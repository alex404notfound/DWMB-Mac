#!/bin/bash
# Runs `swift test`. The Command Line Tools ship swift-testing outside the
# default search paths, so add them when no full Xcode toolchain is present.
set -euo pipefail
cd "$(dirname "$0")/.."
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
if [ -d "$F/Testing.framework" ]; then
  exec swift test \
    -Xswiftc -F"$F" \
    -Xlinker -F"$F" \
    -Xlinker -rpath -Xlinker "$F" \
    -Xlinker -rpath -Xlinker "$L" \
    "$@"
else
  exec swift test "$@"
fi
