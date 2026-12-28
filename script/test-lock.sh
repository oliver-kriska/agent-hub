#!/bin/sh
# A focused test run under the gate's lock (script/gate-lock.sh), for a worker:
#
#   script/test-lock.sh [-m TIME] [--gap TIME] [--wait-max TIME] [--who NAME] [--what TEXT] -- COMMAND...
#
#   script/test-lock.sh --what "hub_log tests" -- mix test test/hub/log_file_test.exs
#
# - Under a live "GATE running" or "TESTS running" lock it refuses (exit 2) and says whose;
#   with --wait-max it waits for that lock instead, at most TIME, and takes it the moment it is
#   free (it looks every CHIEF_GATE_POLL seconds, default 20, and writes nothing meanwhile).
# - Under "GATE waiting" it runs beside the waiting gate, in LOCK.side; the gate starts only
#   after it.
# - Otherwise it writes its own lock with its end time (-m, default and at most 15m).
# - It stops the command (and everything it started) at that end time (exit 124), or when a
#   gate's "GATE running" lock appears (exit 125), and removes its lock on every exit.
# - One name pauses for the length of its last run (1 to 15 min). --gap overrides the pause.
# - Otherwise it exits with the command's code.
#
# The command runs in the folder this is started from. It does not wait for a calm machine,
# and without --wait-max not for the lock either: a refusal says when to try again.
set -u
# shellcheck source=script/gate-lock.sh
. "$(dirname "$0")/gate-lock.sh"

usage() {
  echo "usage: script/test-lock.sh [-m TIME] [--gap TIME] [--wait-max TIME] [--who NAME] [--what TEXT] -- COMMAND..." >&2
  exit 2
}

limit=15m
gap_s=
wait_max=0
who=${HUB_NAME:-$(id -un)}
what=

while [ $# -gt 0 ]; do
  case $1 in
    -m) [ $# -ge 2 ] || usage; limit=$2; shift 2 ;;
    --gap) [ $# -ge 2 ] || usage; gap_s=$(lock_seconds "$2") || usage; shift 2 ;;
    --wait-max) [ $# -ge 2 ] || usage; wait_max=$2; shift 2 ;;
    --who) [ $# -ge 2 ] || usage; who=$2; shift 2 ;;
    --what) [ $# -ge 2 ] || usage; what=$2; shift 2 ;;
    --) shift; break ;;
    *) usage ;;
  esac
done
[ $# -gt 0 ] || usage
limit_s=$(lock_seconds "$limit") || usage
wait_s=$(lock_seconds "$wait_max") || usage
poll=${CHIEF_GATE_POLL:-20}
case $poll in '' | *[!0-9]* | 0) echo "test-lock: CHIEF_GATE_POLL takes a whole number of seconds from 1 up" >&2; exit 2 ;; esac
[ "$limit_s" -le 900 ] || {
  echo "test-lock: at most 15 minutes a run; ask the manager first for a longer one" >&2
  exit 2
}
what=${what:-$*}

# Keep the end time on line one for older checkouts. A run with no duration on line two
# was under the old rule: wait the full 15 minutes.
last="$lock_path.last.$(printf '%s' "$who" | tr -c 'A-Za-z0-9_.-' '_')"
gap_ok() {
  [ -f "$last" ] || return 0
  { read -r ended || return 0; read -r duration || duration=900; } <"$last"
  case $ended in '' | *[!0-9]*) return 0 ;; esac
  case $duration in '' | *[!0-9]*) duration=900 ;; esac
  [ "$duration" -ge 60 ] || duration=60
  [ "$duration" -le 900 ] || duration=900
  pause=${gap_s:-$duration}
  [ $((now - ended)) -lt "$pause" ] || return 0
  echo "test-lock: not started: your last run ended at $(lock_clock $((ended - now))); the next from $(lock_clock $((ended + pause - now)))" >&2
  return 1
}
now=$(date +%s)
gap_ok || exit 2

