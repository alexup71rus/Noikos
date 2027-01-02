#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Vendor .build
./Scripts/bootstrap-kiwix.sh
./Scripts/bootstrap-voice.sh
litert_version=v0.20.1
litert_digest=f7f688d9e76d3648a947f1fa750b4435798fedb6aa15d02df617ead4ef5c9d28
if [[ ! -f "Vendor/CLiteRTLM.xcframework/.$litert_digest" ]]; then
    curl -fLSs --retry 3 "https://github.com/google-ai-edge/LiteRT-LM/releases/download/$litert_version/CLiteRTLM.xcframework.zip" -o .build/CLiteRTLM.zip
    echo "$litert_digest  .build/CLiteRTLM.zip" | shasum -a 256 -c -
    unzip -qo .build/CLiteRTLM.zip -d Vendor
    touch "Vendor/CLiteRTLM.xcframework/.$litert_digest"
fi
version=b13171
if [[ ! -d Vendor/llama.xcframework ]]; then
    curl -fLSs --retry 3 "https://github.com/ggml-org/llama.cpp/releases/download/$version/llama-$version-xcframework.zip" -o .build/llama.zip
    echo "63ce4af225bd12da9bfde5afe81bcb4e98c9e18a7d8ca6781e8dbc978870a271  .build/llama.zip" | shasum -a 256 -c -
    unzip -qo .build/llama.zip -d Vendor
    mv Vendor/build-apple/llama.xcframework Vendor/
fi
# The official binary currently ships with device and macOS slices only.
if [[ "${1:-}" == "--simulator" && ! -d Vendor/Simulator/llama.framework ]]; then
    curl -fLSs --retry 3 "https://codeload.github.com/ggml-org/llama.cpp/tar.gz/refs/tags/$version" -o .build/llama-source.tar.gz
    echo "87436fb8d5c089eb4949cb6cc5374108dfb30617b9f57cf4f886295cc4133499  .build/llama-source.tar.gz" | shasum -a 256 -c -
    mkdir -p .build/llama-source Vendor/Simulator
    tar -xzf .build/llama-source.tar.gz --strip-components=1 -C .build/llama-source
    (cd .build/llama-source && bash build-xcframework.sh ios-sim)
    cp -R .build/llama-source/build-apple/llama.xcframework/ios-*-simulator/llama.framework Vendor/Simulator/
fi
if [[ -d Vendor/Simulator/llama.framework ]]; then
    echo 'OTHER_LDFLAGS[sdk=iphonesimulator*] = $(inherited) -framework llama $(NOIKOS_SEARCH_LINK) $(NOIKOS_VOICE_LINK)' > Vendor/Simulator/Link.xcconfig
fi

# Develop against the sibling checkout on both platforms. Standalone clones
# use the same pinned revision as the macOS release build.
case "${NOIKOS_SEARCH:-1}" in
    0)
        # Remove the module and link settings from any earlier enabled build.
        rm -f Vendor/NoikosSearch/Link.xcconfig \
            Vendor/NoikosSearch/{iphoneos,iphonesimulator}/NoikosSearchKit.swiftmodule
        ;;
    1)
        search_revision=63332e4e5909f4d02f8df45c387fcf4ba9d06832
        search_digest=dadc396c661942b0259d3b8efc014d04d64f81b07c90223b44161b10220d49b1
        search_root="${NOIKOS_SEARCH_ROOT:-$PWD/../NoikosSearch}"
        if [[ -z "${NOIKOS_SEARCH_ROOT:-}" && ! -f "$search_root/apple/build.sh" ]]; then
            search_root="$PWD/.build/NoikosSearch-$search_revision"
        fi
        if [[ -z ${NOIKOS_SEARCH_ROOT:-} && ! -f "$search_root/apple/build.sh" ]]; then
            (
                scratch="$(mktemp -d "$PWD/.build/noikos-search.XXXXXX")"
                trap 'rm -rf -- "$scratch"' EXIT
                curl -fLSs --retry 3 "https://codeload.github.com/alexup71rus/Noikos-Search/tar.gz/$search_revision" \
                    -o "$scratch/source.tar.gz"
                echo "$search_digest  $scratch/source.tar.gz" | shasum -a 256 -c -
                tar -xzf "$scratch/source.tar.gz" -C "$scratch"
                mv "$scratch/Noikos-Search-$search_revision" "$search_root"
            )
        fi
        if [[ ! -x "$search_root/apple/build.sh" ]]; then
            echo "Missing Noikos Search build script at $search_root/apple/build.sh" >&2
            exit 1
        fi
        "$search_root/apple/build.sh" ios "$PWD/Vendor/NoikosSearch"
        ;;
    *)
        echo 'NOIKOS_SEARCH must be 1 (default) or 0.' >&2
        exit 1
        ;;
esac

# Search also prepares the Rust targets needed by TinyASR.
./Scripts/bootstrap-tinyasr.sh
./Scripts/bootstrap-speech-model.sh
