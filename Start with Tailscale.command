#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "${1:-}" == "--live" ]]; then
  shift
  exec "./Start Mac.command" --live --tailnet "$@"
fi
exec "./Start Mac.command" --tailnet "$@"
