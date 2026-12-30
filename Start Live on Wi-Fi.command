#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
exec "./Start Mac.command" --live "$@"
