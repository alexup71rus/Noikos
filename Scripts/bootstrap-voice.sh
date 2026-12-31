#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p Vendor/Voice .build/voice
stage="$(mktemp -d Vendor/Voice/.bootstrap.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT

install_framework() {
    local url="$1" digest="$2" name="$3" framework="$4"
    local destination="Vendor/Voice/$name.xcframework"
    local archive=".build/voice/${url##*/}"

    if [[ -f "$destination/.$digest" \
        && -f "$destination/ios-arm64/$framework.framework/$framework" \
        && -f "$destination/ios-arm64_x86_64-simulator/$framework.framework/$framework" ]]; then
        return
    fi

    if ! echo "$digest  $archive" | shasum -a 256 -c --status; then
        curl -fLSs --retry 3 "$url" -o "$stage/${url##*/}"
        echo "$digest  $stage/${url##*/}" | shasum -a 256 -c -
        mv -f "$stage/${url##*/}" "$archive"
    fi
    unzip -q "$archive" -d "$stage"
    touch "$stage/$name.xcframework/.$digest"
    # Keep the new framework staged until the entire archive has been extracted.
    rm -rf "$destination"
    mv "$stage/$name.xcframework" "$destination"
}

# 1.13.8 includes the eSpeak NG phonemizer used by Russian Piper models.
install_framework \
    https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v1.13.8-ios-static.xcframework.zip \
    6b8e769cb153343270fdccbe92e3b3db0d1c421d67fa0989ab01fdf5b2fcf2de \
    sherpa-onnx SherpaOnnxC
# Match the runtime selected by sherpa-onnx v1.13.8's build-ios.sh.
install_framework \
    https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-ios-static-xcframework-1.28.2.xcframework.zip \
    2c2299acbb461d26d4bac4bc85985d40e7c7177ed6072703ae0846d88b0b4599 \
    onnxruntime onnxruntime

# The hosted test target also imports the app's bridging header.
header=SherpaOnnxC.framework/Headers/sherpa-onnx/c-api/c-api.h
cmp "Vendor/Voice/sherpa-onnx.xcframework/ios-arm64/$header" \
    "Vendor/Voice/sherpa-onnx.xcframework/ios-arm64_x86_64-simulator/$header"
cp "Vendor/Voice/sherpa-onnx.xcframework/ios-arm64/$header" "$stage/sherpa-onnx.h"
if ! cmp -s "$stage/sherpa-onnx.h" Vendor/Voice/sherpa-onnx.h; then
    mv "$stage/sherpa-onnx.h" Vendor/Voice/sherpa-onnx.h
fi

cat > "$stage/Link.xcconfig" <<'EOF'
NOIKOS_VOICE_ROOT = $(SRCROOT)/Vendor/Voice
NOIKOS_VOICE_SLICE[sdk=iphoneos*] = ios-arm64
NOIKOS_VOICE_SLICE[sdk=iphonesimulator*] = ios-arm64_x86_64-simulator
NOIKOS_SHERPA_FRAMEWORK = $(NOIKOS_VOICE_ROOT)/sherpa-onnx.xcframework/$(NOIKOS_VOICE_SLICE)/SherpaOnnxC.framework
NOIKOS_ONNX_FRAMEWORK = $(NOIKOS_VOICE_ROOT)/onnxruntime.xcframework/$(NOIKOS_VOICE_SLICE)/onnxruntime.framework
NOIKOS_VOICE_LINK = "$(NOIKOS_SHERPA_FRAMEWORK)/SherpaOnnxC" "$(NOIKOS_ONNX_FRAMEWORK)/onnxruntime" -lc++ -lbz2 -framework CoreML
EOF
mv -f "$stage/Link.xcconfig" Vendor/Voice/Link.xcconfig
