#!/bin/bash
set -euo pipefail
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Codex.app/Contents/Resources:$PATH"
base="$(cd "$(dirname "$0")" && pwd)"
if [[ $# == 0 ]]; then set -- "$base"; fi
args=()
for folder in "$@"; do args+=(--project "$folder"); done
echo "Voice Replies can add messages to saved Mac threads. Keep this window open. Scan with iPhone Camera, then enter the separate code under Voice Replies."
exec node "$base/server/src/main.ts" --tailnet --threads-only --voice-replies --port 8789 "${args[@]}"
