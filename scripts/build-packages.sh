#!/usr/bin/env bash
# ==============================================================================
# OpenWrt 25.12 自定义 APK 软件源核心构建脚本
#
# 功能总览：
#   1. 准备并解压 OpenWrt 官方 SDK（复用缓存），可选导出宿主机 apk 工具供后续签名索引使用；
#   2. 读取 config/feeds.conf，分类拉取外部源码（src-git / pkg-git / pkg-sparse）、
#      本地模板包（pkg-local / bin-pkg）及第三方预编译包（apk-release / apk-url / apk-tarball）；
#   3. 对源码包执行上游同名包 release 对齐，随后调用 OpenWrt SDK 逐个编译打包为 .apk；
#   4. 统一规范化 .apk 文件名（<包名>-<版本>.apk），校验上游版本冲突，输出预期包清单供闸门校验。
#
# 用法：./scripts/build-packages.sh <TARGET> <SUBTARGET> <VERSION> [OUT_DIR]
# ==============================================================================
set -euo pipefail

# 定位脚本目录与仓库根目录
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 解析命令行参数
TARGET="${1:-}"
SUBTARGET="${2:-}"
VERSION="${3:-}"
OUT_DIR="${4:-}"

if [ -z "$TARGET" ] || [ -z "$SUBTARGET" ] || [ -z "$VERSION" ]; then
    echo "Usage: $0 <TARGET> <SUBTARGET> <VERSION> [OUT_DIR]" >&2
    exit 1
fi

# 可选环境变量开关：
#   ALLOW_PARTIAL_BUILD=1  单包下载/编译失败时不立即中止，交由 verify-manifest.py 用缓存回填
#   SKIP_FINAL_VERIFY=1    跳过脚本末尾的强校验（由工作流下一步的 verify-manifest.py 统一负责）
#   SDK_CACHE_DIR          OpenWrt SDK 压缩包缓存目录
#   SDK_DL_DIR             SDK 的 dl/ 源码下载缓存目录
ALLOW_PARTIAL_BUILD="${ALLOW_PARTIAL_BUILD:-0}"
SKIP_FINAL_VERIFY="${SKIP_FINAL_VERIFY:-0}"
SDK_CACHE_DIR="${SDK_CACHE_DIR:-${ROOT_DIR}/.cache/sdk}"
SDK_DL_DIR="${SDK_DL_DIR:-}"

# 日志、警告、报错退出辅助函数
log() {
    printf '[%s] %s\n' "$(date +'%T')" "$*"
}

warn() {
    printf '::warning::[%s] %s\n' "$(date +'%T')" "$*" >&2
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +'%T')" "$*" >&2
    exit 1
}

# 容错分支：开启部分构建容错时仅发警告并返回 0（让调用方安全执行 continue），否则直接中止脚本
warn_or_die() {
    if [ "$ALLOW_PARTIAL_BUILD" = "1" ]; then
        warn "$*"
        return 0
    else
        die "$*"
    fi
}

# 将 OpenWrt Target 映射为 APK 包架构（ARCH）与 Go 二进制架构（GOARCH）
case "$TARGET" in
    x86)
        ARCH="x86_64"
        GOARCH="amd64"
        ;;
    rockchip)
        ARCH="aarch64_generic"
        GOARCH="arm64"
        ;;
    *)
        die "Unsupported target: ${TARGET}"
        ;;
esac

# 默认输出目录为 dist/<ARCH>
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist/${ARCH}}"

# ------------------------------------------------------------------------------
# 规范化 .apk 文件名：通过读取 APK 内部元数据，统一重命名为 "<包名>-<版本>.apk"
# 避免第三方 Release 提供的各种不规则文件名（带下划线、前缀等）影响索引和匹配
# ------------------------------------------------------------------------------
normalize_apk_file() {
    local apk_bin="$1"
    local apk_file="$2"
    local dir base meta tmp_adb
    [ -x "$apk_bin" ] && [ -f "$apk_file" ] || return 0
    dir="$(dirname "$apk_file")"
    base="$(basename "$apk_file")"

    # 优先直接用 apk adbdump 读取包内 name/version
    meta="$("$apk_bin" adbdump --format json "$apk_file" 2>/dev/null \
        | jq -r '(.info // .packages[0] // empty) | select(.name and .version) | "\(.name)-\(.version).apk"' 2>/dev/null | head -n 1 || true)"

    # 兜底方案：若直接 dump 失败，则先生成临时索引再从中提取元数据
    if [ -z "$meta" ]; then
        tmp_adb="$(mktemp)"
        if "$apk_bin" mkndx --allow-untrusted --output "$tmp_adb" "$apk_file" >/dev/null 2>&1; then
            meta="$("$apk_bin" adbdump --format json "$tmp_adb" 2>/dev/null \
                | jq -r '(.packages[0] // empty) | select(.name and .version) | "\(.name)-\(.version).apk"' 2>/dev/null | head -n 1 || true)"
        fi
        rm -f "$tmp_adb"
    fi

    # 若标准名与当前文件名不同，执行重命名
    if [ -n "$meta" ] && [ "$meta" != "$base" ]; then
        log "Renaming APK to canonical name: ${base} -> ${meta}"
        mv -f "$apk_file" "${dir}/${meta}"
    fi
}

