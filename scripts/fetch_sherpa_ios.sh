#!/bin/sh
# Fetch or build sherpa-onnx v2.0.3 for Apple platforms (no-TTS lean ASR + Silero VAD configuration).
# Modes:
#   --ios              Build arm64 iPhoneOS + arm64 Simulator XCFrameworks (default for Xcode Macs)
#   --ios-device-only  Fast CI mode: build arm64 iPhoneOS static archive + ONNX Runtime XCFramework
#   --macos-host       Download & SHA-256 verify upstream macOS arm64 static library
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TP_DIR="$ROOT_DIR/platforms/ios/third-party"
mkdir -p "$TP_DIR"

MODE="${1:---ios}"
SHERPA_VERSION="2.0.3"
ORT_VERSION="1.28.2"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
MACOS_ARCHIVE="sherpa-onnx-v2.0.3-osx-arm64-static-no-tts-lib.tar.bz2"
MACOS_SHA256="02d0059b66a8fcd20d711962943b37b59b499536077e6c3a42bb64c3d750455f"

if [ "$MODE" = "--macos-host" ]; then
    ARCHIVE_PATH="$TP_DIR/$MACOS_ARCHIVE"
    verify() { printf '%s  %s\n' "$MACOS_SHA256" "$1" | shasum -a 256 -c -; }
    if [ ! -f "$ARCHIVE_PATH" ]; then
        TMP_FILE="$(mktemp "$ARCHIVE_PATH.XXXXXX")"
        trap 'rm -f "$TMP_FILE"' EXIT
        curl --fail --location --retry 2 -o "$TMP_FILE" \
            "https://github.com/k2-fsa/sherpa-onnx/releases/download/v${SHERPA_VERSION}/${MACOS_ARCHIVE}"
        verify "$TMP_FILE"
        mv "$TMP_FILE" "$ARCHIVE_PATH"
    else
        verify "$ARCHIVE_PATH"
    fi
    tar -xjf "$ARCHIVE_PATH" -C "$TP_DIR"
    echo "macOS arm64 static sherpa-onnx v${SHERPA_VERSION} extracted under $TP_DIR"
    exit 0
fi

if [ "$MODE" = "--ios-device-only" ]; then
    if [ -f "$TP_DIR/libsherpa-onnx-ios-arm64.a" ] && [ -d "$TP_DIR/onnxruntime.xcframework/ios-arm64" ]; then
        echo "Cached iOS arm64 sherpa-onnx & onnxruntime already present in $TP_DIR"
        exit 0
    fi
elif [ -d "$TP_DIR/sherpa-onnx.xcframework" ] && [ -d "$TP_DIR/onnxruntime.xcframework" ]; then
    echo "sherpa-onnx.xcframework & onnxruntime.xcframework already present in $TP_DIR"
    exit 0
fi

if ! command -v cmake >/dev/null 2>&1; then
    echo "error: cmake (>= 3.25) is required to build sherpa-onnx (brew install cmake)." >&2
    exit 1
fi
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    echo "error: Full Xcode (iPhoneOS.sdk) is required to build sherpa-onnx for iOS." >&2
    exit 1
fi

ORT_EXTRACT_DIR="$TP_DIR/ort-${ORT_VERSION}"
if [ ! -f "$ORT_EXTRACT_DIR/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/onnxruntime" ]; then
    mkdir -p "$ORT_EXTRACT_DIR"
    ORT_ZIP="$ORT_EXTRACT_DIR/ort.zip"
    echo "==> Downloading prebuilt ONNX Runtime iOS static XCFramework v${ORT_VERSION}..."
    curl --fail --location --retry 3 -o "$ORT_ZIP" \
        "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v${ORT_VERSION}/onnxruntime-ios-static-xcframework-${ORT_VERSION}.xcframework.zip"
    unzip -q -o "$ORT_ZIP" -d "$ORT_EXTRACT_DIR"
    rm -f "$ORT_ZIP"
fi
rm -rf "$TP_DIR/onnxruntime.xcframework"
cp -R "$ORT_EXTRACT_DIR/onnxruntime.xcframework" "$TP_DIR/onnxruntime.xcframework"

SRC_DIR="$TP_DIR/sherpa-onnx-src-v${SHERPA_VERSION}"
if [ ! -d "$SRC_DIR" ]; then
    echo "==> Cloning k2-fsa/sherpa-onnx v${SHERPA_VERSION}..."
    git clone --depth 1 --branch "v${SHERPA_VERSION}" https://github.com/k2-fsa/sherpa-onnx.git "$SRC_DIR"
fi

BUILD_ROOT="$TP_DIR/cmake-build-ios"
mkdir -p "$BUILD_ROOT"

