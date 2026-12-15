#!/bin/sh
# Builds and runs ltr_check.m: does this Mac's H.264 encoder recover from lost frames with LTR?
set -e
cd "$(dirname "$0")"
mkdir -p ../target
xcrun clang -fobjc-arc -O1 -Wall ltr_check.m -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo -o ../target/ltr_check
../target/ltr_check
