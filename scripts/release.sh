#!/bin/bash
# 发布新版本：运行测试、打标签、生成安装包，并上传到 GitHub Releases。中途失败时可以用同样的参数重试。
# 发布前先在 CHANGELOG.md 里写好这个版本的更新内容。发布后，已安装的旧版本会收到更新。
# 用法：scripts/release.sh 0.3.0
set -euo pipefail
source "$(dirname "$0")/env.sh"
version="${1:-}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "用法：scripts/release.sh 0.3.0" >&2; exit 2; fi
tag="v$version"
packages=("dist/Tiquota-$version.dmg" "dist/Tiquota-$version.zip")
# 取出 CHANGELOG.md 里这个版本的内容
notes="$(awk -v heading="## $version" '/^## /{found = index($0 " ", heading " ") == 1; next} found' CHANGELOG.md)"
branch="$(git branch --show-current)"
changes="$(git status --porcelain)"
head="$(git rev-parse HEAD)"
if [[ "$branch" != main ]]; then echo "请在 main 分支上发布" >&2; exit 1; fi
if [[ -n "$changes" ]]; then echo "还有未提交的改动" >&2; exit 1; fi
if [[ -z "${notes//[[:space:]]/}" ]]; then echo "CHANGELOG.md 里没有 $version 的更新内容" >&2; exit 1; fi
# 图标不在仓库里，缺少时界面会变成几何图形
for icon in claude codex antigravity; do
  if [[ ! -s "Resources/ProviderIcons/$icon.svg" ]]; then echo "缺少图标 Resources/ProviderIcons/$icon.svg" >&2; exit 1; fi
done
gh auth status >/dev/null

scripts/test.sh
if tagged="$(git rev-parse -q --verify "refs/tags/$tag^{commit}")"; then
  # 上次推送后上传失败，继续完成
  if [[ "$tagged" != "$head" ]]; then echo "标签 $tag 已用于其他提交。没有推送过的话，可以用 git tag -d $tag 删除后重试" >&2; exit 1; fi
else
  git tag -a "$tag" -m "Tiquota $version"
  # 推送之前失败时撤销标签
  trap 'git tag -d "$tag" >/dev/null' EXIT
fi
# 删除以前生成的同名安装包，避免上传旧的
rm -f "${packages[@]}"
scripts/package.sh
for package in "${packages[@]}"; do
  if [[ ! -f "$package" ]]; then echo "生成的版本不是 ${version}，打包期间可能有文件被修改" >&2; exit 1; fi
done
# 推送中断时不知道远端是否已经收到，所以从这里开始保留标签，重试时继续使用
trap - EXIT
git push --atomic origin main "$tag"

state="$(gh release view "$tag" --json isDraft --jq .isDraft 2>/dev/null || true)"
case "$state" in
  false) echo "$tag 已经发布过" >&2; exit 1 ;;
  true)
    gh release upload "$tag" "${packages[@]}" --clobber
    gh release edit "$tag" --notes "$notes" --draft=false ;;
  *) gh release create "$tag" "${packages[@]}" --verify-tag --title "Tiquota $version" --notes "$notes" ;;
esac
