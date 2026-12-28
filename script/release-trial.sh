#!/bin/sh
# The packaged trial of a release, before it is published: unpack the archive rel/package.sh
# made into a throwaway folder and try it there, with nothing of the caller's environment.
#
#   script/release-trial.sh [--keep] [--no-setup] [--from OLDER_ARCHIVE | --import-from CHIEF_ARCHIVE] ARCHIVE
#
# It makes a new folder /tmp/release-trial.XXXXXX (0700) with rt (the unpacked release, from
# --strip-components=1), home and data (both 0700), and runs every program of the release as
#
#   env -i HOME=…/home PATH=/usr/bin:/bin:/usr/sbin:/sbin HUB_HOME=…/data \
#     HUB_STABLE_ROOT=…/rt …/rt/bin/PROGRAM ARGS
#
# from that home, so it never sees the real data folder or socket: before anything starts, it
# asks the release where its socket would be (`hubd eval`, which reads the config and
# connects to nothing) and refuses (exit 2) when that is outside the folder.
#
# The checks, in order, each one line in the summary (ok, or what it saw):
#   - socket: the release's socket follows HUB_HOME (…/data/hub.sock);
#   - owners: the archive's tar headers: every entry under agent-hub-VERSION/, owner 0 and no
#     owner or group name (rel/check-paths.sh archive);
#   - launcher: `sh -x bin/hub --version` execs erlexec, not bin/hubd; `--help` runs;
#   - start: `hubd start` in the background, the socket there within a minute;
#   - version: both lines of `hub --version` name the archive's version and commit;
#   - doctor: `hub doctor` exits 0 (its counts in the line);
#   - round trip between two names, t-a and t-b: a two-line request, t-b's inbox shows it, an
#     answer, t-a's inbox shows it with the request's first line, request_bytes and
#     request_cut, and `status N` shows the whole request;
#   - asked, waiting, progress: before that inbox read, the question, waiting_since and
#     both progress lines in status;
#   - agents: `hub agents`, `--all` and `--json` (with left_out);
#   - stats: `hub stats` exits 0 and counts the one request;
#   - person.*: preview, registration, refusals and a mailbox round trip with t-a;
#   - clients: `hub mcp` and `hub next` have no cookie or node name in ps and no TCP listener;
#   - preload: this build's next, MCP inbox and Stop hook wake after their release folder moves;
#   - the setup round trip (left out with --no-setup), with stand-ins for `claude` and `codex`
#     first on PATH (they log their arguments; no real one runs) and a person's own content
#     already in ~/.claude/settings.json (another Stop hook, a permission, a setting) and
#     ~/.codex/config.toml (a comment, a setting, another MCP server); ~/.codex/hooks.json and
#     the data folder's hub-setup.json are not there:
#     - setup.dry: `hubctl hub.setup --hooks --codex --dry-run` writes nothing and runs no
#       `claude mcp` (each step's use of the stand-ins is logged on its own);
#     - setup: the same for real: the hooks, the Codex table and hooks, the skill link, all
#       naming this release; the stand-in claude was asked to add the hub's MCP server;
#     - setup.own: the person's content is still there;
#     - setup.doc: `hub doctor` says ok for the skill, Claude Code's hooks, Codex's server and
#       hooks;
#     - setup.2nd: a second run changes no byte (the three files and the record);
#     - allow.dry: `--allow-tools --dry-run` writes nothing;
#     - allow: `--allow-tools`, `=all`, then `=read`: at each, the rules in settings.json and
#       the approvals in config.toml are exactly that tier's tools, the record names both, and
#       the doctor's two allow lines count them;
#     - allow.off: `--no-allow-tools`: both files as they were after the first real run;
#     - remove: `--remove-hooks`, then `--remove-codex` (setup takes them one at a time), then
#       `--remove`: settings.json and config.toml byte for byte as before the first run (and
#       their modes), hooks.json gone (setup made it), the skill link gone, and the record
#       naming no re-arm add, Codex or rules; what else the stage left in the home is said, not
#       judged (setup leaves the ~/.claude/skills it made);
#     - allow.mix: `--hooks --antigravity --allow-tools` is refused, naming the two runs to
#       make instead, and writes nothing.
#   - speed: the median of ten `hub --version` runs, in ms (said, not judged);
#   - hooks: run by hand on '{}', `codex-hook` exits 0 and prints nothing, `antigravity-hook`
#     exits 0 and prints `{}` (its answer when it has nothing to say);
#   - stop: `hubd stop`, and the hub and every process under rt/ gone within 30 s;
#   - log: data/logs/hub.log there, 0600, with a dated line and without the request's text;
#   - listeners: no TCP listener of a process from the trial folder (and no epmd it started);
#     what else changed on the machine is said, not judged;
#   - left: no process left whose command line is under the trial folder (what is left is
#     stopped, TERM then KILL, and named).
# With --from OLDER_ARCHIVE it is an upgrade first, as `brew upgrade` makes one, all inside the
# folder: the older release is unpacked to rt-old, `current` links to it, and the older hub
# starts through that link (HUB_STABLE_ROOT=…/current, as Homebrew's opt link). The older
# client makes the state an upgrade meets (an answered call, an open one with a note, a held
# one, a line) and leaves a `hub next` waiting. Then `current` is pointed at rt and rt-old
# moved away (brew removes the old version's folder), and the hub must restart on the new build
# by itself (Hub.Upgrade: two looks at BUILD 30 s apart, exit 75, the start wrapper starts the
# new version). Lines:
#   - from: the older build's socket follows HUB_HOME too;
#   - start: the older hub's socket;
#   - state: the calls, note, hold and line made with the older client;
#   - handover: the hub runs the new build, by itself, within HUB_TRIAL_HANDOVER_S (180 s);
#   - person.kept: a person registered on the older build is still a person (from 0.1.20);
#   - copy: the database copy named for the older build, and the hub said so;
#   - migrations: every migration of the new build is in the database (sqlite3, read-only);
#   - open: the open call is still there and its answer reaches the asker;
#   - kept: the answered call and the held one read as before (request, answer, hold);
#   - counts: `hub stats` counts the same requests;
#   - old client: the older `hub next`, waiting since before, gets a request sent after;
# then every check above on the upgraded hub, and at the end:
#   - refusal: the older build started on the migrated data folder refuses and ends, naming
#     the copies to go back to; when no migration lies between them (and so no copy was made),
#     `back` instead: the older build starts again on the folder, and is stopped.
# With --import-from CHIEF_ARCHIVE it is the move from a chief install instead, by one
# reinstall: the chief release is unpacked to rt-chief and started on a data folder of its own,
# old-data (CHIEF_HOME=…/old-data, CHIEF_STABLE_ROOT=…/rt-chief, the same env -i), and its
# client makes the state an import meets (an answered call, an open one with a note, a held
# one, a line, three names with their secrets); then it is stopped, and this release's
# `hubctl hub.import_ledger --from …/old-data` puts that ledger in data, which nothing has
# used yet, before this release first starts there. Lines:
#   - old.socket: the chief build's socket follows its own CHIEF_HOME (…/old-data/hub.sock);
#   - old.start: the chief hub's socket;
#   - old.state: the calls, note, hold and line, and a secret for each name in hub/names;
#   - old.setup: the chief build's own `chiefctl hub.setup --hooks --codex --allow-tools`, then
#     `--antigravity`, as a person ran them, on a home that already holds a person's own entries
#     (a Stop hook, an allow and a deny rule and a setting in ~/.claude/settings.json, another
#     MCP server in ~/.claude.json, ~/.codex/config.toml with a comment, a setting and another
#     server's table with a tool approval, another server in Antigravity's mcp_config.json, a
#     setting of Amp's), run through opt/chief/libexec (a link to rt-chief, as Homebrew's opt
#     link) with the stand-ins and bin/ first on PATH: bin/hub is a link to the chief client, as
#     Homebrew's bin/hub, so the old setup names that path (after the reinstall the same path is
#     this build's client), and its links lead through the opt path (the shape by which the
#     import knows them as the old install's).
#     Its hooks, Codex's table (CHIEF_HOME in env_vars) with 8 approvals, Codex's hooks, the
#     links and Antigravity's server are there;
#   - old.stop: `chief stop`, and no process of rt-chief/ left (the import refuses while a hub
#     answers);
#     then the opt link goes and bin/hub links to this release's client (brew uninstall chief,
#     brew install agent-hub);
#   - import.dry: `hub.import_ledger --dry-run` exits 0, says it wrote nothing, and data is as
#     it was;
#   - import: the import exits 0 with its `imported:` line, and the database, the build record
#     and the secrets are in data;
#   - normalized: its `normalized:` line;
#   - old.kept: old-data byte for byte as before the import, no file added;
# then this release starts on data (the start line), and:
#   - migrations: every migration of this build is in the imported database, and the start
#     made no copy of it (none was needed);
#   - names: the secrets byte for byte (0600, the folder 0700), and a name attaches with its
#     own on this build;
#   - open, kept, counts: as after an upgrade;
#   - this build's `hubctl hub.setup --hooks --codex --allow-tools` (the person's line again),
#     then `--antigravity`, with bin/ on PATH, as docs/coming-from-chief.md says; then:
#   - setup.codex: Codex's table is this build's (HUB_HOME in its env_vars, not CHIEF_HOME),
#     and the setup line exits 0;
#   - setup.allow: the 8 tools of the person's --allow-tools in settings.json and as Codex's
#     approvals, no more and no fewer;
#   - setup.links: the Claude Code and Antigravity skill links and the Amp plugin lead into this
#     release;
#   - setup.names: no file or link in the home names the old install (rt-chief, its opt path,
#     its control command, its data folder old-data, its two variables);
#     ~/.local/chief (a client link the old hub makes) is left on purpose: said, with the
#     number of `rm -rf ~/.local/chief` lines in the import's output;
#   - setup.own: the person's entries, each byte for byte;
#     then that home and the setup record are moved aside (home.setup-old,
#     hub-setup.json.setup-old in the trial folder), so that the setup round trip starts as
#     without --import-from;
# then every check above on that hub. Both options at once are a usage error. Without either,
# the summary says `upgrade -- skipped (no older agent-hub release)`, so that a trial without
# an older release never passes unsaid.
# What it cannot show: a turn the hub ran (it registers no thread, so none runs), a launchd
# start (brew services), and an Amp plugin or a Claude Code session on the older client.
#
# Then one summary block to paste, "==== RELEASE TRIAL SUMMARY", and the folder is removed
# (kept with --keep). Exit 0 when every check passed, 1 when one failed, 2 not started (no
# archive, an archive without bin/hub and bin/hubd, a socket outside the folder). Stopped (INT,
# TERM, HUP): it stops the hub and what it started, removes the folder, prints the summary so
# far and exits 130, 143 or 129.
#
# It builds nothing and publishes nothing. Settings for tests: HUB_TRIAL_BASE (where the
# folder is made, default /tmp), HUB_TRIAL_START_S (the wait for the socket, default 60),
# HUB_TRIAL_HANDOVER_S (the wait for the handover, default 180).
set -u

