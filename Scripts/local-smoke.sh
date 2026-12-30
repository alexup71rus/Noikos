#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
frameworks="$PWD/Vendor/llama.xcframework/macos-arm64_x86_64"
mkdir -p .build
swiftc -O -swift-version 5 -F "$frameworks" -framework llama -Xlinker -rpath -Xlinker "$frameworks" \
    Noikos/Core/Contracts.swift Noikos/Skills/SkillSchema.swift Noikos/Engines/Local*.swift Tests/LocalSmoke.swift -o .build/local-smoke
.build/local-smoke "$@"
