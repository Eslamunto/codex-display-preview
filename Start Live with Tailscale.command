#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
exec "./Start with Tailscale.command" --live "$@"
