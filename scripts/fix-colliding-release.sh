#!/usr/bin/env bash
# ==============================================================================
# 同名包 release 对齐与预编译版本检查（参考 QiuSimons/OpenWrt-Add）
#
# 背景：OpenWrt 25.12 的 apk 包管理器在多个软件源存在同名包时，会自动选择“版本号更高”的那一份。
# 本脚本做两件事：
#   1. 源码编译包（--source-dir）：若 OpenWrt 官方源已有同名且 PKG_VERSION 相同的包，
#      自动将我们 Makefile 里的 PKG_RELEASE 提升到「上游最大值 + 1」，保证固件优先选我们的包。
#   2. 预编译 APK（--apk-dir）：比对已收集的预编译包与官方源版本，若不高于上游则打印警告。
# ==============================================================================
set -euo pipefail

# 默认参数，可通过环境变量或命令行选项覆盖
ARCH="${ARCH:-x86_64}"
OPENWRT_VERSION="${OPENWRT_VERSION:-}"
UPSTREAM_URL="${UPSTREAM_URL:-https://downloads.openwrt.org}"
SOURCE_DIR=""
APK_DIR=""

# 解析命令行参数（例如 --source-dir xxx --arch x86_64 --version 25.12.7）
while [ $# -gt 0 ]; do
    case "$1" in
        --source-dir) SOURCE_DIR="${2:-}"; shift 2 ;;
        --apk-dir)    APK_DIR="${2:-}"; shift 2 ;;
        --arch)       ARCH="${2:-}"; shift 2 ;;
        --version)    OPENWRT_VERSION="${2:-}"; shift 2 ;;
        *)            shift ;;
    esac
done

# 日志输出辅助函数
log()  { printf '[release-align] %s\n' "$*"; }
warn() { printf '[release-align] WARN: %s\n' "$*" >&2; }

# 未传 OpenWrt 版本号时直接跳过，不阻塞构建
[ -n "$OPENWRT_VERSION" ] || { warn "OPENWRT_VERSION 未设置，跳过上游对齐"; exit 0; }

# 创建临时目录保存下载的上游目录索引，脚本退出时自动删除
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
INDEX="$WORK/index.html"
: > "$INDEX"

# 从上游目录 HTML 中抓取所有子源名称（如 base、luci、packages、routing、telephony）
feeds_of() {
    curl -fsSL --retry 3 --retry-delay 2 -m 30 \
        "${UPSTREAM_URL%/}/releases/$1/packages/$ARCH/" 2>/dev/null \
        | grep -oE 'href="[a-z0-9_]+/"' | sed 's/href="//; s#/"##' | sort -u || true
}

# 依次拉取上游各子源的包列表并合并到 $INDEX 中
fetched=0
for feed in $(feeds_of "$OPENWRT_VERSION"); do
    if curl -fsSL --retry 3 --retry-delay 2 -m 60 \
        "${UPSTREAM_URL%/}/releases/$OPENWRT_VERSION/packages/$ARCH/$feed/" -o "$WORK/feed.html" 2>/dev/null; then
        cat "$WORK/feed.html" >> "$INDEX"
        fetched=$((fetched + 1))
    else
        warn "拉取上游索引失败: ${OPENWRT_VERSION}/${ARCH}/${feed}"
    fi
done

# 若网络异常导致上游索引全未拉到，仅告警并放行，不影响正常编译
[ "$fetched" -gt 0 ] || { warn "未取到上游索引，跳过对齐检查"; exit 0; }
log "已加载上游索引: ${fetched} 个 feed (${OPENWRT_VERSION} / ${ARCH})"

