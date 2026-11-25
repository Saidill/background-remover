#!/bin/bash
# Runs the unit tests (Swift Testing; no Xcode required). Extra arguments go to `swift test`,
# e.g. ./scripts/test.sh --filter PDFTools
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/sdk-env.sh

# With Command Line Tools only, the compiler sometimes fails to load Swift Testing's macro plugin
# ("plugin for module 'TestingMacros' not found"); the next incremental build succeeds. Retry only that error.
log=$(mktemp)
trap 'rm -f "$log"' EXIT
for attempt in 1 2 3; do
    swift test "$@" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    if [ "$status" -eq 0 ] || ! grep -q "plugin for module 'TestingMacros' not found" "$log"; then
        exit "$status"
    fi
    echo "--- Swift Testing macro plugin failed to load (toolchain hiccup); retrying ($attempt/3) ---"
done
exit "$status"