usage() {
  echo "usage: script/release-trial.sh [--keep] [--no-setup] [--from OLDER_ARCHIVE | --import-from CHIEF_ARCHIVE] ARCHIVE" >&2
  exit 2
}

keep=
no_setup=
archive=
from=
import_from=
while [ $# -gt 0 ]; do
  case $1 in
    --keep) keep=1; shift ;;
    --no-setup) no_setup=1; shift ;;
    --from) [ $# -ge 2 ] || usage; from=$2; shift 2 ;;
    --import-from) [ $# -ge 2 ] || usage; import_from=$2; shift 2 ;;
    -*) usage ;;
    *) [ -z "$archive" ] || usage; archive=$1; shift ;;
  esac
done
[ -n "$archive" ] || usage
# an upgrade in place or an import from a chief install: one trial tries one of them
[ -z "$from" ] || [ -z "$import_from" ] || usage
[ -f "$archive" ] || { echo "release-trial: not started: no archive $archive" >&2; exit 2; }
[ -z "$from" ] || [ -f "$from" ] || { echo "release-trial: not started: no older archive $from" >&2; exit 2; }
[ -z "$import_from" ] || [ -f "$import_from" ] || { echo "release-trial: not started: no chief archive $import_from" >&2; exit 2; }
start_s=${HUB_TRIAL_START_S:-60}
handover_s=${HUB_TRIAL_HANDOVER_S:-180}

base=${HUB_TRIAL_BASE:-/tmp}
made=$(mktemp -d "$base/release-trial.XXXXXX") || { echo "release-trial: not started: no folder in $base" >&2; exit 2; }
T=$(CDPATH='' cd "$made" && pwd -P) && [ -n "$T" ] || { rm -rf "$made"; echo "release-trial: not started: $made cannot be read" >&2; exit 2; }
# the builds' temporary files (env -i drops TMPDIR): inside the trial folder, gone with it
(umask 077 && mkdir "$T/tmp")
chmod 700 "$T"
rt=$T/rt
old=$T/rt-old
gone=$T/rt-gone
current=$T/current
crt=$T/rt-chief
# Homebrew's opt link of the chief install, its stable root (a link to rt-chief): the shape the
# import knows the old install's links by
copt=$T/opt/chief/libexec
old_data=$T/old-data
home=$T/home
data=$T/data
summary=$T/summary
failed=0
version=
commit=
old_version=
old_commit=
hub_up=
hub_pid=
stopped_hub=
old_up=
# a mark in the texts of the state an upgrade or an import meets
up="up-$$-$(date +%s)"

# the variables this release reads for its data folder and its install root: e, es, the
# launcher and the timing pass them as NAME=VALUE to env
new_home=HUB_HOME # this build; the old install reads CHIEF_HOME (ec)
new_root=HUB_STABLE_ROOT # this build

# e PROGRAM ARGS...: a program of the release, with nothing of this environment
e() {
  p=$1
  shift
  env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$T/tmp" "$new_home=$data" \
    "$new_root=$rt" "$rt/bin/$p" "$@"
}

# eo PROGRAM ARGS...: a program of the installed release, through `current` (the older one
# until the handover), as Homebrew's opt link starts it
eo() {
  p=$1
  shift
  env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$T/tmp" HUB_HOME="$data" \
    HUB_STABLE_ROOT="$current" "$current/bin/$p" "$@"
}

# ec PROGRAM ARGS...: a program of the chief release (--import-from), on its own data folder
ec() {
  p=$1
  shift
  # the old install: CHIEF_HOME, and HUB_ONLY=1 as its Homebrew service set it
  env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$T/tmp" CHIEF_HOME="$old_data" \
    HUB_ONLY=1 CHIEF_STABLE_ROOT="$crt" "$crt/bin/$p" "$@"
}

# the requests `hub stats --json` counts, from a client given as its words
requests() {
  "$@" hub stats --json 2>/dev/null | tr -d ' \n' | sed -n 's/.*"requests":{[^}]*"total":\([0-9]*\).*/\1/p'
}

# step WHAT COMMAND...: one piece of the state an upgrade or an import meets; a failure goes to
# a file, as step often runs in a pipeline's subshell
step() {
  w=$1
  shift
  if ! said=$("$@" 2>&1); then
    printf '; %s: %s' "$w" "$(first "$said")" >>"$T/steps"
    return 1
  fi
  printf '%s\n' "$said"
}
call_no() { sed -n 's/^call \([0-9][0-9]*\) sent.*/\1/p' | head -n 1; }

# make_state CLIENT: with the older client (eo or ec), an answered call (c1), an open one with a
# note (c2), a held one (c3) and a line, between t-a, t-b and t-c; status1 and count0 as they
# read then. What failed is in $T/steps.
make_state() {
  cl=$1
  : >"$T/steps"
  for name in t-a t-b t-c; do step "inbox $name" "$cl" hub --as "$name" inbox >/dev/null; done
  c1=$(printf 'answered %s\n' "$up" | step "ask 1" "$cl" hub --as t-a ask t-b - | call_no)
  [ -z "$c1" ] || printf 'answer-1 %s\n' "$up" | step "answer 1" "$cl" hub --as t-b answer "$c1" - >/dev/null
  c2=$(printf 'open %s\n' "$up" | step "ask 2" "$cl" hub --as t-a ask t-b - | call_no)
  [ -z "$c2" ] || step "note" "$cl" hub --as t-a note "$c2" "note $up" >/dev/null
  c3=$(printf 'held %s\n' "$up" | step "ask 3" "$cl" hub --as t-a ask t-b - | call_no)
  step "inbox t-b" "$cl" hub --as t-b inbox >/dev/null
  [ -z "$c3" ] || step "hold" "$cl" hub --as t-b hold "$c3" "a person decides $up" >/dev/null
  step "say" "$cl" hub --as t-c say t-b "line $up" >/dev/null
  status1=$("$cl" hub --as t-a status "${c1:-0}" 2>&1)
  count0=$(requests "$cl")
}

