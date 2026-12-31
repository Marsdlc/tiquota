#!/bin/bash
# 生成可以发给别人的安装包 dist/Tiquota-<版本>.dmg。参数传给 bundle.sh
set -euo pipefail
source "$(dirname "$0")/env.sh"
scripts/bundle.sh "$@"
version="$(plutil -extract TiquotaRevision raw dist/Tiquota.app/Contents/Info.plist 2>/dev/null \
  || plutil -extract CFBundleShortVersionString raw dist/Tiquota.app/Contents/Info.plist)"
staging="$(mktemp -d "$PWD/dist/.dmg.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/content"
mv dist/Tiquota.app "$staging/content/"
ln -s /Applications "$staging/content/Applications"
cp Resources/首次打开说明.txt "$staging/content/"
hdiutil create -quiet -volname "Tiquota" -srcfolder "$staging/content" -format UDZO "$staging/Tiquota.dmg"
hdiutil verify -quiet "$staging/Tiquota.dmg"
output="dist/Tiquota-$version.dmg"
mv -f "$staging/Tiquota.dmg" "$output"
echo "已生成 ${output}（$(du -h "$output" | cut -f1 | tr -d ' ')）"
