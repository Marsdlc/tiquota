#!/bin/bash
# 打包并安装到“应用程序”，替换旧版后重新打开。参数传给 bundle.sh
set -euo pipefail
source "$(dirname "$0")/env.sh"
applications="${TIQUOTA_INSTALL_DIR:-/Applications}"
target="$applications/Tiquota.app"
scripts/bundle.sh "$@"

# 先完整复制到同一个磁盘上，之后替换只是改名，不会停在一半
staging="$(mktemp -d "$applications/.Tiquota.XXXXXX")"
installed=0
cleanup() {
  if [[ $installed == 0 && -d "$staging/previous.app" ]]; then
    # 新版没有装好，换回旧版。换不回去时保留备份
    if [[ -d "$target" ]]; then mv "$target" "$staging/failed.app"; fi
    if ! mv "$staging/previous.app" "$target"; then
      echo "无法恢复旧版，备份在：$staging/previous.app" >&2
      return
    fi
    echo "安装失败，已恢复旧版" >&2
    open "$target" || true
  fi
  rm -rf "$staging"
}
trap cleanup EXIT
ditto dist/Tiquota.app "$staging/new.app"
codesign --verify --strict "$staging/new.app"

# 打包好的应用的进程。按可执行文件的路径判断，不影响开发时直接运行的程序
running() {
  local pid
  for pid in $(pgrep -U "$UID" -x Tiquota || true); do
    case "$(ps -o comm= -p "$pid" || true)" in */Tiquota.app/Contents/MacOS/Tiquota) echo "$pid" ;; esac
  done
}
pids="$(running)"
if [[ -n "$pids" ]]; then
  # 按空白拆成多个进程号
  kill $pids || true
  for _ in {1..50}; do
    pids="$(running)"
    if [[ -z "$pids" ]]; then break; fi
    sleep 0.1
  done
  if [[ -n "$pids" ]]; then echo "无法退出正在运行的 Tiquota" >&2; exit 1; fi
fi

if [[ -d "$target" ]]; then mv "$target" "$staging/previous.app"; fi
mv "$staging/new.app" "$target"
open "$target"
installed=1
# 同一个应用有两份时，系统可能打开另一份
rm -rf dist/Tiquota.app
echo "已安装 ${target}（$(plutil -extract CFBundleShortVersionString raw "$target/Contents/Info.plist")）"
