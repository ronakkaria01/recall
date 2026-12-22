#!/bin/bash
# Runs all tests. Extra arguments go to swift test, for example: ./scripts/test.sh --filter ScheduleTests
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
swift test "$@"