# ------------------------------------------------------------------------------
# 解析 GitHub Release 的版本号：当配置写 "latest" 时，通过 HTTP 302 跳转提取最新 tag
# （不调用 GitHub REST API，避免触发未认证速率限制）
# ------------------------------------------------------------------------------
resolve_github_tag() {
    local repo="$1"
    local tag="$2"
    if [ "$tag" = "latest" ]; then
        tag="$(curl -fsSI --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/latest" \
            | grep -i '^location:' | head -n 1 | tr -d '\r' | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
        [ -n "$tag" ] || return 1
    fi
    printf '%s\n' "$tag"
}

# ------------------------------------------------------------------------------
# 从指定 GitHub Release 页面中按正则匹配出唯一附件名并拼出下载直链
# 参数：$1=repo  $2=tag  $3=asset_regex  $4=可选后缀过滤（如 '\.apk'）
# ------------------------------------------------------------------------------
resolve_release_asset_url() {
    local repo="$1" tag="$2" asset_regex="$3" suffix_re="${4:-}"
    local assets matched_asset

    assets="$(curl -fsSL --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/expanded_assets/${tag}" \
        | grep -oE "href=\"/${repo}/releases/download/[^\"]+${suffix_re}\"" \
        | sed -E 's|.*/([^/]+)"$|\1|' | sort -u || true)"
    [ -n "$assets" ] || return 1

    matched_asset="$(printf '%s\n' "$assets" | grep -E "$asset_regex" | head -n 1 || true)"
    [ -n "$matched_asset" ] || return 1

    printf 'https://github.com/%s/releases/download/%s/%s\n' "$repo" "$tag" "$matched_asset"
}

FEEDS_CONF="${ROOT_DIR}/config/feeds.conf"
PKGS_CONF="${ROOT_DIR}/config/packages.conf"

