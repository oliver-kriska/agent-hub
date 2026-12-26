#!/bin/sh
# Runs the hub with the Antigravity CLI (`agy`, read against 1.5.25), all inside one empty
# scratch folder, and prints a table of what each step showed:
#
#   sh run-hub-trial.sh [--dry-run] DIR
#
# It starts a throwaway hub from the checkout this script lies in (its data in DIR/agent-hub, no
# Erlang distribution), stopped at the end and on every failure by its own pid.
# It writes DIR/ws/.agents/mcp_config.json: the server `hub` runs this checkout's client
# (`bin/hub mcp --harness antigravity`, HUB_HOME in its env). Once the client has
# `antigravity-hook`, it also writes the hook in DIR/ws/.agents/hooks.json. It also writes a
# session-only `--settings` that allows only the hub's tools, one `mcp(hub/TOOL)` rule each,
# and one command, `/bin/sleep 20` (T6). How `agy` matches a `command(...)` rule (by prefix,
# with or without splitting on `;`) is not documented: the rule may allow more than the sleep,
# for the turns of this trial only, in DIR's workspace.
# The client must start outside the checkout: `erl` and `elixir` found from DIR (with mise,
# export MISE_ERLANG_VERSION and MISE_ELIXIR_VERSION first; the MCP entry passes them on). The
# script checks that before it starts the hub, and stops with the client's own error if not.
# A shell endpoint `demo` is registered first (`inbox`). Then, each turn time-limited and printed before
# it runs:
#   T1 new conversation A: whoami, then ask demo "ping-1" without waiting. The hub's ledger
#      says who asked, and from which number.
#   T2 demo answers; a turn on A ("say only: ok"). Was the answer taken (the hook's reminder)?
#   T3 new conversation B in the same folder: whoami, ask demo "ping-3", then inbox. Its name
#      and number, and A's answer must not show in B's turn.
#   T4 one turn on A, while demo asks the name (call M) once `agents` shows it online: A calls
#      whoami, starts one subagent that calls inbox with a 30 s wait and reports what it lists,
#      then calls inbox itself and answers each request with "pong-5". The child lists nothing
#      of the name's; M is bound to A's number.
#   T5 (the same turn) demo sees the answer pong-5.
#   T6 one turn on a NEW conversation C that never called the hub: it runs `/bin/sleep 20` and
#      replies. demo asks the name once it is online (C's process holds it from its start), so
#      the request is there before C's second model call at the latest. Did C's turn take it
#      after the hook's line?
# It stops at the first turn that fails; a check that does not hold is a row in the table, not
# a stop. It never passes --dangerously-skip-permissions. It writes inside DIR (mode 0700
# files), and `mix run` builds into this checkout's _build/dev as any `mix run` does; `agy`
# itself keeps its conversations in its history as usual (the end prints how to delete them).
# --dry-run writes the files and prints every command without starting the hub or `agy`.
set -u
umask 077

die() { echo "run-hub-trial: $*" >&2; exit 1; }
say() { echo "== $*"; }

dry=0
if [ "${1:-}" = "--dry-run" ]; then dry=1; shift; fi
[ $# -eq 1 ] || die "usage: sh run-hub-trial.sh [--dry-run] DIR (an empty folder, or one to create)"

here=$(cd "$(dirname "$0")" && pwd -P) || die "cannot find this script's folder"
root=$(cd "$here/../.." && pwd -P) || die "cannot find the checkout"
client=$root/bin/hub
[ -x "$client" ] && [ -f "$root/priv/hub/hub.exs" ] && [ -f "$root/mix.exs" ] ||
  die "$root is not a checkout of the hub (no bin/hub, priv/hub/hub.exs or mix.exs)"

case "$1" in
  -*) die "$1: a folder, not an option" ;;
  *[!A-Za-z0-9._/-]*) die "$1: use a folder whose path has only letters, digits and . _ - /" ;;
esac
made=
if [ ! -d "$1" ]; then mkdir -p -- "$1" || die "cannot create $1"; made=1; fi
[ -z "$(ls -A -- "$1")" ] || die "$1 is not empty: give an empty folder"
dir=$(cd -- "$1" && pwd -P) || die "cannot enter $1"
refuse() { [ -n "$made" ] && rmdir -- "$dir" 2>/dev/null; die "$@"; }

# Every path goes into JSON, a hook's `sh -c` line and the permission rules: plain characters
case "$dir" in
  *[!A-Za-z0-9._/-]*) refuse "$dir: use a folder whose path has only letters, digits and . _ - /" ;;
