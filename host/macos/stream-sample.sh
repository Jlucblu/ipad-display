#!/bin/sh
# Builds and runs stream_sample.m: 10 s of video encoded like the host, for client/tools/decode_bench.m.
# Usage: host/macos/stream-sample.sh [kbit/s] [out.ipds] [WxH]
set -e
cd "$(dirname "$0")"
mkdir -p ../target
xcrun clang -fobjc-arc -O1 -Wall stream_sample.m -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreGraphics -framework CoreText -o ../target/stream_sample
../target/stream_sample "$@"
