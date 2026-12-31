#!/bin/bash
# 发布新版本：运行测试、打标签、生成 DMG，并上传到 GitHub Releases。中途失败时可以用同样的参数重试。
# 用法：scripts/release.sh 0.2.0 [传给 bundle.sh 的参数]
set -euo pipefail
source "$(dirname "$0")/env.sh"
version="${1:-}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "用法：scripts/release.sh 0.2.0" >&2; exit 2; fi
shift
tag="v$version"
package="dist/Tiquota-$version.dmg"
branch="$(git branch --show-current)"
changes="$(git status --porcelain)"
head="$(git rev-parse HEAD)"
if [[ "$branch" != main ]]; then echo "请在 main 分支上发布" >&2; exit 1; fi
if [[ -n "$changes" ]]; then echo "还有未提交的改动" >&2; exit 1; fi
gh auth status >/dev/null

scripts/test.sh
if tagged="$(git rev-parse -q --verify "refs/tags/$tag^{commit}")"; then
  # 上次推送后上传失败，继续完成
  if [[ "$tagged" != "$head" ]]; then echo "标签 $tag 已用于其他提交" >&2; exit 1; fi
else
  git tag -a "$tag" -m "Tiquota $version"
  # 推送之前失败时撤销标签
  trap 'git tag -d "$tag" >/dev/null' EXIT
fi
# 删除以前生成的同名安装包，避免上传旧的
rm -f "$package"
scripts/dmg.sh "$@"
if [[ ! -f "$package" ]]; then echo "生成的版本不是 ${version}，打包期间可能有文件被修改" >&2; exit 1; fi
git push --atomic origin main "$tag"
trap - EXIT

state="$(gh release view "$tag" --json isDraft --jq .isDraft 2>/dev/null || true)"
case "$state" in
  false) echo "$tag 已经发布过" >&2; exit 1 ;;
  true)
    gh release upload "$tag" "$package" --clobber
    gh release edit "$tag" --draft=false ;;
  *) gh release create "$tag" "$package" --verify-tag --title "Tiquota $version" --generate-notes ;;
esac
