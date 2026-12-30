#!/bin/bash
set -euo pipefail
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Codex.app/Contents/Resources:$PATH"
base="$(cd "$(dirname "$0")" && pwd)"
if [[ $# == 0 ]]; then set -- "$base"; fi
args=()
for folder in "$@"; do args+=(--project "$folder"); done
echo "Read-only Mac history. Keep this window open. Scan with iPhone Camera, then enter the separate code under Threads."
exec node "$base/server/src/main.ts" --tailnet --threads-only --port 8788 "${args[@]}"