# the modes of files, as 644 (GNU stat first, then the BSD one)
modes() { for f in "$@"; do stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f"; done | tr '\n' ' '; }

# a line of the summary: NAME ok TEXT, or NAME FAIL TEXT
ok() { printf '%-10s ok   %s\n' "$1" "$2" >>"$summary"; }
fail() {
  printf '%-10s FAIL %s\n' "$1" "$2" >>"$summary"
  failed=1
}
skip() { printf '%-10s --   %s\n' "$1" "$2" >>"$summary"; }
# the first line of a text, cut to 150 characters
first() { printf '%s\n' "$1" | head -n 1 | cut -c 1-150; }

# shellcheck source=script/mailbox-trial.sh
. "$(dirname "$0")/mailbox-trial.sh"
mail_root=$rt
mail_exec() {
  env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$T/tmp" HUB_HOME="$data" \
    HUB_STABLE_ROOT="$mail_root" "$@"
}

# As in Hub.Test.Helpers.detached_port: leave the launching agent's ancestry,
# not just its environment. The CLI itself checks ps; no TTY or human is implied.
# The intermediate parent exits; a pipe brings back the real client's exit code.
plain() {
  mail_exec /usr/bin/perl -MPOSIX=setsid -e '
    pipe(my $read, my $write) or die "pipe: $!";
    defined(my $parent = fork) or die "fork: $!";
    if ($parent) {
      close $write;
      waitpid($parent, 0);
      exit(readline($read) // 125);
    }
    defined(my $child = fork) or die "fork: $!";
    exit 0 if $child;
    setsid() or die "setsid: $!";
    system(@ARGV);
    print $write (($? & 127) ? 128 + ($? & 127) : $? >> 8);
  ' "$mail_root/bin/hub" "$@"
}

# processes of the trial: those whose program is in the trial folder (rt/, rt-old/, current/,
# rt-chief/; also run by a shell, as a script); a command of someone else's that only names the
# folder (a `tail` of its log) is not one. With a folder: only those whose program is there.
# (The folder goes to awk through its environment: on its command line awk would find itself.)
trial_pids() {
  ps -axww -o pid=,args= 2>/dev/null | TRIAL_RT="${1:-$T/}" awk -v me="$$" '
    $1 == me { next }
    index($2, ENVIRON["TRIAL_RT"]) == 1 || (index($3, ENVIRON["TRIAL_RT"]) == 1 && $2 ~ /(^|\/)(ba|da|z)?sh$/) { print $1 }'
}

# a process that still runs (a zombie, ended and not yet reaped, does not)
alive() {
  s=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  case $s in Z* | '') return 1 ;; esac
}

# "PROGRAM PORT" of every TCP listener; with a pid list: only those processes'
listeners() {
  lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { p = $9; sub(/.*:/, "", p); print $1, p }' | sort -u
}
trial_listeners() {
  pids=$(trial_pids | tr '\n' ' ')
  [ -n "$pids" ] || return 0
  lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk -v pids=" $pids" 'NR > 1 && index(pids, " " $2 " ") { p = $9; sub(/.*:/, "", p); print $1, p }' | sort -u
}
by_program() {
  sort -k1,1 -k2,2n | awk '
    $1 != prog { out = out (out == "" ? "" : " / ") $1 ": " $2; prog = $1; next }
    { out = out ", " $2 }
    END { print out }'
}

# stop the hub (once), then whatever of the trial still runs: TERM, KILL after 5 s
cleanup() {
  if [ -n "$old_up" ]; then
    old_up=
    ec chief stop >/dev/null 2>&1
  fi
  if [ -n "$hub_up" ] && [ -z "$stopped_hub" ]; then
    stopped_hub=1
    e hubd stop >/dev/null 2>&1
  fi
  left=$(trial_pids)
  if [ -n "$left" ]; then
    names=$(for p in $left; do ps -o pid=,comm= -p "$p" 2>/dev/null; done | awk '{ print $1 " " $2 }' | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    # shellcheck disable=SC2086 # a list of pids
    kill -TERM $left 2>/dev/null
    tries=0
    while [ "$tries" -lt 5 ] && [ -n "$(trial_pids)" ]; do
      sleep 1
      tries=$((tries + 1))
    done
    still=$(trial_pids)
    # shellcheck disable=SC2086
    [ -z "$still" ] || kill -KILL $still 2>/dev/null
    fail left "still running at the end, stopped: $names"
  else
    ok left "no process of the trial left"
  fi
}

finish() {
  # a second Ctrl-C must not stop the cleanup half way
  trap '' INT TERM HUP
  trap - EXIT
  code=$1
  how=$2
  [ -z "${3:-}" ] || skip stopped "$3"
  cleanup
  # a process left behind is a failure too
  if [ "$failed" = 1 ] && [ "$code" = 0 ]; then
    code=1
    how=red
  fi
  {
    echo "==== RELEASE TRIAL SUMMARY"
    printf '%-10s %s\n' archive "$archive"
    printf '%-10s %s\n' build "${version:-?} (commit ${commit:-?})"
    [ -z "$from" ] || printf '%-10s %s\n' from "$from: ${old_version:-?} (commit ${old_commit:-?})"
    [ -z "$import_from" ] || printf '%-10s %s\n' old "$import_from: ${old_version:-?} (commit ${old_commit:-?}), imported"
    printf '%-10s %s\n' folder "$T$(if [ -n "$keep" ]; then echo " (kept)"; else echo " (removed)"; fi)"
    cat "$summary"
    printf '%-10s %s\n' exit "$code ($how)"
  }
  [ -n "$keep" ] || rm -rf "$T"
  exit "$code"
}
not_started() {
  echo "release-trial: not started: $1" >&2
  trap - INT TERM HUP EXIT
  rm -rf "$T"
  exit 2
}
trap 'finish 130 stopped "stopped by INT"' INT
trap 'finish 143 stopped "stopped by TERM"' TERM
trap 'finish 129 stopped "stopped by HUP"' HUP
trap 'finish 1 red "ended early"' EXIT
# rel/check-paths.sh of the checkout this script is in (the owners line)
checker=$(CDPATH='' cd "$(dirname "$0")/.." 2>/dev/null && pwd -P)/rel/check-paths.sh
if ! { mkdir "$rt" && mkdir -m 700 "$home" "$data" && : >"$summary"; }; then
  not_started "cannot make the folders in $T"
fi
# every program runs from the throwaway home, not from where this was started
cd "$home" || not_started "cannot enter $home"

# -- the archive ------------------------------------------------------------------------------
tar -xzf "$archive" --strip-components=1 -C "$rt" 2>"$T/tar.err" || not_started "$archive does not unpack: $(first "$(cat "$T/tar.err")")"
[ -x "$rt/bin/hub" ] && [ -x "$rt/bin/hubd" ] || not_started "$archive holds no bin/hub and bin/hubd"
build=$(cat "$rt/BUILD" 2>/dev/null)
version=$(printf '%s' "$build" | sed -n 's/^agent-hub \([^ ]*\) (commit \([0-9a-f]*\)).*/\1/p')
commit=$(printf '%s' "$build" | sed -n 's/^agent-hub \([^ ]*\) (commit \([0-9a-f]*\)).*/\2/p')
[ -n "$version" ] || not_started "$archive has no BUILD that names its version and commit"
if [ -n "$from" ]; then
  if ! { mkdir "$old" && tar -xzf "$from" --strip-components=1 -C "$old" 2>"$T/tar.err"; }; then
    not_started "$from does not unpack: $(first "$(cat "$T/tar.err")")"
  fi
  [ -x "$old/bin/hub" ] && [ -x "$old/bin/hubd" ] || not_started "$from holds no bin/hub and bin/hubd"
  old_build=$(cat "$old/BUILD" 2>/dev/null)
  old_version=$(printf '%s' "$old_build" | sed -n 's/^agent-hub \([^ ]*\) (commit \([0-9a-f]*\)).*/\1/p')
  old_commit=$(printf '%s' "$old_build" | sed -n 's/^agent-hub \([^ ]*\) (commit \([0-9a-f]*\)).*/\2/p')
  [ -n "$old_version" ] || not_started "$from has no BUILD that names its version and commit"
  [ "$old_build" != "$build" ] || not_started "$from is the same build as $archive"
  ln -s rt-old "$current" || not_started "cannot link $current"
fi
if [ -n "$import_from" ]; then
  if ! { mkdir "$crt" && mkdir -m 700 "$old_data" && tar -xzf "$import_from" --strip-components=1 -C "$crt" 2>"$T/tar.err"; }; then
    not_started "$import_from does not unpack: $(first "$(cat "$T/tar.err")")"
  fi
  [ -x "$crt/bin/hub" ] && [ -x "$crt/bin/chief" ] || not_started "$import_from holds no bin/hub and bin/chief"
  [ -x "$rt/bin/hubctl" ] || not_started "$archive holds no bin/hubctl, which runs the import"
  old_build=$(cat "$crt/BUILD" 2>/dev/null)
  old_version=$(printf '%s' "$old_build" | sed -n 's/^chief \([^ ]*\) (commit \([0-9a-f]*\)).*/\1/p')
  old_commit=$(printf '%s' "$old_build" | sed -n 's/^chief \([^ ]*\) (commit \([0-9a-f]*\)).*/\2/p')
  [ -n "$old_version" ] || not_started "$import_from has no BUILD that names its version and commit"
fi

# -- where its socket would be, before anything starts ----------------------------------------
# from the config, through `hubd eval`: nothing connects to a socket before this is known
said=$(e hubd eval 'Application.load(:hub); IO.puts("socket=" <> Application.fetch_env!(:hub, :hub_socket))' 2>&1)
where=$(printf '%s\n' "$said" | sed -n 's/^socket=//p' | head -n 1)
case $where in
  "$data/hub.sock") ok socket "follows HUB_HOME: $where" ;;
  "$T"/*) fail socket "under the trial folder but not HUB_HOME's: $where" ;;
  '') not_started "the release did not say where its socket is: $(first "$said")" ;;
  *) not_started "the release would use a socket outside $T: $where" ;;
esac
if [ -n "$from" ]; then
  said=$(eo hubd eval 'Application.load(:hub); IO.puts("socket=" <> Application.fetch_env!(:hub, :hub_socket))' 2>&1)
  where=$(printf '%s\n' "$said" | sed -n 's/^socket=//p' | head -n 1)
  case $where in
    "$data/hub.sock") ok from "the older build's socket follows HUB_HOME too" ;;
    '') not_started "the older release did not say where its socket is: $(first "$said")" ;;
    *) not_started "the older release would use another socket: $where" ;;
  esac
elif [ -n "$import_from" ]; then
  said=$(ec chief eval 'app = if Application.load(:hub) in [:ok, {:error, {:already_loaded, :hub}}], do: :hub, else: :"chief"; Application.load(app); IO.puts("socket=" <> Application.fetch_env!(app, :hub_socket))' 2>&1)
  where=$(printf '%s\n' "$said" | sed -n 's/^socket=//p' | head -n 1)
  case $where in
    "$old_data/hub.sock") ok old.socket "the chief build's socket follows its own CHIEF_HOME: $where" ;;
    '') not_started "the chief release did not say where its socket is: $(first "$said")" ;;
    *) not_started "the chief release would use another socket: $where" ;;
  esac
else
  skip upgrade "skipped (no older agent-hub release)"
fi

# the archive's tar headers: every entry under agent-hub-VERSION/, owner 0 with no names (no login
# name of the packer's travels with it)
if [ ! -f "$checker" ]; then
  fail owners "no rel/check-paths.sh beside this script ($checker)"
elif said=$(sh "$checker" archive "$archive" "agent-hub-$version" 2>&1); then
  ok owners "$(first "$said" | sed 's/^check-paths: //')"
else
  fail owners "$(printf '%s\n' "$said" | sed -n '1,2p' | sed 's/^check-paths: //; s/^ *//' | tr '\n' ' ')"
fi

listeners >"$T/listeners.before"
epmd_before=$(pgrep -x epmd >/dev/null 2>&1 && echo running || echo none)

# -- the launcher --------------------------------------------------------------------------------
execs=$(env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$new_home=$data" \
  "$new_root=$rt" sh -x "$rt/bin/hub" --version 2>&1 | grep '^+ exec' | head -n 1)
case $execs in
  *bin/hubd*) fail launcher "bin/hub goes through bin/hubd: $(first "$execs")" ;;
  *erlexec*) ok launcher "bin/hub execs erlexec itself" ;;
  *) fail launcher "no exec of erlexec in sh -x bin/hub --version: $(first "${execs:-nothing}")" ;;
esac
if help=$(e hub --help 2>&1) && [ -n "$help" ]; then ok help "hub --help runs"; else fail help "hub --help: $(first "$help")"; fi

# -- the setup helpers (the setup round trip, and the old setup of --import-from) -----------------
# es PROGRAM ARGS...: as e, with the stand-ins for claude and codex first on PATH
es() {
  p=$1
  shift
  env -i HOME="$home" PATH="$T/standin:/usr/bin:/bin:/usr/sbin:/sbin" "$new_home=$data" \
    "$new_root=$rt" STANDIN_LOG="$T/standin.log" "$rt/bin/$p" "$@"
}
cs=$home/.claude/settings.json
ct=$home/.codex/config.toml
ch=$home/.codex/hooks.json
rec=$data/hub-setup.json
# the three files and the record: a checksum each, or "absent"
sums() {
  for f in "$cs" "$ct" "$ch" "$rec"; do
    if [ -f "$f" ]; then shasum "$f" | cut -d ' ' -f 1; else echo absent; fi
  done
}
# setup NAME ARGS...: hubctl hub.setup ARGS, its output in $T/setup.NAME.log, its exit in rc,
# what it ran of the stand-ins in $T/standin.NAME.log
setup() {
  n=$1
  shift
  : >"$T/standin.log"
  es hubctl hub.setup "$@" >"$T/setup.$n.log" 2>&1
  rc=$?
  mv "$T/standin.log" "$T/standin.$n.log"
}
# ran_mcp NAME: the step ran a `claude mcp` command
ran_mcp() { grep -q '^claude mcp' "$T/standin.$1.log"; }
# the hub tools allowed in settings.json, and those with an approval in config.toml, sorted
claude_rules() { grep -o '"mcp__hub__[a-z_]*"' "$cs" 2>/dev/null | sed 's/"mcp__hub__\(.*\)"/\1/' | sort | tr '\n' ' ' | sed 's/ $//'; }
codex_rules() { sed -n 's/^\[mcp_servers\.hub\.tools\.\([a-z_]*\)\]$/\1/p' "$ct" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }
# doctor_ok CHECK...: the checks `hub doctor` does not say ok for (empty: all ok)
doctor_ok() {
  es hub doctor >"$T/setup.doctor.log" 2>&1
  for c in "$@"; do
    grep -Eq "^ok +$c " "$T/setup.doctor.log" || printf '%s ' "$c"
  done
}
# a line of the doctor's output for CHECK
doctor_line() { sed -n "s/^[a-z]* *$1 *//p" "$T/setup.doctor.log" | head -n 1; }

