#!/bin/bash
# Checks the filter that scripts/fetch-deps.sh adds to FluidAudio's rescorer against the full comparison it stands in
# front of, on random words and terms. When FluidAudio is vendored, also checks that the vendored copy is that same file.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
gate="$root/scripts/similarity-gate"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT

mkdir -p "$root/.cache/clang"
export CLANG_MODULE_CACHE_PATH="$root/.cache/clang"
swiftc -O -module-name SimilarityGateCheck -o "$build/check" "$gate/SimilarityGate.swift" "$gate/main.swift"
"$build/check"

vendored="$root/Vendor/FluidAudio/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/CustomVocabulary/Rescorer"
if [[ ! -d "$vendored" ]]; then
    echo "FluidAudio is not vendored, so the wiring was not checked."
    exit 0
fi
cmp -s "$gate/SimilarityGate.swift" "$vendored/SimilarityGate.swift" || { echo "FAIL  the vendored SimilarityGate.swift differs from scripts/similarity-gate" >&2; exit 1; }
[[ "$(grep -cE 'gate\.(reaches|starts)\(' "$vendored/VocabularyRescorer+TokenRescoring.swift")" == 2 ]] || { echo "FAIL  the rescorer should ask the gate for single words and for phrases" >&2; exit 1; }
echo "pass  the vendored rescorer asks the gate"
