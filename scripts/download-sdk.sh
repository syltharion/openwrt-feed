#!/usr/bin/env bash
# ==============================================================================
# 下载并缓存 OpenWrt 官方 SDK 压缩包（用于编译源码插件与导出宿主机 apk 工具）
# 用法：./scripts/download-sdk.sh <TARGET> <SUBTARGET> <VERSION>
# 示例：./scripts/download-sdk.sh x86 64 25.12.7
# ==============================================================================

# 严格模式：-e 遇错即停，-u 禁止使用未定义变量，-o pipefail 管道中任一命令失败即算失败
set -euo pipefail

# 计算当前脚本目录与项目根目录的绝对路径
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 读取命令行传入的 3 个位置参数（${1:-} 在未传参时为空字符串，避免触发 -u 报错）
TARGET="${1:-}"
SUBTARGET="${2:-}"
VERSION="${3:-}"

# 参数校验：任一参数为空则输出用法并退出
if [ -z "$TARGET" ] || [ -z "$SUBTARGET" ] || [ -z "$VERSION" ]; then
    echo "Usage: $0 <TARGET> <SUBTARGET> <VERSION>" >&2
    exit 1
fi

# SDK 压缩包缓存目录（默认放在 .cache/sdk，与 GitHub Actions cache 路径对应）
SDK_CACHE_DIR="${SDK_CACHE_DIR:-${ROOT_DIR}/.cache/sdk}"
mkdir -p "$SDK_CACHE_DIR"

# 如果缓存目录中已有对应版本的非空 SDK 压缩包，直接复用，不再重复下载
existing="$(find "$SDK_CACHE_DIR" -maxdepth 1 -type f -name "openwrt-sdk-${VERSION}-${TARGET}-${SUBTARGET}_*.tar.zst" | head -n 1 || true)"
if [ -n "$existing" ] && [ -s "$existing" ]; then
    echo "Using cached SDK archive: ${existing}"
    exit 0
fi

# 从 OpenWrt 官方发布的 sha256sums 清单中解析出完整的 SDK 文件名（含编译器版本后缀）
BASE_URL="https://downloads.openwrt.org/releases/${VERSION}/targets/${TARGET}/${SUBTARGET}"
echo "Resolving OpenWrt SDK archive from ${BASE_URL}/sha256sums..."
SDK_FILE="$(curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/sha256sums" \
    | grep -oE 'openwrt-sdk-[^ *]+\.tar\.zst' | head -n 1 || true)"
[ -n "$SDK_FILE" ] || { echo "ERROR: Cannot find SDK archive in ${BASE_URL}/sha256sums" >&2; exit 1; }

# 先下载到临时文件，下载完成并确认非空后再重命名（原子替换，防止中途中断留下损坏文件）
DEST="${SDK_CACHE_DIR}/${SDK_FILE}"
TMP="${DEST}.tmp.$$"
# 注册退出钩子：无论脚本正常结束还是中途出错，都会自动清理未完成的临时文件
trap 'rm -f "$TMP"' EXIT

echo "Downloading SDK: ${BASE_URL}/${SDK_FILE}"
curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/${SDK_FILE}" -o "$TMP"
[ -s "$TMP" ] || { echo "ERROR: Downloaded SDK archive is empty" >&2; exit 1; }
mv -f "$TMP" "$DEST"
echo "Cached SDK archive: ${DEST}"
