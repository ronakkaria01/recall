#!/bin/bash
# Builds build/Recall.app with the background runner and MCP server inside it.
# Set RECALL_SIGN_IDENTITY to a Developer ID or Apple Development identity to sign with that instead of ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh

swift build -c release
bin="$(swift build -c release --show-bin-path)"
app="build/Recall.app"
runner="$app/Contents/Library/RecallRunner.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$runner/Contents/MacOS" "$runner/Contents/Resources"
cp Resources/App-Info.plist "$app/Contents/Info.plist"
cp Resources/Runner-Info.plist "$runner/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
cp Resources/AppIcon.icns "$runner/Contents/Resources/"
cp "$bin/RecallApp" "$app/Contents/MacOS/Recall"
cp "$bin/RecallMCP" "$app/Contents/MacOS/RecallMCP"
cp "$bin/RecallRunner" "$runner/Contents/MacOS/RecallRunner"

# Sign from the inside out. The hardened runtime blocks library injection into these programs.
identity="${RECALL_SIGN_IDENTITY:--}"
codesign --force --options runtime --sign "$identity" --identifier local.recall.mcp "$app/Contents/MacOS/RecallMCP"
codesign --force --options runtime --sign "$identity" "$runner"
codesign --force --options runtime --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
echo "Built $app"
