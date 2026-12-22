#!/bin/bash
# Installs Recall in /Applications, starts the background runner and opens the app. The website and scripts/install.sh both use this file.
#   curl -fsSL https://ronakkaria01.github.io/recall/install.sh | bash
# Pass --with-claude to also register the MCP server with Claude Code. Set RECALL_APP to install your own build instead of the latest release.
set -euo pipefail

# In a function, so bash has read the whole script before any of it runs, and a dropped connection cannot leave half an install.
main() {
    if [[ "$(uname)" != Darwin || "$(sw_vers -productVersion | cut -d. -f1)" -lt 14 ]]; then echo "Recall needs macOS 14 or later." >&2; exit 1; fi
    if [[ ! -w /Applications ]]; then echo "Your account cannot add apps to /Applications. Ask an administrator of this Mac to install Recall." >&2; exit 1; fi

    app="${RECALL_APP:-}"
    if [[ -z "$app" ]]; then
        download="$(mktemp -d)"
        trap 'hdiutil detach -force -quiet "$download/image" 2>/dev/null || true; rm -rf "$download"' EXIT
        echo "Downloading Recall..."
        curl -fL --progress-bar -o "$download/Recall.dmg" https://github.com/ronakkaria01/recall/releases/latest/download/Recall.dmg
        hdiutil attach -quiet -nobrowse -readonly -mountpoint "$download/image" "$download/Recall.dmg"
        app="$download/image/Recall.app"
    fi
    codesign --verify --deep --strict "$app"

    target="/Applications/Recall.app"
    runner="$target/Contents/Library/RecallRunner.app/Contents/MacOS/RecallRunner"
    osascript -e 'if application id "local.recall.app" is running then tell application id "local.recall.app" to quit' >/dev/null 2>&1 || true
    if [[ -x "$runner" ]]; then "$runner" --uninstall; fi
    rm -rf "$target"
    cp -R "$app" "$target"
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
}

main "$@"
