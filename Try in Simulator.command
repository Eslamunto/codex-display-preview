#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Codex.app/Contents/Resources:$PATH"
for tool in node codex xcodegen xcodebuild xcrun; do
    command -v "$tool" >/dev/null || { echo "Missing $tool. See “Try it now on the Mac” in docs/iphone.md for prerequisites."; exit 1; }
done
node -e 'const [major, minor] = process.versions.node.split(".").map(Number); process.exit(major > 24 || major === 24 && minor >= 12 ? 0 : 1)' || {
    echo "Install Node.js 24.12 or later and try again."
    exit 1
}
if [[ ! -d ios/Frameworks/MetaWearablesDAT || ! -d ios/Frameworks/WebRTC.xcframework ]]; then
    echo "Preparing the Meta and WebRTC frameworks…"
    bash scripts/bootstrap.sh
fi
exec node server/demo-simulator.mjs "$@"
