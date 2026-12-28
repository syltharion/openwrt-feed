#!/usr/bin/env bash
# ==============================================================================
# 生成签名 APK 软件源索引（packages.adb）与展示网页（index.html）
# 用法：./scripts/publish-index.sh [SITE_DIR] [APK_TOOL_DIR] [OPENWRT_VERSION]
# ==============================================================================
set -euo pipefail

# 读取参数，未传则使用默认值
SITE_DIR="${1:-site}"
APK_TOOL_DIR="${2:-apk-tool}"
OPENWRT_VERSION="${3:-unknown}"

# 日志与报错退出辅助函数
log() {
    printf '[%s] %s\n' "$(date +'%T')" "$*"
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +'%T')" "$*" >&2
    exit 1
}

# 确认静态站点目录存在，并转换为绝对路径
[ -d "$SITE_DIR" ] || die "Site directory not found: ${SITE_DIR}"
SITE_DIR="$(cd "$SITE_DIR" && pwd)"

# 解压从构建阶段传过来的宿主机 apk 工具压缩包（保留符号链接和可执行权限）
if [ -f "${APK_TOOL_DIR}/apk-tool.tar.gz" ]; then
    tar -xzf "${APK_TOOL_DIR}/apk-tool.tar.gz" -C "${APK_TOOL_DIR}"
fi

# 补回可能被 Actions artifact zip 丢失的可执行权限
chmod +x "${APK_TOOL_DIR}/bin/apk" "${APK_TOOL_DIR}/bin/.apk.bin" "${APK_TOOL_DIR}/apk" "${APK_TOOL_DIR}/.apk.bin" 2>/dev/null || true
find "${APK_TOOL_DIR}/lib" -maxdepth 1 -type f -name 'ld-linux-*.so*' -exec chmod +x {} + 2>/dev/null || true

# 查找可用的 apk 可执行文件（优先使用从 SDK 导出的版本，保证与 OpenWrt 25.12 格式完全一致）
APK_BIN=""
for candidate in "${APK_TOOL_DIR}/bin/apk" "${APK_TOOL_DIR}/apk" "$(command -v apk || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
        APK_BIN="$candidate"
        break
    fi
done
[ -n "$APK_BIN" ] || die "Executable apk binary not found in ${APK_TOOL_DIR} or PATH"
APK_BIN="$(cd "$(dirname "$APK_BIN")" && pwd)/$(basename "$APK_BIN")"

# 如果直接运行 apk 缺少动态库，则通过 SDK 自带的动态链接器 ld-linux 或局部 LD_LIBRARY_PATH 启动
# （避免污染全局 LD_LIBRARY_PATH 影响系统自带的 openssl / curl 等命令）
APK_RUNNER=("$APK_BIN")
if ! "$APK_BIN" --version >/dev/null 2>&1 && [ -d "${APK_TOOL_DIR}/lib" ]; then
    LIB_DIR="$(cd "${APK_TOOL_DIR}/lib" && pwd)"
    LD_SO="$(find "$LIB_DIR" -maxdepth 1 \( -type f -o -type l \) -name 'ld-linux-*.so*' | head -n 1 || true)"
    if [ -n "$LD_SO" ] && [ -x "$LD_SO" ] && "$LD_SO" --library-path "$LIB_DIR" "$APK_BIN" --version >/dev/null 2>&1; then
        APK_RUNNER=("$LD_SO" --library-path "$LIB_DIR" "$APK_BIN")
    elif env LD_LIBRARY_PATH="${LIB_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" "$APK_BIN" --version >/dev/null 2>&1; then
        APK_RUNNER=(env LD_LIBRARY_PATH="${LIB_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" "$APK_BIN")
    fi
fi

# 统一封装调用 apk 工具的函数
run_apk() {
    "${APK_RUNNER[@]}" "$@"
}

# 自检 apk 是否能正常运行
APK_VER="$(run_apk --version 2>/dev/null | head -n 1 || true)"
run_apk --version >/dev/null 2>&1 || die "Failed to execute apk binary: ${APK_RUNNER[*]}"
log "Using apk binary: ${APK_RUNNER[*]} (${APK_VER})"

# 创建临时目录存放私钥，脚本退出时自动彻底清除，绝不把私钥留在站点目录里
KEY_TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$KEY_TMP_DIR"' EXIT

PRIV_KEY="${KEY_TMP_DIR}/private-key.pem"
PUB_KEY_DIR="${SITE_DIR}/keys"
PUB_KEY="${PUB_KEY_DIR}/openwrt-feed.pem"
mkdir -p "$PUB_KEY_DIR"

# 准备签名私钥：优先使用 GitHub Secrets 中配置的持久化私钥，未配置时临时生成一把 ECDSA 密钥
if [ -n "${APK_SIGNING_KEY:-}" ]; then
    log "Using persistent private signing key from APK_SIGNING_KEY secret."
    (
        # umask 077 保证私钥文件仅当前用户可读（权限 600）
        umask 077
        printf '%s\n' "$APK_SIGNING_KEY" > "$PRIV_KEY"
    )
else
    log "WARNING: APK_SIGNING_KEY secret is not set; generating an ephemeral ECDSA signing key for this publish."
    log "WARNING: Configure APK_SIGNING_KEY in GitHub Secrets so already-flashed routers can run 'apk upgrade' seamlessly."
    (
        umask 077
        openssl ecparam -name prime256v1 -genkey -noout -out "$PRIV_KEY"
    )
fi

# 从私钥导出公钥，发布到 site/keys/openwrt-feed.pem 供固件和路由器校验签名
openssl pkey -in "$PRIV_KEY" -pubout -out "$PUB_KEY" || die "Failed to extract public key from signing key"
chmod 0644 "$PUB_KEY"

