#!/bin/bash
# No app build, trackers, or user session are involved.
set -euo pipefail
cd "$(dirname "$0")/../../.."
artifact="Vendor/Artifacts"
experiment_root="$(mktemp -d /tmp/ShatlSequential.XXXXXX)"
compiler="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang++"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
sdk="$(xcrun --sdk macosx --show-sdk-path)"
"$compiler" -isysroot "$sdk" -std=c++17 -O2 -fexceptions \
  -I"$artifact/libtorrent/macos-arm64/include" \
  -I"$artifact/openssl/macos-arm64/include" -I"$artifact/boost/include" \
  -DBOOST_ASIO_ENABLE_CANCELIO -DBOOST_ASIO_NO_DEPRECATED \
  -DTORRENT_USE_OPENSSL -DTORRENT_USE_LIBCRYPTO -DTORRENT_SSL_PEERS -DTORRENT_USE_RTC=0 \
  Scripts/Diagnostics/SequentialDownload/sequential-download.cpp \
  "$artifact/libtorrent/macos-arm64/lib/libtorrent-rasterbar.a" \
  "$artifact/openssl/macos-arm64/lib/libssl.a" "$artifact/openssl/macos-arm64/lib/libcrypto.a" \
  -framework CoreFoundation -framework SystemConfiguration -o "$experiment_root/probe"
echo "Results: $experiment_root/results"
"$experiment_root/probe" "$experiment_root/results" | tee "$experiment_root/run.log"
