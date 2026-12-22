#!/bin/bash
# Removes the app, its background runner, its login item, the recall command and the Claude Code registration. Your tasks stay in ~/Library/Application Support/Recall.
# Pass --all to delete your tasks, history, settings and saved secrets too.
set -euo pipefail
app="/Applications/Recall.app"
runner="$app/Contents/Library/RecallRunner.app/Contents/MacOS/RecallRunner"
data="$HOME/Library/Application Support/Recall"

if [[ "${1:-}" == "--all" ]]; then
    read -r -p "This deletes all Recall tasks, history, settings and saved secrets for good. Type yes to continue: " answer
    if [[ "$answer" != "yes" ]]; then echo "Nothing was removed."; exit 1; fi
fi

if [[ -d "$app" ]]; then
    osascript -e 'if application id "local.recall.app" is running then tell application id "local.recall.app" to quit' >/dev/null 2>&1 || true
    if [[ -x "$runner" ]]; then "$runner" --uninstall; fi
    if [[ -x "$app/Contents/MacOS/Recall" ]]; then "$app/Contents/MacOS/Recall" --remove-login-item || true; fi
    # Open Claude Code sessions each keep a helper running that would hold on to the old database.
    pkill -f "^$app/Contents/MacOS/RecallMCP" || true
    rm -rf "$app"
fi
if [[ "$(readlink "$HOME/.local/bin/recall" 2>/dev/null)" == *Recall.app* ]]; then rm "$HOME/.local/bin/recall"; fi
if command -v claude >/dev/null; then claude mcp remove --scope user recall >/dev/null 2>&1 || true; fi

if [[ "${1:-}" == "--all" ]]; then
    # A data folder the user chose may hold other things, so it is only named.
    if [[ -f "$data/config.json" ]]; then echo "Your data was moved to another folder, which is not deleted: $(plutil -extract dataDirectory raw "$data/config.json" 2>/dev/null || echo unknown)"; fi
    rm -rf "$data"
    while security delete-generic-password -s local.recall.secret >/dev/null 2>&1; do :; done
    defaults delete local.recall.app >/dev/null 2>&1 || true
    echo "Removed Recall and all of its data."
else
    echo "Removed Recall. Your data is still in $data."
fi
