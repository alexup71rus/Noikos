#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

revision=39021c5372df3d311c9968583c60331e03ab097b
vendor="$PWD/Vendor/TinyASR"
build="$PWD/.build/tinyasr"
mkdir -p "$vendor" "$build"

case "$(uname -m)" in
    arm64) sim_target=aarch64-apple-ios-sim; sim_arch=arm64 ;;
    x86_64) sim_target=x86_64-apple-ios; sim_arch=x86_64 ;;
esac
stamp="$vendor/.$revision-$sim_arch-v2"

if [[ ! -f "$stamp" || ! -s "$vendor/tinyasr.h" || ! -s "$vendor/tinylid.h" \
      || ! -s "$vendor/iphoneos/libtinyasr.a" || ! -s "$vendor/iphonesimulator/libtinyasr.a" ]]; then
    if ! command -v cargo >/dev/null && [[ -x "$HOME/.cargo/bin/cargo" ]]; then
        export PATH="$HOME/.cargo/bin:$PATH"
    fi
    if ! cargo --version >/dev/null 2>&1 || ! rustc --version >/dev/null 2>&1 \
        || [[ ! -d "$(rustc --print target-libdir --target aarch64-apple-ios)" ]] \
        || [[ ! -d "$(rustc --print target-libdir --target "$sim_target")" ]]; then
        echo "TinyASR disabled. To enable it, install Rust with Cargo and run 'rustup target add aarch64-apple-ios $sim_target', then rerun bootstrap." >&2
        echo '/* No TinyASR C API in this build. */' > "$vendor/tinyasr.h"
        echo '/* No TinyLID C API in this build. */' > "$vendor/tinylid.h"
        echo '// TinyASR is disabled in this build.' > "$vendor/Link.xcconfig"
        if [[ -f "$stamp" ]]; then unlink "$stamp"; fi
        exit 0
    fi

    stage="$(mktemp -d "$build/stage.XXXXXXXX")"
    trap 'rm -rf "$stage"' EXIT
    source="$stage/source"
    mkdir "$source"
    git -C "$source" init -q
    git -C "$source" config remote.origin.url https://github.com/dkaraush/tinyasr.git
    git -C "$source" config remote.origin.promisor true
    git -C "$source" config remote.origin.partialclonefilter blob:none
    git -C "$source" fetch -q --depth=1 --filter=blob:none origin "$revision"
    git -C "$source" sparse-checkout set --no-cone '/src/' '/include/' '/Cargo.toml' '/LICENSE' '/README.md'
    git -C "$source" checkout -q --detach FETCH_HEAD
    [[ "$(git -C "$source" rev-parse HEAD)" == "$revision" ]]

    export CARGO_TARGET_DIR="$stage/cargo"
    export IPHONEOS_DEPLOYMENT_TARGET=18.0
    build_library() {
        local sdk="$1" target="$2" arch="$3" platform="$4"
        local object="$stage/$sdk.o" exports="$stage/$sdk.exports"
        env SDKROOT="$(xcrun --sdk "$sdk" --show-sdk-path)" cargo rustc --manifest-path "$source/Cargo.toml" \
            --release --offline --features c-api --target "$target" --lib -- \
            --remap-path-prefix "$source=TinyASR"
        # Resolve this archive's Rust references together before localizing its Rust symbols.
        # The app can then link other Rust libraries without sharing their runtimes.
        xcrun --sdk "$sdk" ld -r -arch "$arch" \
            -platform_version "$platform" "$IPHONEOS_DEPLOYMENT_TARGET" "$(xcrun --sdk "$sdk" --show-sdk-version)" \
            -all_load "$CARGO_TARGET_DIR/$target/release/libtinyasr.a" -o "$object"
        xcrun nm -gUj "$object" | awk '/^_tinyasr_|^_tinylid_/' > "$exports"
        [[ -s "$exports" ]]
        xcrun nmedit -s "$exports" "$object"
        # ld -r records the temporary Cargo object paths. Remove the stale debug map
        # before archiving so dsymutil never needs the discarded build directory.
        xcrun strip -S "$object"
        mkdir -p "$stage/$sdk"
        xcrun libtool -static -o "$stage/$sdk/libtinyasr.a" "$object"
    }
    build_library iphoneos aarch64-apple-ios arm64 ios
    build_library iphonesimulator "$sim_target" "$sim_arch" ios-simulator

    mkdir -p "$vendor/iphoneos" "$vendor/iphonesimulator"
    mv -f "$stage/iphoneos/libtinyasr.a" "$vendor/iphoneos/libtinyasr.a"
    mv -f "$stage/iphonesimulator/libtinyasr.a" "$vendor/iphonesimulator/libtinyasr.a"
    cp "$source/include/tinyasr.h" "$vendor/tinyasr.h"
    cp "$source/include/tinylid.h" "$vendor/tinylid.h"
    touch "$stamp"
fi

cat > "$vendor/Link.xcconfig" <<'EOF'
SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) NOIKOS_TINYASR
NOIKOS_TINYASR_LINK = "$(SRCROOT)/Vendor/TinyASR/$(PLATFORM_NAME)/libtinyasr.a" -lz
EOF
