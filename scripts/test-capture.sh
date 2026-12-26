#!/bin/zsh
# Run scripts/test.sh with the same CLIPFLOW_BUILD_CACHE first.
set -euo pipefail
cd "${0:A:h}/.."
cache="${CLIPFLOW_BUILD_CACHE:-$HOME/Library/Caches/ClipFlowTesting}"
dir="$cache/$(uname -m)-apple-macosx/debug"
if [[ ! -d "$dir/ClipFlowCore.build" ]]; then
    echo '请先运行 ./scripts/test.sh' >&2
    exit 1
fi
swiftc -parse-as-library -swift-version 5 -I "$dir/Modules" -I Sources/CSQLite \
    Sources/ClipFlowApp/CaptureView.swift scripts/test-capture.swift \
    "$dir"/ClipFlowCore.build/*.swift.o -lsqlite3 -o "$cache/test-capture"
"$cache/test-capture"