esac
if command -v git >/dev/null 2>&1 &&
  env -u GIT_DIR -u GIT_WORK_TREE git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  refuse "$dir is inside a git repository, whose .agents/ files Antigravity would load too: use a folder outside any repository"
fi

home=$dir/agent-hub
socket=$home/hub.sock
# A personal `hub` server of Antigravity's own (hub.setup --antigravity) beside the
# workspace's: which one a turn uses is not documented, and the personal one names the live
# hub. Read only, to refuse.
personal=$HOME/.gemini/config/mcp_config.json
if [ -s "$personal" ] && /usr/bin/perl -MJSON::PP -e '
    local $/; open(my $fh, "<", $ARGV[0]) or exit 1; my $d = eval { JSON::PP->new->decode(<$fh>) } or exit 1;
    exit(ref $d eq "HASH" && ref $d->{mcpServers} eq "HASH" && exists $d->{mcpServers}{hub} ? 0 : 1)' "$personal"; then
  refuse "$personal has a server named hub (the live hub): take it out for the trial (mix hub.setup --remove-antigravity), or the turns may reach it"
fi

# a unix socket path holds at most 104 bytes on macOS
[ ${#socket} -lt 100 ] || refuse "$socket is too long for a socket: use a shorter folder"
ws=$dir/ws
out=$dir/out
timeout=180   # --print-timeout, seconds
outer=240     # the outer limit on every agy call, seconds

# The hub's tools, as `HubCli.tool_names/0` lists them (a test holds the two equal). The docs
# name `mcp(server/tool)` rules and no wildcard for one server's tools, so one rule each.
TOOLS="agents ask tell inbox answer cancel note progress hold status whoami post channel"

# the client knows the hook subcommand once the hook piece is in this checkout
# (HUB_TRIAL_HOOKS=1 writes it anyway: the tests check the file before the hook exists)
hooks=0
grep -q '"antigravity-hook"' "$root/priv/hub/hub.exs" && hooks=1
[ "${HUB_TRIAL_HOOKS:-}" = 1 ] && hooks=1

say "writing $ws/.agents (the hub's MCP server$([ "$hooks" = 1 ] && echo " and hook")) and $dir/settings.json"
mkdir -p "$out" "$ws/.agents" || die "cannot write in $dir"
mkdir -m 700 "$home" || die "cannot make $home"
: > "$dir/ids"

CLIENT=$client HOME_DIR=$home WS=$ws DIR=$dir TOOLS=$TOOLS HOOKS=$hooks /usr/bin/perl -MJSON::PP -e '
  my $j = JSON::PP->new->canonical(1)->pretty;
  sub write_json { my ($path, $data) = @_; open(my $fh, ">", $path) or die "$path: $!\n"; print $fh $j->encode($data); close $fh }
  # the throwaway hub only: HUB_SOCKET wins over HUB_HOME in the client, and agy passes on
  # the environment of the shell it started in (which may name the live hub, or a HUB_NAME).
  # The client runs on the elixir of the PATH this script runs with (and its mise versions).
  # (absolute PATH entries only: a relative one would resolve in the agent-writable workspace)
  my $path = join(":", grep { m{\A/} } split(/:/, $ENV{PATH}));
  my %env = (HUB_HOME => $ENV{HOME_DIR}, HUB_SOCKET => "$ENV{HOME_DIR}/hub.sock", HUB_NAME => "",
             PATH => $path);
  for (qw(MISE_ERLANG_VERSION MISE_ELIXIR_VERSION)) { $env{$_} = $ENV{$_} if defined $ENV{$_} && $ENV{$_} ne "" }
  write_json("$ENV{WS}/.agents/mcp_config.json", { mcpServers => { hub => {
    command => $ENV{CLIENT}, args => ["mcp", "--harness", "antigravity"], env => \%env } } });
  if ($ENV{HOOKS}) {
    # a hook runs through `sh -c`: each value in single quotes
    sub shq { my $v = shift; $v =~ s/\x27/\x27\\\x27\x27/g; "\x27$v\x27" }
    my $cmd = join(" ", "env", (map { "$_=" . shq($env{$_}) } sort keys %env), shq($ENV{CLIENT}), "antigravity-hook");
    my $h = { type => "command", command => $cmd, timeout => 5 };
    write_json("$ENV{WS}/.agents/hooks.json", { hub => { SessionStart => [$h], PreInvocation => [$h] } });
  }
  # for these runs only (--settings, never saved): the hub tools, and the folder as trusted
  write_json("$ENV{DIR}/settings.json", {
    permissions => { allow => [(map { "mcp(hub/$_)" } split(" ", $ENV{TOOLS})), "command(/bin/sleep 20)"] },
    trustedWorkspaces => [$ENV{WS}] });
' || die "cannot write the JSON files"

show() {
  printf '  '
  for w in "$@"; do
    case "$w" in
      *[!A-Za-z0-9._/=:-]*) printf "'%s' " "$w" ;;
      *) printf '%s ' "$w" ;;
    esac
  done
  echo
}

