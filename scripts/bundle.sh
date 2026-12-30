#!/bin/bash
# 生成 dist/Tiquota.app 并做 ad-hoc 签名。
# --no-logos：不打包各家的标志，改用几何图形。公开发布时使用，原因见 docs/DEVELOPMENT.md 第 14 节
set -euo pipefail
source "$(dirname "$0")/env.sh"

logos=1
for argument in "$@"; do
  case "$argument" in
    --no-logos) logos=0 ;;
    *) echo "无法识别：$argument" >&2; exit 2 ;;
  esac
done

swift build -c release --product Tiquota
app="dist/Tiquota.app"
# 和目标放在同一个磁盘上，最后替换时只是改名，不会复制到一半失败
mkdir -p dist
staging="$(mktemp -d "$PWD/dist/.staging.XXXXXX")"
previous="$staging/previous.app"
cleanup() {
  # 旧版本已经移走、新版本却没有就位时，恢复旧版本
  if [[ -d "$previous" && ! -d "$app" ]]; then mv "$previous" "$app"; fi
  rm -rf "$staging"
}
trap cleanup EXIT
contents="$staging/Tiquota.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp .build/release/Tiquota "$contents/MacOS/"
cp Resources/Info.plist "$contents/"
cp Resources/THIRD_PARTY_NOTICES.md "$contents/Resources/"
if [[ $logos == 1 ]]; then cp -R Resources/ProviderIcons "$contents/Resources/"; fi
swift scripts/make-icon.swift "$staging/AppIcon.iconset"
iconutil -c icns "$staging/AppIcon.iconset" -o "$contents/Resources/AppIcon.icns"
strip -x "$contents/MacOS/Tiquota"
codesign --force --sign - "$staging/Tiquota.app"
codesign --verify --strict "$staging/Tiquota.app"

# 全部成功后再替换旧版本
if [[ -d "$app" ]]; then mv "$app" "$previous"; fi
mv "$staging/Tiquota.app" "$app"
echo "已生成 $app（$(du -sh "$app" | cut -f1 | tr -d ' ')）"
