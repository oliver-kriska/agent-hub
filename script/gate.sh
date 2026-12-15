#!/bin/sh
# The gate before a merge to main: every check, once, on one commit of this checkout.
#
#   script/gate.sh [-n N] [--load MAX] [--wait-max TIME] [--load-hard MAX] [--hard-wait-max TIME]
#                  [--give-up] [--who NAME] COMMIT
#
# What it does, in order:
#   1. refuses (exit 2) when this checkout is not clean or not at COMMIT;
#   2. takes the lock (script/gate-lock.sh). Under another gate's lock it refuses (exit 2) and
#      says whose; under a focused run's ("TESTS running") it waits for it, within --wait-max,
#      writing nothing meanwhile, and takes the lock the moment it is free;
#   3. waits until the 1-minute and the 5-minute load are both under MAX (default 12) and no
#      focused run beside it is going. The lock says "GATE waiting" meanwhile. After
#      --wait-max (default 20m, counted from the start, the wait for the lock included) it
#      runs anyway and says so, or, with --give-up, exits 2. Not over --load-hard (default 60):
#      at a load that high a run measures only the machine, so it waits on until both loads
#      are under it, within --hard-wait-max (default 30m, also from the start), and then exits
#      2 without running;
#   4. says "GATE running" and checks:
#      - mix format --check-formatted;
#      - MIX_ENV=test mix compile --force --warnings-as-errors;
#      - the whole suite in N partitions (script/test-partitions.sh -n N, default 5), and
#        when anything failed, the failures once more (script/test-partitions.sh --failed).
#        The log of each partition that failed is kept as tmp/gate/first-failures-I.log
#        before the rerun writes over it (rerun-failures-I.log for a rerun's), and the
#        summary names those partitions and shows the first 20 lines of each failure;
#      - bun test test/amp test/opencode, and once more when it failed. The first run's log stays as
#        tmp/gate/bun.log (the rerun's is bun-rerun.log), and the summary names the tests that
#        failed in it;
#      - sh rel/make-formula.sh --check (a tree with no Formula/ folder: a line saying so);
#      - sh script/names-check.sh and sh script/secrets-scan.sh on the tracked tree, each with
#        a summary line, a hit failing the gate (a script not on the branch: a line saying so);
#      - the head and the worktree unchanged at the end;
#   5. lists the TCP listeners (program and port) and the install folder (~/.local/agent-hub:
#      names, sizes and times, never what is in the files) before and after, and prints what
#      changed;
#   6. prints one summary block to paste, and removes its lock.
#
# Exit: 0 green; 3 the full run or bun test had failures and all of them passed when rerun
# (it names them: a person decides); 1 red; 2 not started. Stopped (INT, TERM): it ends every process it
# started, removes its lock and exits 130 or 143.
#
# It does not: fetch, merge, push or tag; change anything outside this checkout's tmp/gate/
# and the lock; start or stop a hub; judge the listeners and the install folder (it says
# what changed). It takes the tools on PATH (mix, bun) as they are.
#
# Settings for tests: CHIEF_GATE_LOCK (the lock file), CHIEF_GATE_LOADAVG ("1m 5m", in place
# of the machine's), CHIEF_GATE_POLL (seconds between load checks, default 20),
# CHIEF_GATE_INSTALL (the install folder).
set -u
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=script/gate-lock.sh
. script/gate-lock.sh

usage() {
  echo "usage: script/gate.sh [-n N] [--load MAX] [--wait-max TIME] [--load-hard MAX] [--hard-wait-max TIME] [--give-up] [--who NAME] COMMIT" >&2
  exit 2
}

n=5
load_max=12
wait_max=20m
load_hard=60
hard_wait_max=30m
give_up=
who=${HUB_NAME:-$(id -un)}
commit=

while [ $# -gt 0 ]; do
  case $1 in
    -n) [ $# -ge 2 ] || usage; n=$2; shift 2 ;;
    --load) [ $# -ge 2 ] || usage; load_max=$2; shift 2 ;;
    --wait-max) [ $# -ge 2 ] || usage; wait_max=$2; shift 2 ;;
    --load-hard) [ $# -ge 2 ] || usage; load_hard=$2; shift 2 ;;
    --hard-wait-max) [ $# -ge 2 ] || usage; hard_wait_max=$2; shift 2 ;;
    --give-up) give_up=1; shift ;;
    --who) [ $# -ge 2 ] || usage; who=$2; shift 2 ;;
    -*) usage ;;
    *) [ -z "$commit" ] || usage; commit=$1; shift ;;
  esac
