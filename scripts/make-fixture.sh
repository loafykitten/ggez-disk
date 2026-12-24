#!/bin/bash
# Creates or removes the disk images used for testing. Never touches anything else.
#   scripts/make-fixture.sh up      build and mount GGEZTest, GGEZDest, GGEZExfat, GGEZHfs, GGEZTiny
#   scripts/make-fixture.sh down    unmount and delete them
set -euo pipefail
cd "$(dirname "$0")/.."
DIR="$PWD/.build/fixtures"
NAMES=(GGEZTest GGEZDest GGEZExfat GGEZHfs GGEZTiny GGEZNested)

# Prints the device of one of our image files, if attached. Matched by exact image path.
device_of() {
  local info
  info=$(hdiutil info -plist | plutil -convert json -o - -) || return 1
  jq -r --arg image "$DIR/$1.sparseimage" '[.images[] | select(."image-path" == $image)
      | [."system-entities"[]."dev-entry"] | sort | .[0]] | .[0] // ""' <<<"$info"
}

down() {
  local name device
  # The nested image has to go before the one holding it.
  for name in GGEZNested GGEZTest GGEZDest GGEZExfat GGEZHfs GGEZTiny; do
    device=$(device_of "$name") || { echo "error: can't list disk images" >&2; exit 1; }
    [[ -n "$device" ]] || continue
    hdiutil detach "$device" -quiet 2>/dev/null || hdiutil detach "$device" -force -quiet
  done
  for name in "${NAMES[@]}"; do
    device=$(device_of "$name") || { echo "error: can't list disk images" >&2; exit 1; }
    [[ -z "$device" ]] || { echo "error: $name is still mounted" >&2; exit 1; }
    rm -f "${DIR:?}/${name:?}.sparseimage"
  done
  rm -f "${DIR:?}/manifest.json"
  [[ ! -d "$DIR" ]] || rmdir "$DIR" # Fails, on purpose, if anything unexpected is in there.
}

make() { # name size filesystem [mount point]
  local mounted wanted="${4:-/Volumes/$1}"
  hdiutil create -quiet -size "$2" -fs "$3" -volname "$1" -type SPARSE "$DIR/$1.sparseimage"
  mounted=$(hdiutil attach -plist -owners on "$DIR/$1.sparseimage" ${4:+-mountpoint "$4"} |
    plutil -convert json -o - - | jq -r '[."system-entities"[]."mount-point" // empty] | .[0]')
  # Another volume with this name could have appeared, putting ours somewhere else.
  [[ "$mounted" == "$wanted" ]] || { echo "error: $1 was mounted at '$mounted', not '$wanted'" >&2; exit 1; }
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
  make GGEZNested 50m APFS "/Volumes/GGEZTest/Mounted drive"
  mkfile 5m "/Volumes/GGEZTest/Mounted drive/must not be counted.bin"
  sync
  echo "ready: /Volumes/GGEZTest (manifest in $DIR/manifest.json)"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  *) echo "usage: $0 up|down" >&2; exit 2 ;;
esac
