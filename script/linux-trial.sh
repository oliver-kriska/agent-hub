#!/bin/sh
# Inside one disposable container, invoked by release-linux-trial.sh only.
set -eu
target=$1
new=$2
old=$3
arch=$4

fail() { echo "linux-trial: FAIL $*" >&2; exit 1; }
[ "$PWD" = /home/tester ] && [ "$HOME" = "$PWD" ] && [ "$(id -u)" != 0 ] || fail 'expected the trial user'
case $arch:$(uname -m) in
  arm64:aarch64|x86_64:x86_64) ;;
  *) fail "expected $arch, got $(uname -m)" ;;
esac
grep -Eq '^Seccomp:[[:space:]]+2$' /proc/self/status || fail 'no seccomp filter'
for cmd in erl elixir mix cc gcc g++ clang make; do
  if command -v "$cmd" >/dev/null; then fail "unexpected system $cmd"; fi
done
trap 'if [ "$?" != 0 ] && [ -f start.log ]; then tail -n 30 start.log >&2; fi' EXIT

install=$HOME/.local/agent-hub
current=$install/current
hubd=$current/bin/hubd
hub=$current/bin/hub

# The container already has an empty environment apart from the trial settings
# and no agent above this shell. The client checks the real process list.
# shellcheck source=script/mailbox-trial.sh
. ./mailbox-trial.sh
mail_root=$current
mail_exec() { "$@"; }
plain() { "$hub" "$@"; }
ok() { echo "ok: $1: $2"; }
skip() { echo "$1: $2"; }
first() { printf '%s\n' "$1" | head -n 1 | cut -c 1-150; }

# Run the install block shipped from rel/linux/README.md. Both downloads are
# already here. A rehearsal's version comes from git describe, not a release tag.
install_from_guide() {
  umask 002
  mkdir -p .local/share
  chmod 775 .local .local/share
  tar -xOzf "$file" "$top/README.md" >guide
  awk -v version="$new" '
    /^```sh$/ {block=1; next}
    block && /^```$/ {exit !(downloads == 2 && versions == 1)}
    block && /^V=/ {print "V=" version; versions++; next}
    block && /^[[:space:]]*curl / {downloads++; next}
    block {print}
  ' guide >install.sh || fail 'expected the install block in the Linux guide'
  sh -eu install.sh
  [ "$(readlink "$current")" = "$top" ] || fail 'guide did not link the new version'
  for dir in .local .local/share "$install"; do
    [ "$(stat -c %a "$dir")" = 755 ] || fail "guide left $dir writable"
  done
}

unpack() {
  top=agent-hub-$1
  file=$top-linux-$arch.tar.gz
  tar -tzf "$file" >entries
  awk -v top="$top/" 'index($0, top) != 1 {exit 1}' entries || fail "entry outside $top in $file"
  if [ "$target" = runtime ]; then
    install_from_guide
  else
    mkdir -p "$install"
    tar -xzf "$file" -C "$install"
  fi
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
  if [ "$target" != runtime ]; then ln -sfn "agent-hub-$1" "$current"; fi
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
if [ "$target" != upgrade ]; then
  /sbin/ldconfig -p >libraries
  if grep -q libsctp libraries; then fail 'unexpected libsctp'; fi
fi
case $target in
  no-tinfo|no-cxx)
    case $target in no-tinfo) lib=libtinfo.so.6 ;; no-cxx) lib=libstdc++.so.6 ;; esac
    if "$root/bin/hub" --version >out 2>err; then fail "hub ran without $lib"; fi
    [ ! -s out ] && grep -qF "$lib" err || fail "hub did not name $lib on stderr"
    if "$root/bin/hubd" start >out 2>err; then fail "hubd ran without $lib"; fi
    [ ! -s out ] && grep -qF "$lib" err || fail "hubd did not name $lib on stderr"
    echo "ok: loader names $lib on stderr"
    exit 0
    ;;
  unit)
    ln -s "agent-hub-$new" "$current"
    unit=$HOME/.config/systemd/user/agent-hub.service
    cat >systemctl <<'EOF'
#!/bin/sh
case "$*" in
  '--user show --property=Version') echo Version=test ;;
  '--user is-enabled agent-hub.service') echo enabled ;;
  '--user is-active agent-hub.service') echo active ;;
  '--user daemon-reload'|'--user enable --now agent-hub.service'|'--user disable --now agent-hub.service')
    echo "$*" >>"$HOME/actions" ;;
  *) exit 2 ;;
