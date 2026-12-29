#!/bin/sh
# A load trial of the hub: many stand-in sessions, requests and lines at a steady rate, a
# restart in the middle, and at the end every message held against the hub's own ledger.
#
#   script/load-trial.sh [--sessions N] [--rate R] [--time S] [--seed N] [--wake-cap N]
#                        [--files N] [--no-restart] [--no-expire] [--eager] [--keep] [ARCHIVE]
#
#   script/load-trial.sh                           # 20 sessions, 2 a second, 3 minutes
#   script/test-lock.sh -- script/load-trial.sh    # as a worker runs it: it loads the machine
#
# The hub is this checkout's (mix run, MIX_ENV=dev), or the release in ARCHIVE. It runs in a new
# folder /tmp/load-trial.XXXXXX (0700) with a home and a data folder of its own, under env -i,
# and its socket is in there: the installed hub is never asked. No agent CLI is run and nothing
# goes over a network. The stand-ins (script/load-trial.exs) are one Elixir process that speaks
# the socket protocol as the clients do. Both start in process groups of their own, and only
# what this script started is stopped.
#
#   --sessions   how many stand-in sessions (20, at least 4). Three in ten share a name, two by two
#   --rate       requests and lines a second, all sessions together (2). Answers, notes and
#                cancels come on top
#   --time       how long, in seconds (180). The restart is at half of it. Then the trial waits
#                until nothing is open: about 80 s more, as a request takes a minute to expire
#   --seed       of the choice of who writes what to whom (1). The timing is the machine's own
#   --wake-cap   the hub's HUB_MAX_WAKES_PER_HOUR (0: off). The default of a real hub, 30 an
#                hour, would hold back most of a trial's messages for an hour
#   --files      how many files the hub may have open, a connection counts as one (the shell's
#                own limit). A hub keeps the limit it is started with; `launchctl limit maxfiles`
#                shows what macOS gives a login service
#   --no-restart, --no-expire   leave out the restart, or the requests that expire (a short run)
#   --eager      the sessions that only wait in the foreground wait again in the same millisecond
#                they confirmed the last result, as no agent does: harder on the hub
#   --keep       keep the folder. It is kept too when an invariant broke, for its ledger, the
#                hub's log and facts.json (what each stand-in sent and saw); all text is made up
#
# The summary has one line for each invariant (ok, or how many cases broke it and the first);
# under it the numbers, and up to five cases of each broken one, told in order of time.
#
# Exit: 0 every invariant held; 1 one did not, or the hub or the stand-ins failed; 2 not
# started; 129, 130 and 143 stopped by a signal.
set -u

usage() {
  echo "usage: script/load-trial.sh [--sessions N] [--rate R] [--time S] [--seed N] [--wake-cap N] [--files N] [--no-restart] [--no-expire] [--eager] [--keep] [ARCHIVE]" >&2
  exit 2
}
whole() { case $1 in '' | *[!0-9]*) usage ;; esac; }

sessions=20
rate=2
time=180
seed=1
wake_cap=0
files=
restart=1
expire=
eager=
keep=
archive=
while [ $# -gt 0 ]; do
  case $1 in
    --sessions) [ $# -ge 2 ] || usage; whole "$2"; sessions=$2; shift 2 ;;
    --rate) [ $# -ge 2 ] || usage; rate=$2; shift 2 ;;
    --time) [ $# -ge 2 ] || usage; whole "$2"; time=$2; shift 2 ;;
    --seed) [ $# -ge 2 ] || usage; whole "$2"; seed=$2; shift 2 ;;
    --wake-cap) [ $# -ge 2 ] || usage; whole "$2"; wake_cap=$2; shift 2 ;;
    --files) [ $# -ge 2 ] || usage; whole "$2"; files=$2; shift 2 ;;
    --no-restart) restart=; shift ;;
    --no-expire) expire=--no-expire; shift ;;
    --eager) eager=--eager; shift ;;
    --keep) keep=1; shift ;;
    -*) usage ;;
    *) [ -z "$archive" ] || usage; archive=$1; shift ;;
  esac