# 将包名或版本号中的正则特殊字符（如 . + -）转义，防止 grep 误匹配
escape_re() { printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'; }

# 查询上游索引中「指定包名 + 指定主版本」的最大 -rN 修订号（无 -rN 时按 0 计）
max_release() {
    local en eb
    en="$(escape_re "$1")"
    eb="$(escape_re "$2")"
    grep -oE "(^|[^A-Za-z0-9+._-])${en}-${eb}(-r[0-9]+)?\.apk" "$INDEX" 2>/dev/null \
        | sed -E 's/\.apk$//' \
        | sed -E 's/^.*-r([0-9]+)$/\1/; t; s/.*/0/' \
        | sort -n | tail -n 1 || true
}

# 查询上游索引中某个包名出现的最高完整版本号（sort -V 按版本号自然排序）
highest_version() {
    local en
    en="$(escape_re "$1")"
    grep -oE "(^|[^A-Za-z0-9+._-])${en}-[0-9][A-Za-z0-9._~+-]*\.apk" "$INDEX" 2>/dev/null \
        | sed -E 's/\.apk$//' \
        | sed -E "s/^.*[^A-Za-z0-9+._-]${en}-//" \
        | sort -V | tail -n 1 || true
}

# ------------------------------------------------------------------------------
# 阶段 1：扫描源码目录中的 Makefile，自动提升同名同版本包的 PKG_RELEASE
# ------------------------------------------------------------------------------
if [ -n "$SOURCE_DIR" ] && [ -d "$SOURCE_DIR" ]; then
    bumped=0
    scanned=0
    while IFS= read -r mk; do
        scanned=$((scanned + 1))
        # 提取 Makefile 中的 PKG_VERSION 和 PKG_RELEASE
        version="$(sed -nE 's/^PKG_VERSION[[:space:]]*:=[[:space:]]*(.*)$/\1/p' "$mk" | head -n 1 | tr -d '[:space:]')"
        release="$(sed -nE 's/^PKG_RELEASE[[:space:]]*:=[[:space:]]*(.*)$/\1/p' "$mk" | head -n 1 | tr -d '[:space:]')"

        # 若版本号为空或包含变量引用（如 $(...)），则跳过不改写
        case "$version" in ''|*'$'*) continue ;; esac
        [ "$release" = '$(AUTORELEASE)' ] && release=1
        case "$release" in ''|*'$'*|*[!0-9]*) continue ;; esac

        # 从 Makefile 中提取该包定义的所有产出包名（define Package/xxx 与 BuildPackage,xxx）
        names="$(
            {
                sed -nE 's/^[[:space:]]*define[[:space:]]+Package\/([A-Za-z0-9._+-]+)(\/.*)?[[:space:]]*$/\1/p' "$mk"
                grep -oE 'BuildPackage,[A-Za-z0-9._+-]+' "$mk" | sed 's/^BuildPackage,//' || true
            } | sort -u
        )"
        [ -n "$names" ] || continue

        # 逐个包名查上游最大 release，取「上游最大值 + 1」作为目标值
        desired=0
        for name in $names; do
            upstream_release="$(max_release "$name" "$version")"
            if [ -n "$upstream_release" ]; then
                candidate=$((upstream_release + 1))
                [ "$candidate" -gt "$desired" ] && desired="$candidate"
            fi
        done

        # 若当前 release 已经高于上游则无需改动
        [ "$desired" -gt "$release" ] || continue
        log "$(basename "$(dirname "$mk")"): PKG_VERSION=${version}  PKG_RELEASE ${release} -> ${desired}"
        # 原地替换 Makefile 中第一处 PKG_RELEASE 定义
        sed -i -E "0,/^PKG_RELEASE[[:space:]]*:=.*/s|^PKG_RELEASE[[:space:]]*:=.*|PKG_RELEASE:=${desired}|" "$mk"
        bumped=$((bumped + 1))
    done < <(find "$SOURCE_DIR" -name Makefile -not -path '*/src/*' -not -path '*/.git/*' | sort)

    log "源码扫描 ${scanned} 个 Makefile，已对齐提升 ${bumped} 个"
fi

# ------------------------------------------------------------------------------
# 阶段 2：扫描已收集的预编译 APK，若版本不高于上游则打印 Actions 警告提醒
# ------------------------------------------------------------------------------
if [ -n "$APK_DIR" ] && [ -d "$APK_DIR" ]; then
    for apk_file in "$APK_DIR"/*.apk; do
        [ -f "$apk_file" ] || continue
        base="$(basename "$apk_file" .apk)"
        # 按 "包名-数字开头的版本号" 拆分出包名与版本
        pkg_name="$(printf '%s' "$base" | sed -E 's/-[0-9].*$//')"
        pkg_ver="${base#${pkg_name}-}"
        [ -n "$pkg_name" ] && [ "$pkg_ver" != "$base" ] || continue

        # 若上游没有同名包则直接跳过
        up_ver="$(highest_version "$pkg_name")"
        [ -n "$up_ver" ] || continue

        # 用 sort -V 比较版本号，若本地版本 <= 上游版本则输出警告
        winner="$(printf '%s\n%s\n' "$pkg_ver" "$up_ver" | sort -V | tail -n 1)"
        if [ "$winner" != "$pkg_ver" ] || [ "$pkg_ver" = "$up_ver" ]; then
            echo "::warning::[release-align] 预编译包 ${pkg_name} (${pkg_ver}) 不高于 OpenWrt 上游版本 (${up_ver})，apk 可能会优先选用上游包"
        else
            log "预编译包 ${pkg_name}: 本地 ${pkg_ver} > 上游 ${up_ver} (OK)"
        fi
    done
fi
