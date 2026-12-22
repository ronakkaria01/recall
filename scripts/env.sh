# Sourced by the other scripts. The macOS 27 SDK needs a SwiftUI macro plugin that only full Xcode ships, so with Command Line Tools alone build against the newest 26.x SDK.
if [[ "$(xcode-select -p)" == *CommandLineTools* && -z "${SDKROOT:-}" ]]; then
    sdk="$(find /Library/Developer/CommandLineTools/SDKs -maxdepth 1 -name 'MacOSX26.*.sdk' 2>/dev/null | sort -V | tail -1)"
    if [[ -n "$sdk" ]]; then export SDKROOT="$sdk"; fi
fi
