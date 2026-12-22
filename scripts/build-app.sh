#!/bin/bash
# Builds build/Recall.app with the background runner and MCP server inside it.
# Pass --universal on an Apple Silicon Mac to include Intel Macs, which takes about twice as long.
# Set RECALL_SIGN_IDENTITY to a Developer ID or Apple Development identity to sign with that instead of ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh

swift build -c release
bin="$(swift build -c release --show-bin-path)"
intel_bin=""
if [[ "${1:-}" == "--universal" ]]; then
    # Its own folder, or it would replace the build above. `--arch arm64 --arch x86_64` would be shorter, but does not link with the Command Line Tools alone.
    intel=(swift build -c release --triple x86_64-apple-macosx14.0 --scratch-path .build/intel)
    "${intel[@]}"
    intel_bin="$("${intel[@]}" --show-bin-path)"
fi

copy_program() {
    if [[ -n "$intel_bin" ]]; then lipo -create "$bin/$1" "$intel_bin/$1" -output "$2"; else cp "$bin/$1" "$2"; fi
}

app="build/Recall.app"
runner="$app/Contents/Library/RecallRunner.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$runner/Contents/MacOS" "$runner/Contents/Resources"
cp Resources/App-Info.plist "$app/Contents/Info.plist"
cp Resources/Runner-Info.plist "$runner/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
cp Resources/AppIcon.icns "$runner/Contents/Resources/"
copy_program RecallApp "$app/Contents/MacOS/Recall"
copy_program RecallMCP "$app/Contents/MacOS/RecallMCP"
copy_program RecallRunner "$runner/Contents/MacOS/RecallRunner"

# Sign from the inside out. The hardened runtime blocks library injection into these programs.
identity="${RECALL_SIGN_IDENTITY:--}"
codesign --force --options runtime --sign "$identity" --identifier local.recall.mcp "$app/Contents/MacOS/RecallMCP"
codesign --force --options runtime --sign "$identity" "$runner"
codesign --force --options runtime --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
echo "Built $app"
