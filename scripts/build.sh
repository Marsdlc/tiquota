#!/bin/bash
# 编译。参数原样传给 swift build，例如：scripts/build.sh -c release
set -euo pipefail
source "$(dirname "$0")/env.sh"
swift build "$@"
