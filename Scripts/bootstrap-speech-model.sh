#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dest=Vendor/TinyASR/Resources/TinyASR
mkdir -p "$dest"
if ! grep -q '^NOIKOS_TINYASR_LINK =' Vendor/TinyASR/Link.xcconfig; then
    # Keep the resource directory valid for a system-only build.
    for file in en-ru-uk.tzf.gz silero_vad.onnx.gz tinylid.bin.gz; do
        if [[ -f "$dest/$file" ]]; then unlink "$dest/$file"; fi
    done
    exit 0
fi
revision=6297f3fbcb4178b01aaccb12d9261c633348859d
source="https://raw.githubusercontent.com/alexup71rus/Noikos-Desktop/$revision/Resources/TinyASR"
stage=$(mktemp -d Vendor/TinyASR/.models.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT

model() {
    local name="$1" digest="$2" sibling="../NoikosDesktop/Resources/TinyASR/$1"
    if [[ -s "$dest/$name" ]] && echo "$digest  $dest/$name" | shasum -c -a 256 -s; then return; fi
    if [[ -s "$sibling" ]] && echo "$digest  $sibling" | shasum -c -a 256 -s; then
        cp "$sibling" "$stage/$name"
    else
        curl --fail --location --silent --show-error --retry 3 --proto '=https' --proto-redir '=https' \
            "${3:-$source/$name}" -o "$stage/$name"
    fi
    echo "$digest  $stage/$name" | shasum -c -a 256
    mv -f "$stage/$name" "$dest/$name"
}
model en-ru-uk.tzf.gz 5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53
model silero_vad.onnx.gz 4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13
model tinylid.bin.gz 40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876 \
    "https://huggingface.co/TelegramMessenger/TinyASR/resolve/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models/tinylid.bin.gz"
