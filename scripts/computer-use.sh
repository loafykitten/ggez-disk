#!/bin/bash
# Lets Codex operate the app on the test drives and take screenshots.
#   scripts/computer-use.sh <name> <checklist-file> [extra app arguments...]
# The app is always confined to the test drives.
set -euo pipefail
cd "$(dirname "$0")/.."
name=$1 checklist=$2
shift 2
out="$PWD/.build/computer-use/$name"
mkdir -p "$out"
app="${GGEZ_APP:-$PWD/.build/DerivedData/Build/Products/Debug/GGEZ System.app}"

for volume in GGEZTest GGEZDest; do
  [[ -d "/Volumes/$volume" ]] || { echo "run scripts/make-fixture.sh up first" >&2; exit 1; }
done
# Never close or drive a copy that the user has open. Test copies always have the lock.
pkill -f 'GGEZ System --confine-operations-to' || true
sleep 1
if pgrep -x "GGEZ System" >/dev/null; then echo "GGEZ System is open; quit it first" >&2; exit 1; fi
id=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
open -n "$app" --args --confine-operations-to /Volumes/GGEZTest --confine-operations-to /Volumes/GGEZDest \
  --screen "${GGEZ_SCREEN:-DELL}" "$@"
sleep 3
pgrep -x "GGEZ System" >/dev/null || { echo "the app didn't start" >&2; exit 1; }

cat > "$out/prompt.md" <<PROMPT
You are verifying a macOS app for Claude. Verification only: do not modify repository files, fix bugs, commit, or change system settings.

App: "GGEZ System" (bundle id $id, at $app), a tool to look after a Mac. Its window shows a purple "Test mode" strip; if you see a window without it, stop immediately and report that. Never launch the app yourself. It is ALREADY RUNNING on the display named ${GGEZ_SCREEN:-DELL}. Use computer use to operate it.
Artifact directory for screenshots: $out

Hard rules:
- Interact only with the GGEZ System window. No other apps, no System Settings, no closing the user's windows. If the app opens Finder, take a screenshot and return to GGEZ System.
- In its sidebar, among the drives, select ONLY those named GGEZTest, GGEZDest, GGEZExfat, GGEZHfs or GGEZTiny. NEVER select or scan "Macintosh HD", "Storage" or any other drive or folder.
- If macOS shows a permission prompt for GGEZ System, screenshot it and stop there; do not answer it.
- Screenshots must show the GGEZ System window only, at full resolution (PNG). Capture just that window, not the desktop.
- Report what you observed, never what should happen. If a step is blocked, screenshot it and say so.

Do these in order, saving one screenshot per numbered item as NN-short-name.png:
$(cat "$checklist")

Final message: for each item pass/fail, the screenshot file name and exact steps to reproduce any failure. Then list anything else that looked broken, clipped, misaligned, slow or confusing.
PROMPT

codex exec -m gpt-6.1-sol -c model_reasoning_effort="high" -C "$PWD" --add-dir "$out" -s danger-full-access \
  -o "$out/report.md" - < "$out/prompt.md" > "$out/log.txt" 2>&1
cat "$out/report.md"
# Every copy that ran must have had the test lock.
if pgrep -lfx ".*/GGEZ System" ; then echo "WARNING: a copy without the test lock is running" >&2; pkill -fx ".*/GGEZ System"; exit 1; fi
ls "$out"/*.png
