#!/bin/bash
# Reproduce local evidence. Real Codex turns are opt-in. Never places a paid Live call.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--codex" ) ]]; then
  echo "Usage: scripts/verify.sh [--codex]" >&2
  exit 2
fi
mkdir -p .build/checks
root="$PWD"
export WRANGLER_SEND_METRICS=false
function display_check {
  local name="$1"
  shift
  local output="$root/.build/checks/$name.log"
  echo "Running $name"
  if ! "$@" >"$output" 2>&1; then
    grep -E 'error:|Error:|^✖ |^not ok|TEST FAILED' "$output" | tail -12 | cut -c1-240 || true
    echo "Failed. Local output in $output" >&2
    exit 1
  fi
  grep -E '^(ℹ (pass|fail|skipped)|\*\* (BUILD|TEST) SUCCEEDED)|^[[:space:]]+Executed [0-9]+ tests?, with' "$output" | tail -5 || true
}
display_check device-selection python3 -B scripts/test_iphone_selection.py
display_check restart-runner python3 -B scripts/test_iphone_restart.py
display_check restart-storage-build xcrun swiftc -swift-version 5 -warnings-as-errors ios/Probes/RestartStorage.swift \
  scripts/test_restart_storage.swift -o "$root/.build/checks/restart-storage"
display_check restart-storage "$root/.build/checks/restart-storage"
display_check cache-fixtures-build xcrun swiftc -warnings-as-errors ios/Tests/RestartCache.swift \
  scripts/test_restart_cache.swift -o "$root/.build/checks/cache-fixtures"
display_check cache-fixtures "$root/.build/checks/cache-fixtures"
scripts/bootstrap.sh
display_check media-peer-compile xcrun --sdk iphoneos swiftc -typecheck -warnings-as-errors \
  -swift-version 5 -strict-concurrency=complete -target arm64-apple-ios17.2 -F ios/Frameworks/WebRTC.xcframework/ios-arm64 \
  ios/Display/Live/MediaPeer.swift
# Some imported-framework concurrency warnings still return success with -warnings-as-errors.
if grep -q 'MediaPeer.swift:.*: warning:' "$root/.build/checks/media-peer-compile.log"; then
  echo "Unexpected Swift diagnostic in MediaPeer. See .build/checks/media-peer-compile.log" >&2
  exit 1
fi
(cd server && npm ci --prefer-offline --ignore-scripts --no-fund --no-audit && display_check bridge npm run check)
display_check standalone node --test display/test.mjs display/*.test.mjs
display_check broker node --test live/broker.test.mjs live/local.test.mjs live/usb.test.mjs
(cd live/worker && npm ci --prefer-offline --ignore-scripts --no-fund --no-audit && display_check worker npm test && display_check bundle npm run check)
sim="${CODEX_DISPLAY_SIMULATOR:-$(xcrun simctl list devices available -j | python3 -c '
import json,sys
phones=[d for os,devices in json.load(sys.stdin)["devices"].items() if ".iOS-" in os for d in devices if d["name"].startswith("iPhone")]
phones.sort(key=lambda d:(d["state"]!="Booted", d["name"]!="iPhone 17 Pro"))
if phones: print(phones[0]["udid"])
')}"
if [[ -z "$sim" ]]; then echo "Install an iOS simulator in Xcode." >&2; exit 1; fi
ios=(xcodebuild -project ios/CodexDisplay.xcodeproj -scheme CodexDisplay -configuration Debug -derivedDataPath "$root/.build/ios")
display_check phone-build "${ios[@]}" -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO build
products="$root/.build/ios/Build/Products"
display_check phone-package python3 -B scripts/check_ios_bundle.py iphoneos "$products/Debug-iphoneos/CodexDisplay.app"
display_check release-build xcodebuild -project ios/CodexDisplay.xcodeproj -scheme CodexDisplay -configuration Release \
  -derivedDataPath "$root/.build/ios" -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO build
display_check release-package python3 -B scripts/check_ios_bundle.py iphoneos "$products/Release-iphoneos/CodexDisplay.app"
destination="platform=iOS Simulator,id=$sim"
display_check simulated-app "${ios[@]}" -destination "$destination" -parallel-testing-enabled NO \
  -skip-testing:DisplayTests/MacIntegrationTests -skip-testing:DisplayTests/LiveGatewayTests \
  -skip-testing:DisplayTests/ConnectionLossTests -skip-testing:DisplayTests/LiveTaskTests \
  -skip-testing:DisplayUITests/ProjectUITests test
display_check simulator-package python3 -B scripts/check_ios_bundle.py iphonesimulator "$products/Debug-iphonesimulator/CodexDisplay.app"
(cd live && xcodegen generate && display_check webrtc xcodebuild -project LivePeer.xcodeproj -scheme LivePeerTests -derivedDataPath "$root/.build/peer" -destination "$destination" -parallel-testing-enabled NO test)
if [[ "${1:-}" == "--codex" ]]; then
  cd server
  display_check codex-model npm run doctor
  display_check codex-turns npm run test:live
  display_check codex-ios npm run test:ios -- --simulator "$sim"
  display_check codex-lan npm run test:ios -- --simulator "$sim" --lan auto
  display_check codex-ui npm run test:ios -- --simulator "$sim" --lan auto --ui
  display_check mac-live-gateway npm run test:ios -- --simulator "$sim" --lan auto --live-gateway
fi
echo "Checks passed. Logs are in .build/checks. Physical devices and the Live API require separate testing."