# take_lock: 0 taken (`mine` names the file), 1 held (`held` says by what). It writes
# nothing while the lock is held: a lock line of its own goes in only once it is free.
take_lock() {
  since=$(lock_clock)
  until=$(lock_clock "$limit_s")
  # a run beside a gate that has since gone may still be going: nothing is written then
  if [ ! -f "$lock_path" ] && lock_live "$lock_path.side"; then
    held="a run is still going: $(head -n 1 "$lock_path.side")"
    return 1
  fi
  if said=$(lock_take "$lock_path" "TESTS running by $who (pid $$) since $since until $until: $what; no other test runs while this file exists" 2>&1); then
    [ -z "$said" ] || echo "$said" >&2
    # ... or started in the moment before
    if lock_live "$lock_path.side"; then
      lock_drop "$lock_path"
      held="a run is still going: $(head -n 1 "$lock_path.side")"
      return 1
    fi
    mine=$lock_path
    return 0
  fi
  # the holder's line, read once: what is decided below is decided from it
  holder=$(head -n 1 "$lock_path" 2>/dev/null)
  if [ -z "$holder" ]; then
    # gone, or being written, in the moment since: try again at the next look
    held="the lock changed hands"
    return 1
  fi
  if [ "$(printf '%s\n' "$holder" | awk '{ print $1, $2 }')" = "GATE waiting" ]; then
    if ! said=$(lock_take "$lock_path.side" "TESTS beside a waiting gate by $who (pid $$) since $since until $until: $what" 2>&1); then
      held="another run is beside the waiting gate: $(head -n 1 "$lock_path.side" 2>/dev/null)"
      return 1
    fi
    [ -z "$said" ] || echo "$said" >&2
    # the gate may have started running in the moment before
    if [ "$(lock_state "$lock_path")" != "GATE waiting" ]; then
      lock_drop "$lock_path.side"
      held="the gate started meanwhile: $(head -n 1 "$lock_path" 2>/dev/null)"
      return 1
    fi
    mine=$lock_path.side
    echo "test-lock: running beside a waiting gate: $holder" >&2
  else
    held="held: $holder"
    return 1
  fi
}

waited_for=
while ! take_lock; do
  if [ $(($(date +%s) - now)) -ge "$wait_s" ]; then
    if [ "$wait_s" -gt 0 ]; then
      echo "test-lock: not started: still held after $wait_max: $held" >&2
    else
      echo "$held" >&2
      echo "test-lock: not started: the lock is held (above); try again after it, or give --wait-max" >&2
    fi
    exit 2
  fi
  # said once for each holder
  if [ "$held" != "$waited_for" ]; then
    echo "test-lock: waiting for the lock (at most $wait_max): $held" >&2
    waited_for=$held
  fi
  # INT or TERM while waiting: nothing of this run's to remove
  sleep "$poll" &
  wait $! || exit 130
done
now=$(date +%s)
# Another run of the same name may have finished while this one waited.
gap_ok || { lock_drop "$mine"; exit 2; }

finish() {
  trap - INT TERM EXIT
  kill_children
  ended=$(date +%s)
  printf '%s\n%s\n' "$ended" "$((ended - now))" >"$last"
  lock_drop "$mine"
  [ -z "$1" ] || echo "test-lock: $1" >&2
  exit "$2"
}
trap 'finish "stopped (INT)" 130' INT
trap 'finish "stopped (TERM)" 143' TERM
trap 'finish "stopped (HUP)" 129' HUP
trap 'finish "" $?' EXIT

"$@" &
cmd=$!
end=$((now + limit_s))
while kill -0 "$cmd" 2>/dev/null; do
  if [ "$(date +%s)" -ge "$end" ]; then
    finish "stopped at its end time, $until ($limit)" 124
  fi
  state=$(lock_state "$lock_path")
  if [ "$state" = "GATE running" ] || { [ "$mine" = "$lock_path" ] && ! lock_mine "$lock_path"; }; then
    finish "stopped: the lock is no longer this run's: $(head -n 1 "$lock_path" 2>/dev/null)" 125
  fi
  sleep 1 &
  wait $!
done
wait "$cmd"
finish "" $?
