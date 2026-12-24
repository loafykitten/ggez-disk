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
if ((INSTALL)) && [[ $CONFIG != Release ]]; then echo "only release builds are installed" >&2; exit 2; fi

# Only FileOps may change the file system.
PATTERN='removeItem|trashItem|moveItem|copyItem|replaceItem|\b(unlink|unlinkat|rmdir|rename|renameat|renamex_np|renameatx_np|removefile|truncate|ftruncate)\('
if rg -n "$PATTERN" App Packages/DiskKit/Sources/DiskKit Packages/DiskKit/Sources/ggez-scan Packages/DiskKit/Sources/CBulkScan; then
  echo "error: file-changing calls are only allowed in Sources/FileOps" >&2
  exit 1
fi
if rg -n "$PATTERN" Helper Packages/SystemKit/Sources; then
  echo "error: SystemKit and the helper may not change files" >&2
  exit 1
fi
# Only SystemActions and the helper may change the system.
SYSTEM='kill\([^)]*, SIG|\.terminate\(\)|"(bootout|bootstrap|deletelocalsnapshots)"|\["eject"|NSAppleScript|administrator privileges'
if rg -n "$SYSTEM" App Packages/SystemKit/Sources/{SystemKit,HelperKit} Packages/DiskKit/Sources; then
  echo "error: quitting, ejecting and switching belong in SystemActions or HelperServer" >&2
  exit 1
fi
if rg -n 'URLSession|NWConnection|URLRequest|import Network' App Helper Packages/*/Sources; then
  echo "error: this app makes no network requests" >&2
  exit 1
fi

if ((TEST)); then
  swiftformat --lint --quiet .
  swiftlint lint --quiet --strict
  swift test --package-path Packages/DiskKit
  swift test --package-path Packages/SystemKit
fi

xcodebuild -project GGEZSystem.xcodeproj -scheme "GGEZ System" -configuration "$CONFIG" \
  -derivedDataPath .build/DerivedData -destination 'platform=macOS,arch=arm64' build | xcbeautify --quiet

APP=".build/DerivedData/Build/Products/$CONFIG/GGEZ System.app"
echo "built: $APP"
if ((INSTALL)); then
  mkdir -p "$HOME/Applications" .build/previous
  # Swapped in whole, so a copy that's open right now keeps working until it's quit. Nothing that is
  # installed gets moved before the new copy has been checked.
  target="$HOME/Applications/GGEZ System.app"
  staging=$(mktemp -d "$HOME/Applications/.ggez-install.XXXXXX")
  ditto "$APP" "$staging/GGEZ System.app"
  codesign --verify --strict --deep "$staging/GGEZ System.app"
  if codesign -d --entitlements - "$staging/GGEZ System.app" 2>/dev/null | grep -q get-task-allow; then
    echo "error: this build can be debugged, and the helper would turn it away" >&2
    exit 1
  fi
  if [[ -e "$target" ]]; then mv "$target" "$staging/previous.app"; fi
  if ! mv "$staging/GGEZ System.app" "$target"; then
    if [[ -e "$staging/previous.app" ]]; then mv "$staging/previous.app" "$target"; fi
    exit 1
  fi
  # The name before version 2. Two copies with one ID would confuse macOS's permissions.
  older="$HOME/Applications/GGEZ Disk.app"
  if [[ -e "$older" ]]; then mv "$older" "$staging/GGEZ Disk.app"; fi
  mv "$staging" ".build/previous/$(date +%s)"
  echo "installed: $target"
fi