done
printf '%s\n' "$rate" | grep -Eq '^[0-9]+(\.[0-9]+)?$' || usage
case $rate in *.*) ;; *) rate=$rate.0 ;; esac
[ "$sessions" -ge 4 ] && [ "$time" -ge 4 ] && ! printf '%s\n' "$rate" | grep -Eq '^0+\.0+$' || usage

T=
not_started() {
  echo "load-trial: not started: $1" >&2
  trap - INT TERM HUP EXIT
  [ -z "$T" ] || rm -rf "$T"
  exit 2
}
[ -z "$archive" ] || [ -f "$archive" ] || not_started "no archive $archive"
for p in elixir sqlite3 lsof perl; do command -v "$p" >/dev/null 2>&1 || not_started "$p is not on PATH"; done
[ -z "$files" ] || (ulimit -S -n "$files") 2>/dev/null || not_started "the hub cannot be given $files open files here"
[ -n "$files" ] || files=$(ulimit -S -n)

root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P) || exit 2
# A version manager's elixir on PATH (mise, asdf) is a stand-in that finds the real one, and its
# Mix folder, through the caller's home, which the trial's programs do not have. So ask it here,
# once: the real folders of elixir and erl, and Mix's own. If it does not say, PATH stays as it is.
trial_path=$PATH
mix_home=${MIX_HOME:-$HOME/.mix}
hint="; if elixir comes from a version manager, put the folders of the real elixir and erl first in PATH and set MIX_HOME"
real=$(cd "$root" && elixir -e '
  IO.puts(Path.expand("../../bin", :code.lib_dir(:elixir)))
  IO.puts(Path.join(:code.root_dir(), "bin"))
  IO.puts(Mix.Utils.mix_home())' 2>/dev/null)
elixir_bin=$(printf '%s\n' "$real" | sed -n 1p)
erl_bin=$(printf '%s\n' "$real" | sed -n 2p)
if [ -x "$elixir_bin/elixir" ] && [ -x "$elixir_bin/mix" ] && [ -x "$erl_bin/erl" ]; then
  trial_path=$elixir_bin:$erl_bin:$PATH
  mix_home=$(printf '%s\n' "$real" | sed -n 3p)
  hint=
fi
base=${HUB_TRIAL_BASE:-/tmp}
made=$(mktemp -d "$base/load-trial.XXXXXX") || not_started "no folder in $base"
T=$(CDPATH='' cd "$made" && pwd -P)
chmod 700 "$T"
home=$T/home
data=$T/data
sock=$data/hub.sock
summary=$T/summary
rt=$T/rt
(umask 077 && mkdir "$home" "$data" "$T/tmp" && : >"$summary") || not_started "cannot make the folders in $T"

failed=0
hub_pid=
load_pid=
started_pids=
mem_start=
mem_half=
mem_end=
peak=0
used=
open_files=
ledger=
what="this checkout"
ok() { printf '%-11s ok   %s\n' "$1" "$2" >>"$summary"; }
fail() {
  printf '%-11s FAIL %s\n' "$1" "$2" >>"$summary"
  failed=1
}
last_of() { grep -v '^ *$' "$1" 2>/dev/null | tail -n 1 | cut -c 1-200; }

# a process that still runs (a zombie, ended and not yet reaped, does not)
alive() {
  s=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  case $s in Z* | '') return 1 ;; esac
}
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
listeners() {
  lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { p = $9; sub(/.*:/, "", p); print $1, p, $2 }' | sort -u
}
# whether a pid is one of the trial's: started by it, or with its folder in the environment
ours() {
  case " $started_pids " in *" $1 "*) return 0 ;; esac
  ps eww -p "$1" 2>/dev/null | grep -qF "$T/"
}
# a process and everything under it, kept to look for at the end
remember() {
  started_pids="$started_pids $(ps -axo pid=,ppid= | awk -v top="$1" '
    { up[$1] = $2 }
    END { for (p in up) { q = p; while (q != "" && q != top && q > 1) q = up[q]; if (q == top) printf "%s ", p } }')"
}

