#!/bin/sh
# Build Rust `migala-ffi` static libraries, stage shared dictionary/scheme assets,
# and assemble `platforms/ios/MigalaFFI.xcframework` when full Xcode iOS SDKs are installed.
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

MODE="${1:---auto}"

mkdir -p platforms/ios/Resources
cp -f shared-assets/dicts/sys_dict.bin platforms/ios/Resources/sys_dict.bin
cp -f shared-assets/schemes/migala3.json platforms/ios/Resources/migala3.json
cat shared-assets/dict_src/AUTHORS-rime-stroke shared-assets/dict_src/LICENSE-rime-stroke shared-assets/dict_src/LICENSE-unicode shared-assets/dict_src/LICENSE-pinyin-data shared-assets/dict_src/LICENSE-lccc LICENSE > platforms/ios/Resources/ThirdPartyLicenses.txt
cp -f crates/migala-ffi/include/migala_ffi.h platforms/ios/Sources/CMigalaFFI/include/cmigala_ffi.h

echo "[1/3] Building host static library for SwiftPM unit tests..."
cargo build --locked --release -p migala-ffi --no-default-features

if [ "$MODE" = "--host-only" ]; then
    echo "Host static library ready at target/release/libmigala_ffi.a"
    exit 0
fi

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    if [ "$MODE" = "--ios-required" ]; then
        echo "error: Full Xcode (iPhoneOS.sdk) is required to build MigalaFFI.xcframework." >&2
        exit 1
    fi
    echo "[skip] Full Xcode iPhoneOS.sdk not detected; host library & staged resources are ready."
    echo "       Install Xcode.app and re-run ./scripts/build_ios_xcframework.sh to emit MigalaFFI.xcframework."
    exit 0
fi

echo "[2/3] Ensuring Rust iOS targets (aarch64-apple-ios & aarch64-apple-ios-sim)..."
rustup target add aarch64-apple-ios aarch64-apple-ios-sim

cargo build --locked --release -p migala-ffi --no-default-features --target aarch64-apple-ios
cargo build --locked --release -p migala-ffi --no-default-features --target aarch64-apple-ios-sim

echo "[3/3] Creating platforms/ios/MigalaFFI.xcframework..."
rm -rf platforms/ios/MigalaFFI.xcframework
xcodebuild -create-xcframework \
    -library target/aarch64-apple-ios/release/libmigala_ffi.a \
    -library target/aarch64-apple-ios-sim/release/libmigala_ffi.a \
    -output platforms/ios/MigalaFFI.xcframework

echo "MigalaFFI.xcframework built at platforms/ios/MigalaFFI.xcframework"
