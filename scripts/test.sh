#!/bin/bash
# 运行测试。参数原样传给 swift test，例如：scripts/test.sh --filter Codex
set -euo pipefail
source "$(dirname "$0")/env.sh"
# 显式加载 Swift Testing 的宏插件。只靠编译器自动查找时，全新编译常会报找不到 TestingMacros
macros="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
flags=()
if [[ -f "$macros" ]]; then flags=(-Xswiftc -load-plugin-library -Xswiftc "$macros"); fi
swift test ${flags[@]+"${flags[@]}"} "$@"
