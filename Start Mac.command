#!/bin/bash
# A local Terminal window owns the bridge, its private address, and the pairing code.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Codex.app/Contents/Resources:$PATH"
if ! command -v node >/dev/null || ! command -v codex >/dev/null; then
  echo "Install Node 24.12+ and the Codex CLI on this Mac, then sign in with codex login."
  exit 1
fi
if [[ ! -t 1 ]]; then
  echo "Open this file in Terminal. The pairing code should stay on your Mac screen."
  exit 1
fi
echo "Checking the Codex model and available tools…"
node server/src/doctor.ts
echo
if [[ "${1:-}" == "--live" ]]; then
  live=1
  shift
else
  live=0
fi
if [[ "${1:-}" == "--tailnet" ]]; then
  echo "Tailscale only. Connect both devices to the same private tailnet."
  echo "Scan the QR with iPhone Camera, check the fingerprint, and enter the separate code."
elif [[ "${1:-}" == "--loopback" ]]; then
  shift
  echo "Local bridge only. For cellular access, use your own private HTTPS tunnel to this loopback address."
  echo "On iPhone, pair with the private HTTPS address and the one-time code."
else
  set -- --lan auto "$@"
  echo "On the same trusted Wi-Fi, scan the QR with iPhone Camera or paste the full address."
  echo "Open Codex Display, verify the address, then enter the one-time code."
fi
echo "Leave this Terminal open while testing. Type quit to stop the bridge."
echo
if [[ "$live" == 1 ]]; then
  exec node --env-file-if-exists=.env.local live/local.mjs "$@"
fi
exec node server/src/main.ts "$@"