# make_standins: the stand-ins for claude and codex in $T/standin; they log their arguments to
# $STANDIN_LOG, and no real one runs
# eco PROGRAM ARGS...: a program of the chief release as a person's shell ran it, through its
# opt link, with the stand-ins and bin/ (Homebrew's bin, where its client is linked) on PATH
eco() {
  p=$1
  shift
  env -i HOME="$home" PATH="$T/standin:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" CHIEF_HOME="$old_data" \
    CHIEF_STABLE_ROOT="$copt" STANDIN_LOG="$T/standin.log" "$copt/bin/$p" "$@"
}
# esb PROGRAM ARGS...: as es, with bin/ on PATH too, as a person's shell after the reinstall
esb() {
  p=$1
  shift
  env -i HOME="$home" PATH="$T/standin:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$new_home=$data" \
    "$new_root=$rt" STANDIN_LOG="$T/standin.log" "$rt/bin/$p" "$@"
}
# the hub's table in config.toml, up to the next table: its keys only
hub_table() { sed -n '/^\[mcp_servers\.hub\]$/,/^\[/p' "$ct" 2>/dev/null | grep -v '^\['; }
# the tools of the tiers of --allow-tools
read_t='agents channel inbox status whoami'
reply_t='agents answer channel hold inbox progress status whoami'
all_t='agents answer ask cancel channel hold inbox note post progress status tell whoami'
make_standins() {
  mkdir -p "$T/standin"
  for s in claude codex; do
    # shellcheck disable=SC2016 # the stand-in's own variables
    printf '#!/bin/sh\necho "%s $*" >>"$STANDIN_LOG"\n[ "$1" = --version ] && echo "%s"\nexit 0\n' \
      "$s" "$([ "$s" = claude ] && echo '2.1.300 (Claude Code)' || echo 'codex-cli 0.174.0')" >"$T/standin/$s"
    chmod 755 "$T/standin/$s"
  done
}

# -- an import from a chief install (--import-from) -----------------------------------------------
if [ -n "$import_from" ]; then
  ec chief start >"$T/old-start.log" 2>&1 &
  old_pid=$!
  old_up=1
  waited=0
  while [ ! -S "$old_data/hub.sock" ] && [ "$waited" -lt "$start_s" ] && alive "$old_pid"; do
    sleep 1
    waited=$((waited + 1))
  done
  if [ ! -S "$old_data/hub.sock" ]; then
    if alive "$old_pid"; then why="no socket after ${start_s} s"; else why="chief start ended without a socket"; fi
    fail old.start "$why: $(first "$(tail -n 3 "$T/old-start.log")")"
    finish 1 red
  fi
  ok old.start "the chief hub ($old_version): the socket after about $waited s"

  make_state ec
  steps=$(cat "$T/steps")
  for name in t-a t-b t-c; do
    [ -s "$old_data/hub/names/$name" ] || steps="$steps; no secret of $name in old-data/hub/names"
  done
  if [ -n "$c1" ] && [ -n "$c2" ] && [ -n "$c3" ] && [ -z "$steps" ]; then
    ok old.state "chief client: call $c1 answered, $c2 open with a note, $c3 held, a line; t-a, t-b, t-c with secrets"
  else
    fail old.state "chief client${steps:-: no call number}"
  fi

  # the old build's own setup, as a person ran it, on a home that has a person's own entries,
  # in the two parts of Homebrew's layout that decide what the import and this build's setup
  # meet: the client it names is `hub` on PATH, bin/hub, a link to the old client (after the
  # reinstall the same path is this build's client), and its links lead through its opt path
  make_standins
  mkdir -p "$home/.claude" "$home/.codex" "$home/.gemini/config" "$home/.config/amp" "$T/bin" "${copt%/*}"
  ln -s "$crt" "$copt"
  ln -s "$copt/bin/hub" "$T/bin/hub"
  printf '%s\n' '{' '  "hooks": {' '    "Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]' '  },' \
    '  "permissions": {"allow": ["Bash(ls:*)"], "deny": ["Bash(rm -rf:*)"]},' '  "model": "opus"' '}' >"$cs"
  printf '%s\n' '{"mcpServers": {"other": {"type": "stdio", "command": "other-mcp", "args": [], "env": {}}}}' \
    >"$home/.claude.json"
  printf '%s\n' '# my own comment' 'model = "o5"' '' '[mcp_servers.other]' 'command = "other-mcp"' '' \
    '[mcp_servers.other.tools.search]' 'approval_mode = "approve"' >"$ct"
  chmod 600 "$ct"
  printf '%s\n' '{"mcpServers": {"other": {"command": "other-mcp"}}}' >"$home/.gemini/config/mcp_config.json"
  printf '%s\n' '{"amp.notifications.enabled": false}' >"$home/.config/amp/settings.json"
  : >"$T/standin.log"
  eco chiefctl hub.setup --hooks --codex --allow-tools >"$T/old-setup.log" 2>&1
  rc=$?
  eco chiefctl hub.setup --antigravity >>"$T/old-setup.log" 2>&1
  rc2=$?
  mv "$T/standin.log" "$T/standin.old-setup.log"
  table=$(hub_table)
  miss=
  printf '%s\n' "$table" | grep -qxF "command = \"$T/bin/hub\"" || miss="$miss Codex's table naming bin/hub,"
  printf '%s\n' "$table" | grep -q '^env_vars = .*"CHIEF_HOME"' || miss="$miss CHIEF_HOME in its env_vars,"
  got_x=$(codex_rules)
  [ "$got_x" = "$reply_t" ] || miss="$miss its approvals (${got_x:-none}),"
  [ "$(claude_rules)" = "$reply_t" ] || miss="$miss Claude Code's rules,"
  grep -qF "\"$T/bin/hub wait-hook\"" "$cs" || miss="$miss Claude Code's hooks naming bin/hub,"
  grep -qF 'codex-hook' "$ch" 2>/dev/null || miss="$miss Codex's hooks,"
  for l in .claude/skills/hub .config/amp/plugins/hub-inbox.ts .gemini/config/skills/hub; do
    case $(readlink "$home/$l") in "$copt"/*) ;; *) miss="$miss the link ~/$l," ;; esac
  done
  grep -qF '"hub"' "$home/.gemini/config/mcp_config.json" || miss="$miss Antigravity's server,"
  if [ "$rc" = 0 ] && [ "$rc2" = 0 ] && [ -z "$miss" ]; then
    ok old.setup "chiefctl hub.setup --hooks --codex --allow-tools, then --antigravity: hooks, Codex's table (CHIEF_HOME in env_vars) with 8 approvals, the links, all naming bin/hub or the opt path"
  else
    fail old.setup "exit $rc and $rc2; missing:${miss:- nothing} ($(first "$(grep -v '^ *$' "$T/old-setup.log" | tail -n 1)"))"
  fi
  # for a reader of a kept folder: the home as the old setup left it
  cp -Rp "$home" "$T/home.old-setup"

  # the import refuses while a hub answers on the old folder's socket
  said=$(ec chief stop 2>&1)
  rc=$?
  waited=0
  while { alive "$old_pid" || [ -n "$(trial_pids "$crt/")" ]; } && [ "$waited" -lt 30 ]; do
    sleep 1
    waited=$((waited + 1))
  done
  if [ "$rc" = 0 ] && [ "$waited" -lt 30 ]; then
    old_up=
    wait "$old_pid" 2>/dev/null
    ok old.stop "chief stop: the chief hub gone after about $waited s"
    # brew uninstall chief, brew install agent-hub: the opt link is gone, and bin/hub is this
    # build's client now
    rm -f "$copt"
    ln -sfn "$rt/bin/hub" "$T/bin/hub"
  else
    fail old.stop "chief stop exit $rc, still running after $waited s: $(first "$said")"
    finish 1 red
  fi

  # the old folder as the import finds it: every entry with its type, mode and size (GNU stat
  # first, then the BSD one), and a checksum of each file
  old_files() {
    (
      cd "$old_data" || exit 1
      find . -mindepth 1 -exec stat -c '%F %a %s %n' {} + 2>/dev/null ||
        find . -mindepth 1 -exec stat -f '%HT %Lp %z %N' {} +
      find . -type f -exec shasum {} +
    ) | sort -k 2
  }
  old_files >"$T/old-data.before"
  in_data() { (cd "$data" && find . -mindepth 1 | sort | tr '\n' ' ' | sed 's/ $//'); }
  data_before=$(in_data)

  e hubctl hub.import_ledger --from "$old_data" --dry-run >"$T/import.dry.log" 2>&1
  rc=$?
  if [ "$rc" = 0 ] && grep -q '^dry run: nothing was written' "$T/import.dry.log" &&
    [ "$(in_data)" = "$data_before" ] && [ ! -e "$data/hub.db" ]; then
    ok import.dry "--dry-run: exit 0, nothing written, data $([ -z "$data_before" ] && echo "still empty" || echo "as before ($data_before)")"
  else
    fail import.dry "--dry-run: exit $rc; data: ${data_before:-empty} before, $(in_data) after; $(first "$(tail -n 2 "$T/import.dry.log" | tr '\n' ' ')")"
  fi

  e hubctl hub.import_ledger --from "$old_data" >"$T/import.log" 2>&1
  rc=$?
  imported=$(grep -m 1 '^imported: ' "$T/import.log")
  normalized=$(grep -m 1 '^normalized: ' "$T/import.log")
  miss=
  [ -f "$data/hub.db" ] || miss="$miss hub.db,"
  [ -f "$data/hub.db.build" ] || miss="$miss hub.db.build,"
  for name in t-a t-b t-c; do [ -f "$data/hub/names/$name" ] || miss="$miss hub/names/$name,"; done
  if [ "$rc" = 0 ] && [ -n "$imported" ] && [ -z "$miss" ]; then
    ok import "exit 0, $(first "$imported")"
  else
    # its message and first reason, without the release's prefix
    why=$(sed -n '/hub\.import_ledger: /,$p' "$T/import.log" | sed 's/^.*hub\.import_ledger: /hub.import_ledger: /; s/^ *//' | head -n 2 | tr '\n' ' ')
    fail import "exit $rc$([ -z "$miss" ] || echo "; not in data:${miss%,}"); $(first "${why:-$(tail -n 2 "$T/import.log" | tr '\n' ' ')}")"
    finish 1 red
  fi
  # a chief release holds chief proper's retired migrations: the copy without them shows that
  # normalization ran
  retired=$(printf '%s\n' "$normalized" | sed -n 's/.*retired migration versions removed: \([0-9][0-9]*\).*/\1/p')
  if [ -z "$normalized" ]; then
    fail normalized "no normalized: line: $(first "$(tail -n 1 "$T/import.log")")"
  elif [ "${retired:-0}" -gt 0 ]; then
    ok normalized "$(first "$normalized")"
  else
    fail normalized "no retired migration version removed from a chief database: $(first "$normalized")"
  fi
  tmp_left=$(find "$T/tmp" -mindepth 1 -maxdepth 1 | sed 's|.*/||' | tr '\n' ' ')
  [ -z "$tmp_left" ] || fail import "left in its TMPDIR: $tmp_left"

  old_files >"$T/old-data.after"
  if cmp -s "$T/old-data.before" "$T/old-data.after"; then
    ok old.kept "old-data as before the import: $(find "$old_data" -mindepth 1 | grep -c .) entries of the same type, mode and size, $(find "$old_data" -type f | grep -c .) files byte for byte, none added"
  else
    fail old.kept "old-data changed: $(diff "$T/old-data.before" "$T/old-data.after" | sed -n 's/^[<>] .* \.\//\.\//p' | sort -u | tr '\n' ' ')"
  fi

  # a chief build from before `hub stats` (pre.35) gives no count: read it from its database,
  # stopped and whole (no -wal left), without writing anything beside it
  count_from=stats
  if [ -z "$count0" ] && [ ! -s "$old_data/chief.db-wal" ]; then
    count0=$(sqlite3 -readonly "file:$old_data/chief.db?immutable=1" "select count(*) from hub_calls where status != 'said'" 2>/dev/null)
    count_from=database
  fi