done

[ -n "$commit" ] || usage
case $n in '' | *[!0-9]* | 0) echo "gate: -n takes a whole number from 1 up" >&2; exit 2 ;; esac
case $load_max in '' | *[!0-9.]*) echo "gate: --load takes a number" >&2; exit 2 ;; esac
case $load_hard in '' | *[!0-9.]*) echo "gate: --load-hard takes a number" >&2; exit 2 ;; esac
wait_s=$(lock_seconds "$wait_max") || { echo "gate: --wait-max takes 20m, 90s or 1h" >&2; exit 2; }
hard_s=$(lock_seconds "$hard_wait_max") || { echo "gate: --hard-wait-max takes 30m, 90s or 1h" >&2; exit 2; }
poll=${CHIEF_GATE_POLL:-20}
case $poll in '' | *[!0-9]* | 0) echo "gate: CHIEF_GATE_POLL takes a whole number of seconds from 1 up" >&2; exit 2 ;; esac
install=${CHIEF_GATE_INSTALL:-$HOME/.local/agent-hub}

# 1. the checkout
sha=$(git rev-parse --verify --quiet "$commit^{commit}") || {
  echo "gate: not started: no commit $commit here" >&2
  exit 2
}
head=$(git rev-parse HEAD)
[ "$head" = "$sha" ] || { echo "gate: not started: this checkout is at $head, not $sha" >&2; exit 2; }
[ -z "$(git status --porcelain)" ] || { echo "gate: not started: this checkout is not clean" >&2; exit 2; }
short=$(git rev-parse --short "$sha")

# 2. the lock
line() {
  case $1 in
    waiting) echo "GATE waiting by $who (pid $$) since $since, commit $short, for a calm machine at most $wait_max (over load $load_hard at most $hard_wait_max, then not at all), then about 15 min running; a short focused run may go ahead beside it (script/test-lock.sh) until this says GATE running" ;;
    running) echo "GATE running by $who (pid $$) since $since, commit $short, about 15 min; no test runs while this file exists" ;;
  esac
}
t0=$(date +%s)
waited_for=
while :; do
  since=$(lock_clock)
  if said=$(lock_take "$lock_path" "$(line waiting)" 2>&1); then
    [ -z "$said" ] || echo "$said" >&2
    break
  fi
  # the holder's line, read once: what is decided below is decided from it
  holder=$(head -n 1 "$lock_path" 2>/dev/null)
  if [ -z "$holder" ]; then
    # gone, or being written, in the moment since: look again
    sleep 1 &
    wait $! || exit 130
    continue
  fi
  # another gate's lock: no waiting behind it
  if [ "$(printf '%s\n' "$holder" | awk '{ print $1, $2 }')" != "TESTS running" ]; then
    echo "held: $holder" >&2
    echo "gate: not started: the lock $lock_path is held (above)" >&2
    exit 2
  fi
  if [ $(($(date +%s) - t0)) -ge "$wait_s" ]; then
    echo "held: $holder" >&2
    echo "gate: not started: the focused run's lock is still held after $wait_max (above)" >&2
    exit 2
  fi
  # said once for each holder; nothing is written to the lock while it is the run's
  if [ "$holder" != "$waited_for" ]; then
    echo "gate: waiting for a focused run to end (at most $wait_max): $holder"
    waited_for=$holder
  fi
  sleep "$poll" &
  wait $! || exit 130
done

out=tmp/gate
mkdir -p "$out"
# fd 3: this script's own stderr, for a trap that runs while a step's output goes to its log
exec 3>&2
stopped() {
  trap - INT TERM EXIT
  kill_children
  lock_drop "$lock_path"
  echo "gate: stopped ($1); every process it started ended, its lock removed" >&3
  exit "$2"
}
trap 'stopped INT 130' INT
trap 'stopped TERM 143' TERM
trap 'stopped HUP 129' HUP
trap 'kill_children; lock_drop "$lock_path"' EXIT

# the lock stays young while this gate lives (lock_live counts 60 minutes); it ends with the
# gate, also one killed outright, and holds none of its output open
(while sleep 300; do
  kill -0 $$ 2>/dev/null || exit 0
  if lock_mine "$lock_path"; then touch "$lock_path"; fi
done) </dev/null >/dev/null 2>&1 3>&- &

