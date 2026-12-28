#!/usr/bin/env bash
# Download and cache the official OpenWrt SDK archive for a given target/subtarget/version.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET="${1:-}"
SUBTARGET="${2:-}"
VERSION="${3:-}"

if [ -z "$TARGET" ] || [ -z "$SUBTARGET" ] || [ -z "$VERSION" ]; then
    echo "Usage: $0 <TARGET> <SUBTARGET> <VERSION>" >&2
    exit 1
fi

SDK_CACHE_DIR="${SDK_CACHE_DIR:-${ROOT_DIR}/.cache/sdk}"
mkdir -p "$SDK_CACHE_DIR"

existing="$(find "$SDK_CACHE_DIR" -maxdepth 1 -type f -name "openwrt-sdk-${VERSION}-${TARGET}-${SUBTARGET}_*.tar.zst" | head -n 1 || true)"
if [ -n "$existing" ] && [ -s "$existing" ]; then
    echo "Using cached SDK archive: ${existing}"
    exit 0
fi

BASE_URL="https://downloads.openwrt.org/releases/${VERSION}/targets/${TARGET}/${SUBTARGET}"
echo "Resolving OpenWrt SDK archive from ${BASE_URL}/sha256sums..."
SDK_FILE="$(curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/sha256sums" \
    | grep -oE 'openwrt-sdk-[^ *]+\.tar\.zst' | head -n 1 || true)"
[ -n "$SDK_FILE" ] || { echo "ERROR: Cannot find SDK archive in ${BASE_URL}/sha256sums" >&2; exit 1; }

DEST="${SDK_CACHE_DIR}/${SDK_FILE}"
TMP="${DEST}.tmp.$$"
trap 'rm -f "$TMP"' EXIT

echo "Downloading SDK: ${BASE_URL}/${SDK_FILE}"
curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/${SDK_FILE}" -o "$TMP"
[ -s "$TMP" ] || { echo "ERROR: Downloaded SDK archive is empty" >&2; exit 1; }
mv -f "$TMP" "$DEST"
echo "Cached SDK archive: ${DEST}"
