#!/bin/zsh
set -euo pipefail
output="$1"
mkdir -p "${output:h}"
xcrun --sdk macosx clang -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -fobjc-arc -fblocks -Wall -O2 -framework Foundation -framework CoreMedia \
    -framework CoreVideo -framework CoreImage -framework CoreGraphics \
    -Wl,-undefined,dynamic_lookup "${0:A:h:h}/Helpers/IOSBridge.m" -o "$output"
codesign --force --sign - --timestamp=none "$output"