# the environment of the trial's programs: nothing of the caller's but the way to Elixir. They
# get a process group of their own, away from the terminal, and keep the pid (own)
in_trial() {
  env -i HOME="$home" PATH="$trial_path" TMPDIR="$T/tmp" LANG="${LANG:-C.UTF-8}" MIX_ENV=dev \
    MIX_HOME="$mix_home" HEX_HOME="${HEX_HOME:-$HOME/.hex}" HUB_HOME="$data" \
    HUB_STABLE_ROOT="$rt" HUB_MAX_WAKES_PER_HOUR="$wake_cap" RELEASE_DISTRIBUTION=none \
    ERL_CRASH_DUMP="$T/erl_crash.dump" "$@"
}
own='POSIX::setsid(); exec { $ARGV[0] } @ARGV or die "cannot run $ARGV[0]: $!\n"'
# whether something takes a connection on the trial's socket
answers() { [ -S "$sock" ] && perl -MIO::Socket::UNIX -e 'exit(IO::Socket::UNIX->new(Peer => $ARGV[0]) ? 0 : 1)' "$sock"; }

# start_hub: until it takes a connection, at most a minute; its pid is the one that holds the socket
start_hub() {
  if [ -n "$archive" ]; then
    (cd "$home" && ulimit -S -n "$files" && in_trial perl -MPOSIX -e "$own" "$rt/bin/hubd" start) </dev/null >>"$T/hub.out" 2>&1 &
  else
    (cd "$root" && ulimit -S -n "$files" && in_trial perl -MPOSIX -e "$own" mix run --no-compile --no-deps-check --no-halt) \
      </dev/null >>"$T/hub.out" 2>&1 &
  fi
  top=$!
  tries=0
  while [ "$tries" -lt 600 ]; do
    if answers; then
      hub_pid=$(lsof -t "$sock" 2>/dev/null | head -n 1)
      [ -n "$hub_pid" ] || return 1
      remember "$top"
      remember "$hub_pid"
      return 0
    fi
    alive "$top" || return 1
    sleep 0.1
    tries=$((tries + 1))
  done
  remember "$top"
  return 1
}

# TERM to the hub, as hubd stop and mix hub.stop send it; KILL after 30 s, which is a finding
stop_hub() {
  [ -n "$hub_pid" ] || return 0
  remember "$hub_pid"
  kill -TERM "$hub_pid" 2>/dev/null
  tries=0
  while alive "$hub_pid" && [ "$tries" -lt 300 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
  if alive "$hub_pid"; then
    fail stop "the hub (pid $hub_pid) still ran 30 s after TERM; killed"
    kill -KILL "$hub_pid" 2>/dev/null
  fi
  hub_pid=
}
memory() { ps -o rss= -p "$hub_pid" 2>/dev/null | awk '{ printf "%.0f MB", $1 / 1024 }'; }
# the most memory of the looks taken once a second, in KB
look() {
  kb=$(ps -o rss= -p "$hub_pid" 2>/dev/null | tr -d ' ')
  [ "${kb:-0}" -le "$peak" ] || peak=$kb
}
# the processor time the hub has used, in ms: ps says it as [days-][hours:]minutes:seconds
cpu_ms() {
  ps -o time= -p "$hub_pid" 2>/dev/null | awk '{
    d = 0; t = $1
    if (split(t, a, "-") == 2) { d = a[1]; t = a[2] }
    n = split(t, a, ":"); s = 0
    for (i = 1; i <= n; i++) s = s * 60 + a[i]
    printf "%d", (d * 86400 + s) * 1000 }'
}
# span WORD: what the hub used since cpu_from and at_from, and its open files now
span() {
  used="$used${used:+, }$(awk -v c="$(($(cpu_ms) - cpu_from))" -v t="$(($(now_ms) - at_from))" -v w="$1" \
    'BEGIN { printf "%.1f s in the %.0f s %s (%.0f%% of one core)", c / 1000, t / 1000, w, 100 * c / t }')"
  open_files="$open_files${open_files:+, }$(lsof -nP -p "$hub_pid" 2>/dev/null | awk -v w="$1" '
    $4 ~ /^[0-9]/ { n++; if ($5 == "unix") u++ }
    END { printf "%d (%d of them sockets) %s", n, u, w }')"
}
from_here() {
  cpu_from=$(cpu_ms)
  at_from=$(now_ms)
}