# run CMD...: in the background, so a signal is acted on at once, not after the step; fd 3
# stays here (a process a step leaves behind must not hold the caller's output open)
run() {
  "$@" 3>&- &
  wait $!
}

load() {
  if [ -n "${CHIEF_GATE_LOADAVG:-}" ]; then
    echo "$CHIEF_GATE_LOADAVG"
  elif l=$(sysctl -n vm.loadavg 2>/dev/null); then
    echo "$l" | awk '{ print $2, $3 }'
  else
    awk '{ print $1, $2 }' /proc/loadavg
  fi
}

# under L [MAX]: both loads in L under MAX (default --load)
under() {
  echo "$1" | awk -v m="${2:-$load_max}" '{ exit !($1 < m && $2 < m) }'
}

# 3. a calm machine, and no focused run beside it (the wait for the lock counts)
wait_start=$t0
waited_note=
hard_said=
while :; do
  l=$(load)
  if under "$l" && ! lock_live "$lock_path.side"; then break; fi
  if [ $(($(date +%s) - t0)) -ge "$wait_s" ]; then
    if [ -n "$give_up" ]; then
      if lock_live "$lock_path.side"; then
        echo "gate: not started: a run beside it after $wait_max: $(head -n 1 "$lock_path.side")" >&2
      else
        echo "gate: not started: the load was $l after $wait_max (limit $load_max)" >&2
      fi
      exit 2
    fi
    if lock_live "$lock_path.side"; then
      echo "gate: waiting on past $wait_max for the run beside it: $(head -n 1 "$lock_path.side")"
      t0=$(date +%s)
      wait_s=60
      continue
    fi
    if ! under "$l" "$load_hard"; then
      # past the hard limit a run measures only the machine: no running anyway
      if [ $(($(date +%s) - wait_start)) -ge "$hard_s" ]; then
        echo "gate: not started: the load was $l after $hard_wait_max, over the hard limit $load_hard (and the limit $load_max)" >&2
        exit 2
      fi
      if [ -z "$hard_said" ]; then
        echo "gate: load $l is over the hard limit $load_hard after $wait_max: waiting on, at most $hard_wait_max from the start"
        hard_said=1
      fi
      sleep "$poll" &
      wait $!
      continue
    fi
    waited_note=" (ran anyway after $wait_max at load $l, limit $load_max, hard limit $load_hard)"
    echo "gate: running anyway after $wait_max: load $l, limit $load_max, hard limit $load_hard"
    break
  fi
  sleep "$poll" &
  wait $!
done
waited=$(($(date +%s) - wait_start))
start_load=$(load)
since=$(lock_clock)
lock_set "$lock_path" "$(line running)" || {
  echo "gate: not started: its lock is no longer its own: $(head -n 1 "$lock_path" 2>/dev/null)" >&2
  trap - EXIT
  kill_children
  exit 2
}
# a run beside it that started in the moment before: it sees "GATE running" and stops itself
while lock_live "$lock_path.side"; do
  sleep 1 &
  wait $!
done
started=$(date +%s)
echo "gate: running on $sha at load $start_load$waited_note"

listeners() {
  lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { p = $9; sub(/.*:/, "", p); print $1, p }' | sort -u
}
listing() {
  if [ -d "$install" ]; then ls -lAR "$install" 2>&1; else echo "(no $install)"; fi
}
# "PROGRAM PORT" lines as one line, the ports grouped by program:
# "beam.smp: 4050, 50884 / node: 3000"
by_program() {
  sort -k1,1 -k2,2n | awk '
    $1 != prog { out = out (out == "" ? "" : " / ") $1 ": " $2; prog = $1; next }
    { out = out ", " $2 }
    END { print out }'
}

listeners >"$out/listeners.before"
listing >"$out/install.before"

fail=0
flaky=0
bun_flaky=0
summary="$out/summary"
: >"$summary"
note() { printf '%-9s %s\n' "$1" "$2" >>"$summary"; }

# step NAME LOG CMD...: one check, its output in LOG, a line in the summary
step() {
  name=$1 log=$2
  shift 2
  echo "== $name: $*"
  s=$(date +%s)
  run "$@" >"$log" 2>&1
  rc=$?
  secs=$(($(date +%s) - s))
  if [ "$rc" = 0 ]; then
    note "$name" "ok ($secs s)"
  else
    note "$name" "exit $rc ($secs s); output in $log"
    tail -n 30 "$log"
  fi
  return "$rc"
}

