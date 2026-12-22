#!/bin/bash
# Builds Recall from this folder and installs it. Options are passed on to docs/install.sh, for example --with-claude.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh
RECALL_APP=build/Recall.app ./docs/install.sh "$@"
