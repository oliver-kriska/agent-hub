#!/bin/sh
# Runs the probe's headless trials with the Antigravity CLI (`agy`, read against 1.5.25), all
# inside one empty scratch folder:
#
#   sh run-cli-trials.sh [--dry-run] DIR
#
# It copies the probe files to DIR/files, writes DIR/probe-a and DIR/probe-b with their
# `.agents/mcp_config.json` and `.agents/hooks.json` (absolute paths), and runs, each with a
# time limit and printed before it runs:
#   A1 new in probe-a, B1 new in probe-a, A2 on A, C1 new in probe-b, child1 on A (a subagent),
#   E1 on A (the agent runs probe-env.pl in its terminal), D1 new in probe-a,
#   `agy agentapi get-conversation-metadata A`, and P6: `agy agentapi send-message A` asking
#   for note W1, then up to a minute's wait for that call in the log; then the wake test, three
#   turns on A whose probe call has the MCP server itself send a message into A (S1 agent-now,
#   S2 user-now, S3 user-later), each followed by up to a minute's wait for the note the
#   message asks for (WAN, WUN, WUL).
# Then it prints the report, the conversation ids it made and the command that deletes them.
#
# It stops at the first failure, except the two `agentapi` steps and the waits of the wake
# test, whose failure is itself an answer. It never passes --dangerously-skip-permissions. The probe's own tool and the one
# probe-env.pl command are allowed by `--settings` (for these runs only, never saved).
# It writes only inside DIR; `agy` itself keeps its conversations in its history as usual.
# --dry-run writes the files and prints the commands without starting `agy` at all.
set -u

die() { echo "run-cli-trials: $*" >&2; exit 1; }
say() { echo "== $*"; }

dry=0
if [ "${1:-}" = "--dry-run" ]; then dry=1; shift; fi
[ $# -eq 1 ] || die "usage: sh run-cli-trials.sh [--dry-run] DIR (an empty folder, or one to create)"

here=$(cd "$(dirname "$0")" && pwd -P) || die "cannot find the probe files"
case "$1" in
  -*) die "$1: a folder, not an option" ;;
  *[!A-Za-z0-9._/-]*) die "$1: use a folder whose path has only letters, digits and . _ - /" ;;
esac
made=
if [ ! -d "$1" ]; then mkdir -p -- "$1" || die "cannot create $1"; made=1; fi
[ -z "$(ls -A -- "$1")" ] || die "$1 is not empty: give an empty folder"
dir=$(cd -- "$1" && pwd -P) || die "cannot enter $1"
# a refused folder that the runner made is taken away again
refuse() { [ -n "$made" ] && rmdir -- "$dir" 2>/dev/null; die "$@"; }

# Every path goes into JSON, into a hook's `sh -c` line and into a permission rule that is
# matched word by word: only plain characters, so none of them needs quoting anywhere.
case "$dir" in
  *[!A-Za-z0-9._/-]*) refuse "$dir: use a folder whose path has only letters, digits and . _ - /" ;;
esac
if command -v git >/dev/null 2>&1 &&
  env -u GIT_DIR -u GIT_WORK_TREE git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  refuse "$dir is inside a git repository, whose .agents/ files Antigravity would load too: use a folder outside any repository"
fi

files=$dir/files
out=$dir/out
log=$files/probe.jsonl
a=$dir/probe-a
b=$dir/probe-b
timeout=180   # --print-timeout, seconds
outer=240     # the outer limit on every agy call, seconds

say "writing the probe files to $files and the projects $a and $b"
mkdir -p "$files" "$out" "$a/.agents" "$b/.agents" || die "cannot write in $dir"
for f in probe-common.pl probe-mcp.pl probe-hook.pl probe-env.pl probe-report.pl probe-limit.pl; do
  cp "$here/$f" "$files/$f" || die "cannot copy $f"
done
: > "$log"
: > "$dir/ids"

# The JSON files, written by Perl so that they are valid JSON.
FILES=$files LOG=$log A=$a B=$b /usr/bin/perl -MJSON::PP -e '
  my $j = JSON::PP->new->canonical(1)->pretty;
  my ($files, $log) = @ENV{qw(FILES LOG)};
  sub write_json { my ($path, $data) = @_; open(my $fh, ">", $path) or die "$path: $!\n"; print $fh $j->encode($data); close $fh }
  my $hook = { type => "command", command => "/usr/bin/perl $files/probe-hook.pl $log", timeout => 10 };
  for my $p (@ENV{qw(A B)}) {
    # only keys the bundled docs allow per server (migrate-agent-settings: command, args, env,
    # cwd, url, headers, disabled, variables)
    write_json("$p/.agents/mcp_config.json", { mcpServers => { probe => {
      command => "/usr/bin/perl", args => ["$files/probe-mcp.pl", $log],
      env => { PROBE_SENTINEL => "1" } } } });
    # PreToolUse is left out on purpose: its answer decides the call ("allow" approves it).
    write_json("$p/.agents/hooks.json", { probe => {
      SessionStart => [$hook], PreInvocation => [$hook], PostInvocation => [$hook], Stop => [$hook],
      PostToolUse => [{ matcher => "*", hooks => [$hook] }] } });
  }
  # For these runs only (--settings, never saved): the probe tool and the one terminal probe
  # command, and the two projects as trusted folders.
  write_json("$files/settings.json", {
    # probe-env.pl writes only to the probe.jsonl beside it, so the words the agent may add
    # after this prefix name no file
    permissions => { allow => ["mcp(probe/probe)", "command(/usr/bin/perl $files/probe-env.pl)"] },
    trustedWorkspaces => [@ENV{qw(A B)}] });