esac
EOF
    chmod +x systemctl
    chmod 775 .local
    if "$hub" setup --systemd >out 2>err; then fail 'enabled service under writable parent'; fi
    grep -qF "chmod go-w $HOME/.local" err || fail "$(cat err)"
    [ ! -e actions ] && [ ! -e "$unit" ] || fail 'service changed before refusal'
    [ "$(stat -c %a .local)" = 775 ] || fail 'setup changed permissions'
    chmod 755 .local
    "$hub" setup --systemd --dry-run >plan
    [ ! -e actions ] && [ ! -e "$unit" ] && grep -qF 'ExecStart=%h/.local/agent-hub/current/bin/hubd start' plan || fail 'service preview'
    "$hub" setup --systemd >install.log
    grep -qF 'loginctl enable-linger' install.log || fail 'missing linger guidance'
    mkdir -m 700 .run
    XDG_RUNTIME_DIR=$HOME/.run systemd-analyze --user verify "$unit"
    start "$new"
    "$hub" doctor >report
    grep -q 'ok .*linux.systemd .*enabled, active' report || fail "$(cat report)"
    kill -TERM "$wrapper"
    wait "$wrapper"
    [ ! -d "/proc/$pid" ] || fail 'VM survived wrapper stop'
    "$hub" setup --remove-systemd --dry-run
    [ -f "$unit" ] && [ "$(wc -l <actions)" = 2 ] || fail 'removal preview changed service'
    cp "$unit" original
    echo '# local edits' >>"$unit"
    for flag in --systemd --remove-systemd; do
      if "$hub" setup "$flag"; then fail 'changed a custom unit'; fi
    done
    grep -qF 'local edits' "$unit" || fail 'lost local edits'
    mv original "$unit"
    "$hub" setup --remove-systemd
    [ ! -e "$unit" ] || fail 'service left behind'
    diff - actions <<'EOF'
--user daemon-reload
--user enable --now agent-hub.service
--user disable --now agent-hub.service
--user daemon-reload
EOF
    echo 'ok: offline systemd user unit verification, preview, setup and undo with stand-in'
    exit 0
    ;;
  no-perl)
    if command -v perl; then fail 'perl still installed'; fi
    start "$new"
    "$hub" doctor >report
    grep -q 'warn .*linux.perl' report && grep -q 'fix: install perl' report || fail 'missing Perl diagnosis'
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
    echo "$doctor" | grep -qF 'fix: install procps' || fail "$doctor"
    ask 'without ps'
    answer 'without ps'
    stop
    exit 0
    ;;
esac

if [ "$target" = runtime ]; then
  start "$new"
  ask 'guide install with umask 002'
  ordinary_mail "$call" 'question guide install with umask 002'
  answer 'guide install with umask 002'
  person_mail
  # Without a locale OTP on Linux takes an argument for Latin-1, unless the launcher has the
  # flag (+fnui, rel/vm.args.eex): the inbox then holds other characters than were sent. And
  # hubctl prints \x{2026} for the "…" without the other flag there (standard_io_encoding).
  locale=$LANG
  unset LANG LC_ALL LC_CTYPE
  ask 'no locale: č … 漢字'
  shown=$("${hubd%hubd}hubctl" hub.thread "$call")
  echo "$shown" | grep -qF 'question no locale: č … 漢字' || fail "hubctl hub.thread: $shown"
  LANG=$locale
  export LANG
  answer 'no locale: č … 漢字'
  # A folder whose name is not UTF-8: Erlang would hang in it, the launcher says so instead.
  odd=$(printf 'odd-\377')
  mkdir "$odd"
  if (cd "$odd" && "$hub" --as t-a inbox) >out 2>err; then fail 'client ran in a folder with no UTF-8 name'; fi
  grep -qF 'its name is not valid UTF-8' err || fail "$(cat err)"
  # An argument from a terminal set to another character set: words, not Erlang's dump.
  if "$hub" --as t-a ask t-b "$(printf 'caf\351')" >out 2>err; then fail 'client took an argument that is not UTF-8'; fi
  grep -qF 'an argument is not valid UTF-8; nothing was sent' err || fail "$(cat err)"
  stop
  umask 022

  chmod 775 .local/share
  "$hubd" start >start.log 2>&1 &
  wrapper=$!
  deadline=$(($(date +%s) + 60))
  until [ -S "$data/hub.sock" ] && grep -qF "chmod go-w $HOME/.local/share" start.log; do
    kill -0 "$wrapper" 2>/dev/null || fail 'hub refused to start'
    [ "$(date +%s)" -lt "$deadline" ] || fail 'missing startup warning'
    sleep 1
  done
  [ "$(grep -cF 'untrusted socket:' start.log)" = 1 ] || fail 'expected one warning'
  [ "$(stat -c %a .local/share)" = 775 ] || fail 'startup changed permissions'
  if "$hub" --as t-b inbox >out 2>err; then fail 'client accepted writable parent'; fi
  grep -qF "chmod go-w $HOME/.local/share" err || fail "$(cat err)"
  chmod 755 .local/share
  ready
  stop

  export XDG_DATA_HOME="$HOME/xdg"
  data=$XDG_DATA_HOME/agent-hub
  start "$new"
  ask restart
  stop
  start "$new"
  answer restart
  "$hub" doctor --json >report
  perl -MJSON::PP -0777 -ne 'die unless decode_json($_)->{ok}' report
  grep -qF linux.systemd report || fail 'missing service check'
  if grep -Ei 'homebrew|macOS|launchctl|launchd' report; then fail 'Mac diagnosis'; fi
  [ "$(echo '{}' | "$hub" antigravity-hook)" = '{}' ] || fail 'hook stdout'
  echo '{}' | "$hub" codex-hook >out
  [ ! -s out ] || fail 'codex-hook stdout'
  if "$hub" setup --systemd >out 2>err; then fail 'no user manager'; fi
  grep -q 'no systemd user manager.*hubd start' err || fail "$(cat err)"
  stop

  # The hub itself without a locale, as a service may start it, its data in a folder beyond
  # ASCII: start, status, stop and the client must all mean the same folder.
  unset LANG LC_ALL LC_CTYPE
  export HUB_HOME="$HOME/override-č"
  data=$HUB_HOME
  start "$new"
  ask 'hub without a locale: č … 漢字'
  LANG=$locale
  export LANG
  answer 'hub without a locale: č … 漢字'
  stop

  # The same ledger where a hub before 0.1.13 kept it: each byte of the "č" as a character of
  # its own. The new hub starts empty, says so, and the command it prints brings the call back.
  mv "$data" "$HOME/$(printf 'override-\303\204\302\215')"
  start "$new"
  if "$hub" --as t-a status "$call" >out 2>&1; then fail "the new ledger knows call $call"; fi
  "$hub" doctor --json >report
  grep -qF data.garbled report || fail "$(cat report)"
  stop
  back=$(sed -n 's/.*stop the hub, run `\(.*\)`, then start it again.*/\1/p' start.log)
  [ -n "$back" ] || fail 'no line about the garbled folder'
  sh -c "$back"
  start "$new"
  kept=$("$hub" --as t-a status "$call")
  echo "$kept" | grep -qF 'hub without a locale: č … 漢字' || fail "$kept"
  if grep -qF 'an older hub kept its calls' start.log; then fail 'still says so'; fi
  stop

  export HUB_HOME="$HOME/override"
  data=$HUB_HOME
  start "$new"
  # A direct client runs git to find its project. The setup command below
  # would go through hubctl, whose runtime.exs clears the override anyway.
  mkdir -p probe
  cat >probe/git <<'EOF'