finish() {
  # a second Ctrl-C must not stop the cleanup half way
  trap '' INT TERM HUP
  trap - EXIT
  code=$1
  how=$2
  if [ -n "$load_pid" ]; then
    remember "$load_pid"
    kill -TERM "$load_pid" 2>/dev/null
    load_pid=
  fi
  stop_hub
  sleep 1
  left=
  # shellcheck disable=SC2086 # a list of pids
  for p in $(printf '%s\n' $started_pids | sort -un); do
    ! alive "$p" || left="$left $p"
  done
  if [ -n "$left" ]; then
    fail left "still running at the end, stopped:$left"
    # shellcheck disable=SC2086
    kill -KILL $left 2>/dev/null
  else
    ok left "no process of the trial left"
  fi
  listeners >"$T/listeners.after"
  epmd_after=$(pgrep -x epmd >/dev/null 2>&1 && echo running || echo none)
  comm -13 "$T/listeners.before" "$T/listeners.after" >"$T/listeners.new"
  new=$(tr '\n' ',' <"$T/listeners.new" | sed 's/,$//; s/,/, /g')
  mine=
  while read -r name port pid; do
    ! ours "$pid" || mine="$mine $name $port (pid $pid)"
  done <"$T/listeners.new"
  if [ "$epmd_before" != "$epmd_after" ]; then
    fail listeners "epmd was $epmd_before before and is $epmd_after after"
  elif [ -n "$mine" ]; then
    fail listeners "still open:$mine"
  else
    ok listeners "none of the trial's; opened by other programs meanwhile: ${new:-none}"
  fi
  [ "$failed" = 0 ] || [ "$code" != 0 ] || code=1
  # the evidence of a broken invariant is worth more than a clean /tmp
  [ "$code" != 1 ] || keep=1
  {
    echo "==== LOAD TRIAL SUMMARY"
    printf '%-11s %s\n' hub "$what"
    printf '%-11s %s\n' load "$sessions sessions, $rate requests and lines a second for $time s, seed $seed, wake cap $wake_cap$([ -n "$restart" ] || echo ", no restart")$([ -z "$eager" ] || echo ", eager")"
    printf '%-11s %s\n' folder "$T$(if [ -n "$keep" ]; then echo " (kept)"; else echo " (removed)"; fi)"
    cat "$summary"
    printf '%-11s %s\n' exit "$code$how"
    [ ! -f "$T/numbers" ] || { echo; cat "$T/numbers"; }
    [ -z "$mem_start" ] || echo "hub memory: $mem_start at the start${mem_half:+, $mem_half before the restart}${mem_end:+, $mem_end at the end}, $((peak / 1024)) MB the most seen"
    [ -z "$used" ] || echo "hub processor time: $used"
    [ -z "$open_files" ] || echo "hub open files: $open_files; it may have $files"
    [ -z "$ledger" ] || echo "ledger: $ledger on disk at the end"
    if [ -s "$T/cases" ]; then
      echo
      # up to five of each invariant; all are in the folder
      awk '/^-- / { n = $3 + 0; show = n <= 5 } show' "$T/cases"
    fi
    if [ -s "$T/repeats" ]; then
      echo
      echo "shown more than once to one session, a case of each kind (counted, not all of them broken):"
      cat "$T/repeats"
    fi
  }
  [ -n "$keep" ] || rm -rf "$T"
  exit "$code"
}

# -- the hub ----------------------------------------------------------------------------------
if [ -n "$archive" ]; then
  mkdir "$rt" && tar -xzf "$archive" --strip-components=1 -C "$rt" 2>"$T/tar.err" || not_started "$archive does not unpack"
  [ -x "$rt/bin/hubd" ] && [ -x "$rt/bin/hub" ] || not_started "$archive holds no bin/hub and bin/hubd"
  what="$archive, $(head -n 1 "$rt/BUILD" 2>/dev/null)"
  cli=$rt/bin/hub