fi

# -- the hub ---------------------------------------------------------------------------------------
if [ -n "$from" ]; then
  eo hubd start >"$T/start.log" 2>&1 &
else
  e hubd start >"$T/start.log" 2>&1 &
fi
hub_pid=$!
hub_up=1
waited=0
while [ ! -S "$data/hub.sock" ] && [ "$waited" -lt "$start_s" ] && alive "$hub_pid"; do
  sleep 1
  waited=$((waited + 1))
done
if [ ! -S "$data/hub.sock" ]; then
  if alive "$hub_pid"; then why="no socket after ${start_s} s"; else why="hubd start ended without a socket"; fi
  fail start "$why: $(first "$(tail -n 3 "$T/start.log")")"
  finish 1 red
fi
if [ -n "$from" ]; then
  ok start "the older hub ($old_version): the socket after about $waited s"
elif [ -n "$import_from" ]; then
  ok start "this build on the imported data folder: the socket after about $waited s"
else
  ok start "the socket after about $waited s"
fi

# -- after the import (--import-from) -------------------------------------------------------------
if [ -n "$import_from" ]; then
  mine=$(for f in "$rt"/lib/hub-*/priv/repo/migrations/*.exs; do [ -e "$f" ] && basename "$f" | sed 's/_.*//'; done | sort -u)
  have=$(sqlite3 -readonly "$data/hub.db" 'select version from schema_migrations' 2>&1 | sort -u)
  missing=$(printf '%s\n' "$mine" | grep -vxF -f /dev/fd/3 3<<EOF
$have
EOF
)
  # normalized: no version but this build's, and none of chief proper's tables
  extra=$(printf '%s\n' "$have" | grep -vxF -f /dev/fd/3 3<<EOF
$mine
EOF
)
  old_tables=$(sqlite3 -readonly "$data/hub.db" "select name from sqlite_master where type = 'table' and name in ('agents', 'runs', 'turns', 'jobs', 'messages')" 2>&1 | tr '\n' ' ')
  baks=$(for f in "$data"/hub.db.*.bak; do [ -e "$f" ] && basename "$f"; done | tr '\n' ' ')
  if [ -z "$mine" ]; then
    fail migrations "no migrations in $rt/lib/hub-*/priv/repo/migrations"
  elif [ -n "$missing" ]; then
    fail migrations "not in the imported database: $(printf '%s' "$missing" | tr '\n' ' ') ($(first "$have"))"
  elif [ -n "$extra" ]; then
    fail migrations "versions in the imported database that this build does not have: $(printf '%s' "$extra" | tr '\n' ' ')"
  elif [ -n "$old_tables" ]; then
    fail migrations "chief proper's tables still in the imported database: $old_tables"
  elif [ -n "$baks" ]; then
    fail migrations "all in the imported database, yet the start copied it: $baks"
  else
    ok migrations "the imported database has exactly the $(printf '%s\n' "$mine" | grep -c .) of this build, none of chief proper's tables; the start copied nothing"
  fi

  bad=
  for name in t-a t-b t-c; do
    cmp -s "$old_data/hub/names/$name" "$data/hub/names/$name" || bad="$bad $name differs,"
    [ "$(modes "$data/hub/names/$name")" = "600 " ] || bad="$bad $name is $(modes "$data/hub/names/$name"),"
  done
  [ "$(modes "$data/hub/names")" = "700 " ] || bad="$bad the folder is $(modes "$data/hub/names"),"
  said=$(e hub --as t-c inbox 2>&1) || bad="$bad t-c does not attach: $(first "$said"),"
  if [ -z "$bad" ]; then
    ok names "t-a, t-b, t-c: the secrets byte for byte (0600, folder 0700); t-c attaches with its own"
  else
    fail names "${bad# }"
  fi

  # the note on the open call and the line to t-b, made in the chief install
  noted=$(e hub --as t-a status "${c2:-0}" 2>&1)
  lines=$(e hub --as t-b inbox 2>&1)
  if printf '%s' "$noted" | grep -q "note $up" && printf '%s' "$lines" | grep -q "line $up"; then
    ok notes "call $c2's note in its status; t-c's line in t-b's inbox"
  else
    printf '%s' "$noted" | grep -q "note $up" || fail notes "status $c2 has no note: $(first "$noted")"
    printf '%s' "$lines" | grep -q "line $up" || fail notes "t-b's inbox has no line from t-c: $(first "$lines")"
  fi

  if said=$(printf 'answer-2 %s\n' "$up" | e hub --as t-b answer "${c2:-0}" - 2>&1) &&
    e hub --as t-a inbox 2>&1 | grep -q "answer-2 $up"; then
    ok open "call $c2, open in the chief install, answered after the import; the answer reached t-a"
  else
    fail open "call ${c2:-?}: $(first "$said")"
  fi
  status1b=$(e hub --as t-a status "${c1:-0}" 2>&1)
  status3=$(e hub --as t-a status "${c3:-0}" 2>&1)
  for want in "answered $up" "answer-1 $up"; do
    printf '%s' "$status1" | grep -q "$want" || fail kept "status $c1 in the chief install had no $want"
    printf '%s' "$status1b" | grep -q "$want" || fail kept "status $c1 after the import has no $want: $(first "$status1b")"
  done
  printf '%s' "$status3" | grep -q "a person decides $up" || fail kept "status $c3 after the import has no hold: $(first "$status3")"
  grep -q '^kept ' "$summary" || ok kept "call $c1 reads as before (request, answer); call $c3 still held"
  count1=$(requests e)
  if [ -n "$count0" ] && [ "$count0" -ge 3 ] && [ "$count0" = "$count1" ]; then
    if [ "$count_from" = stats ]; then
      ok counts "hub stats: $count1 requests in the chief install and after the import"
    else
      ok counts "$count1 requests in the chief install (its database: that build has no hub stats) and in hub stats after the import"
    fi
  else
    fail counts "hub stats: ${count0:-?} requests in the chief install, ${count1:-?} after the import"
  fi

  # this build's setup on the home the old one set up, after the import and the first start,
  # with the same line the person ran before (as docs/coming-from-chief.md says), then
  # --antigravity, whose skill link the start does not make again
  : >"$T/standin.log"
  esb hubctl hub.setup --hooks --codex --allow-tools >"$T/setup-old.log" 2>&1
  rc=$?
  esb hubctl hub.setup --antigravity >>"$T/setup-old.log" 2>&1
  rc2=$?
  mv "$T/standin.log" "$T/standin.setup-old.log"
  table=$(hub_table)
  env_vars=$(printf '%s\n' "$table" | grep '^env_vars = ')
  if [ "$rc" = 0 ] && [ -n "$table" ] && printf '%s' "$env_vars" | grep -q '"HUB_HOME"' &&
    ! printf '%s' "$env_vars" | grep -q 'CHIEF_HOME'; then
    ok setup.codex "this build's Codex table ($(printf '%s\n' "$table" | grep '^command = ' | cut -c 1-80)), HUB_HOME in env_vars, not CHIEF_HOME; the setup line exits 0"
  else
    fail setup.codex "the setup line exit $rc; env_vars: ${env_vars:-none}; $(first "$(grep -m 1 -e 'changed nothing' -e refuse "$T/setup-old.log")")"
  fi

  got_c=$(claude_rules)
  got_x=$(codex_rules)
  if [ "$got_c" = "$reply_t" ] && [ "$got_x" = "$reply_t" ]; then
    ok setup.allow "the person's --allow-tools: the 8 reply and read tools, in settings.json and as Codex approvals"
  else
    fail setup.allow "settings.json: ${got_c:-none}; config.toml: ${got_x:-none}; want: $reply_t"
  fi

  bad=
  for l in .claude/skills/hub .config/amp/plugins/hub-inbox.ts .gemini/config/skills/hub; do
    to=$(readlink "$home/$l")
    case $to in "$rt"/*) [ -e "$home/$l" ] || bad="$bad ~/$l leads nowhere," ;; *) bad="$bad ~/$l -> ${to:-none}," ;; esac
  done
  if [ "$rc2" = 0 ] && [ -z "$bad" ]; then
    ok setup.links "the skill links and the Amp plugin lead into this install"
  else
    fail setup.links "setup --antigravity exit $rc2;${bad:- the links are right}"
  fi

  # what still names the old install: its root, its control command, its data folder, its
  # variables; ~/.local/chief is left on purpose (a pre.14 client link of the old hub's; the
  # import names its rm line)
  old_names="$crt|$copt|chiefctl|$old_data|CHIEF_HOME|CHIEF_STABLE_ROOT"
  named=$(cd "$home" && find . -path ./.local/chief -prune -o -type f -print | sort | while IFS= read -r f; do
    grep -qE "$old_names" "$f" && printf '%s ' "${f#./}"
  done)
  links=$(cd "$home" && find . -path ./.local/chief -prune -o -type l -print | sort | while IFS= read -r f; do
    t=$(readlink "$f")
    if [ "${t#"$crt"/}" != "$t" ] || [ "${t#"$copt"/}" != "$t" ] || [ "${t#"$old_data"/}" != "$t" ]; then printf '%s ' "${f#./}"; fi
  done)
  named=${named% }
  links=${links% }
  kept=
  [ ! -e "$home/.local/chief" ] || kept=" (left on purpose: ~/.local/chief, $(grep -c 'rm -rf ~/.local/chief' "$T/import.log") rm line in the import's output)"
  if [ -z "$named$links" ]; then
    ok setup.names "no file or link in the home names the old install$kept"
  else
    fail setup.names "still naming the old install:${named:+ files: $named}${links:+ links: $links}"
  fi

  # the person's own entries, each byte for byte where it was
  lost=
  for w in '{"type": "command", "command": "say done"}' '"Bash(ls:*)"' '"deny": ["Bash(rm -rf:*)"]' '"model": "opus"'; do
    grep -qF "$w" "$cs" || lost="$lost settings.json $w,"
  done
  grep -qF '"other": {"type": "stdio", "command": "other-mcp"' "$home/.claude.json" || lost="$lost .claude.json's other server,"
  for w in '# my own comment' 'model = "o5"' '[mcp_servers.other]' 'command = "other-mcp"' '[mcp_servers.other.tools.search]' 'approval_mode = "approve"'; do
    grep -qxF "$w" "$ct" || lost="$lost config.toml $w,"
  done
  grep -qF '"other-mcp"' "$home/.gemini/config/mcp_config.json" || lost="$lost mcp_config.json's other server,"
  grep -qF '"amp.notifications.enabled": false' "$home/.config/amp/settings.json" || lost="$lost Amp's setting,"
  if [ -z "$lost" ]; then
    ok setup.own "the person's entries in settings.json, .claude.json, config.toml, mcp_config.json and Amp's settings, byte for byte"
  else
    fail setup.own "changed or gone:${lost%,}"
  fi

  # the setup round trip below starts from a home and a data folder without a setup, as
  # without --import-from: this stage's home and the setup record are moved aside
  mv "$home" "$T/home.setup-old" && mkdir -m 700 "$home"
  [ ! -f "$rec" ] || mv "$rec" "$T/hub-setup.json.setup-old"
fi

# -- an upgrade from the older build (--from) ----------------------------------------------------
if [ -n "$from" ]; then
  make_state eo
  mail_root=$current
  before_person "$old_version"
  step "inbox t-d" eo hub --as t-d inbox >/dev/null
  (eo hub --as t-d next >"$T/next.out" 2>&1) &
  next_pid=$!
  # the older hub lists t-d as waiting: its next is connected, before the files are replaced
  waited=0
  listening=
  while [ "$waited" -lt 40 ] && alive "$next_pid"; do
    if eo hub agents --json 2>/dev/null | tr -d ' \n' | tr '{' '\n' | grep '"name":"t-d"' | grep -q '"listening":"waiting"'; then
      listening=1
      break
    fi
    sleep 0.5
    waited=$((waited + 1))
  done
  steps=$(cat "$T/steps")
  [ -n "$listening" ] || steps="$steps; t-d's next is not listed as waiting: $(first "$(cat "$T/next.out")")"
  if [ -n "$c1" ] && [ -n "$c2" ] && [ -n "$c3" ] && [ -z "$steps" ]; then
    ok state "older client: call $c1 answered, $c2 open with a note, $c3 held, a line; t-d waits in next"
  else
    fail state "older client${steps:-: no call number}"
  fi

  # the new build in its place, the older one's folder gone, as brew upgrade leaves them
  ln -sfn rt "$current" && mv "$old" "$gone"
  waited=0
  running=
  while [ "$waited" -lt "$handover_s" ]; do
    running=$(e hub --version 2>/dev/null | sed -n 2p)
    case $running in *"agent-hub $version (commit $commit"*) break ;; esac
    alive "$hub_pid" || break
    sleep 2
    waited=$((waited + 2))
  done
  case $running in
    *"agent-hub $version (commit $commit"*)
      ok handover "the hub restarted on $version by itself after about $waited s"
      mail_root=$rt
      after_person "$old_version"
      ;;
    *)
      if alive "$hub_pid"; then why="not on the new build after $handover_s s"; else why="the start wrapper ended"; fi
      fail handover "$why: $(first "${running:-no hub}"); $(first "$(tail -n 2 "$T/start.log")")"
      finish 1 red
      ;;
  esac

  mine=$(for f in "$rt"/lib/hub-*/priv/repo/migrations/*.exs; do basename "$f" | sed 's/_.*//'; done | sort -u)
  theirs=$(for f in "$gone"/lib/*/priv/repo/migrations/*.exs; do basename "$f" | sed 's/_.*//'; done | sort -u)
  have=$(sqlite3 -readonly "$data/hub.db" 'select version from schema_migrations' 2>&1 | sort -u)
  missing=$(printf '%s\n' "$mine" | grep -vxF -f /dev/fd/3 3<<EOF
$have
EOF
)
  added=$(printf '%s\n' "$mine" | grep -cvxF -f /dev/fd/3 3<<EOF
$theirs
EOF
)
  if [ -z "$mine" ]; then
    fail migrations "no migrations in $rt/lib/hub-*/priv/repo/migrations"
  elif [ -n "$missing" ]; then
    fail migrations "not in the database: $(printf '%s' "$missing" | tr '\n' ' ') ($(first "$have"))"
  else
    ok migrations "all $(printf '%s\n' "$mine" | grep -c .) in the database, $added of them new since $old_version"
  fi

  copy="$data/hub.db.$old_version-$(printf '%.7s' "$old_commit").bak"
  if [ "$added" = 0 ]; then
    # nothing to migrate: the hub copies nothing, and nothing needs a way back
    made=$(for f in "$data"/hub.db.*.bak; do [ -e "$f" ] && basename "$f"; done | tr '\n' ' ')
    if [ -z "$made" ]; then ok copy "no new migration since $old_version: no copy, none needed"; else fail copy "no new migration, yet copies: $made"; fi
  elif [ ! -f "$copy" ]; then
    fail copy "no $(basename "$copy"): $(for f in "$data"/hub.db.*.bak; do [ -e "$f" ] && basename "$f"; done | tr '\n' ' ')"
  elif ! grep -qF "copied the database to $copy before migrating" "$T/start.log" "$data/logs/hub.log" 2>/dev/null; then
    fail copy "$(basename "$copy") is there, but no line says so"
  else
    ok copy "$(basename "$copy"), and the hub said so"
  fi

  if said=$(printf 'answer-2 %s\n' "$up" | e hub --as t-b answer "${c2:-0}" - 2>&1) &&
    e hub --as t-a inbox 2>&1 | grep -q "answer-2 $up"; then
    ok open "call $c2, open before the handover, answered after it; the answer reached t-a"
  else
    fail open "call ${c2:-?}: $(first "$said")"
  fi
  status1b=$(e hub --as t-a status "${c1:-0}" 2>&1)
  status3=$(e hub --as t-a status "${c3:-0}" 2>&1)
  for want in "answered $up" "answer-1 $up"; do
    printf '%s' "$status1" | grep -q "$want" || fail kept "status $c1 before the handover had no $want"
    printf '%s' "$status1b" | grep -q "$want" || fail kept "status $c1 after the handover has no $want: $(first "$status1b")"
  done
  printf '%s' "$status3" | grep -q "a person decides $up" || fail kept "status $c3 after the handover has no hold: $(first "$status3")"
  grep -q '^kept ' "$summary" || ok kept "call $c1 reads as before (request, answer); call $c3 still held"
  count1=$(requests e)
  if [ -n "$count0" ] && [ "$count0" -ge 3 ] && [ "$count0" = "$count1" ]; then ok counts "hub stats: $count1 requests before and after"; else fail counts "hub stats: ${count0:-?} requests before, ${count1:-?} after"; fi

  sent=$(printf 'for the older client %s\n' "$up" | e hub --as t-a ask t-d - 2>&1)
  waited=0
  while alive "$next_pid" && [ "$waited" -lt 60 ]; do
    sleep 1
    waited=$((waited + 1))
  done
  if grep -q "for the older client $up" "$T/next.out" 2>/dev/null; then
    ok "old client" "a hub next of $old_version, waiting since before the handover, got a request sent after it"
  else
    fail "old client" "the older hub next has not got it after $waited s ($(first "$sent")): $(first "$(tail -n 2 "$T/next.out")")"
  fi
  if alive "$next_pid"; then
    for p in $(ps -axo pid=,ppid= | awk -v b="$next_pid" '$2 == b { print $1 }') "$next_pid"; do kill "$p" 2>/dev/null; done
  fi
  wait "$next_pid" 2>/dev/null
fi

out=$(e hub --version 2>&1)
named=$(printf '%s\n' "$out" | grep -c "agent-hub $version (commit $commit")
if [ "$named" -ge 2 ]; then ok version "both lines name $version and $commit"; else fail version "$(printf '%s' "$out" | tr '\n' '|')"; fi

out=$(e hub doctor 2>&1)
rc=$?
counts=$(printf '%s\n' "$out" | tail -n 1)
if [ "$rc" = 0 ]; then ok doctor "$counts"; else fail doctor "exit $rc: $counts; $(printf '%s\n' "$out" | grep '^fail' | head -n 2 | tr '\n' ' ')"; fi

# a request with a text of its own: it must not reach the log file
base=$(requests e)
mark="trial-text-$$-$(date +%s)"
e hub --as t-b inbox >/dev/null 2>&1
asked=$(printf 'first line %s\nsecond line %s\n' "$mark" "$mark" | e hub --as t-a ask t-b - 2>&1)
n=$(printf '%s\n' "$asked" | sed -n 's/^call \([0-9][0-9]*\) sent.*/\1/p' | head -n 1)
if [ -z "$n" ]; then
  fail trip "the ask: $(first "$asked")"
else
  ordinary_mail "$n" "first line $mark"
  got=$(e hub --as t-b inbox 2>&1)
  printf '%s' "$got" | grep -q "second line $mark" || fail trip "t-b's inbox does not show call $n: $(first "$got")"
  said=$(printf 'answer %s\n' "$mark" | e hub --as t-b answer "$n" - 2>&1) || fail trip "the answer: $(first "$said")"
  got=$(e hub --as t-a inbox 2>&1)
  for want in "answer $mark" "first line $mark" request_bytes request_cut; do
    printf '%s' "$got" | grep -q "$want" || fail trip "t-a's inbox has no $want: $(first "$got")"
  done
  got=$(e hub --as t-a status "$n" 2>&1)
  printf '%s' "$got" | grep -q "second line $mark" || fail trip "status $n does not show the whole request: $(first "$got")"
  grep -q '^trip ' "$summary" || ok trip "call $n: asked, shown, answered, the answer back, the whole request in status"
fi

for args in "" --all --json; do
  # shellcheck disable=SC2086 # no option, or one
  out=$(e hub agents $args 2>&1) || { fail agents "hub agents $args: $(first "$out")"; continue; }
  if [ "$args" = --json ] && ! printf '%s' "$out" | grep -q left_out; then fail agents "--json has no left_out"; fi
done
grep -q '^agents ' "$summary" || ok agents "hub agents, --all and --json (left_out)"

out=$(e hub stats --json 2>&1)
rc=$?
want=$((${base:-0} + 1))
if [ "$rc" != 0 ]; then
  fail stats "exit $rc: $(first "$out")"
elif printf '%s' "$out" | tr -d ' \n' | grep -q "\"requests\":{[^}]*\"total\":${want}[,}]"; then
  ok stats "the one request counted"
else
  fail stats "no count of $want requests: $(printf '%s' "$out" | tr -d '\n' | cut -c 1-150)"
fi

person_mail

# clients that stay: no cookie, no node name, no TCP listener
for cmd in mcp next; do
  if [ "$cmd" = mcp ]; then
    (sleep 30 | e hub --as t-m mcp >/dev/null 2>&1) &
  else
    (e hub --as t-c next >/dev/null 2>&1) &
  fi
  bg=$!
  pid=
  tries=0
  while [ -z "$pid" ] && [ "$tries" -lt 20 ]; do
    # the runtime itself, once bin/hub has execed it
    pid=$(ps -axww -o pid=,args= | TRIAL_RT="$rt/erts-" TRIAL_CMD=" $cmd " awk 'index($0, ENVIRON["TRIAL_RT"]) && index($0 " ", ENVIRON["TRIAL_CMD"]) { print $1; exit }')
    [ -n "$pid" ] || sleep 1
    tries=$((tries + 1))
  done
  if [ -z "$pid" ]; then
    fail clients "no running hub $cmd to look at"
  else
    args=$(ps -ww -o args= -p "$pid" 2>/dev/null)
    net=$(lsof -nP -a -p "$pid" -i 2>/dev/null | awk 'NR > 1' | head -n 1)
    case $args in
      *-setcookie* | *" -sname "* | *" -name "*) fail clients "hub $cmd has a cookie or a node name: $(first "$args")" ;;
    esac
    [ -z "$net" ] || fail clients "hub $cmd has a network socket: $net"
  fi
  # the listeners of the trial's own processes, while they run
  tl=$(trial_listeners)
  [ -z "$tl" ] || fail listeners "the trial listens on TCP: $(printf '%s\n' "$tl" | by_program)"
  for p in $(ps -axww -o pid=,ppid= | awk -v b="$bg" '$2 == b { print $1 }') "$bg"; do kill "$p" 2>/dev/null; done
  [ -z "$pid" ] || kill "$pid" 2>/dev/null
  wait "$bg" 2>/dev/null
done
grep -q '^clients ' "$summary" || ok clients "hub mcp and hub next: no cookie, no node name, no TCP socket"

# The older next above tests compatibility. Here the clients under test are this build's,
# even without --from. Leave the hub and the sender their own unmoved copy (also for cleanup).
probe=$T/preload
clients=$probe/rt
if ! mkdir "$probe" || ! cp -Rp "$rt" "$clients" || ! ln -s /usr/bin/perl "$probe/claude"; then
  fail preload "cannot make the client release and its stand-in sessions"
  finish 1 red
fi
: >"$probe/next.in"
printf '%s\n' '{"session_id":"trial-hook","hook_event_name":"Stop","stop_hook_active":false}' >"$probe/wait-hook.in"
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"inbox","arguments":{"wait_seconds":120}}}' >"$probe/mcp.in"