# ------------------------------------------------------------------------------
# 遍历每个架构目录（x86_64 / aarch64_generic），生成并验签 packages.adb 索引
# ------------------------------------------------------------------------------
ARCH_FOUND=0
for arch_dir in "${SITE_DIR}"/*; do
    [ -d "$arch_dir" ] || continue
    arch="$(basename "$arch_dir")"
    [ "$arch" != "keys" ] || continue
    # 若该目录下没有任何 .apk 文件则跳过
    compgen -G "${arch_dir}/*.apk" >/dev/null || continue

    ARCH_FOUND=1
    log "Generating signed APK index for ${arch}..."

    # 参考 OpenWrt-Add：最多重试 5 次，若遇单个损坏 .apk 导致 mkndx 失败，自动剔除坏包后重试
    indexed=0
    attempt=0
    while [ "$attempt" -lt 5 ]; do
        attempt=$((attempt + 1))
        compgen -G "${arch_dir}/*.apk" >/dev/null || break

        # 临时关闭 -e 以捕获 mkndx 的输出和退出码
        set +e
        mkndx_out="$(
            cd "$arch_dir"
            rm -f packages.adb
            run_apk mkndx --allow-untrusted --sign "$PRIV_KEY" --output packages.adb *.apk 2>&1
        )"
        mkndx_rc=$?
        set -e

        if [ "$mkndx_rc" -eq 0 ]; then
            indexed=1
            break
        fi

        # 从报错信息中提取损坏的 .apk 文件名并删除
        printf '%s\n' "$mkndx_out" >&2
        bad_files="$(printf '%s\n' "$mkndx_out" | sed -n 's/^ERROR:[[:space:]]*\([^: ]*\.apk\).*/\1/p' | sort -u || true)"
        removed=0
        for bf in $bad_files; do
            target_file=""
            if [ -f "$bf" ]; then
                target_file="$bf"
            elif [ -f "${arch_dir}/$(basename "$bf")" ]; then
                target_file="${arch_dir}/$(basename "$bf")"
            fi
            if [ -n "$target_file" ]; then
                echo "::warning::[${arch}] removing invalid apk: ${target_file}" >&2
                rm -f "$target_file"
                removed=1
            fi
        done
        # 如果没定位到可剔除的坏包，直接跳出循环并报错
        [ "$removed" -eq 1 ] || break
    done

    [ "$indexed" -eq 1 ] || die "Failed to create signed packages.adb index for ${arch}"

    # 使用刚导出的公钥反向校验 packages.adb 签名，确保线上发布的一定是可验证的合法索引
    log "Verifying ${arch}/packages.adb signature..."
    run_apk verify --keys-dir "$PUB_KEY_DIR" "${arch_dir}/packages.adb" \
        || die "Signature verification failed for ${arch}/packages.adb"
done

[ "$ARCH_FOUND" -eq 1 ] || die "No architecture APK directories found in ${SITE_DIR}"

# 创建 .nojekyll 告诉 GitHub Pages 直接提供静态文件，不要跑 Jekyll 处理
touch "${SITE_DIR}/.nojekyll"

# ------------------------------------------------------------------------------
# 生成简洁的 HTML 首页，方便在浏览器中直观查看公钥、各架构包数量及文件大小
# ------------------------------------------------------------------------------
BUILD_TIME="$(date -u +'%Y-%m-%d %H:%M:%S UTC')"
{
    cat <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>OpenWrt ${OPENWRT_VERSION} Custom APK Feed</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; max-width: 860px; margin: 2rem auto; padding: 0 1rem; line-height: 1.6; color: #222; }
    code, pre { background: #f4f4f6; padding: 0.15rem 0.35rem; border-radius: 4px; }
    h2 { margin-top: 2rem; border-bottom: 1px solid #e5e7eb; padding-bottom: 0.3rem; }
    .meta { color: #666; font-size: 0.9em; margin-left: 0.5rem; }
  </style>
</head>
<body>
  <h1>OpenWrt ${OPENWRT_VERSION} Custom APK Feed</h1>
  <p>Last built: <strong>${BUILD_TIME}</strong></p>
  <p>Public signing key: <a href="./keys/openwrt-feed.pem"><code>keys/openwrt-feed.pem</code></a></p>
EOF
    for arch_dir in "${SITE_DIR}"/*; do
        [ -d "$arch_dir" ] || continue
        arch="$(basename "$arch_dir")"
        [ "$arch" != "keys" ] || continue
        [ -f "${arch_dir}/packages.adb" ] || continue
        apk_count="$(find "$arch_dir" -maxdepth 1 -type f -name '*.apk' | wc -l | xargs)"
        printf '  <h2>%s <span class="meta">(%s packages)</span></h2>\n' "$arch" "$apk_count"
        printf '  <p>Index: <a href="./%s/packages.adb"><code>%s/packages.adb</code></a></p>\n' "$arch" "$arch"
        printf '  <ul>\n'
        for apk_file in "${arch_dir}"/*.apk; do
            [ -f "$apk_file" ] || continue
            fname="$(basename "$apk_file")"
            fsize="$(du -h "$apk_file" | awk '{print $1}')"
            printf '    <li><a href="./%s/%s">%s</a><span class="meta">(%s)</span></li>\n' "$arch" "$fname" "$fname" "$fsize"
        done
        printf '  </ul>\n'
    done
    printf '</body>\n</html>\n'
} > "${SITE_DIR}/index.html"

log "Feed index generation completed successfully."
