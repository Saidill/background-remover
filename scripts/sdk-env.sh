# Sourced by build-app.sh and test.sh.
# Command Line Tools for macOS 27 lack SwiftUI's macro plugin (it ships with Xcode only), so @State fails to
# compile against the 27 SDK. Without Xcode, fall back to the newest installed macOS 26 SDK.
CLT=/Library/Developer/CommandLineTools
if [ -z "${SDKROOT:-}" ] && [ "$(xcode-select -p)" = "$CLT" ] \
   && ! ls "$CLT"/usr/lib/swift/host/plugins/*SwiftUIMacros* >/dev/null 2>&1; then
    OLD_SDK=$(ls -d "$CLT"/SDKs/MacOSX26*.sdk 2>/dev/null | sort -V | tail -1 || true)
    if [ -n "$OLD_SDK" ]; then export SDKROOT="$OLD_SDK"; echo "Using $OLD_SDK"; fi
fi