COMMON_CMAKE_ARGS="
  -DSHERPA_ONNX_ENABLE_TTS=OFF
  -DCMAKE_TOOLCHAIN_FILE=$SRC_DIR/toolchains/ios.toolchain.cmake
  -DENABLE_BITCODE=0
  -DENABLE_ARC=1
  -DENABLE_VISIBILITY=1
  -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SHARED_LIBS=OFF
  -DSHERPA_ONNX_ENABLE_PYTHON=OFF
  -DSHERPA_ONNX_ENABLE_BINARY=OFF
  -DSHERPA_ONNX_ENABLE_TESTS=OFF
  -DSHERPA_ONNX_ENABLE_CHECK=OFF
  -DSHERPA_ONNX_ENABLE_PORTAUDIO=OFF
  -DSHERPA_ONNX_ENABLE_JNI=OFF
  -DSHERPA_ONNX_ENABLE_C_API=ON
  -DSHERPA_ONNX_ENABLE_WEBSOCKET=OFF
  -DDEPLOYMENT_TARGET=16.0
"

echo "==> Building sherpa-onnx v${SHERPA_VERSION} for iOS arm64 (OS64, -j ${JOBS})..."
export SHERPA_ONNXRUNTIME_LIB_DIR="$TP_DIR/onnxruntime.xcframework/ios-arm64"
export SHERPA_ONNXRUNTIME_INCLUDE_DIR="$TP_DIR/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/Headers"

# shellcheck disable=SC2086
cmake -S "$SRC_DIR" -B "$BUILD_ROOT/os64" -DPLATFORM=OS64 $COMMON_CMAKE_ARGS
cmake --build "$BUILD_ROOT/os64" -j "$JOBS"

merge_archives() {
    IN_LIB_DIR="$1"
    OUT_ARCHIVE="$2"
    libtool -static -o "$OUT_ARCHIVE" \
        "$IN_LIB_DIR/libkaldi-native-fbank-core.a" \
        "$IN_LIB_DIR/libkissfft-float.a" \
        "$IN_LIB_DIR/libsherpa-onnx-c-api.a" \
        "$IN_LIB_DIR/libsherpa-onnx-core.a" \
        "$IN_LIB_DIR/libsherpa-onnx-fst.a" \
        "$IN_LIB_DIR/libsherpa-onnx-fstfar.a" \
        "$IN_LIB_DIR/libsherpa-onnx-kaldifst-core.a" \
        "$IN_LIB_DIR/libkaldi-decoder-core.a" \
        "$IN_LIB_DIR/libkaldi-hmm-gmm-core.a" \
        "$IN_LIB_DIR/libkaldi-native-io-core.a" \
        "$IN_LIB_DIR/libssentencepiece_core.a" \
        "$IN_LIB_DIR/libutf8proc.a"
}

merge_archives "$BUILD_ROOT/os64/lib" "$TP_DIR/libsherpa-onnx-ios-arm64.a"

if [ "$MODE" = "--ios-device-only" ]; then
    rm -rf "$SRC_DIR" "$BUILD_ROOT" "$ORT_EXTRACT_DIR"
    echo "==> Ready: $TP_DIR/libsherpa-onnx-ios-arm64.a & $TP_DIR/onnxruntime.xcframework"
    exit 0
fi

echo "==> Building sherpa-onnx v${SHERPA_VERSION} for iOS Simulator arm64 (-j ${JOBS})..."
export SHERPA_ONNXRUNTIME_LIB_DIR="$TP_DIR/onnxruntime.xcframework/ios-arm64_x86_64-simulator"
export SHERPA_ONNXRUNTIME_INCLUDE_DIR="$TP_DIR/onnxruntime.xcframework/ios-arm64_x86_64-simulator/onnxruntime.framework/Headers"

# shellcheck disable=SC2086
cmake -S "$SRC_DIR" -B "$BUILD_ROOT/sim_arm64" -DPLATFORM=SIMULATORARM64 $COMMON_CMAKE_ARGS
cmake --build "$BUILD_ROOT/sim_arm64" -j "$JOBS"

merge_archives "$BUILD_ROOT/sim_arm64/lib" "$TP_DIR/libsherpa-onnx-ios-sim-arm64.a"

rm -rf "$TP_DIR/sherpa-onnx.xcframework"
xcodebuild -create-xcframework \
    -library "$TP_DIR/libsherpa-onnx-ios-arm64.a" \
    -library "$TP_DIR/libsherpa-onnx-ios-sim-arm64.a" \
    -output "$TP_DIR/sherpa-onnx.xcframework"

rm -rf "$SRC_DIR" "$BUILD_ROOT" "$ORT_EXTRACT_DIR"
echo "==> iOS XCFrameworks ready in $TP_DIR"