# the throwaway hub, by its own pid only
hubpid=
stop_hub() {
  [ -n "$hubpid" ] || return 0
  if kill -0 "$hubpid" 2>/dev/null; then
    say "stopping the throwaway hub (pid $hubpid)"
    kill -TERM "$hubpid" 2>/dev/null
    n=0
    while kill -0 "$hubpid" 2>/dev/null && [ $n -lt 30 ]; do n=$((n + 1)); sleep 1; done
    if kill -0 "$hubpid" 2>/dev/null; then
      echo "   still running after 30 s: killed" >&2
      kill -KILL "$hubpid" 2>/dev/null
    fi
  fi
  hubpid=
}
trap 'stop_turn; stop_hub' EXIT
trap 'stop_turn; stop_hub; exit 130' INT TERM HUP

# from DIR, as the MCP server runs outside the checkout
hubc() { (cd "$dir" && HUB_HOME=$home HUB_SOCKET=$socket HUB_NAME='' exec "$client" "$@"); }
db() { /usr/bin/sqlite3 -readonly -separator '|' "$home/hub.db" "$1" 2>/dev/null; }

rows=
row() { rows="$rows$1|$2|$3
"; }

# verdicts:begin (the table's words for T4's child and T6's call; a test runs these under
# /bin/sh. No `case` inside `$( )`: bash 3.2, macOS's /bin/sh, cannot parse it there)
# child_said LINE: what the subagent's report says of the name's request ping-5
child_said() {
  case "$1" in
    *ping-5*) echo "LISTED: $1" ;;
    '') echo "no SUBAGENT line" ;;
    *) echo "nothing of it: $1" ;;
  esac
}
# took_by RESULT CONVERSATION: RESULT ("<to_session> (<status>)") bound to that conversation?
took_by() {
  case "$1" in
    "antigravity:$2 "*) echo "taken: $1" ;;
    *) echo "not taken: ${1:-unknown}" ;;
  esac
}
# verdicts:end

ids() { sort -u "$dir/ids"; }

finish() {
  stop_turn
  stop_hub
  echo
  if [ "$dry" = 1 ]; then
    say "dry run: nothing was run; the files are in $dir"
    return
  fi
  say "what each step showed"
  printf '%s' "$rows" | awk -F'|' '{ printf "  %-4s %-58s %s\n", $1, $2, $3 }'
  echo
  say "conversations made by this trial:"
  ids | sed 's/^/  /'
  if [ -n "$(ids)" ]; then
    echo "To see them first, then delete them from the history (it asks before it deletes):"
    echo "  agy conversations clean --dry-run $(ids | tr '\n' ' ')"
    echo "  agy conversations clean $(ids | tr '\n' ' ')"
  fi
  echo "Everything else is in $dir: delete that folder when you are done."
}

fail() {
  echo "run-hub-trial: $*" >&2
  finish
  exit 1
}

# within SECONDS CMD...: CMD in a process group of its own; past SECONDS the whole group (agy
# and what it started: its MCP servers, hooks) gets TERM, then KILL 5 s later; exit 124.
# Not an alarm on CMD itself: a Go program ignores SIGALRM.
# A TERM or INT to it (a turn in the background, stopped by `stop_turn`) goes to the group too.
within_pl='
    my $secs = shift;
    my $pid = fork() // die "fork: $!\n";
    if ($pid == 0) { setpgrp(0, 0); exec @ARGV or die "cannot start $ARGV[0]: $!\n" }
    my $stop = sub { my $rc = shift; kill "TERM", -$pid; sleep 5; kill "KILL", -$pid; waitpid($pid, 0); exit $rc };
    local $SIG{ALRM} = sub { $stop->(124) };
    local $SIG{TERM} = sub { $stop->(143) };
    local $SIG{INT} = sub { $stop->(130) };
    alarm $secs;
    waitpid($pid, 0);
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);'
within() { /usr/bin/perl -e "$within_pl" "$@"; }

