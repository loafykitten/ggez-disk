#!/bin/bash
# Creates or removes the disk images used for testing. Never touches anything else.
#   scripts/make-fixture.sh up      build and mount GGEZTest, GGEZDest, GGEZExfat, GGEZHfs, GGEZTiny
#   scripts/make-fixture.sh down    unmount and delete them
set -euo pipefail
cd "$(dirname "$0")/.."
DIR="$PWD/.build/fixtures"
NAMES=(GGEZTest GGEZDest GGEZExfat GGEZHfs GGEZTiny GGEZNested)

# Devices backed by our own image files, matched by image path rather than volume name.
our_devices() {
  hdiutil info -plist | plutil -convert json -o - - |
    jq -r --arg dir "$DIR/" '.images[] | select(."image-path" | startswith($dir))
      | [."system-entities"[]."dev-entry"] | sort | .[0]'
}

down() {
  local pass device
  for pass in 1 2 3; do # The nested image has to go before the one holding it.
    for device in $(our_devices); do
      hdiutil detach "$device" -quiet 2>/dev/null || { ((pass < 3)) || hdiutil detach "$device" -force; }
    done
  done
  [[ -z "$(our_devices)" ]] || { echo "error: some test images are still mounted" >&2; exit 1; }
  rm -rf "$DIR"
}

make() { # name size filesystem
  hdiutil create -quiet -size "$2" -fs "$3" -volname "$1" -type SPARSE "$DIR/$1.sparseimage"
  hdiutil attach -quiet -owners on "$DIR/$1.sparseimage" "${@:4}"
}

up() {
  down
  for name in "${NAMES[@]}"; do
    if [[ -e "/Volumes/$name" ]]; then
      echo "error: /Volumes/$name already exists and isn't ours" >&2
      exit 1
    fi
  done
  mkdir -p "$DIR"
  make GGEZTest 3g APFS
  make GGEZDest 3g APFS
  make GGEZExfat 600m ExFAT
  make GGEZHfs 600m HFS+
  make GGEZTiny 30m APFS
  python3 scripts/fill-fixture.py /Volumes/GGEZTest "$DIR/manifest.json"
  make GGEZNested 50m APFS -mountpoint "/Volumes/GGEZTest/Mounted drive"
  mkfile 5m "/Volumes/GGEZTest/Mounted drive/must not be counted.bin"
  sync
  echo "ready: /Volumes/GGEZTest (manifest in $DIR/manifest.json)"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  *) echo "usage: $0 up|down" >&2; exit 2 ;;
esac
