#!/bin/bash
# Builds Recall, copies it to /Applications, starts the background runner and opens the app.
# Pass --with-claude to also register the MCP server with Claude Code.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh

target="/Applications/Recall.app"
runner="$target/Contents/Library/RecallRunner.app/Contents/MacOS/RecallRunner"
osascript -e 'if application id "local.recall.app" is running then tell application id "local.recall.app" to quit' >/dev/null 2>&1 || true
[[ -x "$runner" ]] && "$runner" --uninstall
rm -rf "$target"
cp -R build/Recall.app "$target"
"$runner" --install
open "$target"
echo "Recall is installed. Allow notifications when macOS asks."

command="$target/Contents/MacOS/RecallMCP"

# The terminal command is a link to the same program. Never replace a `recall` that belongs to something else.
link="$HOME/.local/bin/recall"
if [[ ( ! -e "$link" && ! -L "$link" ) || "$(readlink "$link" 2>/dev/null)" == *Recall.app* ]]; then
    mkdir -p "$HOME/.local/bin"
    ln -sf "$command" "$link"
    if [[ ":$PATH:" == *":$HOME/.local/bin:"* ]]; then echo "Terminal command: recall help"; else echo "To use the recall command, add ~/.local/bin to your PATH."; fi
else
    echo "Skipped the terminal command: $link already exists and is not Recall's."
fi

if [[ "${1:-}" == "--with-claude" ]]; then
    claude mcp remove --scope user recall >/dev/null 2>&1 || true
    claude mcp add --scope user recall -- "$command"
else
    echo "To connect Claude Code: claude mcp add --scope user recall -- $command"
fi