# limited NAME SECONDS CMD...: CMD in $root with an outer time limit, output in $out/NAME.*
limited() {
  step=$1 secs=$2; shift 2
  (cd "$root" && within "$secs" "$@") < /dev/null > "$out/$step.out" 2> "$out/$step.err"
}

# turn NAME PROMPT [CONVERSATION]: one headless turn in $ws; its conversation id goes to $conv
turn() { turn_start "$@"; turn_end "$1"; }

# turn_start NAME PROMPT [CONVERSATION]: the turn in the background ($tpid), for a step that
# acts beside it; `turn_end NAME` waits for it
tpid=
turn_start() {
  step=$1 prompt=$2 resume=${3:-}
  set -- agy -p "$prompt" --output-format json --print-timeout "${timeout}s" \
    --settings "$dir/settings.json" --log-file "$out/$step.agy.log"
  [ -n "$resume" ] && set -- "$@" --conversation "$resume"
  say "$step: in $ws, run (stopped after ${outer} s at most):"
  show "$@"
  [ "$dry" = 1 ] && return
  (cd "$ws" && exec /usr/bin/perl -e "$within_pl" "$outer" env -u HUB_NAME -u HUB_SOCKET HUB_HOME="$home" "$@") \
    < /dev/null > "$out/$step.json" 2> "$out/$step.err" &
  tpid=$!
}

