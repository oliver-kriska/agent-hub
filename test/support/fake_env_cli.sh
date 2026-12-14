#!/bin/sh
# Test-only stand-in for any CLI a launcher starts (rex, claude, rsvg-convert, osascript): it
# writes its environment to $FAKE_ENV_LOG, creates the file after `-o` if there is one (what
# rsvg-convert would write), and prints `[]` (an empty `claude agents --json`).
[ -n "$FAKE_ENV_LOG" ] && env > "$FAKE_ENV_LOG"
while [ $# -gt 0 ]; do
  [ "$1" = "-o" ] && [ -n "$2" ] && : > "$2"
  shift
done
echo '[]'
