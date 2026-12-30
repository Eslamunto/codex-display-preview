#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
exec "./Try in Simulator.command" --preview "$@"