# the summary block, and the exit: report CODE WORDS
report() {
  {
    echo "==== GATE SUMMARY"
    printf '%-9s %s\n' commit "$sha"
    printf '%-9s %s\n' started "$(date '+%Y-%m-%d') $(lock_clock $((started - $(date +%s)))) at load $start_load (limit $load_max, hard limit $load_hard), after $waited s waiting$waited_note"
    cat "$summary"
    printf '%-9s %s\n' ended "$(date '+%H:%M:%S'), $(($(date +%s) - started)) s in all"
    printf '%-9s %s\n' exit "$1 ($2)"
  }
  exit "$1"
}

# the format check and the compile first: either failing ends the gate before any test runs
for check in format compile; do
  if [ "$check" = format ]; then
    step format "$out/format.log" mix format --check-formatted
  else
    step compile "$out/compile.log" env MIX_ENV=test mix compile --force --warnings-as-errors
  fi || {
    note stopped "after the $check step failed: no test, bun, formula or tree check ran"
    report 1 "red: $check"
  }
done

# partitions LOG [PREFIX]: the partition lines and the failed tests of a run, in the summary
partitions() {
  grep -E '^partition |^failed|^  test/' "$1" | sed "s/^/  ${2:-}/" >>"$summary"
}

# keep WHICH: the log of each partition that failed, kept as $out/WHICH-failures-I.log before
# a rerun writes over it; a line naming those partitions, and the first 20 lines of each
# failure (at most 10 failures), in the summary
keep() {
  held='' kept=''
  i=1
  while [ "$i" -le "$n" ]; do
    p=tmp/test-partitions/$n-$i
    code=none
    [ ! -f "$p.status" ] || read -r code _ <"$p.status"
    if [ "$code" != 0 ] && [ -f "$p.log" ]; then
      cp "$p.log" "$out/$1-failures-$i.log"
      tests=$(grep -cE '^ +test/[^ ]+\.exs:[0-9]+$' "$p.log")
      held="${held:+$held, }partition $i of $n ($tests failed)"
      kept="$kept $out/$1-failures-$i.log"
    fi
    i=$((i + 1))
  done
  [ -n "$held" ] || return 0
  note failures "$1 run: $held; kept in$kept"
  # shellcheck disable=SC2086 # one word per kept log; their paths hold no spaces
  awk '
    /^  [0-9]+\) / { if (k >= 10) { more++; inside = 0; next } k++; inside = 1; c = 0 }
    /^Finished in / || /^Result: / { inside = 0 }
    inside && /[^ ]/ && c < 20 { print "  " $0; c++ }
    END { if (more) print "  (" more " more failures in the kept logs)" }' $kept >>"$summary"
}
echo "== suite: script/test-partitions.sh -n $n"
s=$(date +%s)
run sh script/test-partitions.sh -n "$n" >"$out/suite.log" 2>&1
rc=$?
note suite "exit $rc ($(($(date +%s) - s)) s), $n partitions; output in $out/suite.log"
partitions "$out/suite.log"
grep -E '^partition |^failed|^  test/|partitions:' "$out/suite.log"
if [ "$rc" = 0 ]; then
  note rerun "not needed"
elif [ ! -s "tmp/test-partitions/$n-failed.txt" ] ||
  grep -Eq '^partition [0-9]+ of [0-9]+: exit ([1-9][0-9]*|none) .*no summary line' "$out/suite.log"; then
  # a partition that crashed (killed, out of memory) names no failed test: a rerun of none
  # would pass, so this is red
  fail=1
  note rerun "not possible: a partition ended without naming its failures; see $out/suite.log"
  keep first
else
  keep first
  echo "== rerun: script/test-partitions.sh --failed"
  s=$(date +%s)
  run sh script/test-partitions.sh --failed >"$out/rerun.log" 2>&1
  rc2=$?
  grep -E '^partition |^failed|^  test/|partitions:' "$out/rerun.log"
  if [ "$rc2" = 0 ]; then
    flaky=1
    note rerun "ok ($(($(date +%s) - s)) s): every failure above passed again"
  else
    fail=1
    note rerun "exit $rc2 ($(($(date +%s) - s)) s); output in $out/rerun.log"
    partitions "$out/rerun.log" "rerun "
    keep rerun
  fi
