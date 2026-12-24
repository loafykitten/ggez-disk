#!/bin/bash
# Takes a picture of every tool with made-up data. Development builds only.
#   scripts/shots.sh <folder> <light|dark> <width>x<height> [tool ...] [-- extra app arguments]
set -euo pipefail
cd "$(dirname "$0")/.."
out=".build/shots/$1" look=$2 size=$3
shift 3
tools=()
while (($#)); do
  if [[ $1 == -- ]]; then shift; break; fi
  tools+=("$1"); shift
done
((${#tools[@]})) || tools=(using recorder startup changes performance crashes drives permissions apps archives)
app="$PWD/.build/DerivedData/Build/Products/Debug/GGEZ System.app/Contents/MacOS/GGEZ System"
mkdir -p "$out"
[[ -x .build/winid ]] || swiftc -o .build/winid scripts/winid.swift
for tool in "${tools[@]}"; do
  "$app" --demo --tool "$tool" --screen "${GGEZ_SCREEN:-DELL}" --window-size "$size" --appearance "$look" "$@" >/dev/null 2>&1 &
  pid=$!
  window=""
  for _ in $(seq 40); do
    sleep 0.25
    window=$(.build/winid "$pid")
    [[ -z "$window" ]] || break
  done
  if [[ $tool == performance ]]; then sleep 14; else sleep 2.5; fi
  [[ -n "$window" ]] && screencapture -x -o -l "$window" "$out/$tool.png"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
done
ls "$out"
