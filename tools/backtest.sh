#!/bin/zsh
# Builds the backtest tool and runs it. Usage:
#   tools/backtest.sh gen  results.jsonl [--model sonnet] [--jobs 3] [--limit N]
#   tools/backtest.sh score results.jsonl [--tune] [--legacy]
# Each prompt makes 5 Claude Code requests on your subscription (about 385 for all 77).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
if [[ ! -x build/backtest || Sources/KrillionHunter.swift -nt build/backtest || tools/Backtest.swift -nt build/backtest ]]; then
  swiftc -O -parse-as-library -D HARNESS -target arm64-apple-macos14.0 \
    -o build/backtest Sources/KrillionHunter.swift tools/Backtest.swift
fi
exec build/backtest "$@"