# 清空并初始化输出目录，保证每次构建产物干净
mkdir -p "$OUT_DIR" "$SDK_CACHE_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
SDK_CACHE_DIR="$(cd "$SDK_CACHE_DIR" && pwd)"
rm -rf "${OUT_DIR:?}"/*

# 读取配置文件中所有非空、非 "#" 注释的有效行
read_active_lines() {
    local file="$1"
    [ -f "$file" ] || return 0
    grep -vE '^[[:space:]]*(#|$)' "$file" || true
}

FEED_LINES="$(read_active_lines "$FEEDS_CONF")"
PKG_LINES="$(read_active_lines "$PKGS_CONF")"

if [ -z "$FEED_LINES" ]; then
    die "No active entries configured in ${FEEDS_CONF}"
fi

# ------------------------------------------------------------------------------
# 阶段 1：准备 OpenWrt SDK（复用缓存或自动下载并解压）
# ------------------------------------------------------------------------------
WORK_DIR="${ROOT_DIR}/build_sdk_${TARGET}_${SUBTARGET}"
mkdir -p "$WORK_DIR"
MANIFEST_OUT="${MANIFEST_OUT:-${WORK_DIR}/expected-${ARCH}.txt}"

# 查找缓存的 SDK 压缩包；未命中则调用 download-sdk.sh 下载
SDK_ARCHIVE="$(find "$SDK_CACHE_DIR" -maxdepth 1 -type f -name "openwrt-sdk-${VERSION}-${TARGET}-${SUBTARGET}_*.tar.zst" | head -n 1 || true)"
if [ -z "$SDK_ARCHIVE" ] || [ ! -s "$SDK_ARCHIVE" ]; then
    SDK_CACHE_DIR="$SDK_CACHE_DIR" bash "${SCRIPT_DIR}/download-sdk.sh" "$TARGET" "$SUBTARGET" "$VERSION"
    SDK_ARCHIVE="$(find "$SDK_CACHE_DIR" -maxdepth 1 -type f -name "openwrt-sdk-${VERSION}-${TARGET}-${SUBTARGET}_*.tar.zst" | head -n 1 || true)"
fi
[ -n "$SDK_ARCHIVE" ] && [ -s "$SDK_ARCHIVE" ] || die "SDK archive not found in ${SDK_CACHE_DIR}"

SDK_FILE="$(basename "$SDK_ARCHIVE")"
SDK_DIR="${WORK_DIR}/${SDK_FILE%.tar.zst}"

if [ ! -d "$SDK_DIR" ]; then
    log "Extracting SDK: ${SDK_ARCHIVE}"
    tar --zstd -xf "$SDK_ARCHIVE" -C "$WORK_DIR"
fi

[ -d "$SDK_DIR" ] || die "Extracted SDK directory not found: ${SDK_DIR}"

# 如果配置了 SDK_DL_DIR，将 SDK 内部的 dl/ 目录软链接过去，实现源码压缩包跨次缓存复用
if [ -n "$SDK_DL_DIR" ]; then
    mkdir -p "$SDK_DL_DIR"
    SDK_DL_DIR="$(cd "$SDK_DL_DIR" && pwd)"
    rm -rf "${SDK_DIR}/dl"
    ln -sfn "$SDK_DL_DIR" "${SDK_DIR}/dl"
    log "Linked SDK dl cache: ${SDK_DIR}/dl -> ${SDK_DL_DIR}"
fi

cd "$SDK_DIR"

# 定位 SDK 内置的宿主机版 apk 工具
HOST_APK="${SDK_DIR}/staging_dir/host/bin/apk"
[ -x "$HOST_APK" ] || die "Host apk binary not found in SDK: ${HOST_APK}"

# 如果指定了 EXPORT_APK_TOOL_DIR，把 apk 及它依赖的共享库打包为 tar.gz，供 publish 阶段签名索引使用
if [ -n "${EXPORT_APK_TOOL_DIR:-}" ]; then
    mkdir -p "$EXPORT_APK_TOOL_DIR"
    tmp_apk_stage="$(mktemp -d)"
    mkdir -p "${tmp_apk_stage}/bin" "${tmp_apk_stage}/lib"
    cp -af "$HOST_APK" "${tmp_apk_stage}/bin/apk"
    if [ -f "${SDK_DIR}/staging_dir/host/bin/.apk.bin" ]; then
        cp -af "${SDK_DIR}/staging_dir/host/bin/.apk.bin" "${tmp_apk_stage}/bin/.apk.bin"
    fi
    if [ -d "${SDK_DIR}/staging_dir/host/lib" ]; then
        find "${SDK_DIR}/staging_dir/host/lib" -maxdepth 1 \( -type f -o -type l \) -name '*.so*' \
            -exec cp -af {} "${tmp_apk_stage}/lib/" \;
    fi
    # 自检打包的 apk 可执行，再压缩归档（tar.gz 能完整保留隐藏文件、符号链接与权限）
    "${tmp_apk_stage}/bin/apk" --version || die "Staged apk tool failed self-test"
    tar -czf "${EXPORT_APK_TOOL_DIR}/apk-tool.tar.gz" -C "$tmp_apk_stage" .
    rm -rf "$tmp_apk_stage"
    log "Exported self-tested host apk tarball to ${EXPORT_APK_TOOL_DIR}/apk-tool.tar.gz"
fi

# ------------------------------------------------------------------------------
# 阶段 2：逐行解析 config/feeds.conf，拉取源码、打包二进制或下载预编译 APK
# ------------------------------------------------------------------------------
cp -f feeds.conf.default feeds.conf
CUSTOM_FEEDS=()       # 需要通过 SDK feeds 机制更新安装的自定义源名
RELEASE_PKGS=()       # 通过预编译方式直接下载的预期包名清单
CUSTOM_SRC_DIR="${SDK_DIR}/custom-src"  # 存放所有零散源码包与本地包的临时自定义 feed 目录
HAS_LOCAL_CUSTOM_FEED=0
rm -rf "$CUSTOM_SRC_DIR"

while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    # 将当前行按空格拆分为数组 ftokens，第 0 项为源类型
    read -r -a ftokens <<< "$line"
    feed_type="${ftokens[0]}"

    case "$feed_type" in
        src-git|src-git-full|src-link)
            # 标准 OpenWrt feed 仓库：直接追加到 SDK 的 feeds.conf
            feed_name="${ftokens[1]:-}"
            [ -n "$feed_name" ] || die "Invalid feed line in ${FEEDS_CONF}: ${line}"
            printf '%s\n' "$line" >> feeds.conf
            CUSTOM_FEEDS+=("$feed_name")
            ;;
        pkg-git)
            # 独立单包 Git 仓库（根目录即 Makefile）：克隆到 custom-src/<pkg_dir>
            [ "${#ftokens[@]}" -ge 3 ] || die "Invalid pkg-git line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            url="${ftokens[2]}"
            ref="${ftokens[3]:-}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"
            rm -rf "$dest"

            log "Fetching pkg-git '${pkg_dir}' from ${url}${ref:+ (${ref})}..."
            if [ -z "$ref" ]; then
                git clone --depth=1 "$url" "$dest" || { warn_or_die "Failed to clone ${url}"; continue; }
            elif [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
                # 40 位十六进制字符串视为具体 commit SHA
                git clone "$url" "$dest" && git -C "$dest" checkout "$ref" || { warn_or_die "Failed to checkout ${url}@${ref}"; continue; }
            else
                git clone --depth=1 --branch "$ref" "$url" "$dest" || { warn_or_die "Failed to clone ${url} (${ref})"; continue; }
            fi
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        pkg-sparse)
            # 从大型 monorepo 中只稀疏拉取某一个子目录（例如 immortalwrt/packages 里的 net/vlmcsd）
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid pkg-sparse line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            url="${ftokens[2]}"
            branch="${ftokens[3]}"
            subdir="${ftokens[4]}"
            commit="${ftokens[5]:-}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"

            tmp_sparse="$(mktemp -d)"
            sparse_ok=1
            if [ -n "$commit" ]; then
                log "Sparse-cloning '${subdir}' as '${pkg_dir}' from ${url} (${branch}@${commit})..."
                git init -q "$tmp_sparse" \
                    && git -C "$tmp_sparse" remote add origin "$url" \
                    && git -C "$tmp_sparse" sparse-checkout set "$subdir" \
                    && git -C "$tmp_sparse" fetch --depth=1 --filter=blob:none origin "$commit" \
                    && git -C "$tmp_sparse" checkout --detach FETCH_HEAD || sparse_ok=0
            else
                log "Sparse-cloning '${subdir}' as '${pkg_dir}' from ${url} (${branch})..."
                git clone --depth=1 --filter=blob:none --sparse --branch "$branch" "$url" "$tmp_sparse" \
                    && git -C "$tmp_sparse" sparse-checkout set "$subdir" || sparse_ok=0
            fi
            if [ "$sparse_ok" -ne 1 ] || [ ! -d "${tmp_sparse}/${subdir}" ]; then
                rm -rf "$tmp_sparse"
                warn_or_die "Sparse subdir fetch failed: ${subdir} in ${url} (${branch}${commit:+@${commit}})"
                continue
            fi
            rm -rf "$dest"
            mv "${tmp_sparse}/${subdir}" "$dest"
            rm -rf "$tmp_sparse"
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        pkg-local)
            # 本仓库 ./packages/<pkg_dir> 下的自定义包（如 mwan3 中文翻译包）
            [ "${#ftokens[@]}" -ge 2 ] || die "Invalid pkg-local line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            src_pkg="${ROOT_DIR}/packages/${pkg_dir}"
            [ -d "$src_pkg" ] || die "Local package directory not found: ${src_pkg}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"
            rm -rf "$dest"
            cp -af "$src_pkg" "$dest"
            log "Staged local package '${pkg_dir}'"
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        bin-pkg)
            # 下载官方预编译二进制压缩包（如 AdGuardHome），提取主程序放入本地 Makefile 模板打包成 APK
            [ "${#ftokens[@]}" -ge 7 ] || die "Invalid bin-pkg line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            repo="${ftokens[2]}"
            tag="$(resolve_github_tag "$repo" "${ftokens[3]}" || true)"
            [ -n "$tag" ] || { warn_or_die "Failed to resolve tag for ${repo}"; continue; }
            # 把正则与归档内路径中的 {ARCH} / {GOARCH} / {TAG} / {VER} 占位符替换为当前值
            clean_ver="${tag#v}"
            asset_regex="${ftokens[4]//\{ARCH\}/${ARCH}}"
            asset_regex="${asset_regex//\{GOARCH\}/${GOARCH}}"
            asset_regex="${asset_regex//\{TAG\}/${tag}}"
            asset_regex="${asset_regex//\{VER\}/${clean_ver}}"
            tar_member="${ftokens[5]//\{ARCH\}/${ARCH}}"
            tar_member="${tar_member//\{GOARCH\}/${GOARCH}}"
            tar_member="${tar_member//\{TAG\}/${tag}}"
            tar_member="${tar_member//\{VER\}/${clean_ver}}"
            dest_file_name="${ftokens[6]}"

            src_pkg="${ROOT_DIR}/packages/${pkg_dir}"
            [ -d "$src_pkg" ] || die "Local package template directory not found: ${src_pkg}"

            # 匹配 GitHub Release 中对应的压缩包下载链接
            tar_url="$(resolve_release_asset_url "$repo" "$tag" "$asset_regex" || true)"
            [ -n "$tar_url" ] || { warn_or_die "No asset matching '${asset_regex}' in ${repo} (${tag})"; continue; }
            matched_asset="$(basename "$tar_url")"
            log "Downloading binary tarball for local package '${pkg_dir}': ${tar_url}"
            tmp_tar_dir="$(mktemp -d)"
            if ! curl -fsSL --retry 3 --retry-delay 2 "$tar_url" -o "${tmp_tar_dir}/${matched_asset}"; then
                rm -rf "$tmp_tar_dir"
                warn_or_die "Failed to download ${tar_url}"
                continue
            fi
            tar -xf "${tmp_tar_dir}/${matched_asset}" -C "$tmp_tar_dir"

            if [ ! -f "${tmp_tar_dir}/${tar_member}" ]; then
                rm -rf "$tmp_tar_dir"
                warn_or_die "Expected archive member not found: ${tar_member} in ${tar_url}"
                continue
            fi

            # 复制本地模板并把提取出的二进制放进 files/ 目录，再同步更新 Makefile 的 PKG_VERSION
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"
            rm -rf "$dest"
            cp -af "$src_pkg" "$dest"
            mkdir -p "${dest}/files"
            cp -vf "${tmp_tar_dir}/${tar_member}" "${dest}/files/${dest_file_name}"
            chmod 0755 "${dest}/files/${dest_file_name}"
            rm -rf "$tmp_tar_dir"
            [ -s "${dest}/files/${dest_file_name}" ] || { warn_or_die "Extracted binary is empty: ${dest}/files/${dest_file_name}"; continue; }

            clean_ver="${tag#v}"
            if [ -f "${dest}/Makefile" ] && [[ "$clean_ver" =~ ^[0-9] ]]; then
                sed -i -E "s|^PKG_VERSION:=.*|PKG_VERSION:=${clean_ver}|" "${dest}/Makefile"
            fi
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        apk-release)
            # 直接从 GitHub Release 下载现成的单个 .apk 文件（零编译）
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid apk-release line in ${FEEDS_CONF}: ${line}"
            repo="${ftokens[1]}"
            rpkg="${ftokens[3]}"
            RELEASE_PKGS+=("$rpkg")
            tag="$(resolve_github_tag "$repo" "${ftokens[2]}" || true)"
            [ -n "$tag" ] || { warn_or_die "Failed to resolve tag for ${repo} (${rpkg})"; continue; }
            asset_regex="${ftokens[4]//\{ARCH\}/${ARCH}}"

            apk_url="$(resolve_release_asset_url "$repo" "$tag" "$asset_regex" '\.apk' || true)"
            [ -n "$apk_url" ] || { warn_or_die "No .apk asset matching '${asset_regex}' in ${repo} (${tag}) for ${rpkg}"; continue; }
            matched_asset="$(basename "$apk_url")"
            log "Downloading prebuilt release APK (${rpkg}): ${apk_url}"
            if curl -fsSL --retry 3 --retry-delay 2 "$apk_url" -o "${OUT_DIR}/${matched_asset}"; then
                normalize_apk_file "$HOST_APK" "${OUT_DIR}/${matched_asset}"
            else
                rm -f "${OUT_DIR}/${matched_asset}"
                warn_or_die "Failed to download ${apk_url}"
                continue
            fi
            ;;
        apk-url)
            # 直接从任意直链 URL 下载单个 .apk 文件
            [ "${#ftokens[@]}" -ge 3 ] || die "Invalid apk-url line in ${FEEDS_CONF}: ${line}"
            rpkg="${ftokens[1]}"
            RELEASE_PKGS+=("$rpkg")
            apk_url="${ftokens[2]//\{ARCH\}/${ARCH}}"
            apk_base="$(basename "${apk_url%%\?*}")"
            [ -n "$apk_base" ] || die "Invalid apk-url filename in ${FEEDS_CONF}: ${line}"

            log "Downloading direct prebuilt APK (${rpkg}): ${apk_url}"
            if curl -fsSL --retry 3 --retry-delay 2 "$apk_url" -o "${OUT_DIR}/${apk_base}"; then
                normalize_apk_file "$HOST_APK" "${OUT_DIR}/${apk_base}"
            else
                rm -f "${OUT_DIR}/${apk_base}"
                warn_or_die "Failed to download ${apk_url}"
                continue
            fi
            ;;
        apk-tarball)
            # 从 GitHub Release 下载包含多个 .apk 的压缩包（如 mosdns），解压并收集全部 .apk
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid apk-tarball line in ${FEEDS_CONF}: ${line}"
            repo="${ftokens[1]}"
            # 把第 4 项及之后的所有预期包名登记到 RELEASE_PKGS
            for rpkg in "${ftokens[@]:4}"; do
                RELEASE_PKGS+=("$rpkg")
            done
            tag="$(resolve_github_tag "$repo" "${ftokens[2]}" || true)"
            [ -n "$tag" ] || { warn_or_die "Failed to resolve tag for ${repo}"; continue; }
            asset_regex="${ftokens[3]//\{ARCH\}/${ARCH}}"

            tar_url="$(resolve_release_asset_url "$repo" "$tag" "$asset_regex" || true)"
            [ -n "$tar_url" ] || { warn_or_die "No asset matching '${asset_regex}' in ${repo} (${tag})"; continue; }
            matched_asset="$(basename "$tar_url")"
            log "Downloading prebuilt APK tarball: ${tar_url}"
            tmp_tar_dir="$(mktemp -d)"
            if ! curl -fsSL --retry 3 --retry-delay 2 "$tar_url" -o "${tmp_tar_dir}/${matched_asset}"; then
                rm -rf "$tmp_tar_dir"
                warn_or_die "Failed to download ${tar_url}"
                continue
            fi
            tar -xf "${tmp_tar_dir}/${matched_asset}" -C "$tmp_tar_dir"

            extracted_count=0
            while IFS= read -r extracted_apk; do
                dest_apk="${OUT_DIR}/$(basename "$extracted_apk")"
                cp -vf "$extracted_apk" "$dest_apk"
                normalize_apk_file "$HOST_APK" "$dest_apk"
                extracted_count=$((extracted_count + 1))
            done < <(find "$tmp_tar_dir" -type f -name '*.apk')
            rm -rf "$tmp_tar_dir"

            [ "$extracted_count" -gt 0 ] || { warn_or_die "No .apk files found inside ${tar_url}"; continue; }
            ;;
        *)
            die "Unsupported feed type in ${FEEDS_CONF}: ${line}"
            ;;
    esac
done <<< "$FEED_LINES"

# ------------------------------------------------------------------------------
# 阶段 3：使用 OpenWrt SDK 编译 config/packages.conf 中配置的源码包
# ------------------------------------------------------------------------------
ALL_PKGS=()

if [ -n "$PKG_LINES" ]; then
    if [ "$HAS_LOCAL_CUSTOM_FEED" -eq 1 ]; then
        # 修正 LuCI 插件 Makefile 里的相对路径 include ../../luci.mk，使其在自定义 feed 中也能找到 luci.mk
        for mk in "${CUSTOM_SRC_DIR}"/*/Makefile; do
            [ -f "$mk" ] || continue
            sed -i -E 's|^include[[:space:]]+\.\./\.\./luci\.mk|include $(TOPDIR)/feeds/luci/luci.mk|' "$mk"
        done
        # 编译前自动对齐同名包的 PKG_RELEASE，避免与 OpenWrt 官方源冲突
        if [ -f "${SCRIPT_DIR}/fix-colliding-release.sh" ]; then
            bash "${SCRIPT_DIR}/fix-colliding-release.sh" \
                --source-dir "$CUSTOM_SRC_DIR" \
                --arch "$ARCH" \
                --version "$VERSION" || true
        fi
        # 把 custom-src 注册为名为 custom 的本地 feed
        printf 'src-link custom %s\n' "$CUSTOM_SRC_DIR" >> feeds.conf
        CUSTOM_FEEDS+=("custom")
    fi

    # 更新所有软件源索引
    log "Updating feeds..."
    ./scripts/feeds update -a

    # 兼容老旧 LuCI 插件：OpenWrt 25.12 使用 po/zh_Hans，把旧式 po/zh-cn 软链过去以生成中文包
    NORMALIZED_PO=0
    for feed in "${CUSTOM_FEEDS[@]}"; do
        [ -e "feeds/${feed}" ] || continue
        while IFS= read -r po_dir; do
            parent_dir="$(dirname "$po_dir")"
            if [ ! -e "${parent_dir}/zh_Hans" ]; then
                log "Normalizing legacy translation dir: ${po_dir} -> ${parent_dir}/zh_Hans"
                ln -s zh-cn "${parent_dir}/zh_Hans"
                NORMALIZED_PO=1
            fi
        done < <(find -L "feeds/${feed}" -type d -path '*/po/zh-cn')
    done
    if [ "$NORMALIZED_PO" -eq 1 ]; then
        log "Refreshing feed index after normalizing legacy po/zh-cn directories..."
        ./scripts/feeds update -i
    fi

    # 安装 luci-base（用于提供中文语言 Kconfig 符号与 po2lmo 翻译编译工具）
    log "Installing luci-base (for LuCI i18n Kconfig symbols & po2lmo host tool)..."
    ./scripts/feeds install luci-base

    # 强制安装所有自定义源中的软件包定义（-f 允许覆盖官方源中的同名定义）
    for feed in "${CUSTOM_FEEDS[@]}"; do
        log "Installing feed packages from '${feed}'..."
        ./scripts/feeds install -p "$feed" -a -f
    done

    # 生成精简的 SDK .config：启用 APK 格式，关闭全量编译，开启简体中文支持
    cat > .config <<'EOF'
