#!/bin/bash
# 下载最新价格，更新随应用打包的备用价格表
set -euo pipefail
source "$(dirname "$0")/env.sh"
swift build -c release >/dev/null
.build/release/tiquotactl prices --update --write-fallback Sources/TiquotaCore/Resources/pricing-fallback.json