# As in wait_hook_test.exs: Perl named claude, detached so an agent running the trial is
# never an outer session. Keep MCP stdin open until its reply; EOF ends the server. Both
# the stand-ins and clients run from paths under T, so trial_pids covers an interrupted run.
for cmd in next mcp wait-hook; do
  env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$T/tmp" HUB_HOME="$data" \
    HUB_STABLE_ROOT="$clients" CLAUDE_CODE_ENTRYPOINT=cli HUB_HOOK_DEBUG="$probe/hook.log" \
    "$probe/claude" -MPOSIX=setsid -MIPC::Open2 -e '
      my $file = shift;
      defined(my $pid = fork) or die "fork: $!";
      exit 0 if $pid;
      setsid() or die "setsid: $!";
      if ($ARGV[-1] eq "mcp") {
        my $mcp = open2(my $out, my $in, @ARGV);
        $| = 1;
        print $in scalar <STDIN>;
        print scalar <$out>;
        print $in $_ while <STDIN>;
        print scalar <$out>;
        close $in;
        waitpid($mcp, 0);
      } else {
        system(@ARGV);
      }
      my $rc = ($? & 127) ? 128 + ($? & 127) : $? >> 8;
      open(my $f, ">", "$file.rc") or die; print $f $rc;
    ' "$probe/$cmd" "$clients/bin/hub" --as "t-$cmd" "$cmd" <"$probe/$cmd.in" >"$probe/$cmd.out" 2>"$probe/$cmd.err" || {
      fail preload "cannot start the stand-in for hub $cmd: $(first "$(cat "$probe/$cmd.err")")"
      finish 1 red
    }
