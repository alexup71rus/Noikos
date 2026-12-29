#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/quality
options=(-swift-version 5 -parse-as-library -target arm64-apple-macos15.0 -D SUPERGEM_STUDIO -j 4)
sources=(SuperGem/Core/{Contracts,ChatReplay}.swift SuperGem/Skills/{SkillSchema,SkillLibrary,NativeSkillTools}.swift
         SuperGem/Tools/{ToolHub,MCPHTTP}.swift SuperGem/Engines/{LocalPrompt,LocalGemma4,LocalOutput,CloudDiscovery,RemoteEngine,OpenAIResponses}.swift
         Tests/Quality/*.swift)
for arg in "$@"; do
    if [[ "$arg" == --gguf ]]; then
        fw="$PWD/Vendor/llama.xcframework/macos-arm64_x86_64"
        [[ -d "$fw/llama.framework" ]] || { echo 'Для GGUF подготовьте llama.cpp через Scripts/bootstrap.sh' >&2; exit 1; }
        options+=(-D QUALITY_GGUF -F "$fw" -framework llama -Xlinker -rpath -Xlinker "$fw")
        sources+=(SuperGem/Engines/LocalEngine.swift)
        break
    fi
done
build="$(mktemp -d .build/quality/build.XXXXXX)"
trap 'if [[ -f "$build/runner" ]]; then rm "$build/runner"; fi; rmdir "$build"' EXIT
xcrun swiftc "${options[@]}" "${sources[@]}" -o "$build/runner"
"$build/runner" "$@"
