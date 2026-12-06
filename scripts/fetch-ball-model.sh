#!/bin/bash
set -euo pipefail

# Apple Core ML Gallery: YOLOv3 Tiny Int8LUT — 80-class COCO model.
# Class "sports ball" is used by BAT TV OM6 Beta. The network is NOT
# basketball-specific. Source: https://developer.apple.com/machine-learning/models/
# Apple-hosted model: https://ml-assets.apple.com/coreml/models/Image/ObjectDetection/YOLOv3Tiny/YOLOv3TinyInt8LUT.mlmodel
#
# The model is fetched at build time (not checked into the app's Git history),
# compiled by Xcode and then works completely offline at runtime.
root="$(cd "$(dirname "$0")/.." && pwd)"
target="$root/iPhone/COURTSIDE/Models/YOLOv3TinyInt8LUT.mlmodel"
url='https://ml-assets.apple.com/coreml/models/Image/ObjectDetection/YOLOv3Tiny/YOLOv3TinyInt8LUT.mlmodel'
mkdir -p "$(dirname "$target")"
if [ -s "$target" ]; then
  echo "Ball detector already present: $(du -h "$target" | cut -f1)"
  exit 0
fi
temp="$(mktemp)"
trap 'rm -f "$temp"' EXIT
curl --fail --location --show-error --silent --retry 3 --connect-timeout 20 --max-time 240 "$url" --output "$temp"
bytes="$(wc -c < "$temp" | tr -d ' ')"
if [ "$bytes" -lt 4000000 ] || [ "$bytes" -gt 30000000 ]; then
  echo "Model download size is unexpected: $bytes bytes" >&2
  exit 1
fi
echo "YOLOv3TinyInt8LUT.mlmodel bytes: $bytes"
shasum -a 256 "$temp"
mv "$temp" "$target"