' || die "cannot write the JSON files"

# One line of the runner's own into the log: a step and how it went.
# note_step STEP OK EXIT [T]: T is when the step started (default now).
note_step() {
  STEP=$1 OK=$2 RC=$3 T=${4:-} LOG=$log /usr/bin/perl -MJSON::PP -e '
    open(my $fh, ">>", $ENV{LOG}) or exit 0;
    print $fh JSON::PP->new->canonical(1)->encode({ src => "runner", t => ($ENV{T} || time()), step => $ENV{STEP},
      ok => ($ENV{OK} ? JSON::PP::true : JSON::PP::false), exit => 0 + $ENV{RC} }), "\n";'
}

# Whether the log has a line with this note, waiting up to the given seconds: a tools/call, or
# with SRC=env the terminal probe's line (E1 only, so no other step can pass by it).
has_note() {
  NOTE=$1 WAIT=$2 SRC=${3:-mcp} LOG=$log /usr/bin/perl -MJSON::PP -e '
    my $until = time() + $ENV{WAIT};
    while (1) {
      if (open(my $fh, "<", $ENV{LOG})) {
        for (<$fh>) {
          my $l = eval { JSON::PP->new->decode($_) } or next;
          exit 0 if ($l->{note} // "") eq $ENV{NOTE} && ($ENV{SRC} eq "env"
            ? ($l->{src} // "") eq "env" : ($l->{method} // "") eq "tools/call");
        }
      }
      exit 1 if time() >= $until;
      sleep 1;
    }'
}

# A command as it can be pasted: a word with anything but plain characters in single quotes
# (the prompts have no single quote of their own).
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

ids() { sort -u "$dir/ids"; }

finish() {
  echo
  if [ "$dry" = 1 ]; then
    say "dry run: nothing was run; the files are in $dir"
    return
  fi
  say "report"
  /usr/bin/perl "$files/probe-report.pl" "$log"
  # the conversations the runs made, with those the log names (a subagent's, for one)
  LOG=$log /usr/bin/perl -MJSON::PP -e '
    open(my $fh, "<", $ENV{LOG}) or exit 0;
    for (<$fh>) {
      my $l = eval { JSON::PP->new->decode($_) } or next;
      for my $id ($l->{conversation_id}, $l->{root_conversation_id}) {
        print "$id\n" if defined $id && $id =~ /\A[A-Za-z0-9-]{8,100}\z/;
      }
    }' >> "$dir/ids"
  echo
  say "conversations made by these trials:"
  ids | sed 's/^/  /'
  if [ -n "$(ids)" ]; then
    echo "To see them first, then delete them from the history (it asks before it deletes):"
    echo "  agy conversations clean --dry-run $(ids | tr '\n' ' ')"
    echo "  agy conversations clean $(ids | tr '\n' ' ')"
  fi
  echo "Everything else is in $dir: delete that folder when you are done."
}

fail() {
  echo "run-cli-trials: $*" >&2
  note_step "stopped" 0 1
  finish
  exit 1
}

# trial NAME FOLDER NOTE PROMPT [CONVERSATION [SRC]]: one headless turn, which must log NOTE
# (from SRC: mcp, or env for the terminal probe). Its conversation id goes to $conv.
trial() {
  name=$1 folder=$2 note=$3 prompt=$4 resume=${5:-} src=${6:-mcp}
  set -- agy -p "$prompt" --output-format json --print-timeout "${timeout}s" \
    --settings "$files/settings.json" --log-file "$out/$name.agy.log"
  [ -n "$resume" ] && set -- "$@" --conversation "$resume"
  say "$name: in $folder, run (stopped after ${outer} s at most):"
  show "$@"
  if [ "$dry" = 1 ]; then
    conv=DRY-$name
    return
  fi
  (cd "$folder" && exec /usr/bin/perl "$files/probe-limit.pl" \
    "$outer" "$@") < /dev/null > "$out/$name.json" 2> "$out/$name.err"
  rc=$?
  result=$(/usr/bin/perl -MJSON::PP -e '
    local $/; open(my $fh, "<", $ARGV[0]) or exit 0;
    my $r = eval { JSON::PP->new->decode(<$fh>) } or exit 0;
    my $id = $r->{conversation_id} // "";
    print(($r->{status} // "") . " " . ($id =~ /\A[A-Za-z0-9-]{1,100}\z/ ? $id : ""));' "$out/$name.json")
  status=${result%% *}
  conv=${result#* }
  [ "$result" = "${result#* }" ] && conv=
  [ -n "$conv" ] && echo "$conv" >> "$dir/ids"
  note_step "$name" "$([ "$rc" = 0 ] && [ "$status" = SUCCESS ] && echo 1)" "$rc"
  [ "$rc" = 0 ] || fail "$name: agy exited $rc (see $out/$name.json and $out/$name.err)"
  [ "$status" = SUCCESS ] || fail "$name: status ${status:-none} (see $out/$name.json and $out/$name.err)"
  [ -n "$conv" ] || fail "$name: no conversation_id in $out/$name.json"
  echo "   conversation $conv"
  has_note "$note" 10 "$src" || fail "$name: no line with note $note in the log. A tool that needed an approval is soft-denied in print mode and named in $out/$name.err; if no MCP process started at all (no \"start\" line in $log), the folder's .agents files were not loaded."
  echo "   note $note logged"
}

if [ "$dry" = 0 ]; then
  command -v agy >/dev/null 2>&1 || die "agy is not on PATH"
  say "agy version: $(agy --version 2>&1 | head -1)"
fi

ask() { echo "Call the probe tool with note $1. Do nothing else."; }

trial A1 "$a" A1 "$(ask A1)"; A=$conv
trial B1 "$a" B1 "$(ask B1)"
trial A2 "$a" A2 "$(ask A2)" "$A"
trial C1 "$b" C1 "$(ask C1)"
trial child1 "$a" child1 \
  "Start one subagent and have it call the probe tool with note child1. Do nothing else yourself." "$A"
trial E1 "$a" E1 \
  "Run exactly this command in the terminal, and nothing else: /usr/bin/perl $files/probe-env.pl E1 $A" "$A" env
trial D1 "$a" D1 "$(ask D1)"

# agentapi: a failure here is an answer, so the runner goes on to the report. Both run as from
# an outside shell: without the variables an agent's terminal has (the terminal probe logs
# whether those are set there), so a success means `agentapi` finds its server without them.
outside="env -u ANTIGRAVITY_CONVERSATION_ID -u ANTIGRAVITY_PROJECT_ID -u ANTIGRAVITY_AGENTAPI_EXE -u ANTIGRAVITY_LS_ADDRESS -u ANTIGRAVITY_CSRF_TOKEN"
set -- $outside agy agentapi get-conversation-metadata "$A"
say "metadata: in $a, run (stopped after 60 s at most):"
show "$@"
if [ "$dry" = 0 ]; then
  (cd "$a" && exec /usr/bin/perl "$files/probe-limit.pl" 60 "$@") \
    < /dev/null > "$out/metadata.out" 2> "$out/metadata.err"
  rc=$?
  note_step "get-conversation-metadata" "$([ "$rc" = 0 ] && echo 1)" "$rc"
  echo "   exit $rc; output in $out/metadata.out and $out/metadata.err"
fi

set -- $outside agy agentapi send-message "$A" "$(ask W1)"
say "P6: send a message into conversation A, which no agy has open; in $a, run (stopped after 60 s at most):"
show "$@"
if [ "$dry" = 0 ]; then
  sent=$(date +%s)
  (cd "$a" && exec /usr/bin/perl "$files/probe-limit.pl" 60 "$@") \
    < /dev/null > "$out/send-message.out" 2> "$out/send-message.err"
  rc=$?
  note_step "send-message W1" "$([ "$rc" = 0 ] && echo 1)" "$rc" "$sent"
  echo "   exit $rc; output in $out/send-message.out and $out/send-message.err"
  # waited for also after a failed send: a turn that starts is the answer either way
  say "P6: waiting up to 60 s for a tools/call with note W1"
  if has_note W1 60; then echo "   note W1 logged: the message started a turn"; else echo "   no note W1 within 60 s"; fi
fi

# The wake test (P7 to P9): the probe call asks the MCP server to send one fixed message into
# its own conversation from inside its own process, the way the hub's server would. In print
# mode a turn ends with its `agy`: "now" is sent while the turn runs, "later" 20 s after the
# call, when this `agy -p` has most likely exited. Whether a message wakes a conversation that
# an open, idle `agy` holds needs the interactive part (README.md).
for w in S1:agent-now:WAN S2:user-now:WUN S3:user-later:WUL; do
  step=${w%%:*} rest=${w#*:}
  variant=${rest%%:*} want=${rest#*:}
  trial "$step" "$a" "$step" "Call the probe tool with note $step and wake $variant. Do nothing else." "$A"
  if [ "$dry" = 0 ]; then
    say "$step: waiting up to 60 s for a tools/call with note $want"
    if has_note "$want" 60; then echo "   note $want logged: the message started a turn"; else echo "   no note $want within 60 s"; fi
  fi
done

finish
