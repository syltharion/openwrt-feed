#!/usr/bin/env bash
set -euo pipefail

SITE_DIR="${1:-site}"
APK_TOOL_DIR="${2:-apk-tool}"
OPENWRT_VERSION="${3:-unknown}"

log() {
    printf '[%s] %s\n' "$(date +'%T')" "$*"
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +'%T')" "$*" >&2
    exit 1
}

[ -d "$SITE_DIR" ] || die "Site directory not found: ${SITE_DIR}"
SITE_DIR="$(cd "$SITE_DIR" && pwd)"

APK_BIN="${APK_TOOL_DIR}/apk"
if [ ! -x "$APK_BIN" ]; then
    APK_BIN="$(command -v apk || true)"
fi
[ -n "$APK_BIN" ] && [ -x "$APK_BIN" ] || die "Executable apk binary not found in ${APK_TOOL_DIR}/apk or PATH"
APK_BIN="$(cd "$(dirname "$APK_BIN")" && pwd)/$(basename "$APK_BIN")"

if [ -d "${APK_TOOL_DIR}/lib" ]; then
    LIB_DIR="$(cd "${APK_TOOL_DIR}/lib" && pwd)"
    export LD_LIBRARY_PATH="${LIB_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
fi

log "Using apk binary: ${APK_BIN} ($("$APK_BIN" --version 2>&1 | head -n 1 || true))"

KEY_TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$KEY_TMP_DIR"' EXIT

PRIV_KEY="${KEY_TMP_DIR}/private-key.pem"
PUB_KEY_DIR="${SITE_DIR}/keys"
PUB_KEY="${PUB_KEY_DIR}/openwrt-feed.pem"
mkdir -p "$PUB_KEY_DIR"

if [ -n "${APK_SIGNING_KEY:-}" ]; then
    log "Using persistent private signing key from APK_SIGNING_KEY secret."
    (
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

openssl pkey -in "$PRIV_KEY" -pubout -out "$PUB_KEY" || die "Failed to extract public key from signing key"
chmod 0644 "$PUB_KEY"

ARCH_FOUND=0
for arch_dir in "${SITE_DIR}"/*; do
    [ -d "$arch_dir" ] || continue
    arch="$(basename "$arch_dir")"
    [ "$arch" != "keys" ] || continue
    compgen -G "${arch_dir}/*.apk" >/dev/null || continue

    ARCH_FOUND=1
    log "Generating signed APK index for ${arch}..."
    (
        cd "$arch_dir"
        rm -f packages.adb
        "$APK_BIN" mkndx \
            --allow-untrusted \
            --sign "$PRIV_KEY" \
            --output packages.adb \
            *.apk
    )

    log "Verifying ${arch}/packages.adb signature..."
    "$APK_BIN" verify --keys-dir "$PUB_KEY_DIR" "${arch_dir}/packages.adb" \
        || die "Signature verification failed for ${arch}/packages.adb"
done

[ "$ARCH_FOUND" -eq 1 ] || die "No architecture APK directories found in ${SITE_DIR}"

touch "${SITE_DIR}/.nojekyll"

BUILD_TIME="$(date -u +'%Y-%m-%d %H:%M:%S UTC')"
{
    cat <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>OpenWrt 25.12 Custom APK Feed</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; max-width: 860px; margin: 2rem auto; padding: 0 1rem; line-height: 1.6; color: #222; }
    code, pre { background: #f4f4f6; padding: 0.15rem 0.35rem; border-radius: 4px; }
    h2 { margin-top: 2rem; border-bottom: 1px solid #e5e7eb; padding-bottom: 0.3rem; }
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
        printf '  <h2>%s</h2>\n' "$arch"
        printf '  <p>Index: <a href="./%s/packages.adb"><code>%s/packages.adb</code></a></p>\n' "$arch" "$arch"
        printf '  <ul>\n'
        for apk_file in "${arch_dir}"/*.apk; do
            [ -f "$apk_file" ] || continue
            fname="$(basename "$apk_file")"
            printf '    <li><a href="./%s/%s">%s</a></li>\n' "$arch" "$fname" "$fname"
        done
        printf '  </ul>\n'
    done
    printf '</body>\n</html>\n'
} > "${SITE_DIR}/index.html"

log "Feed index generation completed successfully."
