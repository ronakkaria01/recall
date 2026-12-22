#!/bin/bash
# Builds build/Recall.dmg for Apple Silicon and Intel Macs, and prints the command that publishes it. Needs an Apple Silicon Mac with macOS 26 or later.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh --universal

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -R build/Recall.app "$stage/"
ln -s /Applications "$stage/Applications"
rm -f build/Recall.dmg
# Not `hdiutil create`, which mounts the image while filling it and often fails with "Resource busy" because macOS is scanning it.
diskutil image create from --format UDZO --volumeName Recall "$stage" build/Recall.dmg >/dev/null
echo "Built build/Recall.dmg"
echo "To publish: gh release create v$(plutil -extract CFBundleShortVersionString raw Resources/App-Info.plist) build/Recall.dmg --generate-notes"