CONFIG_USE_APK=y
# CONFIG_ALL_KMODS is not set
# CONFIG_ALL_NONSHARED is not set
# CONFIG_ALL is not set
CONFIG_PACKAGE_luci-base=y
CONFIG_LUCI_LANG_zh_Hans=y
CONFIG_LUCI_LANG_zh-cn=y
EOF

    # 解析 config/packages.conf，把每个待编译包以 "=m"（模块/独立包）形式写入 .config
    SPECS=()
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        read -r -a tokens <<< "$line"
        [ "${#tokens[@]}" -ge 2 ] || die "Invalid package line in ${PKGS_CONF}: ${line}"

        spec="${tokens[0]}"
        SPECS+=("$spec")

        for pkg in "${tokens[@]:1}"; do
            ALL_PKGS+=("$pkg")
            printf 'CONFIG_PACKAGE_%s=m\n' "$pkg" >> .config
        done
    done <<< "$PKG_LINES"

    # 补全依赖配置
    log "Running make defconfig..."
    make defconfig

    # 按配置顺序依次编译每个包（优先多核并行编译，失败时自动单线程 + 详细日志 V=s 重试便于排错）
    JOBS="$(nproc 2>/dev/null || echo 4)"
    for spec in "${SPECS[@]}"; do
        feed="${spec%%:*}"
        subdir="${spec#*:}"
        pkg_path="package/feeds/${feed}/${subdir}"
        if [ ! -d "$pkg_path" ]; then
            warn_or_die "Package directory not found: ${pkg_path}"
            continue
        fi

        # 若仓库内维护了自定义合并版 OAF 特征库（oaf/feature.bin），在编译 appfilter 前自动覆盖注入
        if [ "${feed}:${subdir}" = "oaf:open-app-filter" ] && [ -f "${ROOT_DIR}/oaf/feature.bin" ]; then
            log "Injecting custom OAF feature library: oaf/feature.bin -> ${pkg_path}/files/feature.bin"
            cp -f "${ROOT_DIR}/oaf/feature.bin" "${pkg_path}/files/feature.bin"
        fi

        # 若该包需要 po2lmo 工具编译翻译且尚未编出，则先编宿主机版 luci-base
        if grep -q 'po2lmo' "${pkg_path}/Makefile" 2>/dev/null && [ ! -x "${SDK_DIR}/staging_dir/hostpkg/bin/po2lmo" ] && [ ! -x "${SDK_DIR}/staging_dir/host/bin/po2lmo" ]; then
            log "Building luci-base host tool (po2lmo)..."
            make package/feeds/luci/luci-base/host/compile -j"$JOBS"
        fi

        log "Compiling ${pkg_path}..."
        if ! make "${pkg_path}/compile" -j"$JOBS"; then
            log "Parallel build failed for ${feed}/${subdir}, retrying with -j1 V=s for diagnostics..."
            if ! make "${pkg_path}/compile" -j1 V=s; then
                warn_or_die "Compilation failed for ${pkg_path}"
                continue
            fi
        fi
    done

    # 收集所有编译好的 .apk（先按自定义 feed 目录收，再按包名从 bin/targets 与 bin/packages 补收内核模块等）
    log "Collecting compiled .apk packages into ${OUT_DIR}..."
    for feed in "${CUSTOM_FEEDS[@]}"; do
        if [ -d "bin/packages" ]; then
            find "bin/packages" -path "*/${feed}/*.apk" -type f -exec cp -vf {} "$OUT_DIR/" \;
        fi
    done

    SEARCH_DIRS=()
    [ -d "bin/targets/${TARGET}/${SUBTARGET}/packages" ] && SEARCH_DIRS+=("bin/targets/${TARGET}/${SUBTARGET}/packages")
    [ -d "bin/packages" ] && SEARCH_DIRS+=("bin/packages")

    if [ "${#SEARCH_DIRS[@]}" -gt 0 ]; then
        for pkg in "${ALL_PKGS[@]}"; do
            find "${SEARCH_DIRS[@]}" -type f \( -name "${pkg}-[0-9]*.apk" -o -name "${pkg}_*.apk" \) -exec cp -vf {} "$OUT_DIR/" \;
        done
    fi