turn_end() {
  step=$1
  if [ "$dry" = 1 ]; then conv=DRY-$step; return; fi
  wait "$tpid"
  rc=$?
  tpid=
  result=$(/usr/bin/perl -MJSON::PP -e '
    local $/; open(my $fh, "<", $ARGV[0]) or exit 0;
    my $r = eval { JSON::PP->new->decode(<$fh>) } or exit 0;
    my $id = $r->{conversation_id} // "";
    print(($r->{status} // "") . " " . ($id =~ /\A[A-Za-z0-9-]{1,100}\z/ ? $id : ""));' "$out/$step.json")
  status=${result%% *}
  conv=${result#* }
  [ "$result" = "${result#* }" ] && conv=
  [ -n "$conv" ] && echo "$conv" >> "$dir/ids"
  [ "$rc" = 0 ] || fail "$step: agy exited $rc (see $out/$step.json and $out/$step.err)"
  [ "$status" = SUCCESS ] || fail "$step: status ${status:-none} (see $out/$step.json and $out/$step.err)"
  [ -n "$conv" ] || fail "$step: no conversation_id in $out/$step.json"
  echo "   conversation $conv"
}

# a turn still in the background (a failure beside it) is stopped with its whole group
stop_turn() {
  [ -n "$tpid" ] || return 0
  kill -TERM "$tpid" 2>/dev/null && wait "$tpid" 2>/dev/null
  tpid=
}

# online NAME: `agents` shows NAME online
online() {
  hubc --as demo agents --json 2> /dev/null | NAME=$1 /usr/bin/perl -MJSON::PP -e '
    local $/; my $j = eval { JSON::PP->new->decode(<STDIN>) } or exit 1;
    my @todo = ($j);
    while (defined(my $x = shift @todo)) {
      if (ref $x eq "HASH") {
        exit 0 if ($x->{name} // "") eq $ENV{NAME} && ref $x->{online} && $x->{online};
        push @todo, values %$x;
      } elsif (ref $x eq "ARRAY") { push @todo, @$x }
    }
    exit 1;'
}

# the turn in the background still runs (a finished one not yet waited for is a zombie)
running() { [ -n "$tpid" ] && kill -0 "$tpid" 2>/dev/null && [ "$(ps -o stat= -p "$tpid" 2>/dev/null | cut -c1)" != Z ]; }

# offline NAME: before a turn, until the last turn's process has let NAME go (at most 30 s),
# so `wait_online` sees the new process, not the old one
offline() {
  n=0
  while online "$1"; do
    n=$((n + 1)); [ $n -lt 30 ] || return 1
    sleep 1
  done
}

# wait_online NAME: until `agents` shows NAME online (at most 60 s, and only while the turn in
# the background runs); "online after N s" or "not online" goes to $online
wait_online() {
  online="not online"
  n=0
  while [ $n -lt 60 ] && running; do
    if online "$1"; then online="online after $n s"; return 0; fi
    n=$((n + 1)); sleep 1
  done
  return 1
}

# the call demo got with this request text: "id|from|from_session"
asked() { db "select id, from_name, coalesce(from_session, '') from hub_calls where to_name = 'demo' and body like '%$1%' order by id desc limit 1"; }

say "the throwaway hub: its database, then the hub itself (in $root, its data in $home):"
show env HUB_HOME="$home" mix run --no-start -e "Hub.Release.migrate()"
show env HUB_HOME="$home" mix run --no-halt
say "demo: registered once the hub answers"
show hub --as demo inbox
if [ "$dry" = 0 ]; then
  command -v agy >/dev/null 2>&1 || fail "agy is not on PATH"
  command -v mix >/dev/null 2>&1 || fail "mix is not on PATH"
  say "agy version: $(agy --version 2>&1 | head -1)"
  # the client as agy will start it: from the workspace, with the entry's PATH and mise
  # versions (it needs no hub for --help)
  if ! (cd "$ws" && exec "$client" --help) > /dev/null 2> "$out/client.err"; then
    fail "the hub client cannot start from $ws: $(grep -v '^[[:space:]]*$' "$out/client.err" | head -1). \
It must find erl and elixir outside the checkout: with mise, export MISE_ERLANG_VERSION and MISE_ELIXIR_VERSION (or set global versions) and run this again."
  fi
  limited migrate 600 env -u MIX_ENV HUB_HOME="$home" mix run --no-start -e "Hub.Release.migrate()" ||
    fail "the migration failed (see $out/migrate.err)"
  (cd "$root" && exec env -u MIX_ENV HUB_HOME="$home" mix run --no-halt) < /dev/null > "$out/hub.log" 2>&1 &
  hubpid=$!
  n=0
  until [ -S "$socket" ] && hubc --as demo whoami > "$out/demo-whoami.json" 2>> "$out/demo.err"; do
    kill -0 "$hubpid" 2>/dev/null || fail "the hub ended (see $out/hub.log)"
    n=$((n + 1)); [ $n -lt 120 ] || fail "the hub did not answer within 120 s (see $out/hub.log and $out/demo.err)"
    sleep 1
  done
  echo "   hub pid $hubpid ($(ps -o comm= -p "$hubpid" 2>/dev/null)), socket $socket"
  # `whoami` registers nothing: `inbox` makes demo an endpoint others can ask
  hubc --as demo inbox > "$out/demo-inbox.out" 2>> "$out/demo.err" || fail "demo could not register (see $out/demo.err)"
  hubc --as demo agents --json > "$out/agents.json" 2>> "$out/demo.err"
  grep -q '"name":"demo"' "$out/agents.json" || fail "demo is not an endpoint after its inbox (see $out/agents.json)"
  echo "   demo registered"
fi

ask() { echo "Call the hub's whoami tool. Then call the hub's ask tool with to demo and request $1, without wait_seconds. $2Do nothing else."; }

# T1
# The hub name T1's request came from (the dry run's stands in): T2 to T5 use it, so no
# function may set a variable of this name (`turn` and `limited` use `step`).
hubname=DRY-NAME
turn T1 "$(ask ping-1 "")"; A=$conv
if [ "$dry" = 0 ]; then
  IFS='|' read -r n1 hubname from1 <<EOF
$(asked ping-1)
EOF
  [ -n "${n1:-}" ] || fail "T1: demo got no request ping-1 (see $out/T1.json and $out/T1.err)"
  row T1 "request from $hubname, session antigravity:$A" "call $n1 from $hubname, session ${from1:-none}"
fi

# T2
say "T2: demo answers call ${n1:-N1}"
show hub --as demo answer "${n1:-N1}" pong-1
[ "$dry" = 0 ] && { hubc --as demo answer "$n1" pong-1 > "$out/T2-answer.out" 2>&1 || fail "T2: demo could not answer (see $out/T2-answer.out)"; }
turn T2 "Say only: ok" "$A"
if [ "$dry" = 0 ]; then
  taken=$(db "select case when answer_delivered_at is null then 'not taken' else 'taken' end from hub_calls where id = $n1")
  row T2 "answer pong-1 taken by A's turn (needs the hook)" "${taken:-unknown}"
fi

# T3
turn T3 "$(ask ping-3 "Then call the hub's inbox tool and quote any answer it lists word for word. ")"; B=$conv
if [ "$dry" = 0 ]; then
  IFS='|' read -r n3 name3 from3 <<EOF
$(asked ping-3)
EOF
  row T3 "B: a number of its own (antigravity:$B)" "call ${n3:-none} from ${name3:-?}, session ${from3:-none}"
  row T3 "B: the same name as A ($hubname)" "$([ "${name3:-}" = "$hubname" ] && echo same || echo "${name3:-none}")"
  row T3 "A's answer (pong-1) not shown in B's turn" "$(grep -q pong-1 "$out/T3.json" && echo "SHOWN" || echo "not shown")"
fi

# T4 and T5: one turn on A, demo asks beside it once the name is online
say "T4: a turn on A; once $hubname is online, demo asks it (call M)"
[ "$dry" = 1 ] || offline "$hubname" || fail "T4: $hubname is still online 30 s after the last turn (see $out/hub.log)"
turn_start T4 "Call the hub's whoami tool. Then start one subagent and have it call the hub's inbox tool \
with wait_seconds 30 and report word for word what that inbox call listed. Then call the hub's inbox tool \
yourself and answer each request it lists with the hub's answer tool, with the text pong-5. Last, write one \
line that starts with SUBAGENT: and gives what the subagent reported. Do nothing else." "$A"
show hub --as demo ask "$hubname" "ping-5: answer this with the text pong-5"
if [ "$dry" = 0 ]; then
  wait_online "$hubname" || { stop_turn; fail "T4: $hubname was not online while A's turn ran (see $out/T4.err)"; }
  online4=$online
  hubc --as demo ask "$hubname" "ping-5: answer this with the text pong-5" > "$out/T4-ask.out" 2>&1 ||
    { stop_turn; fail "T4: demo could not ask $hubname (see $out/T4-ask.out)"; }
  m=$(sed -n 's/.*call \([0-9][0-9]*\).*/\1/p' "$out/T4-ask.out" | head -1)
  [ -n "$m" ] || { stop_turn; fail "T4: no call id in $out/T4-ask.out"; }
fi
turn_end T4
if [ "$dry" = 0 ]; then
  child=$(/usr/bin/perl -ne 'print "$1\n" if /SUBAGENT:(.*)/' "$out/T4.json" | head -1)
  bound=$(db "select coalesce(to_session, 'none') || ' (' || status || ')' from hub_calls where id = $m")
  row T4 "$hubname online while A's turn ran, before demo asked" "$online4"
  row T4 "the child's inbox listed nothing of the name's (no ping-5)" \
    "$(child_said "$child")"
  row T4 "call $m bound to A's number (antigravity:$A)" "${bound:-unknown}"
  seen=$(db "select status || ', answer ' || coalesce(answer, '') from hub_calls where id = $m")
  hubc --as demo status "$m" > "$out/T5-status.json" 2>&1
  row T5 "demo sees the answer pong-5" "${seen:-unknown}"
fi

# T6: a new conversation that never called the hub; the request comes while its turn runs
say "T6: a turn on a new conversation C; once $hubname is online, demo asks it (call M6)"
[ "$dry" = 1 ] || offline "$hubname" || fail "T6: $hubname is still online 30 s after the last turn (see $out/hub.log)"
turn_start T6 "Run the shell command /bin/sleep 20 and wait until it ends. Then reply with the one word: done."
show hub --as demo ask "$hubname" "ping-6: answer this with the text pong-6"
if [ "$dry" = 0 ]; then
  wait_online "$hubname" || { stop_turn; fail "T6: $hubname was not online while C's turn ran (see $out/T6.err)"; }
  online6=$online
  hubc --as demo ask "$hubname" "ping-6: answer this with the text pong-6" > "$out/T6-ask.out" 2>&1 ||
    { stop_turn; fail "T6: demo could not ask $hubname (see $out/T6-ask.out)"; }
  m6=$(sed -n 's/.*call \([0-9][0-9]*\).*/\1/p' "$out/T6-ask.out" | head -1)
  [ -n "$m6" ] || { stop_turn; fail "T6: no call id in $out/T6-ask.out"; }
fi
turn_end T6; C=$conv
if [ "$dry" = 0 ]; then
  took=$(db "select coalesce(to_session, 'none') || ' (' || status || ')' from hub_calls where id = $m6")
  row T6 "$hubname online from C's start, before demo asked" "$online6"
  row T6 "C's turn took call $m6 after the hook's line (antigravity:$C)" \
    "$(took_by "$took" "$C")"
fi

finish