fi

# bun_counts LOG LABEL: bun's pass and fail counts, one line in the summary
bun_counts() {
  counts=$(grep -E '^ *[0-9]+ (pass|fail)$' "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //' | tr '\n' ',' | sed 's/,$//; s/,/, /g')
  [ -z "$counts" ] || echo "  $2: $counts" >>"$summary"
}
# bun_failed LOG [PREFIX]: the tests bun names as failed (at most 10), in the summary
bun_failed() {
  grep -E '^\(fail\) ' "$1" 2>/dev/null | head -n 10 | sed "s/^/  ${2:-}/" >>"$summary"
}
# bun once more when it failed (a test's time limit under load, as the suite's rerun): the
# first run's log stays as bun.log
if step bun "$out/bun.log" bun test test/amp test/opencode; then
  bun_counts "$out/bun.log" bun
else
  bun_counts "$out/bun.log" bun
  bun_failed "$out/bun.log"
  echo "== bun rerun: bun test test/amp test/opencode"
  s=$(date +%s)
  run bun test test/amp test/opencode >"$out/bun-rerun.log" 2>&1
  rc2=$?
  if [ "$rc2" = 0 ]; then
    bun_flaky=1
    note "bun rerun" "ok ($(($(date +%s) - s)) s): every failure above passed again; the first run's output is in $out/bun.log"
  else
    fail=1
    note "bun rerun" "exit $rc2 ($(($(date +%s) - s)) s); output in $out/bun-rerun.log"
    bun_failed "$out/bun-rerun.log" "rerun "
    tail -n 30 "$out/bun-rerun.log"
  fi
  bun_counts "$out/bun-rerun.log" "bun rerun"
fi
# the formula against the one committed; a tree without the folder (a copy that left the
# private tap's formula behind) has nothing to compare
if [ -d Formula ]; then
  step formula "$out/formula.log" sh rel/make-formula.sh --check || fail=1
else
  note formula "not here: no Formula/ folder in this tree"
fi

# the whole tracked tree: personal strings (names-check) and secrets (secrets-scan), each a
# line of its own, a hit failing the gate. Their output names file:line and kind, never a value.
tree_step() { # NAME SCRIPT
  if [ ! -f "$2" ]; then
    note "$1" "not here: $2 is not on this branch"
    return
  fi
  if step "$1" "$out/$1.log" sh "$2"; then
    sed -n '$s/^/  /p' "$out/$1.log" >>"$summary"
  else
    head -n 40 "$out/$1.log" | sed 's/^/  /' >>"$summary"
    fail=1
  fi
}
tree_step names script/names-check.sh
tree_step secrets script/secrets-scan.sh

if [ "$(git rev-parse HEAD)" != "$sha" ]; then
  note head "moved to $(git rev-parse HEAD) during the run"
  fail=1
elif [ -n "$(git status --porcelain)" ]; then
  note head "unchanged, but the worktree is no longer clean: $(git status --porcelain | head -n 3 | tr '\n' ' ')"
  fail=1
else
  note head "unchanged, worktree clean"
fi

# 5. what the run left
listeners >"$out/listeners.after"
new=$(comm -13 "$out/listeners.before" "$out/listeners.after" | by_program)
gone=$(comm -23 "$out/listeners.before" "$out/listeners.after" | by_program)
# the whole machine's: another program's listener shows up here too
if [ -z "$new$gone" ]; then
  note listeners "no change (the machine's TCP listeners)"
else
  note listeners "the machine's TCP listeners: new: ${new:-none}; gone: ${gone:-none}"
fi
listing >"$out/install.after"
if cmp -s "$out/install.before" "$out/install.after"; then
  note install "$install unchanged"
else
  diff "$out/install.before" "$out/install.after" >"$out/install.diff"
  note install "$install changed: $out/install.diff"
fi

if [ "$fail" != 0 ]; then
  code=1 said="red"
elif [ "$flaky" != 0 ] || [ "$bun_flaky" != 0 ]; then
  if [ "$bun_flaky" = 0 ]; then
    what="the full run"
  elif [ "$flaky" = 0 ]; then
    what="bun test"
  else
    what="the full run and bun test"
  fi
  code=3 said="$what had failures and all of them passed when rerun: a person decides"
else
  code=0 said="green"
fi

report "$code" "$said"
