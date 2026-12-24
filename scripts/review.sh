#!/bin/bash
# Adversarial review by GPT-6.3-Astra (medium).
#   scripts/review.sh <name> <base-commit> "<focus>"
set -euo pipefail
cd "$(dirname "$0")/.."
name=$1 base=$2 focus=$3
head=$(git rev-parse --short HEAD)
out=".build/reviews/$name"
mkdir -p "$out"
cat > "$out/prompt.md" <<PROMPT
You are an adversarial reviewer. Assume this change is wrong and try to prove it.
Review \`git diff $base..$head\` in this repository. Newer uncommitted work in the tree is not part of the review.
Read docs/GGEZ_DISK_PLAN.md for the requirements; later milestones are not built yet, so don't report them as missing.

Focus on: $focus

For each finding give severity, file:line, a concrete input or sequence that triggers it, and what goes wrong.
Look for data loss first, wrong numbers second, crashes and races third. Skip style.
Do not edit files, do not scan or touch the user's personal folders, and do not run the app.
If you find nothing, name the riskiest untested behaviour.
PROMPT
codex exec -m gpt-6.3-astra -c model_reasoning_effort="medium" -C "$PWD" \
  review -o "$out/report.md" - < "$out/prompt.md" > "$out/log.txt" 2>&1
rg -m2 '^(model|reasoning effort):' "$out/log.txt"
cat "$out/report.md"