done

# Require all three waits in one snapshot, not just three running processes.
waited=0
ready=
missing=
while [ "$waited" -lt 40 ]; do
  if e hub agents --json >"$probe/agents.json" 2>"$probe/agents.err" &&
    missing=$(/usr/bin/perl -MJSON::PP -0777 -e '
      my %waits = map { $_->{name} => 1 } grep { $_->{listening} eq "waiting" } @{decode_json(<>)->{endpoints}};
      print join " ", grep { !$waits{$_} } qw(t-next t-mcp t-wait-hook);
    ' "$probe/agents.json" 2>>"$probe/agents.err") && [ -z "$missing" ]; then
    ready=1
    break
  fi
  [ ! -s "$probe/next.rc" ] && [ ! -s "$probe/mcp.rc" ] && [ ! -s "$probe/wait-hook.rc" ] || break
  sleep 0.5
  waited=$((waited + 1))
done
if [ -z "$ready" ]; then
  fail preload "not waiting: ${missing:-no snapshot}; $(first "$(cat "$probe"/*.err "$probe/hook.log" 2>/dev/null)")"
  finish 1 red
fi
tl=$(trial_listeners)
[ -z "$tl" ] || fail listeners "the trial listens on TCP: $(printf '%s\n' "$tl" | by_program)"
if ! mv "$clients" "$probe/gone" || [ -e "$clients" ]; then
  fail preload "cannot move the waiting clients' release away"
  finish 1 red
fi
for cmd in next mcp wait-hook; do
  sent=$(printf 'after move %s %s\n' "$cmd" "$up" | e hub --as t-a ask "t-$cmd" - 2>&1) || {
    fail preload "ask t-$cmd: $(first "$sent")"
    finish 1 red
  }
done
waited=0
while [ "$waited" -lt 120 ]; do
  if [ -s "$probe/next.rc" ] && [ -s "$probe/mcp.rc" ] && [ -s "$probe/wait-hook.rc" ]; then break; fi
  sleep 0.5
  waited=$((waited + 1))
done
for cmd in next mcp wait-hook; do
  rc=$(cat "$probe/$cmd.rc" 2>/dev/null)
  text="after move $cmd $up"
  case $cmd in
    next) [ "$rc" = 0 ] && grep -F "$text" "$probe/next.out" | grep -q '"answer_with"' ;;
    mcp) [ "$rc" = 0 ] && grep -F "$text" "$probe/mcp.out" | grep -E '"id": *2[,}]' | grep -q '"isError": *false' ;;
    wait-hook) [ "$rc" = 2 ] && grep -F "$text" "$probe/wait-hook.err" | grep -q '"answer_with"' ;;
  esac || fail preload "hub $cmd after the move: exit ${rc:-timeout}, expected its full request: $(first "$(cat "$probe/$cmd.err" "$probe/$cmd.out")")"
done
if grep -q '^preload ' "$summary"; then finish 1 red; fi
ok preload "this build's hub next, hub mcp inbox and hub wait-hook (exit 2) got requests sent after their release folder moved"

# what each hook answers when there is nothing to say: Codex's nothing, Antigravity's `{}`
for hook in codex-hook:'' antigravity-hook:'{}'; do
  want=${hook#*:}
  hook=${hook%%:*}
  out=$(printf '{}' | e hub "$hook" 2>&1)
  rc=$?
  [ "$rc" = 0 ] && [ "$out" = "$want" ] || fail hooks "$hook on '{}': exit $rc, $(first "${out:-no output}")"
done
grep -q '^hooks ' "$summary" || ok hooks "on '{}' codex-hook exits 0 with no output, antigravity-hook with {}"

# -- the setup round trip ------------------------------------------------------------------------
if [ -n "$no_setup" ]; then
  skip setup "left out (--no-setup)"
else
  (cd "$home" && find . -mindepth 1 | sort) >"$T/home.before"
  mkdir -p "$home/.claude" "$home/.codex"
  make_standins
  printf '%s\n' '{' '  "hooks": {' '    "Stop": [' \
    '      {"hooks": [{"type": "command", "command": "say done"}]}' '    ]' '  },' \
    '  "permissions": {"allow": ["Bash(ls:*)"]},' '  "model": "opus"' '}' >"$cs"
  printf '%s\n' '# my own comment' 'model = "o5"' '' '[mcp_servers.other]' 'command = "other-mcp"' >"$ct"
  chmod 600 "$ct"
  cp -p "$cs" "$T/settings.before"
  cp -p "$ct" "$T/config.before"
  modes_before=$(modes "$cs" "$ct")
  before=$(sums)

  setup dry --hooks --codex --dry-run
  if [ "$rc" = 0 ] && [ "$(sums)" = "$before" ] && [ ! -e "$home/.claude/skills/hub" ] && ! ran_mcp dry &&
    [ ! -e "$ch" ] && [ ! -e "$rec" ]; then
    ok setup.dry "--hooks --codex --dry-run: exit 0, nothing written, no claude mcp run"
  else
    fail setup.dry "--hooks --codex --dry-run: exit $rc; $( [ "$(sums)" = "$before" ] || echo 'a file changed; ')$(! ran_mcp dry || echo 'ran claude mcp; ')$(first "$(cat "$T/setup.dry.log")")"
  fi

  setup real --hooks --codex
  miss=
  grep -qF "\"$rt/bin/hub wait-hook\"" "$cs" || miss="$miss Claude Code's wait-hook,"
  grep -qF '"--rearm"' "$cs" || miss="$miss the --rearm hooks,"
  grep -qxF '[mcp_servers.hub]' "$ct" && grep -qxF "command = \"$rt/bin/hub\"" "$ct" || miss="$miss Codex's [mcp_servers.hub],"
  grep -qF "\"$rt/bin/hub codex-hook\"" "$ch" 2>/dev/null || miss="$miss Codex's hooks,"
  [ "$(readlink "$home/.claude/skills/hub")" = "$rt/skills/hub" ] && [ -f "$rt/skills/hub/SKILL.md" ] || miss="$miss the skill link,"
  grep -qxF "claude mcp add --scope user hub -- $rt/bin/hub mcp --harness claude" "$T/standin.real.log" ||
    miss="$miss the claude mcp add line,"
  if [ "$rc" = 0 ] && [ -z "$miss" ] && [ -f "$rec" ]; then
    ok setup "--hooks --codex: hooks, Codex's table and hooks, the skill link, claude mcp add, all naming rt/bin/hub"
  else
    fail setup "--hooks --codex: exit $rc; missing:${miss:- the record} ($(first "$(cat "$T/setup.real.log")"))"
  fi
  cp "$cs" "$T/settings.set"
  cp "$ct" "$T/config.set"
  set_sums=$(sums)

  own=
  grep -qF '"command": "say done"' "$cs" || own="$own the Stop hook,"
  grep -qF '"Bash(ls:*)"' "$cs" || own="$own the permission,"
  grep -qF '"model": "opus"' "$cs" || own="$own the model,"
  # setup appends to config.toml: what was there is its start, byte for byte
  head -c "$(wc -c <"$T/config.before")" "$ct" | cmp -s - "$T/config.before" || own="$own config.toml's start,"
  if [ -z "$own" ]; then ok setup.own "the person's hook, permission and setting, and config.toml's start, kept"; else fail setup.own "lost:$own"; fi

  bad=$(doctor_ok claude.skill claude.hooks codex.mcp codex.hooks)
  if [ -z "$bad" ]; then ok setup.doc "hub doctor: ok for claude.skill, claude.hooks, codex.mcp, codex.hooks"; else fail setup.doc "hub doctor not ok for: $bad"; fi

  setup again --hooks --codex
  if [ "$rc" = 0 ] && [ "$(sums)" = "$set_sums" ]; then ok setup.2nd "a second run: exit 0, no byte changed"; else fail setup.2nd "a second run: exit $rc, the files or the record changed"; fi

  setup allowdry --hooks --codex --allow-tools --dry-run
  if [ "$rc" = 0 ] && [ "$(sums)" = "$set_sums" ] && grep -qF 'mcp__hub__answer' "$T/setup.allowdry.log" && ! ran_mcp allowdry; then
    ok allow.dry "--allow-tools --dry-run: names the rules, writes nothing, no claude mcp run"
  else
    fail allow.dry "--allow-tools --dry-run: exit $rc; $(first "$(cat "$T/setup.allowdry.log")")"
  fi

  said=
  bad_tiers=
  for tier in :"$reply_t" =all:"$all_t" =read:"$read_t"; do
    want=${tier#*:}
    tier=${tier%%:*}
    setup "allow$tier" --hooks --codex "--allow-tools$tier"
    n=$(printf '%s\n' $want | grep -c .)
    got_c=$(claude_rules)
    got_x=$(codex_rules)
    bad=$(doctor_ok claude.allow codex.allow)
    if [ "$rc" != 0 ] || [ "$got_c" != "$want" ] || [ "$got_x" != "$want" ] || [ -n "$bad" ] ||
      ! grep -q '"claude_allow"' "$rec" || ! grep -q '"codex_allow"' "$rec" ||
      ! doctor_line claude.allow | grep -qF "($n rules" || ! doctor_line codex.allow | grep -qF "($n approvals"; then
      bad_tiers="$bad_tiers --allow-tools$tier (exit $rc; settings.json: ${got_c:-none}; config.toml: ${got_x:-none}; doctor: $(doctor_line claude.allow | cut -c 1-60));"
    fi
    said="$said --allow-tools$tier $n,"
  done
  [ -z "$bad_tiers" ] || fail allow "${bad_tiers# }"
  [ -n "$bad_tiers" ] || ok allow "rules and approvals by exact name, the doctor's counts:${said%,} (=read after =all took out the rest)"

  setup noallow --hooks --codex --no-allow-tools
  if [ "$rc" = 0 ] && cmp -s "$cs" "$T/settings.set" && cmp -s "$ct" "$T/config.set"; then
    ok allow.off "--no-allow-tools: settings.json and config.toml as after the first run"
  else
    fail allow.off "--no-allow-tools: exit $rc; settings.json rules: $(claude_rules); config.toml approvals: $(codex_rules)"
  fi

  left=
  for r in "remove-hooks --remove-hooks" "remove-codex --remove-codex" "remove --remove"; do
    # shellcheck disable=SC2086 # NAME FLAG
    setup $r
    [ "$rc" = 0 ] || left="$left ${r#* } exit $rc,"
  done
  cmp -s "$cs" "$T/settings.before" || left="$left settings.json differs,"
  cmp -s "$ct" "$T/config.before" || left="$left config.toml differs,"
  [ "$(modes "$cs" "$ct")" = "$modes_before" ] || left="$left a mode changed,"
  [ ! -e "$ch" ] || left="$left hooks.json is there,"
  [ ! -e "$home/.claude/skills/hub" ] && [ ! -L "$home/.claude/skills/hub" ] || left="$left the skill link is there,"
  keys='"(rearm_added|[a-z_]*allow[a-z_]*|codex[a-z_]*)"'
  ! grep -Eq "$keys" "$rec" 2>/dev/null || left="$left the record still names $(grep -Eo "$keys" "$rec" | sort -u | tr '\n' ' '),"
  # what the stage leaves in the home besides the two files it made for the person
  extra=$(cd "$home" && find . -mindepth 1 | sort | comm -13 "$T/home.before" - |
    grep -vxF -e ./.claude -e ./.codex -e ./.claude/settings.json -e ./.codex/config.toml | sed 's|^\./|~/|' | tr '\n' ' ' | sed 's/ $//')
  if [ -z "$left" ]; then
    ok remove "--remove-hooks, --remove-codex, --remove: settings.json and config.toml byte for byte as before, hooks.json and the link gone$([ -z "$extra" ] || echo "; still there: $extra")"
  else
    fail remove "after --remove-hooks, --remove-codex, --remove:$left"
  fi

  before=$(sums)
  setup mix --hooks --antigravity --allow-tools
  if [ "$rc" != 0 ] && grep -qF 'hubctl hub.setup --hooks --allow-tools' "$T/setup.mix.log" &&
    grep -qF 'hubctl hub.setup --antigravity --allow-tools' "$T/setup.mix.log" && [ "$(sums)" = "$before" ] &&
    ! ran_mcp mix && [ ! -e "$home/.claude/skills/hub" ]; then
    ok allow.mix "--hooks --antigravity --allow-tools: refused (exit $rc), the two runs named, nothing written"
  else
    fail allow.mix "--hooks --antigravity --allow-tools: exit $rc; $(first "$(cat "$T/setup.mix.log")")"
  fi
fi

# how long a `hub` command takes to start: ten `hub --version`, the median
times=$(for _ in 1 2 3 4 5 6 7 8 9 10; do
  # perl keeps its own output for the time and sends the command's to /dev/null
  perl -MTime::HiRes=time -e 'open(my $o, ">&", \*STDOUT) or exit 1; open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null");
    my $t = time; system(@ARGV); printf $o "%d\n", (time - $t) * 1000' \
    env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$new_home=$data" \
    "$new_root=$rt" "$rt/bin/hub" --version
done 2>/dev/null | sort -n)
median=$(printf '%s\n' "$times" | sed -n '5p;6p' | awk '{ s += $1 } END { if (NR) printf "%d", s / NR }')
if [ -n "$median" ]; then ok speed "hub --version: median $median ms of ten ($(printf '%s' "$times" | tr '\n' ' ' | sed 's/ $//'))"; else skip speed "no timing (no perl?)"; fi

# -- the stop --------------------------------------------------------------------------------------
stopped_hub=1
said=$(e hubd stop 2>&1)
rc=$?
waited=0
while { alive "$hub_pid" || [ -n "$(trial_pids)" ]; } && [ "$waited" -lt 30 ]; do
  sleep 1
  waited=$((waited + 1))
done
if [ "$rc" = 0 ] && [ "$waited" -lt 30 ]; then ok stop "hubd stop: the hub gone after about $waited s"; else fail stop "hubd stop exit $rc: $(first "$said")"; fi

# the older build on the migrated data folder: it must refuse, and end
if [ -n "$from" ]; then
  env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin HUB_HOME="$data" HUB_STABLE_ROOT="$gone" \
    "$gone/bin/hubd" start >"$T/refusal.log" 2>&1 &
  refusing=$!
  waited=0
  # with no migration between them it starts and runs: 15 s are enough to see that
  limit=60
  [ "$added" != 0 ] || limit=15
  while alive "$refusing" && [ "$waited" -lt "$limit" ]; do
    sleep 1
    waited=$((waited + 1))
  done
  if alive "$refusing"; then
    if [ "$added" = 0 ] && e hub --version 2>/dev/null | sed -n 2p | grep -qF "agent-hub $old_version (commit $old_commit"; then
      ok back "$old_version starts again on the folder (no migration between the two)"
    elif [ "$added" = 0 ]; then
      fail back "$old_version runs, but the hub does not say it is $old_version: $(first "$(tail -n 2 "$T/refusal.log")")"
    else
      fail refusal "$old_version still runs on the migrated data folder after 60 s: $(first "$(tail -n 2 "$T/refusal.log")")"
    fi
    # it stops as any hub does; its start wrapper passes the TERM on
    e hubd stop >/dev/null 2>&1 || kill -TERM "$refusing" 2>/dev/null
    waited=0
    while alive "$refusing" && [ "$waited" -lt 30 ]; do
      sleep 1
      waited=$((waited + 1))
    done
    alive "$refusing" && kill -KILL "$refusing" 2>/dev/null
    wait "$refusing" 2>/dev/null
  elif [ "$added" = 0 ]; then
    fail back "$old_version did not start again on the folder (no migration between the two): $(first "$(tail -n 2 "$T/refusal.log")")"
  else
    wait "$refusing"
    rc=$?
    said=$(grep -m 1 'does not have' "$T/refusal.log")
    if [ "$rc" != 0 ] && [ -n "$said" ]; then
      ok refusal "$old_version on the migrated folder: exit $rc after about $waited s, $(printf '%s' "$said" | sed 's/.*Start that/Start that/' | cut -c 1-120)"
    else
      fail refusal "$old_version on the migrated folder: exit $rc, $(first "$(tail -n 2 "$T/refusal.log")")"
    fi
  fi
fi

log=$data/logs/hub.log
if [ ! -f "$log" ]; then
  fail log "no $log"
else
  mode=$(modes "$log")
  [ "$mode" = "600 " ] || fail log "hub.log is ${mode% }, not 600"
  grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}' "$log" || fail log "no dated line in hub.log"
  ! grep -q "$mark" "$log" || fail log "the request's text is in hub.log"
  grep -q '^log ' "$summary" || ok log "hub.log 0600, dated lines, no request text"
fi

listeners >"$T/listeners.after"
epmd_after=$(pgrep -x epmd >/dev/null 2>&1 && echo running || echo none)
[ "$epmd_before" = "$epmd_after" ] || fail listeners "epmd was $epmd_before before and is $epmd_after after"
l_new=$(comm -13 "$T/listeners.before" "$T/listeners.after" | by_program)
l_gone=$(comm -23 "$T/listeners.before" "$T/listeners.after" | by_program)
grep -q '^listeners ' "$summary" || ok listeners "none of the trial's; the machine's: new: ${l_new:-none}; gone: ${l_gone:-none}"

if [ "$failed" = 0 ]; then finish 0 green; else finish 1 red; fi
