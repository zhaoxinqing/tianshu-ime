#!/bin/sh
# Fetch or build sherpa-onnx v2.0.3 for Apple platforms (no-TTS lean ASR + Silero VAD configuration).
# - `--macos-host`: Downloads & SHA-256 verifies upstream macOS arm64 static library for local testing.
# - `--ios` (default): Clones sherpa-onnx v2.0.3, pre-fetches ONNX Runtime 1.28.2 via curl, and builds
#   `sherpa-onnx.xcframework` + `onnxruntime.xcframework`.
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TP_DIR="$ROOT_DIR/platforms/ios/third-party"
mkdir -p "$TP_DIR"

MODE="${1:---ios}"
SHERPA_VERSION="2.0.3"
ORT_VERSION="1.28.2"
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

if [ -d "$TP_DIR/sherpa-onnx.xcframework" ] && [ -d "$TP_DIR/onnxruntime.xcframework" ]; then
    echo "sherpa-onnx.xcframework & onnxruntime.xcframework already present in $TP_DIR"
    exit 0
fi

if ! command -v cmake >/dev/null 2>&1; then
    echo "error: cmake (>= 3.25) is required to build sherpa-onnx.xcframework (brew install cmake)." >&2
    exit 1
fi
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    echo "error: Full Xcode (iPhoneOS.sdk) is required to build sherpa-onnx.xcframework." >&2
    exit 1
fi

SRC_DIR="$TP_DIR/sherpa-onnx-src-v${SHERPA_VERSION}"
if [ ! -d "$SRC_DIR" ]; then
    git clone --depth 1 --branch "v${SHERPA_VERSION}" https://github.com/k2-fsa/sherpa-onnx.git "$SRC_DIR"
fi

ORT_DIR="$SRC_DIR/build-ios-no-tts/ios-onnxruntime/$ORT_VERSION"
if [ ! -f "$ORT_DIR/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/onnxruntime" ]; then
    mkdir -p "$ORT_DIR"
    ORT_ZIP="$ORT_DIR/ort.zip"
    curl --fail --location --retry 2 -o "$ORT_ZIP" \
        "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v${ORT_VERSION}/onnxruntime-ios-static-xcframework-${ORT_VERSION}.xcframework.zip"
    unzip -q -o "$ORT_ZIP" -d "$ORT_DIR"
    rm -f "$ORT_ZIP"
    ln -sf "$ORT_VERSION/onnxruntime.xcframework" "$SRC_DIR/build-ios-no-tts/ios-onnxruntime/onnxruntime.xcframework"
fi

cd "$SRC_DIR"
./build-ios-no-tts.sh

rm -rf "$TP_DIR/sherpa-onnx.xcframework" "$TP_DIR/onnxruntime.xcframework"
cp -R build-ios-no-tts/sherpa-onnx.xcframework "$TP_DIR/sherpa-onnx.xcframework"
cp -R "build-ios-no-tts/ios-onnxruntime/$ORT_VERSION/onnxruntime.xcframework" "$TP_DIR/onnxruntime.xcframework"
echo "iOS XCFrameworks ready in $TP_DIR"
