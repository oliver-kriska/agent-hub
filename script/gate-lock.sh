# shellcheck shell=sh
# The gate's lock file, sourced by script/gate.sh and script/test-lock.sh (not run alone).
#
# One file, CHIEF_GATE_LOCK (default /tmp/chief-gate.lock), one line. Its first two words say
# what holds it, for a person or a script reading it:
#
#   GATE waiting   a gate waits for a calm machine: a short focused run may go ahead beside
#                  it (script/test-lock.sh does that); the gate starts only when that is done
#   GATE running   a gate runs the suite: no test runs at all
#   TESTS running  a focused test run holds it, until the end time in the line
#
# The pid in the line, "(pid N)", is its holder's. A lock whose holder is gone, or that is
# older than 60 minutes (a holder refreshes it while it lives), is left over: it is reported
# and replaced. A run beside a waiting gate writes LOCK.side instead, in the same form.
# Nothing here reads anything but these files, and nothing removes a lock that is not its own.

# shellcheck disable=SC2034 # used by the scripts that source this one
lock_path=${CHIEF_GATE_LOCK:-/tmp/chief-gate.lock}

# the holder's pid in a lock line, or nothing
lock_pid() {
  sed -n 's/.*(pid \([0-9][0-9]*\)).*/\1/p' "$1" 2>/dev/null | head -n 1
}

# its first two words
lock_state() {
  awk 'NR == 1 { print $1, $2 }' "$1" 2>/dev/null
}

# true when FILE holds a lock that counts: younger than 60 minutes and its holder alive
lock_live() {
  [ -f "$1" ] || return 1
  [ -n "$(find "$1" -mmin -60 2>/dev/null)" ] || return 1
  p=$(lock_pid "$1")
  [ -z "$p" ] || kill -0 "$p" 2>/dev/null
}

# lock_take FILE LINE: write LINE to FILE only when no live lock is there; a left-over one is
# reported and replaced. 0 taken, 1 held (its line on stderr).
lock_take() {
  if (set -C && printf '%s\n' "$2" >"$1") 2>/dev/null; then
    return 0
  fi
  if lock_live "$1"; then
    echo "held: $(head -n 1 "$1")" >&2
    return 1
  fi
  # claim the left-over one by moving it: of several takers only one moves it
  stale="$1.stale.$$"
  if ! mv "$1" "$stale" 2>/dev/null; then
    echo "held: $(head -n 1 "$1" 2>/dev/null)" >&2
    return 1
  fi
  if lock_live "$stale"; then
    # a live lock was put there in the moment before: it goes back, and this taker waits
    ln "$stale" "$1" 2>/dev/null
    rm -f "$stale"
    echo "held: $(head -n 1 "$1" 2>/dev/null)" >&2
    return 1
  fi
  echo "replacing a left-over lock: $(head -n 1 "$stale" 2>/dev/null)" >&2
  rm -f "$stale"
  (set -C && printf '%s\n' "$2" >"$1") 2>/dev/null
}

# lock_mine FILE: the lock is this shell's own
lock_mine() {
  [ "$(lock_pid "$1")" = "$$" ]
}

# lock_set FILE LINE: replace this shell's own lock's line (and its age)
lock_set() {
  lock_mine "$1" || return 1
  printf '%s\n' "$2" >"$1.$$" && mv -f "$1.$$" "$1"
}

# lock_drop FILE: remove the lock if it is this shell's own
lock_drop() {
  if lock_mine "$1"; then rm -f "$1"; fi
}

# seconds from "20m", "90s", "1h" or a bare number of minutes
lock_seconds() {
  num=${1%[smh]}
  case $num in '' | *[!0-9]*) return 1 ;; esac
  case $1 in
    *s) echo "$num" ;;
    *h) echo $((num * 3600)) ;;
    *) echo $((num * 60)) ;;
  esac
}

# a process that still runs (a zombie, ended and not yet reaped, does not)
running() {
  s=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  case $s in Z* | '') return 1 ;; esac
}

# PID and every process below it, parents first
tree_pids() {
  echo "$1"
  for t in $(pgrep -P "$1" 2>/dev/null); do tree_pids "$t"; done
}

# end every process this shell started, and theirs (not the shell itself or its caller):
# TERM to all of them at once, KILL to any still there after 10 seconds
kill_children() {
  kids=$(pgrep -P $$ 2>/dev/null)
  all=
  for k in $kids; do
    running "$k" && all="$all $(tree_pids "$k" | tr '\n' ' ')"
  done
  [ -n "$all" ] || return 0
  # shellcheck disable=SC2086 # a list of pids
  kill -TERM $all 2>/dev/null
  tries=0
  while [ "$tries" -lt 10 ]; do
    left=
    for k in $all; do running "$k" && left="$left $k"; done
    [ -n "$left" ] || return 0
    sleep 1
    tries=$((tries + 1))
  done
  # shellcheck disable=SC2086
  kill -KILL $left 2>/dev/null
}

# HH:MM, SECONDS from now
lock_clock() {
  if [ "${1:-0}" = 0 ]; then
    date '+%H:%M'
  else
    date -r $(($(date +%s) + $1)) '+%H:%M' 2>/dev/null || date -d "@$(($(date +%s) + $1))" '+%H:%M'
  fi
}
