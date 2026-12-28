defmodule Hub.ReleaseTrialTest do
  # script/release-trial.sh against stand-in archives: release trees of small shell scripts.
  # bin/hub execs a stand-in erlexec that keeps calls in files under the data folder and a
  # name's secret in hub/names beside the socket (refusing a name whose secret is another);
  # bin/hubd start keeps a real SQLite schema_migrations from the archive's migration files,
  # copies the database before migrating, refuses a database with a migration it lacks, holds
  # a Unix socket with perl, and hands over to $HUB_STABLE_ROOT/bin/hubd when that root's
  # BUILD changes, as the release's start wrapper does; bin/hubctl hub.import_ledger copies
  # those files from another data folder. A chief archive (--import-from) is the same stand-in
  # reading the old install's CHIEF_HOME and CHIEF_STABLE_ROOT. What only a real release shows
  # is the trial's own job at a release.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  # a trial is several hundred short processes: on a machine with a load over 200 one took more
  # than ExUnit's 60 s
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  @hub ~S"""
  #!/bin/sh
  root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)
  exec "$root/erts-0/bin/erlexec" -extra "$@"
  """

  @erlexec ~S"""
  #!/bin/sh
  root=$(CDPATH='' cd "$(dirname "$0")/../.." && pwd -P)
  sock=@SOCK@
  st="$HUB_HOME/fake"
  mkdir -p "$st"
  shift
  as=
  [ "$1" = --as ] && { as=$2; shift 2; }
  nd=$HUB_HOME/hub/names
  if [ -n "$as" ]; then
    if [ -f "$st/person.$as" ] && ps -ww -p "$PPID" -o args= | grep -qF "$HUB_HOME/claude "; then
      [ "@MAIL_BREAK@" != yes ] || { echo "hub: connection lost" >&2; exit 1; }
      echo "hub: use a plain terminal outside an agent session" >&2
      exit 1
    fi
    [ -f "$nd/$as" ] || { mkdir -p "$nd"; chmod 700 "$nd"; (umask 077; echo "secret-$as-$$" >"$nd/$as"); }
    [ -f "$st/owner.$as" ] || cp "$nd/$as" "$st/owner.$as"
    cmp -s "$nd/$as" "$st/owner.$as" || { echo "hub: $as is owned by another session" >&2; exit 1; }
  fi
  case $1 in
    --version) cat "$root/BUILD"; echo "hub at $sock: $(cat "$st/running" 2>/dev/null)" ;;
    --help) echo "usage: hub COMMAND" ;;
    person)
      [ "$2" = add ] || exit 2
      key=$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')
      [ ! -f "$st/person.$key" ] || { echo "hub: $3 is already registered (ignoring case)" >&2; exit 1; }
      if [ "$4" = --dry-run ]; then
        [ "@MAIL_BREAK@" != yes ] || : >"$nd/$3"
        exit 0
      fi
      mkdir -p "$nd"
      (umask 077; echo "secret-$3-$$" >"$nd/$3")
      cp "$nd/$3" "$st/owner.$3"
      : >"$st/person.$key" ;;
    agents)
      [ -S "$sock" ] || { echo "hub: cannot reach the hub at $sock: no hub is running. The user should start the hub in a separate terminal: hubd start." >&2; exit 1; }
      if [ "${2:-}" = --json ]; then
        w=
        for f in "$st"/waiting.*; do [ -f "$f" ] && w="$w{\"listening\": \"waiting\", \"name\": \"${f##*/waiting.}\"}, "; done
        for f in "$st"/person.*; do [ -f "$f" ] && w="$w{\"name\": \"${f##*/person.}\", \"person\": true}, "; done
        for f in "$st"/mail.*; do [ -f "$f" ] && w="$w{\"name\": \"${f##*/mail.}\", \"waiting\": 1, \"waiting_since\": \"2026-12-23T12:34:56Z\"}, "; done
        echo "{\"endpoints\": [$w{}], \"left_out\": {\"count\": 0}}"
      else
        echo "t-a t-b"
      fi ;;
    doctor)
      echo "ok       hub.socket  there"
      # the setup lines, read from the files as the doctor reads them
      [ -L "$HOME/.claude/skills/hub" ] && echo "ok       claude.skill   this install's"
      grep -q 'wait-hook' "$HOME/.claude/settings.json" 2>/dev/null && echo "ok       claude.hooks   there"
      grep -qx '\[mcp_servers.hub\]' "$HOME/.codex/config.toml" 2>/dev/null && echo "ok       codex.mcp      there"
      grep -q 'codex-hook' "$HOME/.codex/hooks.json" 2>/dev/null && echo "ok       codex.hooks    there"
      n=$(grep -c 'mcp__hub__' "$HOME/.claude/settings.json" 2>/dev/null)
      echo "ok       claude.allow   allowed (${n:-0} rules)"
      n=$(grep -c '^\[mcp_servers.hub.tools' "$HOME/.codex/config.toml" 2>/dev/null)
      echo "ok       codex.allow    allowed (${n:-0} approvals)"
      echo
      echo "5 ok, 0 warn, 0 fail, 2 skipped"
      exit @DOCTOR_RC@ ;;
    ask)
      n=$(( $(cat "$st/n" 2>/dev/null || echo 0) + 1 ))
      echo "$n" >"$st/n"
      cat >"$st/req.$n"
      echo "$2" >"$st/to.$n"
      echo "$n" >"$st/mail.$2"
      sqlite3 "$st/../hub.db" "insert into hub_calls values ('pending')"
      echo "call $n sent to $2." ;;
    asked)
      read -r i <"$st/mail.$as" || exit 1
      printf '{"asked":[{"call_id":%s,"from":"t-a","request":"%s"}]}\n' "$i" "$(head -n 1 "$st/req.$i")" ;;
    inbox)
      [ ! -f "$st/mail.$as" ] || rm "$st/mail.$as"
      [ ! -f "$st/lines.$as" ] || { cat "$st/lines.$as"; rm -f "$st/lines.$as"; }
      for f in "$st"/to.*; do
        [ -f "$f" ] || continue
        i=${f##*.}
        if [ "$(cat "$f")" = "$as" ]; then
          [ -f "$st/ans.$i" ] || cat "$st/req.$i"
        elif [ -f "$st/ans.$i" ]; then
          printf '{"answer": "%s", "request": "%s", "request_bytes": 40, "request_cut": true}\n' "$(cat "$st/ans.$i")" "$(head -n 1 "$st/req.$i")"
        fi
      done
      echo ;;
    answer) [ -f "$st/req.$2" ] || { echo "hub: no call $2" >&2; exit 1; }; cat >"$st/ans.$2" ;;
    progress)
      [ "@MAIL_BREAK@" != yes ] || : >"$st/progress.$2"
      echo "$3" >>"$st/progress.$2" ;;
    status)
      [ -f "$st/req.$2" ] || { echo "hub: no call $2" >&2; exit 1; }
      if [ -f "$st/person.$as" ] || [ -f "$st/progress.$2" ]; then
        perl -MJSON::PP -e '
          my ($st, $id) = @ARGV;
          open(my $req, "<", "$st/req.$id") or die;
          my @history;
          if (open(my $p, "<", "$st/progress.$id")) {
            while (<$p>) { chomp; unshift @history, {text => $_} }
          }
          print encode_json({call_id => $id, status => "pending", request => join("", <$req>), progress_history => \@history});
        ' "$st" "$2"
      else
        cat "$st/req.$2" "$st/ans.$2" "$st/hold.$2" "$st/note.$2" 2>/dev/null
      fi ;;
    hold) echo "$3" >"$st/hold.$2" ;;
    note) echo "$3" >"$st/note.$2" ;;
    say)
      echo "$3" >>"$st/lines.$2"
      sqlite3 "$st/../hub.db" "insert into hub_calls values ('said')" ;;
    stats)
      [ "@STATS@" = yes ] || { echo "unknown stats" >&2; exit 2; }
      n=0
      for f in "$st"/req.*; do [ -f "$f" ] && n=$((n + 1)); done
      printf '{"requests": {"total": %d}, "lines": {"total": 0}}\n' "$n" ;;
    next|mcp|wait-hook)
      case $1 in
        mcp)
          # The process the start deliberately leaves behind has no name or stdin.
          if [ -z "$as" ]; then while sleep 1; do :; done; fi
          while IFS= read -r line; do
            case $line in
              *'"method":"initialize"'*) echo '{"jsonrpc":"2.0","id":1,"result":{}}' ;;
              *'"method":"tools/call"'*'"name":"inbox"'*'"wait_seconds":'*) break ;;
            esac
          done ;;
        wait-hook) grep -q '"hook_event_name":"Stop"' || exit 0 ;;
      esac
      : >"$st/waiting.$as"
      trap 'rm -f "$st/waiting.$as"' EXIT
      while :; do
        for f in "$st"/to.*; do
          [ -f "$f" ] || continue
          i=${f##*.}
          [ "$(cat "$f")" = "$as" ] && [ ! -f "$st/taken.$i" ] || continue
          : >"$st/taken.$i"
          # Delivery is only a test of preload if the original code path is gone.
          [ ! -e "$root" ] || exit 1
          text=$(cat "$st/req.$i")
          case $1 in
            next) printf '{"requests":[{"request":"%s","answer_with":"hub answer %s -"}]}\n' "$text" "$i" ;;
            mcp)
              printf '{"jsonrpc":"2.0","id":2,"result":{"isError":false,"content":[{"type":"text","text":"%s"}]}}\n' "$text"
              cat >/dev/null ;;
            wait-hook)
              printf '{"requests":[{"request":"%s","answer_with":"hub answer %s -"}]}\n' "$text" "$i" >&2
              exit @HOOK_RC@ ;;
          esac
          exit 0
        done
        sleep 0.2
      done ;;
    codex-hook) cat >/dev/null ;;
    antigravity-hook) cat >/dev/null; echo '{}' ;;
    *) echo "unknown $1" >&2; exit 2 ;;
  esac
  """

  @hubd ~S"""
  #!/bin/sh
  root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)
  build=$(cat "$root/BUILD")
  d=$HUB_HOME
  case $1 in
    start)
      @START_PRE@
      mkdir -p "$d/logs" "$d/fake"
      mine=$(for f in "$root"/lib/hub-*/priv/repo/migrations/*.exs; do basename "$f" | sed 's/_.*//'; done)
      if [ -f "$d/hub.db" ]; then
        have=$(sqlite3 "$d/hub.db" 'select version from schema_migrations')
        for v in $have; do
          case " $(echo $mine) " in
            *" $v "*) ;;
            *) echo "hubd: not starting: the database $d/hub.db has migration(s) $v that this build ($build) does not have: a newer version used it. Start that version again, or restore a copy from before the upgrade ($d/hub.db.*.bak)." >&2; exit 1 ;;
          esac
        done
        if [ "$(echo $have)" != "$(echo $mine)" ] && [ "@COPY@" = yes ]; then
          prev=$(sed -n 's/^agent-hub \([^ ]*\) (commit \([0-9a-f]\{7\}\).*/\1-\2/p' "$d/hub.db.build")
          cp "$d/hub.db" "$d/hub.db.$prev.bak"
          echo "10:00:01.000 [info] hubd: copied the database to $d/hub.db.$prev.bak before migrating"
        fi
      fi
      for v in $mine; do
        sqlite3 "$d/hub.db" "create table if not exists schema_migrations (version integer primary key); insert or ignore into schema_migrations values ($v);"
      done
      sqlite3 "$d/hub.db" "create table if not exists hub_calls (status text)"
      echo "$build" >"$d/hub.db.build"
      # the setup record's links, made again where they are missing or lead nowhere
      lr=${HUB_STABLE_ROOT:-$root}
      if @RELINK@ [ -f "$d/hub-setup.json" ] && [ -d "$HOME/.claude" ] && [ ! -e "$HOME/.claude/skills/hub" ]; then
        mkdir -p "$HOME/.claude/skills" && ln -sfn "$lr/skills/hub" "$HOME/.claude/skills/hub"
      fi
      if @RELINK@ [ -f "$d/hub-setup.json" ] && [ -d "$HOME/.config/amp" ] && [ ! -e "$HOME/.config/amp/plugins/hub-inbox.ts" ]; then
        mkdir -p "$HOME/.config/amp/plugins" && ln -sfn "$lr/amp/hub-inbox.ts" "$HOME/.config/amp/plugins/hub-inbox.ts"
      fi
      echo "2026-12-10 10:00:00.000 [info] hubd: hub ready" >"$d/logs/hub.log"
      chmod 600 "$d/logs/hub.log"
      @LEAVE@
      echo "$build" >"$d/fake/running"
      perl -MIO::Socket::UNIX -e '$s = IO::Socket::UNIX->new(Type => SOCK_STREAM(), Local => $ARGV[0], Listen => 1) or die "no socket: $!"; $SIG{TERM} = sub { unlink $ARGV[0]; exit 0 }; sleep 1 while 1' "$d/hub.sock" &
      p=$!
      trap 'kill $p 2>/dev/null; exit 0' TERM
      sleep 1
      while [ -S "$d/hub.sock" ]; do
        # the start wrapper: another build installed at the stable root, it starts that one
        if [ -n "${HUB_STABLE_ROOT:-}" ] && [ "$(cat "$HUB_STABLE_ROOT/BUILD" 2>/dev/null)" != "$build" ]; then
          kill $p
          wait $p
          echo "hubd: handing over to $(cat "$HUB_STABLE_ROOT/BUILD")"
          exec "$HUB_STABLE_ROOT/bin/hubd" start
        fi
        sleep 0.5
      done
      ;;
    stop) pkill -TERM -f "$d/hub.sock"; exit 0 ;;
    eval) echo "socket=@SOCK@" ;;
  esac
  """

  # hubctl hub.setup as far as the trial's setup stage sees it: the files are the person's
  # (kept at the first real run) plus what the choices made so far add (hooks, Codex's table
  # and hooks, the rules of an --allow-tools tier), written over in place (their modes stay);
  # the skill link, `claude mcp add` through PATH, and a record naming what is there.
  @hubctl ~S"""
  #!/bin/sh
  root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)
  hub=$root/bin/hub
  if [ "$1" = hub.import_ledger ]; then
    [ "$2" = --from ] && [ -d "$3" ] || { echo "usage: hubctl hub.import_ledger --from DIR" >&2; exit 2; }
    from=$3 d=$HUB_HOME
    [ ! -f "$d/hub.db" ] || { echo "** (hubctl) hub.import_ledger: refused, nothing was written:" >&2; exit 1; }
    echo "import the hub's ledger from $from into this install"
    [ "${4:-}" != --dry-run ] || { echo "dry run: nothing was written"; exit 0; }
    @IMPORT_PRE@
    mkdir -p "$d/fake" "$d/hub"
    cp "$from/chief.db" "$d/hub.db"
    cp -Rp "$from/hub/names" "$d/hub/names"
    for f in "$from"/fake/*; do
      case ${f##*/} in running | waiting.*) ;; *) cp "$f" "$d/fake/" ;; esac
    done
    mine=$(for f in "$root"/lib/hub-*/priv/repo/migrations/*.exs; do basename "$f" | sed 's/_.*//'; done)
    retired=0
    if [ "@NORMALIZE@" = yes ]; then
      for v in $(sqlite3 "$d/hub.db" 'select version from schema_migrations'); do
        case " $(echo $mine) " in
          *" $v "*) ;;
          *) sqlite3 "$d/hub.db" "delete from schema_migrations where version = $v"; retired=$((retired + 1)) ;;
        esac
      done
    fi
    for v in $mine; do
      sqlite3 "$d/hub.db" "insert or ignore into schema_migrations values ($v);"
    done
    cp "$root/BUILD" "$d/hub.db.build"
    [ ! -f "$from/hub-setup.json" ] || cp "$from/hub-setup.json" "$d/hub-setup.json"
    @IMPORT_LINKS@
    @IMPORT_CODEX@
    echo "imported: $d/hub.db ($(cat "$d/fake/n") calls), 3 name secret(s), 0 held item(s), 0 listen-off file(s), the build record"
    echo "normalized: chief proper's tables dropped: none; retired migration versions removed: $retired; Oban jobs of chief's queues removed: 0; migrations of this build run: 1"
    exit 0
  fi
  [ "$1" = hub.setup ] || exit 2
  shift
  # the client to name: `hub` on PATH when it is this release's (Homebrew's bin/hub)
  for p in $(printf '%s' "$PATH" | tr ':' ' '); do
    case $p in "$root"/*) continue ;; esac
    if [ -f "$p/hub" ] && [ "$p/hub" -ef "$root/bin/hub" ]; then hub=$p/hub; break; fi
  done
  @OLD_SETUP@
  cs=$HOME/.claude/settings.json ct=$HOME/.codex/config.toml ch=$HOME/.codex/hooks.json
  rec=$HUB_HOME/hub-setup.json st=$HUB_HOME/fake-setup.$(ls -di "$HOME" | awk '{print $1}')
  dry= hooks= codex= agy= allow= rm= tools=
  for a in "$@"; do
    case $a in
      --dry-run) dry=1 ;;
      --hooks) hooks=1 ;;
      --codex) codex=1 ;;
      --antigravity) agy=1 ;;
      --allow-tools) allow=reply ;;
      --allow-tools=*) allow=${a#*=} ;;
      --no-allow-tools) allow=none ;;
      --remove-hooks) rm=hooks ;;
      --remove-codex) rm=codex ;;
      --remove) rm=skill ;;
      *) echo "usage: hubctl hub.setup" >&2; exit 1 ;;
    esac
  done
  @ALLOW_BREAK@
  if [ -n "$agy" ] && [ -n "$allow" ]; then
    echo "hubctl hub.setup: --allow-tools means one thing for --hooks and another for --antigravity. Run them one at a time:" >&2
    echo "    hubctl hub.setup --hooks --allow-tools" >&2
    echo "    hubctl hub.setup --antigravity --allow-tools" >&2
    exit 1
  fi
  case $allow in
    read) tools="agents channel inbox status whoami" ;;
    reply) tools="agents answer channel hold inbox progress status whoami" ;;
    all) tools="agents answer ask cancel channel hold inbox note post progress status tell whoami" ;;
  esac
  # a hub table that is not this command's own: refused, nothing written
  if [ -n "$codex" ] && [ ! -f "$st/codex" ] && grep -qx '\[mcp_servers\.hub\]' "$ct" 2>/dev/null; then
    echo "** (hubctl) changed nothing: $ct: it defines mcp_servers.hub already, not as this command would" >&2
    exit 1
  fi
  if [ -n "$dry" ]; then
    for t in $tools; do echo "would add mcp__hub__$t"; done
    echo "dry run: nothing changed."
    exit 0
  fi
  mkdir -p "$st"
  [ -f "$st/settings" ] || cp "$cs" "$st/settings"
  [ -f "$st/config" ] || cp "$ct" "$st/config"
  [ -z "$hooks" ] || : >"$st/hooks"
  [ -z "$codex" ] || : >"$st/codex"
  [ -z "$allow" ] || echo "$tools" >"$st/allow"
  case $rm in
    hooks) rm -f "$st/hooks"; @SETUP_BREAK@ ;;
    codex) rm -f "$st/codex" ;;
    skill) rm -f "$HOME/.claude/skills/hub" ;;
    *)
      mkdir -p "$HOME/.claude/skills"
      ln -sfn "$root/skills/hub" "$HOME/.claude/skills/hub"
      [ -z "$agy" ] || { mkdir -p "$HOME/.gemini/config/skills" && ln -sfn "$root/skills/hub" "$HOME/.gemini/config/skills/hub"; }
      [ -z "$hooks" ] || claude mcp add --scope user hub -- "$hub" mcp --harness claude ;;
  esac
  on=$(cat "$st/allow" 2>/dev/null)
  {
    cat "$st/settings"
    if [ -f "$st/hooks" ]; then
      printf '"%s wait-hook"\n"--rearm"\n' "$hub"
      for t in $on; do grep -qF "\"mcp__hub__$t\"" "$st/settings" || echo "\"mcp__hub__$t\""; done
    fi
  } >"$st/s.new"
  cat "$st/s.new" >"$cs"
  @OWN_BREAK@
  {
    cat "$st/config"
    if [ -f "$st/codex" ]; then
      printf '\n[mcp_servers.hub]\ncommand = "%s"\nenv_vars = ["HUB_NAME", "HUB_SOCKET", "HUB_HOME", "REX_BLOCK", "CODEX_HOME"]\n' "$hub"
      for t in $on; do printf '\n[mcp_servers.hub.tools.%s]\napproval_mode = "approve"\n' "$t"; done
    fi
  } >"$st/c.new"
  cat "$st/c.new" >"$ct"
  if [ -f "$st/codex" ]; then echo "\"$hub codex-hook\"" >"$ch"; else rm -f "$ch"; fi
  {
    printf '{"claude_settings": "%s"' "$cs"
    [ ! -f "$st/hooks" ] || printf ', "rearm_added": "%s"' "$cs"
    [ -z "$on" ] || [ ! -f "$st/hooks" ] || printf ', "claude_allow": "x"'
    [ -z "$on" ] || [ ! -f "$st/codex" ] || printf ', "codex_allow": "x"'
    echo '}'
  } >"$rec"
  echo done
  """

  # the setup of a released chief build (pre.39), for the trial's old.setup: the entries it
  # writes, in the shapes a real pre.39 run wrote them (the hooks and allow rules of Claude Code,
  # Codex's table with CHIEF_HOME in env_vars and its approvals, Codex's hooks, Antigravity's
  # server, hook and skill link, the skill and Amp plugin links into its stable root), naming
  # `hub` on PATH when it is its own client. Claude Code's settings are written again as one
  # line of JSON (a real one edits them as text): the person's entries keep their bytes.
  @old_setup ~S"""
  lroot=${HUB_STABLE_ROOT:-$root}
  hooks= codex= agy= allow=
  for a in "$@"; do
    case $a in --hooks) hooks=1 ;; --codex) codex=1 ;; --antigravity) agy=1 ;; --allow-tools) allow=1 ;; esac
  done
  tools="whoami agents status inbox channel answer progress hold"
  json() { /usr/bin/python3 -I -c "$1" "$@"; }
  if [ -n "$hooks" ]; then
    mkdir -p "$HOME/.claude/skills"
    ln -sfn "$lroot/skills/hub" "$HOME/.claude/skills/hub"
    if [ -d "$HOME/.config/amp" ]; then
      mkdir -p "$HOME/.config/amp/plugins"
      ln -sfn "$lroot/amp/hub-inbox.ts" "$HOME/.config/amp/plugins/hub-inbox.ts"
    fi
    json '
  import json, sys
  p, hub, allow = sys.argv[2], sys.argv[3], sys.argv[4]
  d = json.load(open(p))
  w = {"hooks": [{"type": "command", "command": hub + " wait-hook", "asyncRewake": True, "timeout": 2147483}]}
  r = {"hooks": [{"type": "command", "command": hub, "args": ["wait-hook", "--rearm"], "asyncRewake": True, "timeout": 2147483}]}
  h = d.setdefault("hooks", {})
  for e, x in (("SessionStart", w), ("Stop", w), ("PostToolUse", r), ("PostToolUseFailure", r)):
      h.setdefault(e, []).append(x)
  if allow:
      d.setdefault("permissions", {}).setdefault("allow", []).extend("mcp__hub__" + t for t in allow.split())
  json.dump(d, open(p, "w"))
  ' "$HOME/.claude/settings.json" "$hub" "${allow:+$tools}"
    claude mcp add --scope user hub -- "$hub" mcp --harness claude
  fi
  if [ -n "$codex" ]; then
    printf '\n[mcp_servers.hub]\ncommand = "%s"\nargs = ["mcp", "--harness", "codex"]\nenv_vars = ["HUB_NAME", "HUB_SOCKET", "HUB_HOME", "REX_BLOCK", "CODEX_HOME"]\ntool_timeout_sec = 630\n' "$hub" >>"$HOME/.codex/config.toml"
    if [ -n "$allow" ]; then
      for t in $tools; do printf '\n[mcp_servers.hub.tools.%s]\napproval_mode = "approve"\n' "$t" >>"$HOME/.codex/config.toml"; done
    fi
    printf '{"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "%s codex-hook", "timeout": 5, "async": true}]}], "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "%s codex-hook", "timeout": 5, "async": true}]}]}}\n' "$hub" "$hub" >"$HOME/.codex/hooks.json"
  fi
  if [ -n "$agy" ] && [ -d "$HOME/.gemini/config" ]; then
    json '
  import json, sys
  p, hub = sys.argv[2], sys.argv[3]
  d = json.load(open(p))
  d.setdefault("mcpServers", {})["hub"] = {"command": hub, "args": ["mcp", "--harness", "antigravity"]}
  json.dump(d, open(p, "w"))
  ' "$HOME/.gemini/config/mcp_config.json" "$hub"
    printf '{"hub": {"PreInvocation": [{"type": "command", "command": "%s antigravity-hook", "timeout": 5}], "Stop": [{"type": "command", "command": "%s antigravity-hook", "timeout": 5}]}}\n' "$hub" "$hub" >"$HOME/.gemini/config/hooks.json"
    mkdir -p "$HOME/.gemini/config/skills"
    ln -sfn "$lroot/skills/hub" "$HOME/.gemini/config/skills/hub"
  fi
  echo '{"mode": "link"}' >"$HUB_HOME/hub-setup.json"
  echo done
  exit 0
  """

  # the import's step on the harness: the links into the old install (known by the shape of
  # its opt path) and, since D3, Codex's table that lists CHIEF_HOME, removed after the copy
  @import_links ~S"""
  for l in "$HOME/.claude/skills/hub" "$HOME/.config/amp/plugins/hub-inbox.ts" "$HOME/.gemini/config/skills/hub"; do
      case $(readlink "$l") in */opt/chief/libexec/*) rm -f "$l"; echo "removed $l" ;; esac
    done
  """
  @import_codex ~S"""
  if grep -q '^env_vars = .*"CHIEF_HOME"' "$HOME/.codex/config.toml" 2>/dev/null; then
      awk '/^\[mcp_servers\.hub(\.tools\.[a-z_]+)?\]$/ { skip = 1; next } /^\[/ { skip = 0 } !skip' \
        "$HOME/.codex/config.toml" >"$d/c.new" && cat "$d/c.new" >"$HOME/.codex/config.toml" && rm -f "$d/c.new"
      echo "removed [mcp_servers.hub] from $HOME/.codex/config.toml"
    fi
  """

  setup %{tmp_dir: tmp} do
    # a short folder for the trials: a Unix socket's path has at most 103 bytes
    base = Path.join("/tmp", "rtt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base, tmp: tmp}
  end

  # an archive as rel/package.sh makes one: one top folder, agent-hub-VERSION
  defp archive(ctx, opts \\ []) do
    version = Keyword.get(opts, :version, "0.0.1-test")
    commit = Keyword.get(opts, :commit, "abc1234def")
    src = Path.join(ctx.tmp, "src-#{version}")
    top = Path.join(src, "agent-hub-#{version}")
    File.rm_rf!(src)

    erlexec =
      @erlexec
      |> String.replace("@SOCK@", Keyword.get(opts, :sock, ~S("$HUB_HOME/hub.sock")))
      |> String.replace("@DOCTOR_RC@", Integer.to_string(Keyword.get(opts, :doctor_rc, 0)))
      |> String.replace("@HOOK_RC@", Integer.to_string(Keyword.get(opts, :hook_rc, 2)))
      |> String.replace("@MAIL_BREAK@", if(opts[:mail_break], do: "yes", else: "no"))
      |> String.replace("@STATS@", if(Keyword.get(opts, :stats, true), do: "yes", else: "no"))

    # a remove that leaves one byte behind in settings.json; an import that fails
    hubctl =
      @hubctl
      |> String.replace(
        "@SETUP_BREAK@",
        if(opts[:setup_break], do: ~S(echo >>"$st/settings"), else: ":")
      )
      |> String.replace("@IMPORT_PRE@", Keyword.get(opts, :import_pre, ":"))
      |> String.replace(
        "@NORMALIZE@",
        if(Keyword.get(opts, :normalize, true), do: "yes", else: "no")
      )
      # the old build's own setup (a chief archive only); the import's step on the harness
      # (import_keeps_codex: the import as it was before D3, leaving the old install's Codex
      # table); a setup that grants the read tier for --allow-tools; one that drops the
      # person's deny rule
      |> String.replace("@OLD_SETUP@", if(opts[:old_install], do: @old_setup, else: ":"))
      |> String.replace("@IMPORT_LINKS@", @import_links)
      |> String.replace(
        "@IMPORT_CODEX@",
        if(opts[:import_keeps_codex], do: ":", else: @import_codex)
      )
      |> String.replace(
        "@ALLOW_BREAK@",
        if(opts[:allow_break], do: ~S([ -z "$allow" ] || allow=read), else: ":")
      )
      |> String.replace(
        "@OWN_BREAK@",
        if(opts[:own_break],
          do:
            ~S{sed 's/"deny": \["Bash(rm -rf:\*)"\]/"deny": []/' "$cs" >"$st/b" && cat "$st/b" >"$cs"},
          else: ":"
        )
      )

    leave =
      if opts[:leave],
        do: ~S{("$root/erts-0/bin/erlexec" -extra mcp) </dev/null >/dev/null 2>&1 &},
        else: ""

    hubd =
      @hubd
      |> String.replace("@SOCK@", Keyword.get(opts, :sock, ~S($HUB_HOME/hub.sock)))
      |> String.replace("@START_PRE@", Keyword.get(opts, :start_pre, ""))
      |> String.replace("@LEAVE@", leave)
      |> String.replace("@COPY@", if(Keyword.get(opts, :copy, true), do: "yes", else: "no"))
      # a start that does not make the record's links again
      |> String.replace("@RELINK@", if(opts[:no_relink], do: "false &&", else: ""))

    migrations =
      for v <- Keyword.get(opts, :migrations, [1, 2, 3]),
          do: {"lib/hub-0.0.1/priv/repo/migrations/#{v}_m.exs", "", 0o644}

    # a chief build (--import-from) has the old install's names: the variables it reads, its
    # commands, its database and its BUILD line
    old_names =
      if opts[:old_install],
        do:
          &(&1
            |> String.replace("HUB_HOME", "CHIEF_HOME")
            |> String.replace("HUB_STABLE_ROOT", "CHIEF_STABLE_ROOT")
            |> String.replace("hub.db", "chief.db")
            |> String.replace("hubctl", "chiefctl")
            |> String.replace("hubd", "chief")
            |> String.replace("agent-hub ", "chief ")),
        else: & &1

    for {path, body, mode} <-
          [
            {"BUILD", "agent-hub #{version} (commit #{commit})\n", 0o644},
            {"bin/hub", @hub, 0o755},
            {"bin/hubd", hubd, 0o755},
            {"bin/hubctl", hubctl, 0o755},
            {"skills/hub/SKILL.md", "# hub\n", 0o644},
            {"amp/hub-inbox.ts", "// hub\n", 0o644},
            {"erts-0/bin/erlexec", erlexec, 0o755}
          ] ++ migrations do
      file = Path.join(top, old_names.(path))
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, old_names.(body))
      File.chmod!(file, mode)
    end

    tar = Path.join(ctx.tmp, "agent-hub-#{version}.tar.gz")

    # as rel/package.sh packs it (owner 0, no names), unless the test wants the packer's own
    owner =
      if Keyword.get(opts, :named, false),
        do: [],
        else: ~w(--uid 0 --gid 0 --numeric-owner)

    {_, 0} = System.cmd("tar", owner ++ ["-czf", tar, "-C", src, Path.basename(top)])
    tar
  end

  defp older(ctx, opts \\ []),
    do:
      archive(
        ctx,
        Keyword.merge([version: "0.0.1-old", commit: "1111111aaaa", migrations: [1, 2]], opts)
      )

  # a released chief install's build: the older build, with the old install's names
  # (900: one of chief proper's migrations, which this build retired and the import removes)
  defp chief_archive(ctx, opts \\ []),
    do: older(ctx, [old_install: true, migrations: [1, 2, 900]] ++ opts)

  defp trial(ctx, args, env \\ [], shell_args \\ []) do
    {out, code} =
      System.cmd("sh", shell_args ++ [Path.expand("script/release-trial.sh") | args],
        env:
          [
            {"HUB_TRIAL_BASE", ctx.base},
            {"HUB_TRIAL_START_S", "10"},
            {"HUB_TRIAL_HANDOVER_S", "20"}
          ] ++ env,
        stderr_to_stdout: true
      )

    {code, out}
  end

  defp trial_folders(ctx), do: Path.wildcard(Path.join(ctx.base, "release-trial.*"))

  # processes whose command line is under the trials' folder
  defp leftovers(ctx) do
    {ps, 0} = System.cmd("ps", ["-axww", "-o", "pid=,args="])
    ps |> String.split("\n") |> Enum.filter(&String.contains?(&1, ctx.base))
  end

  defp line(out, name),
    do: Regex.run(~r/^#{name} +(ok|FAIL|--) +(.*)$/m, out, capture: :all_but_first)

  test "green: every check ok, one summary block, the folder removed, nothing left", ctx do
    {code, out} = trial(ctx, [archive(ctx)])
    assert code == 0, out
    [_, summary] = String.split(out, "==== RELEASE TRIAL SUMMARY\n")
    assert summary =~ ~r/^build +0\.0\.1-test \(commit abc1234def\)$/m

    for name <-
          ~w(socket launcher help start version doctor trip agents stats clients preload hooks speed stop log listeners left) ++
            ~w(asked waiting progress person.dry person.add person.dup person.case) ++
            ~w(person.guard person.ask person.list person.read person.ans) ++
            ~w(setup.dry setup setup.own setup.doc setup.2nd allow.dry allow allow.off remove allow.mix),
        do: assert(["ok", _] = line(out, name), "#{name}: #{out}")

    assert ["ok", "rules and approvals by exact name, the doctor's counts:" <> counts] =
             line(out, "allow")

    assert counts =~ "--allow-tools 8, --allow-tools=all 13, --allow-tools=read 5"
    assert ["ok", "--remove-hooks, --remove-codex, --remove: " <> _] = line(out, "remove")

    assert ["ok", "follows HUB_HOME: " <> sock] = line(out, "socket")
    assert ["ok", "all " <> owners] = line(out, "owners")

    assert owners =~
             ~r/^\d+ entries of the archive are under agent-hub-0\.0\.1-test\/, owner 0:0 with no names$/

    assert sock =~ ~r{/release-trial\.[^/]+/data/hub\.sock$}
    for name <- ~w(handover copy migrations refusal import), do: assert(line(out, name) == nil)
    # no older release: said, so that it never passes unsaid
    assert ["--", "skipped (no older agent-hub release)"] = line(out, "upgrade")
    assert summary =~ ~r/^exit +0 \(green\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "preload: a hook that prints the request but does not wake the session is red", ctx do
    {1, out} = trial(ctx, ["--no-setup", archive(ctx, hook_rc: 0)])
    assert ["FAIL", "hub wait-hook after the move: exit 0" <> _] = line(out, "preload")
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "--from: an upgrade from the older build, handed over by itself, and refused back",
       ctx do
    {code, out} = trial(ctx, ["--from", older(ctx), archive(ctx)])
    assert code == 0, out
    assert out =~ ~r/^from +\S+: 0\.0\.1-old \(commit 1111111aaaa\)$/m
    assert ["ok", "the older hub (0.0.1-old)" <> _] = line(out, "start")

    assert ["ok", "older client: call 1 answered, 2 open with a note, 3 held" <> _] =
             line(out, "state")

    assert ["ok", "the hub restarted on 0.0.1-test by itself" <> _] = line(out, "handover")

    assert ["--", "skipped (0.0.1-old predates person add, introduced in 0.1.20)"] =
             line(out, "person.kept")

    assert ["ok", "hub.db.0.0.1-old-1111111.bak, and the hub said so"] = line(out, "copy")

    assert ["ok", "all 3 in the database, 1 of them new since 0.0.1-old"] =
             line(out, "migrations")

    for name <- ["open", "kept", "counts", "old client"],
        do: assert(["ok", _] = line(out, name), "#{name}: #{out}")

    assert ["ok", "hub stats: 3 requests before and after"] = line(out, "counts")
    assert line(out, "upgrade") == nil
    assert ["ok", "0.0.1-old on the migrated folder: exit 1" <> said] = line(out, "refusal")
    assert said =~ "Start that version again, or restore a copy from before the upgrade"

    # and then every check of a plain trial, on the upgraded hub
    for name <-
          ~w(version doctor trip stats clients preload setup setup.2nd allow allow.off remove stop log left),
        do: assert(["ok", _] = line(out, name), "#{name}: #{out}")

    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "setup: --no-setup leaves the stage out; a remove that is not byte for byte is red",
       ctx do
    {0, out} = trial(ctx, ["--no-setup", archive(ctx)])
    assert ["--", "left out (--no-setup)"] = line(out, "setup")
    assert line(out, "setup.dry") == nil
    assert ["ok", _] = line(out, "stop")

    {1, out} = trial(ctx, [archive(ctx, setup_break: true)])
    assert ["FAIL", said] = line(out, "remove")
    assert said =~ "settings.json differs"
    refute said =~ "config.toml differs"

    for name <-
          ~w(setup.dry setup setup.own setup.doc setup.2nd allow allow.off allow.mix stop left),
        do: assert(["ok", _] = line(out, name), "#{name}: #{out}")

    assert out =~ ~r/^exit +1 \(red\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "owners: an archive whose entries carry the packer's name is red, and says no name",
       ctx do
    {code, out} = trial(ctx, [archive(ctx, named: true)])
    assert code == 1, out
    assert ["FAIL", said] = line(out, "owners")
    assert said =~ ~r/^\d+ of \d+ entries of the archive carry an owner or group name/
    assert said =~ "an owner name"
    # (the archive's own path, in the summary's first lines, may hold it: not the check's)
    {login, 0} = System.cmd("id", ["-un"])
    refute said =~ String.trim(login)
    assert ["ok", _] = line(out, "left")
    assert trial_folders(ctx) == []
  end

  test "--from: no migration between the two: no copy, and the older build starts again",
       ctx do
    old = older(ctx, version: "0.1.20")
    {code, out} = trial(ctx, ["--from", old, archive(ctx, migrations: [1, 2])])
    assert code == 0, out
    assert ["ok", "no new migration since 0.1.20: no copy, none needed"] = line(out, "copy")

    assert ["ok", "all 2 in the database, 0 of them new since 0.1.20"] =
             line(out, "migrations")

    assert ["ok", "t-before registered as a person on 0.1.20, still a person after handover"] =
             line(out, "person.kept")

    assert ["ok", "0.1.20 starts again on the folder" <> _] = line(out, "back")
    assert line(out, "refusal") == nil
    assert ["ok", _] = line(out, "left")
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "--from: no database copy and a lost person despite a surviving secret are red", ctx do
    old = older(ctx, version: "0.1.20")
    new = archive(ctx, copy: false, start_pre: ~S(rm -f "$d/fake/person.t-before"))
    {1, out} = trial(ctx, ["--from", old, new])
    assert ["FAIL", "no hub.db.0.1.20-1111111.bak: " <> _] = line(out, "copy")
    assert ["FAIL", "t-before not a person after handover" <> _] = line(out, "person.kept")
    assert ["ok", _] = line(out, "handover")
    assert out =~ ~r/^exit +1 \(red\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "--from: the same build, a missing older archive: not started", ctx do
    tar = archive(ctx)
    same = Path.join(ctx.tmp, "same.tar.gz")
    File.cp!(tar, same)
    {2, out} = trial(ctx, ["--from", same, tar])
    assert out =~ "not started: #{same} is the same build"
    {2, out} = trial(ctx, ["--from", Path.join(ctx.tmp, "none.tar.gz"), tar])
    assert out =~ "not started: no older archive"
    assert trial_folders(ctx) == []
  end

  test "a release whose socket would be outside the trial folder: not started, nothing run",
       ctx do
    {2, out} = trial(ctx, [archive(ctx, sock: "/elsewhere/hub.sock")])
    assert out =~ "not started: the release would use a socket outside"
    assert out =~ "/elsewhere/hub.sock"
    refute out =~ "SUMMARY"
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "failed checks: exit 1, and the hub stopped and the folder removed all the same", ctx do
    {1, out} = trial(ctx, [archive(ctx, doctor_rc: 1, mail_break: true)])
    assert ["FAIL", "exit 1: 5 ok, 0 warn, 0 fail, 2 skipped" <> _] = line(out, "doctor")
    # Just the latest line, a dry run that left an empty file and a refusal for the wrong reason.
    assert ["FAIL", _] = line(out, "progress")
    assert ["FAIL", _] = line(out, "person.dry")

    assert ["FAIL", "attach under claude exit 1: hub: connection lost"] =
             line(out, "person.guard")

    assert ["ok", _] = line(out, "person.ans")
    assert ["ok", _] = line(out, "stop")
    assert out =~ ~r/^exit +1 \(red\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "a start that ends without a socket: said at once, the rest not tried", ctx do
    started = System.monotonic_time(:second)

    {1, out} =
      trial(ctx, [archive(ctx, start_pre: ~S(echo "hubd: cannot start: boom" >&2; exit 1))])

    assert System.monotonic_time(:second) - started < 8

    assert ["FAIL", "hubd start ended without a socket: hubd: cannot start: boom"] =
             line(out, "start")

    assert line(out, "doctor") == nil
    assert trial_folders(ctx) == []
  end

  test "a process the stop leaves behind: stopped, named, and the trial is red", ctx do
    {1, out} = trial(ctx, [archive(ctx, leave: true)])
    assert ["FAIL", "still running at the end, stopped: " <> named] = line(out, "left")
    assert named =~ ~r/^\d+ \S+$/
    assert out =~ ~r/^exit +1 \(red\)$/m
    assert leftovers(ctx) == []
  end

  test "stopped by TERM while it waits for the hub: everything stopped, folder removed, 143",
       ctx do
    # exec keeps this PID. A command-line search can also find short-lived subshells.
    pidfile = Path.join(ctx.tmp, "trial.pid")
    shell = ["-c", ~S(echo $$ >"$0"; exec sh "$@"), pidfile]
    tar = archive(ctx, start_pre: ~S(: >"$d/started"; while sleep 1; do :; done))
    run = Task.async(fn -> trial(ctx, [tar], [], shell) end)

    # The trial installed its traps and started the stand-in, which has no socket yet.
    Hub.Test.Helpers.eventually(
      fn ->
        Path.wildcard(Path.join(ctx.base, "release-trial.*/data/started")) != []
      end,
      1_500
    )

    pid = pidfile |> File.read!() |> String.trim()
    {_, 0} = System.cmd("kill", ["-TERM", pid])
    {code, out} = Task.await(run, 30_000)
    assert code == 143, out
    assert ["--", "stopped by TERM"] = line(out, "stopped")
    assert out =~ ~r/^exit +143 \(stopped\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "--import-from: a chief install's state, imported into this build before its first start",
       ctx do
    {code, out} = trial(ctx, ["--import-from", chief_archive(ctx), archive(ctx)])
    assert code == 0, out
    assert out =~ ~r/^old +\S+: 0\.0\.1-old \(commit 1111111aaaa\), imported$/m

    assert ["ok", "the chief build's socket follows its own CHIEF_HOME: " <> sock] =
             line(out, "old.socket")

    assert sock =~ ~r{/release-trial\.[^/]+/old-data/hub\.sock$}
    assert ["ok", "the chief hub (0.0.1-old)" <> _] = line(out, "old.start")

    assert [
             "ok",
             "chief client: call 1 answered, 2 open with a note, 3 held, a line; t-a, t-b, t-c with secrets"
           ] = line(out, "old.state")

    assert ["ok", "chief stop: the chief hub gone" <> _] = line(out, "old.stop")
    assert ["ok", "--dry-run: exit 0, nothing written, data " <> _] = line(out, "import.dry")
    assert ["ok", "exit 0, imported: " <> imported] = line(out, "import")
    assert imported =~ ~r{/data/hub\.db \(3 calls\), 3 name secret}
    assert ["ok", "normalized: " <> normalized] = line(out, "normalized")
    assert normalized =~ "retired migration versions removed: 1;"

    assert ["ok", "old-data as before the import: " <> kept] = line(out, "old.kept")
    assert kept =~ ~r/^\d+ entries of the same type, mode and size, \d+ files byte for byte/
    assert ["ok", "this build on the imported data folder" <> _] = line(out, "start")

    assert [
             "ok",
             "the imported database has exactly the 3 of this build, none of chief proper's tables; the start copied nothing"
           ] = line(out, "migrations")

    assert ["ok", "call 2's note in its status; t-c's line in t-b's inbox"] = line(out, "notes")

    assert ["ok", "t-a, t-b, t-c: the secrets byte for byte" <> _] = line(out, "names")

    assert ["ok", "call 2, open in the chief install, answered after the import" <> _] =
             line(out, "open")

    assert ["ok", _] = line(out, "kept")

    assert ["ok", "hub stats: 3 requests in the chief install and after the import"] =
             line(out, "counts")

    # the old build's own setup, and this build's after the import, on the same home
    assert ["ok", old_setup] = line(out, "old.setup")
    assert old_setup =~ "hub.setup --hooks --codex --allow-tools, then --antigravity: hooks"

    assert ["ok", "this build's Codex table (command = \"" <> codex] = line(out, "setup.codex")
    assert codex =~ "HUB_HOME in env_vars, not CHIEF_HOME; the setup line exits 0"
    assert ["ok", "the person's --allow-tools: the 8 " <> _] = line(out, "setup.allow")

    assert ["ok", "the skill links and the Amp plugin lead into this install"] =
             line(out, "setup.links")

    assert ["ok", "no file or link in the home names the old install"] = line(out, "setup.names")
    assert ["ok", "the person's entries in " <> _] = line(out, "setup.own")

    for name <- ~w(from state handover copy refusal back upgrade),
        do: assert(line(out, name) == nil, "#{name}: #{out}")

    # and then every check of a plain trial, on the hub of the imported folder
    for name <-
          ~w(version doctor trip stats clients setup setup.2nd allow allow.off remove stop log listeners left),
        do: assert(["ok", _] = line(out, name), "#{name}: #{out}")

    assert out =~ ~r/^exit +0 \(green\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  # pre.35 was published before `hub stats`: the count before the import comes from its database
  test "--import-from: a chief build without hub stats is counted from its database", ctx do
    {0, out} = trial(ctx, ["--import-from", chief_archive(ctx, stats: false), archive(ctx)])

    assert [
             "ok",
             "3 requests in the chief install (its database: that build has no hub stats) and in hub stats after the import"
           ] = line(out, "counts")

    assert out =~ ~r/^exit +0 \(green\)$/m
    assert leftovers(ctx) == []
  end

  test "--import-from: an import that keeps chief's retired version, or changes a mode, is red",
       ctx do
    {1, out} = trial(ctx, ["--import-from", chief_archive(ctx), archive(ctx, normalize: false)])
    assert ["FAIL", "no retired migration version removed" <> _] = line(out, "normalized")
    assert ["ok", _] = line(out, "left")
    assert leftovers(ctx) == []

    pre = ~S{chmod 604 "$from/chief.db"}
    {1, out} = trial(ctx, ["--import-from", chief_archive(ctx), archive(ctx, import_pre: pre)])
    assert ["FAIL", "old-data changed: ./chief.db" <> _] = line(out, "old.kept")
    assert ["ok", _] = line(out, "left")
    assert leftovers(ctx) == []
  end

  # the import as it was before D3: Codex's table of the old install (CHIEF_HOME in env_vars,
  # under a command path the new client has too) is left; this build's setup refuses it
  test "--import-from: an import that leaves the old install's Codex table is red", ctx do
    {1, out} =
      trial(ctx, ["--import-from", chief_archive(ctx), archive(ctx, import_keeps_codex: true)])

    assert ["ok", _] = line(out, "old.setup")
    assert ["FAIL", "the setup line exit 1; env_vars: " <> why] = line(out, "setup.codex")
    assert why =~ ~s("CHIEF_HOME")
    assert why =~ "defines mcp_servers.hub already"

    assert ["FAIL", "still naming the old install: files: .codex/config.toml"] =
             line(out, "setup.names")

    assert ["ok", _] = line(out, "setup.links")
    assert ["ok", _] = line(out, "setup.allow")
    assert ["ok", _] = line(out, "setup.own")
    # the round trip after it starts from a home without a setup, as without --import-from
    for name <- ~w(setup setup.own setup.2nd allow allow.off remove),
        do: assert(["ok", _] = line(out, name), "#{name}: #{out}")

    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "--import-from: a setup that drops a person's rule or grants another tier, a start that does not link again: red",
       ctx do
    {1, out} =
      trial(ctx, [
        "--import-from",
        chief_archive(ctx),
        archive(ctx, own_break: true, allow_break: true, no_relink: true)
      ])

    assert ["ok", _] = line(out, "setup.codex")
    assert ["ok", _] = line(out, "setup.names")

    assert ["FAIL", "setup --antigravity exit 0; ~/.config/amp/plugins/hub-inbox.ts -> none,"] =
             line(out, "setup.links")

    assert ["FAIL", ~s{changed or gone: settings.json "deny": ["Bash(rm -rf:*)"]}] =
             line(out, "setup.own")

    assert ["FAIL", "settings.json: " <> got] = line(out, "setup.allow")
    assert got =~ "config.toml: agents channel inbox status whoami; want: agents answer"
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  # as for this build's start: what still runs at the end is stopped, and `left` says so
  test "--import-from: a chief hub that never makes its socket is red and is stopped",
       ctx do
    old = chief_archive(ctx, start_pre: "sleep 30")
    {1, out} = trial(ctx, ["--import-from", old, archive(ctx)], [{"HUB_TRIAL_START_S", "2"}])
    assert ["FAIL", "no socket after 2 s" <> _] = line(out, "old.start")
    assert line(out, "old.state") == nil
    assert line(out, "import") == nil
    assert line(out, "start") == nil
    assert ["FAIL", "still running at the end, stopped: " <> _] = line(out, "left")
    assert out =~ ~r/^exit +1 \(red\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []
  end

  test "--import-from: a failed import is red, this build not started; with --from: usage",
       ctx do
    pre = ~S{echo "** (hubctl) hub.import_ledger: the import failed: boom" >&2; exit 1}
    {1, out} = trial(ctx, ["--import-from", chief_archive(ctx), archive(ctx, import_pre: pre)])
    assert ["ok", _] = line(out, "import.dry")
    assert ["FAIL", "exit 1; not in data: hub.db" <> said] = line(out, "import")
    assert said =~ "hub.import_ledger: the import failed: boom"
    assert line(out, "start") == nil
    assert line(out, "doctor") == nil
    assert ["ok", _] = line(out, "left")
    assert out =~ ~r/^exit +1 \(red\)$/m
    assert trial_folders(ctx) == []
    assert leftovers(ctx) == []

    tar = archive(ctx)
    {2, out} = trial(ctx, ["--from", older(ctx), "--import-from", older(ctx), tar])
    assert out =~ "usage: script/release-trial.sh"
    assert out =~ "[--from OLDER_ARCHIVE | --import-from CHIEF_ARCHIVE]"
    {2, out} = trial(ctx, ["--import-from", Path.join(ctx.tmp, "none.tar.gz"), tar])
    assert out =~ "not started: no chief archive"
    {2, out} = trial(ctx, ["--import-from"])
    assert out =~ "usage: script/release-trial.sh"
    assert trial_folders(ctx) == []
  end

  test "--keep keeps the folder; a missing archive or extra words: exit 2", ctx do
    {0, out} = trial(ctx, ["--keep", archive(ctx)])
    assert [folder] = trial_folders(ctx)
    assert out =~ "#{folder} (kept)"
    assert File.dir?(Path.join(folder, "rt/bin"))
    assert File.stat!(folder).mode |> Bitwise.band(0o777) == 0o700

    {2, out} = trial(ctx, [Path.join(ctx.tmp, "none.tar.gz")])
    assert out =~ "not started: no archive"
    {2, out} = trial(ctx, ["a", "b"])
    assert out =~ "usage: script/release-trial.sh"
  end
end