else
  (cd "$root" && MIX_ENV=dev mix compile) >"$T/build.out" 2>&1 || not_started "mix compile failed: $(last_of "$T/build.out")"
  what="this checkout, $(git -C "$root" rev-parse --short HEAD 2>/dev/null)$(git -C "$root" diff --quiet HEAD -- lib priv config 2>/dev/null || echo " with changes")"
  (cd "$root" && in_trial mix run --no-compile --no-deps-check --no-start -e 'Hub.Release.migrate()') >"$T/migrate.out" 2>&1 ||
    not_started "the data folder was not made: $(last_of "$T/migrate.out")$hint"
  [ -f "$data/hub.db" ] || not_started "the checkout's hub does not follow HUB_HOME: no $data/hub.db"
  cli=$root/bin/hub
fi
listeners >"$T/listeners.before"
epmd_before=$(pgrep -x epmd >/dev/null 2>&1 && echo running || echo none)
trap 'finish 130 " (stopped by INT)"' INT
trap 'finish 143 " (stopped by TERM)"' TERM
trap 'finish 129 " (stopped by HUP)"' HUP
trap 'finish 1 " (ended early)"' EXIT

if ! start_hub; then
  fail start "the hub does not listen on $sock: $(last_of "$T/hub.out")"
  finish 1 ""
fi
mem_start=$(memory)

# -- the load ---------------------------------------------------------------------------------
# shellcheck disable=SC2086 # expire and eager are one word or none
(cd "$home" && in_trial perl -MPOSIX -e "$own" elixir "$root/script/load-trial.exs" --dir "$T" \
  --socket "$sock" --db "$data/hub.db" --hub "$cli" --sessions "$sessions" --rate "$rate" \
  --time "$time" --seed "$seed" $expire $eager) </dev/null >"$T/load.out" 2>&1 &
load_pid=$!
tries=0
while [ ! -f "$T/load" ] && alive "$load_pid" && [ "$tries" -lt 600 ]; do
  sleep 0.1
  tries=$((tries + 1))
done
remember "$load_pid"
if [ ! -f "$T/load" ]; then
  fail stand-ins "they did not attach: $(last_of "$T/load.out")"
  finish 1 ""
fi
from_here
word="of the load"

if [ -n "$restart" ]; then
  half=$((time / 2))
  while [ "$half" -gt 0 ] && alive "$load_pid"; do
    sleep 1
    look
    half=$((half - 1))
  done
  mem_half=$(memory)
  span "before the restart"
  down=$(now_ms)
  stop_hub
  if ! start_hub; then
    fail restart "the hub does not listen again: $(last_of "$T/hub.out")"
    finish 1 ""
  fi
  echo "$down $(now_ms)" >"$T/restart.new" && mv "$T/restart.new" "$T/restart"
  from_here
  word="after it"
fi
# until the last message; what follows is the wait for the requests that expire
while [ ! -f "$T/drain" ] && alive "$load_pid"; do
  sleep 1
  look
done
span "$word"

wait "$load_pid"
rc=$?
load_pid=
mem_end=$(memory)
ledger=$(cat "$data"/hub.db* 2>/dev/null | wc -c | awk '{ printf "%.1f MB", $1 / 1048576 }')
[ -f "$T/numbers" ] || fail stand-ins "ended early (exit $rc): $(last_of "$T/load.out")"
[ "$rc" = 0 ] || failed=1
crashes=$(cat "$T/hub.out" "$data"/logs/* 2>/dev/null | grep -c 'terminating\|raised an exception')
if [ "$crashes" = 0 ]; then ok hub.log "no process of the hub crashed"; else fail hub.log "$crashes crash lines in the hub's log"; fi
crashes=$(grep -c 'terminating\|raised an exception' "$T/load.out")
[ "$crashes" = 0 ] || fail stand-ins "$crashes crashed: the trial's own fault, see load.out"
finish "$failed" ""
