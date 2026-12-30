# 供其他脚本 source。固定 SDK 的原因见 docs/DEVELOPMENT.md 2.1
SDKROOT="${TIQUOTA_SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk}"
if [[ ! -d "$SDKROOT" ]]; then
  echo "找不到 SDK：$SDKROOT" >&2
  echo "请安装 Command Line Tools，或用 TIQUOTA_SDKROOT 指定其他 SDK" >&2
  exit 1
fi
export SDKROOT
cd "$(dirname "${BASH_SOURCE[0]}")/.."