else
    log "No source-compiled packages configured in ${PKGS_CONF}; using prebuilt APKs only."
fi

# ------------------------------------------------------------------------------
# 阶段 4：规范化文件名、检查上游版本冲突、生成预期清单
# ------------------------------------------------------------------------------
for apk_file in "${OUT_DIR}"/*.apk; do
    [ -f "$apk_file" ] && normalize_apk_file "$HOST_APK" "$apk_file"
done

# 检查预编译 APK 是否落后于 OpenWrt 官方源版本
if [ -f "${SCRIPT_DIR}/fix-colliding-release.sh" ]; then
    bash "${SCRIPT_DIR}/fix-colliding-release.sh" \
        --apk-dir "$OUT_DIR" \
        --arch "$ARCH" \
        --version "$VERSION" || true
fi

# 合并源码编译包与预编译包的预期清单，去重写入 MANIFEST_OUT 供 verify-manifest.py 闸门校验
REQUIRED_PKGS=()
[ "${#ALL_PKGS[@]}" -gt 0 ] && REQUIRED_PKGS+=("${ALL_PKGS[@]}")
[ "${#RELEASE_PKGS[@]}" -gt 0 ] && REQUIRED_PKGS+=("${RELEASE_PKGS[@]}")

mkdir -p "$(dirname "$MANIFEST_OUT")"
if [ "${#REQUIRED_PKGS[@]}" -gt 0 ]; then
    printf '%s\n' "${REQUIRED_PKGS[@]}" | awk '!seen[$0]++' > "$MANIFEST_OUT"
else
    : > "$MANIFEST_OUT"
fi
log "Wrote expected package manifest (${#REQUIRED_PKGS[@]} entries): ${MANIFEST_OUT}"

# 若未跳过末尾校验，检查每个预期包是否都已存在 .apk
if [ "$SKIP_FINAL_VERIFY" != "1" ]; then
    for pkg in "${REQUIRED_PKGS[@]}"; do
        if ! compgen -G "${OUT_DIR}/${pkg}-[0-9]*.apk" >/dev/null && ! compgen -G "${OUT_DIR}/${pkg}_*.apk" >/dev/null; then
            log "Available .apk files in ${OUT_DIR}:"
            ls -la "$OUT_DIR" || true
            die "Missing expected APK for configured package: ${pkg}"
        fi
    done
fi

log "Collected APKs for ${ARCH} (${VERSION}):"
ls -la "$OUT_DIR" || true
