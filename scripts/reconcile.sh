#!/bin/bash
# 用本机真实的 Claude 日志对账，只输出汇总数字
set -euo pipefail
source "$(dirname "$0")/env.sh"
swift build -c release >/dev/null
.build/release/tiquotactl reconcile
