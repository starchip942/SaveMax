#!/bin/bash
# Builds the VP9 decoder of Google's libvpx (BSD license) for iPhones and for the simulator on this Mac,
# as VPX/CVPX.xcframework. Run it from ios/ before xcodegen. The version is pinned and checked.
set -euo pipefail
cd "$(dirname "$0")"
version=1.16.0
sum=7a479a3c66b9f5d5542a4c6a1b7d3768a983b1e5c14c60a9396edc9b649e015c
rm -rf build CVPX.xcframework && mkdir build && cd build
curl -fsSL -o src.tgz "https://codeload.github.com/webmproject/libvpx/tar.gz/refs/tags/v$version"
echo "$sum  src.tgz" | shasum -a 256 -c -
mkdir src && tar xzf src.tgz -C src --strip-components=1

one() {   # name, sdk, clang target, libvpx target
  # libvpx only knows Macs with these chips, so it's pointed at the other SDK and given a compiler for it.
  cp -R src "src-$1"
  sed -i '' "s/show_darwin_sdk_path macosx/show_darwin_sdk_path $2/" "src-$1/build/make/configure.sh"
  local clang="$(xcrun --sdk "$2" -f clang)" to="-target $3 -isysroot $(xcrun --sdk "$2" --show-sdk-path)"
  mkdir "$1" && (cd "$1" && CC="$clang $to" CXX="$clang++ $to" LD="$clang $to" \
    "../src-$1/configure" --target="$4" \
      --disable-vp8 --disable-vp9-encoder --enable-vp9-decoder --disable-examples --disable-tools --disable-docs \
      --disable-unit-tests --disable-webm-io --disable-libyuv --disable-shared --enable-static --enable-pic \
      --disable-runtime-cpu-detect $([ "$4" = generic-gnu ] || echo --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2) \
      --prefix="$PWD/out" \
    && make -j"$(sysctl -n hw.ncpu)" && make install) > "$1.log" 2>&1 || { tail -40 "$1.log"; tail -30 "$1/config.log" || true; exit 1; }
  cp ../module.modulemap ../savemax_vpx.h "$1/out/include/"
}
one phone iphoneos arm64-apple-ios17.0 arm64-darwin23-gcc
if [ "$(uname -m)" = arm64 ]; then
  one simulator iphonesimulator arm64-apple-ios17.0-simulator arm64-darwin23-gcc
else
  one simulator iphonesimulator x86_64-apple-ios17.0-simulator generic-gnu   # slower, but needs no assembler
fi
xcodebuild -create-xcframework -library phone/out/lib/libvpx.a -headers phone/out/include \
  -library simulator/out/lib/libvpx.a -headers simulator/out/include -output ../CVPX.xcframework
