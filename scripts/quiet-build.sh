#!/bin/bash
# Builds one configuration and prints only problems. Used while developing.
cd "$(dirname "$0")/.." || exit 1
xcodebuild -project GGEZSystem.xcodeproj -scheme "GGEZ System" -configuration "${1:-Debug}" \
  -derivedDataPath .build/DerivedData -destination 'platform=macOS,arch=arm64' build 2>&1 |
  grep -E '^/.*(error|warning):|BUILD (SUCCEEDED|FAILED)' | sort -u | cut -c1-260 | head -"${2:-40}"
