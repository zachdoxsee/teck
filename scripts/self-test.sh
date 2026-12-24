#!/bin/bash
# Runs build/Tecc.app --self-test and prints what it found. Quit Tecc first,
# and leave the mouse and the keyboard alone meanwhile.
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="$(mktemp)"
trap 'rm -f "$out"' EXIT
open -n -W --stdout "$out" --stderr "$out" "$root/build/Tecc.app" --args --self-test
cat "$out"
