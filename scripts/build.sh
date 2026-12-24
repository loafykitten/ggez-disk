#!/bin/bash
# Builds, checks and optionally installs GGEZ System.
#   scripts/build.sh [--test] [--install] [--debug]
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=Release TEST=0 INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --test) TEST=1 ;;
    --install) INSTALL=1 ;;
    --debug) CONFIG=Debug ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

# Only FileOps may change the file system.
PATTERN='removeItem|trashItem|moveItem|copyItem|replaceItem|\b(unlink|unlinkat|rmdir|rename|renameat|renamex_np|renameatx_np|removefile|truncate|ftruncate)\('
if rg -n "$PATTERN" App Packages/DiskKit/Sources/DiskKit Packages/DiskKit/Sources/ggez-scan Packages/DiskKit/Sources/CBulkScan; then
  echo "error: file-changing calls are only allowed in Sources/FileOps" >&2
  exit 1
fi

if ((TEST)); then
  swiftformat --lint --quiet .
  swiftlint lint --quiet --strict
  swift test --package-path Packages/DiskKit
fi

xcodebuild -project GGEZSystem.xcodeproj -scheme "GGEZ System" -configuration "$CONFIG" \
  -derivedDataPath .build/DerivedData -destination 'platform=macOS,arch=arm64' build | xcbeautify --quiet

APP=".build/DerivedData/Build/Products/$CONFIG/GGEZ System.app"
echo "built: $APP"
if ((INSTALL)); then
  mkdir -p "$HOME/Applications"
  # Swapped in whole, so a copy that's open right now keeps working until it's quit.
  target="$HOME/Applications/GGEZ System.app"
  staging=$(mktemp -d "$HOME/Applications/.ggez-install.XXXXXX")
  ditto "$APP" "$staging/GGEZ System.app"
  codesign --verify --strict "$staging/GGEZ System.app"
  if [[ -e "$target" ]]; then mv "$target" "$staging/previous.app"; fi
  if ! mv "$staging/GGEZ System.app" "$target"; then
    mv "$staging/previous.app" "$target"
    exit 1
  fi
  mkdir -p .build/previous
  mv "$staging" ".build/previous/$(date +%s)"
  echo "installed: $HOME/Applications/GGEZ System.app"
fi
