#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
xcrun swiftc -swift-version 5 \
  Noikos/Core/Contracts.swift \
  Noikos/Skills/SkillDraft.swift Noikos/Skills/ChatCreation.swift Noikos/Skills/RandomSelection.swift Noikos/Skills/SkillLibrary.swift Noikos/Skills/SkillSchema.swift \
  Noikos/Skills/SkillTools.swift \
  Tests/SkillsSmoke.swift -o "$build_dir/skills-smoke"
"$build_dir/skills-smoke" "$PWD/Noikos/Skills/Bundled" "$@"
