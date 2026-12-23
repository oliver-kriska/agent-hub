#!/bin/sh
# Test-only stand-in for any CLI a launcher starts (rex, claude, rsvg-convert, osascript): it
# writes its environment to $FAKE_ENV_LOG and prints `[]` (an empty `claude agents --json`).
# In place of PNG bytes, report the converter's paths and the folder's mode during rendering.
[ -n "$FAKE_ENV_LOG" ] && env > "$FAKE_ENV_LOG"
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ] && [ -n "$2" ]; then
    { printf '%s\n' "$2" "$3"; ls -ld "${2%/*}"; } > "$2"
  fi
  shift
done
echo '[]'