#!/bin/sh
printf '%s\n' "${OPENSSL_MODULES-unset}" >"$HOME/git.openssl-modules"
exit 1
EOF
  chmod +x probe/git
  PATH=$HOME/probe:$PATH "$hub" --as t-probe agents --json >/dev/null
  [ "$(cat git.openssl-modules)" = unset ] || fail 'client child inherited OPENSSL_MODULES or probe did not run'
  echo 'ok: direct client cleared OPENSSL_MODULES for its child'
  stop

  # Only Claude Code setup runs a client. Record its arguments and check the
  # command printed for Amp (registration there is a separate user step).
  mkdir -p bin .claude .codex .config/amp .config/opencode .gemini/config
  cat >bin/claude <<'EOF'
#!/bin/sh
case $1 in
  --version) echo '2.1.400 (Claude Code)' ;;
  mcp) echo "$*" >>"$HOME/claude.log" ;;
  *) exit 2 ;;
esac
EOF
  chmod +x bin/claude
  PATH=$HOME/bin:$PATH "$hub" setup --hooks --codex --opencode --antigravity >setup.log || fail "$(cat setup.log)"
  grep -qF "mcp add --scope user hub -- $hub mcp --harness claude" claude.log || fail 'Claude MCP'
  grep -qF "amp mcp add hub -- $hub mcp --harness amp" setup.log || fail "$(cat setup.log)"
  for f in .claude/settings.json .codex/config.toml .codex/hooks.json .config/opencode/opencode.json \
           .gemini/config/mcp_config.json .gemini/config/hooks.json; do
    grep -qF "$hub" "$f" && ! grep -qF "$root/" "$f" || fail "unstable client in $f"
  done
  for link in .claude/skills/hub .config/amp/plugins/hub-inbox.ts .config/opencode/plugins/hub-inbox.ts \
              .config/opencode/skills/hub .gemini/config/skills/hub; do
    [ -e "$link" ] || fail "missing $link"
    case $(readlink "$link") in "$current"/*) ;; *) fail "unstable $link" ;; esac
  done
  echo 'ok: clean JSON and hooks, terminal fallback and stable setup for all five clients'
  exit 0
fi

# Repoint current while the old release runs and wait for its own handover.
export XDG_DATA_HOME="$HOME/xdg"
export HUB_HOME="$HOME/override"
data=$HUB_HOME
if [ "$target" = upgrade ]; then
  unpack "$old"
  start "$old"
  before_person "$old"
  ask before
  answer before
  answered=$call
  ask upgrade
  sha256sum "$data/hub/names/t-a" "$data/hub/names/t-b" >names.sha256
  echo "waiting for automatic handover: $old -> $new"
  ln -sfnT "agent-hub-$new" "$current"
  deadline=$(($(date +%s) + 180))
  while [ -d "/proc/$pid" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail 'timed out waiting for handover'
    sleep 2
  done
  ready
  after_person "$old"
  sha256sum -c names.sha256
  kept=$("$hub" --as t-a status "$answered")
  for text in 'question before' 'reply before'; do
    echo "$kept" | grep -qF "$text" || fail "lost $text: $kept"
  done
  answer upgrade
  echo 'ok: upgrade kept the names, answered call and open call'
fi
stop
