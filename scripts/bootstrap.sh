#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../ios"
mkdir -p Frameworks
dat=Frameworks/MetaWearablesDAT
if [[ ! -d "$dat" ]]; then
  git clone --quiet --depth 1 --branch 1.2.0 https://github.com/meta/meta-wearables-dat-ios.git "$dat"
fi
test "$(git -C "$dat" rev-parse HEAD)" = e632f79513909cfd4e250f050fbccf0bf6392ea1 || { echo 'Unexpected Meta DAT version'; exit 1; }
git -C "$dat" diff --quiet HEAD || { echo 'Modified Meta DAT checkout'; exit 1; }
if [[ ! -d Frameworks/WebRTC.xcframework ]]; then
  file="$(mktemp)"
  trap 'rm -f "$file"' EXIT
  curl --fail --location --retry 2 https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159.xcframework.zip -o "$file"
  echo "34c3be7fbb40818e1f56215d58998811771692c8324d4583a1237ecc6fbaffa7  $file" | shasum -a 256 -c -
  ditto -x -k "$file" Frameworks
fi
xcodegen generate
