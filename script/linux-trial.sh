#!/bin/sh
# Inside one disposable container, invoked by release-linux-trial.sh only.
set -eu
target=$1
new=$2
old=$3

fail() { echo "linux-trial: FAIL $1" >&2; exit 1; }
[ "$PWD" = /home/tester ] && [ "$HOME" = "$PWD" ] && [ "$(id -u)" != 0 ] || fail 'expected the trial user'
[ "$(uname -m)" = aarch64 ] || fail 'not arm64'
grep -Eq '^Seccomp:[[:space:]]+2$' /proc/self/status || fail 'no seccomp filter'
for cmd in erl elixir mix cc gcc g++ clang make; do
  if command -v "$cmd" >/dev/null; then fail "unexpected system $cmd"; fi
done
trap 'if [ "$?" != 0 ] && [ -f start.log ]; then tail -n 30 start.log >&2; fi' EXIT

install=$HOME/.local/agent-hub
current=$install/current
hubd=$current/bin/hubd
hub=$current/bin/hub
mkdir -p "$install"

unpack() {
  top=agent-hub-$1
  file=$top-linux-arm64.tar.gz
  tar -tzf "$file" >entries
  awk -v top="$top/" 'index($0, top) != 1 {exit 1}' entries || fail "entry outside $top in $file"
  tar -xzf "$file" -C "$install"
  root=$install/$top
  [ -x "$root/bin/hubd" ] && [ -x "$root/bin/hub" ] || fail "missing launchers in $file"
  [ -s "$root/LICENSE" ] || fail "missing license in $file"
  case $(cat "$root/BUILD") in
    "agent-hub $1 (commit "*")") ;;
    *) fail "wrong BUILD in $file" ;;
  esac
}

no_listeners() {
  # The container has its own network namespace. 0A is TCP_LISTEN, also on loopback.
  awk '$4 == "0A" {print; exit 1}' /proc/net/tcp* || fail 'TCP listener in trial'
}

# Check the actual socket peer, not the hubd start shell that supervises it.
ready() {
  deadline=$(($(date +%s) + 60))
  until [ -S "$data/hub.sock" ] && status=$("$hubd" status); do
    kill -0 "$wrapper" 2>/dev/null || fail 'hubd start exited'
    [ "$(date +%s)" -lt "$deadline" ] || fail "timed out at $data/hub.sock"
    sleep 1
  done
  [ "$status" = "hubd: hub ready at $data/hub.sock" ] || fail "$status"
  [ -s "$data/hub.db" ] || fail "missing $data/hub.db"
  pid=$("$hubd" pid)
  case $pid in ''|*[!0-9]*) fail "invalid hubd pid: $pid" ;; esac
  root=$(readlink -f "$current")
  case $(readlink "/proc/$pid/exe") in
    "$root"/erts-*/bin/beam.smp) ;;
    *) fail "PID $pid is not the BEAM of $root" ;;
  esac
  build=$(cat "$root/BUILD")
  versions=$("$hub" --version)
  [ "$(printf '%s\n' "$versions" | grep -Fc "$build")" = 2 ] || fail "$versions"
  # Require the private SONAME and reject any system libcrypto.so.3 alongside it.
  set -- "$root"/lib/crypto-*/priv/lib/libhubcrypto.so.3
  [ "$#" = 1 ] && [ -f "$1" ] || fail 'expected one bundled libhubcrypto.so.3'
  awk -v lib="$1" '/\/lib(hub)?crypto\.so|\/ossl-modules\// {
    if ($6 != lib || NF != 6) {print; bad=1}
    else seen=1
  } END {exit (!seen || bad)}' "/proc/$pid/maps" || fail "PID $pid did not use only the bundled libhubcrypto.so.3"
  if tr '\000' '\n' <"/proc/$pid/cmdline" | grep -Eq '^-(s?name)$'; then fail 'distributed node'; fi
  no_listeners
  echo "ok: $build, $status, PID $pid, bundled libhubcrypto.so.3, no distribution"
}

start() {
  ln -sfn "agent-hub-$1" "$current"
  "$hubd" start >start.log 2>&1 &
  wrapper=$!
  ready
}

stop() {
  "$hubd" stop
  wait "$wrapper"
  [ ! -d "/proc/$pid" ] && [ ! -e "$data/hub.sock" ] || fail 'hub process or socket left behind'
  if "$hubd" status >/dev/null 2>&1 || "$hubd" pid >/dev/null 2>&1; then fail 'hub still running'; fi
  no_listeners
}

ask() {
  "$hub" --as t-b inbox >/dev/null
  sent=$("$hub" --as t-a ask t-b "question $1")
  call=$(printf '%s\n' "$sent" | sed -n 's/^call \([0-9][0-9]*\) sent.*/\1/p')
  [ -n "$call" ] || fail "ask: $sent"
}

answer() {
  inbox=$("$hub" --as t-b inbox)
  echo "$inbox" | grep -qF "question $1" || fail "t-b inbox: $inbox"
  "$hub" --as t-b answer "$call" "reply $1" >/dev/null
  inbox=$("$hub" --as t-a inbox)
  echo "$inbox" | grep -qF "reply $1" || fail "t-a inbox: $inbox"
  echo "ok: call $call ($1) delivered and answered"
}

no_listeners
unpack "$new"
data=$HOME/.local/share/agent-hub
case $target in
  no-perl)
    if command -v perl; then fail 'perl still installed'; fi
    start "$new"
    if out=$("$hubd" stop 2>&1); then fail 'stop succeeded without perl'; fi
    echo "$out" | grep -qi perl || fail "stop without perl: $out"
    "$hubd" status
    [ "$("$hubd" pid)" = "$pid" ] || fail 'stop without perl changed the hub PID'
    # Clean up through our own start wrapper, not a PID guessed by a client.
    kill -TERM "$wrapper"
    wait "$wrapper"
    echo 'ok: stop without perl explained the failure and left the hub running'
    exit 0
    ;;
  no-ps)
    if command -v ps; then fail 'ps still installed'; fi
    export XDG_DATA_HOME=relative
    start "$new"
    doctor=$("$hub" doctor) || fail "$doctor"
    echo "$doctor" | grep -qF 'process list could not be read (ps)' || fail "$doctor"
    ask 'without ps'
    answer 'without ps'
    stop
    exit 0
    ;;
esac

export XDG_DATA_HOME="$HOME/xdg"
data=$XDG_DATA_HOME/agent-hub
start "$new"
ask restart
stop
start "$new"
answer restart
stop

# HUB_HOME wins even with an absolute XDG_DATA_HOME. As for an archive install,
# repoint current while the old release runs and wait for its own handover.
export HUB_HOME="$HOME/override"
data=$HUB_HOME
if [ -n "$old" ]; then
  unpack "$old"
  start "$old"
  ask before
  answer before
  answered=$call
  ask upgrade
  sha256sum "$data/hub/names/t-a" "$data/hub/names/t-b" >names.sha256
  echo "waiting for automatic handover: $old -> $new"
  ln -sfn "agent-hub-$new" "$current"
  deadline=$(($(date +%s) + 180))
  while [ -d "/proc/$pid" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail 'timed out waiting for handover'
    sleep 2
  done
  ready
  sha256sum -c names.sha256
  kept=$("$hub" --as t-a status "$answered")
  for text in 'question before' 'reply before'; do
    echo "$kept" | grep -qF "$text" || fail "lost $text: $kept"
  done
  answer upgrade
  echo 'ok: upgrade kept the names, answered call and open call'
else
  start "$new"
fi
stop
