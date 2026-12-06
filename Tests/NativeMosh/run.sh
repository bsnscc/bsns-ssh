#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
MOSH="$ROOT/app/vendor/mosh/mosh-src/src"
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT
c++ -std=c++17 -O2 -pthread \
  -I"$MOSH/network" -I"$MOSH/util" -I"$MOSH/crypto" \
  "$ROOT/Tests/NativeMosh/compressor-concurrency.cc" \
  "$MOSH/network/compressor.cc" -lz -o "$BUILD/compressor-concurrency"
"$BUILD/compressor-concurrency"
