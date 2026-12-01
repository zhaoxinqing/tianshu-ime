#!/bin/sh
set -eu
cd "$(dirname "$0")/../platforms/android"
mkdir -p third-party
file=third-party/sherpa-onnx-2.0.3.aar
hash=7744a3a8f08f017d59c2d8ed8d9b700345561f5abe9f4e06dc6eaef3a0b977b4
verify() { printf '%s  %s\n' "$hash" "$1" | shasum -a 256 -c -; }
if [ -f "$file" ]; then verify "$file"; exit; fi
tmp=$(mktemp "$file.XXXXXX")
trap 'rm -f "$tmp"' EXIT
curl --fail --location --retry 2 -o "$tmp" https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-static-link-onnxruntime-2.0.3.aar
verify "$tmp"
mv "$tmp" "$file"
