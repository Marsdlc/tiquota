#!/bin/bash
# 生成发布用的安装包：dist/Tiquota-<版本>.dmg 用于首次安装，同名的 .zip 用于应用内更新。参数传给 bundle.sh
set -euo pipefail
source "$(dirname "$0")/env.sh"
scripts/bundle.sh "$@"
version="$(plutil -extract TiquotaRevision raw dist/Tiquota.app/Contents/Info.plist 2>/dev/null \
  || plutil -extract CFBundleShortVersionString raw dist/Tiquota.app/Contents/Info.plist)"
staging="$(mktemp -d "$PWD/dist/.package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/content"
mv dist/Tiquota.app "$staging/content/"
ditto -c -k --norsrc --keepParent "$staging/content/Tiquota.app" "$staging/Tiquota.zip"
ln -s /Applications "$staging/content/Applications"
cp Resources/首次打开说明.txt "$staging/content/"
hdiutil create -quiet -volname "Tiquota" -srcfolder "$staging/content" -format UDZO "$staging/Tiquota.dmg"
hdiutil verify -quiet "$staging/Tiquota.dmg"
for type in dmg zip; do
  output="dist/Tiquota-$version.$type"
  mv -f "$staging/Tiquota.$type" "$output"
  echo "已生成 ${output}（$(du -h "$output" | cut -f1 | tr -d ' ')）"
done
