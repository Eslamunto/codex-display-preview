#!/bin/bash
set -euo pipefail
if [[ "$0" == */* ]]; then cd "${0%/*}"; fi
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
exec node --env-file-if-exists=.env.local live/usb.mjs
