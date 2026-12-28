#!/usr/bin/env bash
# ==============================================================================
# 同名包 release 对齐与预编译版本检查（参考 QiuSimons/OpenWrt-Add）
#
# 1. 源码编译包（--source-dir）：若上游 OpenWrt 源存在同名且 PKG_VERSION 相同的包，
#    自动将 PKG_RELEASE 提升到「上游最大值 + 1」，避免 apk 选到上游旧/不兼容包。
# 2. 预编译 APK（--apk-dir）：检查版本号是否低于上游 OpenWrt 源同名包并输出告警。
# ==============================================================================
set -euo pipefail

ARCH="${ARCH:-x86_64}"
OPENWRT_VERSION="${OPENWRT_VERSION:-}"
UPSTREAM_URL="${UPSTREAM_URL:-https://downloads.openwrt.org}"
SOURCE_DIR=""
APK_DIR=""

while [ $# -gt 0 ]; do
    case "$1" in
        --source-dir) SOURCE_DIR="${2:-}"; shift 2 ;;
        --apk-dir)    APK_DIR="${2:-}"; shift 2 ;;
        --arch)       ARCH="${2:-}"; shift 2 ;;
        --version)    OPENWRT_VERSION="${2:-}"; shift 2 ;;
        *)            shift ;;
    esac
done

log()  { printf '[release-align] %s\n' "$*"; }
warn() { printf '[release-align] WARN: %s\n' "$*" >&2; }

[ -n "$OPENWRT_VERSION" ] || { warn "OPENWRT_VERSION 未设置，跳过上游对齐"; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
INDEX="$WORK/index.html"
: > "$INDEX"

feeds_of() {
    curl -fsSL --retry 3 --retry-delay 2 -m 30 \
        "${UPSTREAM_URL%/}/releases/$1/packages/$ARCH/" 2>/dev/null \
        | grep -oE 'href="[a-z0-9_]+/"' | sed 's/href="//; s#/"##' | sort -u || true
}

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

[ "$fetched" -gt 0 ] || { warn "未取到上游索引，跳过对齐检查"; exit 0; }
log "已加载上游索引: ${fetched} 个 feed (${OPENWRT_VERSION} / ${ARCH})"

escape_re() { printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'; }

max_release() {
    local en eb
    en="$(escape_re "$1")"
    eb="$(escape_re "$2")"
    grep -oE "(^|[^A-Za-z0-9+._-])${en}-${eb}(-r[0-9]+)?\.apk" "$INDEX" 2>/dev/null \
        | sed -E 's/\.apk$//' \
        | sed -E 's/^.*-r([0-9]+)$/\1/; t; s/.*/0/' \
        | sort -n | tail -n 1 || true
}

highest_version() {
    local en
    en="$(escape_re "$1")"
    grep -oE "(^|[^A-Za-z0-9+._-])${en}-[0-9][A-Za-z0-9._~+-]*\.apk" "$INDEX" 2>/dev/null \
        | sed -E 's/\.apk$//' \
        | sed -E "s/^.*[^A-Za-z0-9+._-]${en}-//" \
        | sort -V | tail -n 1 || true
}

if [ -n "$SOURCE_DIR" ] && [ -d "$SOURCE_DIR" ]; then
    bumped=0
    scanned=0
    while IFS= read -r mk; do
        scanned=$((scanned + 1))
        version="$(sed -nE 's/^PKG_VERSION[[:space:]]*:=[[:space:]]*(.*)$/\1/p' "$mk" | head -n 1 | tr -d '[:space:]')"
        release="$(sed -nE 's/^PKG_RELEASE[[:space:]]*:=[[:space:]]*(.*)$/\1/p' "$mk" | head -n 1 | tr -d '[:space:]')"

        case "$version" in ''|*'$'*) continue ;; esac
        [ "$release" = '$(AUTORELEASE)' ] && release=1
        case "$release" in ''|*'$'*|*[!0-9]*) continue ;; esac

        names="$(
            {
                sed -nE 's/^[[:space:]]*define[[:space:]]+Package\/([A-Za-z0-9._+-]+)(\/.*)?[[:space:]]*$/\1/p' "$mk"
                grep -oE 'BuildPackage,[A-Za-z0-9._+-]+' "$mk" | sed 's/^BuildPackage,//' || true
            } | sort -u
        )"
        [ -n "$names" ] || continue

        desired=0
        for name in $names; do
            upstream_release="$(max_release "$name" "$version")"
            if [ -n "$upstream_release" ]; then
                candidate=$((upstream_release + 1))
                [ "$candidate" -gt "$desired" ] && desired="$candidate"
            fi
        done

        [ "$desired" -gt "$release" ] || continue
        log "$(basename "$(dirname "$mk")"): PKG_VERSION=${version}  PKG_RELEASE ${release} -> ${desired}"
        sed -i -E "0,/^PKG_RELEASE[[:space:]]*:=.*/s|^PKG_RELEASE[[:space:]]*:=.*|PKG_RELEASE:=${desired}|" "$mk"
        bumped=$((bumped + 1))
    done < <(find "$SOURCE_DIR" -name Makefile -not -path '*/src/*' -not -path '*/.git/*' | sort)

    log "源码扫描 ${scanned} 个 Makefile，已对齐提升 ${bumped} 个"
fi

if [ -n "$APK_DIR" ] && [ -d "$APK_DIR" ]; then
    for apk_file in "$APK_DIR"/*.apk; do
        [ -f "$apk_file" ] || continue
        base="$(basename "$apk_file" .apk)"
        pkg_name="$(printf '%s' "$base" | sed -E 's/-[0-9].*$//')"
        pkg_ver="${base#${pkg_name}-}"
        [ -n "$pkg_name" ] && [ "$pkg_ver" != "$base" ] || continue

        up_ver="$(highest_version "$pkg_name")"
        [ -n "$up_ver" ] || continue

        winner="$(printf '%s\n%s\n' "$pkg_ver" "$up_ver" | sort -V | tail -n 1)"
        if [ "$winner" != "$pkg_ver" ] || [ "$pkg_ver" = "$up_ver" ]; then
            echo "::warning::[release-align] 预编译包 ${pkg_name} (${pkg_ver}) 不高于 OpenWrt 上游版本 (${up_ver})，apk 可能会优先选用上游包"
        else
            log "预编译包 ${pkg_name}: 本地 ${pkg_ver} > 上游 ${up_ver} (OK)"
        fi
    done
fi
