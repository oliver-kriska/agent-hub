#!/bin/sh
# Runs the probe's wait trials (P10 to P15) with the Antigravity CLI (`agy`, read against
# 1.5.26), all inside one empty scratch folder outside any git repository:
#
#   sh run-wait-trials.sh [--dry-run] DIR [STEP...]
#
# STEP is any of T60 T300 T900 K WB WR TU WBC (default: all, in that order). It copies the
# probe files to DIR/files and writes five projects, each with its own `.agents/mcp_config.json`:
#   wait-default  the probe server with Antigravity's default limits
#   wait-long     the same with `"timeoutSeconds": 1200`
#   wait-bg       the same with `"timeoutSeconds": 1200` and the probe tool run as a
#                 background task (`"tools": {"probe": {"background": "always"}}`)
#   wait-off      the same with `"timeoutSeconds": -1` (the page: a negative value turns both
#                 limits off)
#   wait-bgd      the probe tool as a background task with the default limits (no
#                 `timeoutSeconds`)
# Each project also has a `.agents/hooks.json` with one `Stop` hook, the probe's, which changes
# nothing and logs `fullyIdle`.
# Nothing is written to the person's own Antigravity config: the probe tool and one terminal
# command (`/bin/sleep 45`) are allowed by `--settings` for these runs only, never saved.
#
# The steps:
#   T60, T300  one `agy -p` turn in wait-default whose probe call holds 60 or 300 s: how long a
#              tool call may run by default (the docs say 3 minutes)
#   T900       the same in wait-long, holding 900 s (15 minutes): whether the setting lifts it
#   K          a control: in one stream-json session in wait-default, the agent sets a 30 s
#              timer with Antigravity's `schedule` tool (documented to wake the agent) whose
#              prompt asks for note K2
#   WB         one stream-json session in wait-bg: a probe call that holds 60 s as a
#              background task, and note WB2 once its result is back
#   WR         one stream-json session in wait-default: `/bin/sleep 45` as a background
#              command, and note WR2 once it has ended
#   TU         one `agy -p` turn in wait-off whose probe call holds 240 s: whether -1 is
#              taken and the call lives past 180 s
#   WBC        one stream-json session in wait-bgd: a probe call that holds 300 s as a
#              background task under the default limits, and note WBC2 once its result is
#              back: whether the background call is cut at 180 s, and whether the cut starts
#              model steps (what a cut `listen` would cost)
# A stream-json session keeps its input open for a fixed time after the one prompt, so a turn
# that the session starts by itself, without a second prompt, is seen and timed.
#
# A failed step does not stop the others: each is itself an answer. It never passes
# --dangerously-skip-permissions. At the end it prints the report, the conversation ids it made
# and the command that deletes them. --dry-run writes the files and prints the commands
# without starting `agy` at all.
set -u

die() { echo "run-wait-trials: $*" >&2; exit 1; }
say() { echo "== $*"; }

dry=0
if [ "${1:-}" = "--dry-run" ]; then dry=1; shift; fi
[ $# -ge 1 ] || die "usage: sh run-wait-trials.sh [--dry-run] DIR [STEP...] (DIR an empty folder, or one to create)"
target=$1
shift
steps=${*:-T60 T300 T900 K WB WR TU WBC}
for s in $steps; do
  case "$s" in
    T60 | T300 | T900 | K | WB | WR | TU | WBC) ;;
    *) die "$s: not a step (T60 T300 T900 K WB WR TU WBC)" ;;
  esac
done

here=$(cd "$(dirname "$0")" && pwd -P) || die "cannot find the probe files"
case "$target" in
  -*) die "$target: a folder, not an option" ;;
  *[!A-Za-z0-9._/-]*) die "$target: use a folder whose path has only letters, digits and . _ - /" ;;
esac
made=
if [ ! -d "$target" ]; then mkdir -p -- "$target" || die "cannot create $target"; made=1; fi
[ -z "$(ls -A -- "$target")" ] || die "$target is not empty: give an empty folder"
dir=$(cd -- "$target" && pwd -P) || die "cannot enter $target"
refuse() { [ -n "$made" ] && rmdir -- "$dir" 2>/dev/null; die "$@"; }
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

say "writing the probe files to $files and the projects wait-default, wait-long, wait-bg, wait-off and wait-bgd"
mkdir -p "$files" "$out" || die "cannot write in $dir"
for p in wait-default wait-long wait-bg wait-off wait-bgd; do mkdir -p "$dir/$p/.agents" || die "cannot write in $dir"; done
for f in probe-common.pl probe-mcp.pl probe-hook.pl probe-stream.pl probe-wait-report.pl probe-limit.pl; do
  cp "$here/$f" "$files/$f" || die "cannot copy $f"
done
: > "$log"
: > "$dir/ids"

FILES=$files LOG=$log DIR=$dir /usr/bin/perl -MJSON::PP -e '
  my $j = JSON::PP->new->canonical(1)->pretty;
  my ($files, $log, $dir) = @ENV{qw(FILES LOG DIR)};
  sub write_json { my ($path, $data) = @_; open(my $fh, ">", $path) or die "$path: $!\n"; print $fh $j->encode($data); close $fh }
  my %server = (command => "/usr/bin/perl", args => ["$files/probe-mcp.pl", $log]);
  # `timeoutSeconds` and `tools` are the web page https://antigravity.google/docs/mcp (read
  # 2026-12-08); the bundled migration skill lists neither
  write_json("$dir/wait-default/.agents/mcp_config.json", { mcpServers => { probe => {%server} } });
  write_json("$dir/wait-long/.agents/mcp_config.json",
    { mcpServers => { probe => { %server, timeoutSeconds => 1200 } } });
  write_json("$dir/wait-bg/.agents/mcp_config.json",
    { mcpServers => { probe => { %server, timeoutSeconds => 1200, tools => { probe => { background => "always" } } } } });
  write_json("$dir/wait-off/.agents/mcp_config.json",
    { mcpServers => { probe => { %server, timeoutSeconds => -1 } } });
  write_json("$dir/wait-bgd/.agents/mcp_config.json",
    { mcpServers => { probe => { %server, tools => { probe => { background => "always" } } } } });
  # a Stop hook only, which answers {} (change nothing) and logs fullyIdle: whether a waiting
  # background call keeps the end of a turn from being fully idle
  my $hook = { type => "command", command => "/usr/bin/perl $files/probe-hook.pl $log", timeout => 10 };
  write_json("$dir/$_/.agents/hooks.json", { probe => { Stop => [$hook] } }) for qw(wait-default wait-long wait-bg wait-off wait-bgd);
  write_json("$files/settings.json", {
    permissions => { allow => ["mcp(probe/probe)", "command(/bin/sleep 45)"] },
    trustedWorkspaces => [map { "$dir/$_" } qw(wait-default wait-long wait-bg wait-off wait-bgd)] });
' || die "cannot write the JSON files"

# One line of the runner's own into the log: a step, how it went, and when it started.
note_step() {
  STEP=$1 OK=$2 RC=$3 T=$4 EXTRA=${5:-} LOG=$log /usr/bin/perl -MJSON::PP -e '
    open(my $fh, ">>", $ENV{LOG}) or exit 0;
    my %l = (src => "runner", t => time(), started => 0 + $ENV{T}, step => $ENV{STEP},
      ok => ($ENV{OK} ? JSON::PP::true : JSON::PP::false), exit => 0 + $ENV{RC});
    $l{detail} = $ENV{EXTRA} if length($ENV{EXTRA} // "");
    print $fh JSON::PP->new->canonical(1)->encode(\%l), "\n";'
}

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

# hold NAME FOLDER SECS: one `agy -p` turn whose probe call holds SECS seconds.
hold() {
  name=$1 folder=$dir/$2 secs=$3
  limit=$((secs + 300))
  set -- agy -p "Call the probe tool with note $name and hold $secs. Do nothing else." \
    --output-format json --print-timeout "${limit}s" \
    --settings "$files/settings.json" --log-file "$out/$name.agy.log"
  say "$name: in $folder, run (stopped after $((limit + 60)) s at most):"
  show "$@"
  [ "$dry" = 1 ] && return
  started=$(date +%s)
  (cd "$folder" && exec /usr/bin/perl "$files/probe-limit.pl" \
    "$((limit + 60))" "$@") < /dev/null > "$out/$name.json" 2> "$out/$name.err"
  rc=$?
  # the status, the conversation id, and whether the output names a time limit (no other text)
  result=$(/usr/bin/perl -MJSON::PP -e '
    local $/; open(my $fh, "<", $ARGV[0]) or exit 0; my $raw = <$fh>;
    my $r = eval { JSON::PP->new->decode($raw) }; $r = {} unless ref $r eq "HASH";
    my $id = $r->{conversation_id} // "";
    my $err = ""; if (open(my $e, "<", $ARGV[1])) { $err = <$e> // "" }
    print join(" ", ($r->{status} // "none") =~ /\A[A-Z_]{1,30}\z/ ? $r->{status} // "none" : "odd",
      ($raw . $err) =~ /timed out after/ ? "limit" : "-",
      $id =~ /\A[A-Za-z0-9-]{1,100}\z/ ? $id : "");' "$out/$name.json" "$out/$name.err")
  status=${result%% *} rest=${result#* }
  limit_named=${rest%% *} conv=${rest#* }
  [ -n "$conv" ] && [ "$conv" != "$rest" ] && echo "$conv" >> "$dir/ids"
  note_step "$name" "$([ "$rc" = 0 ] && [ "$status" = SUCCESS ] && echo 1)" "$rc" "$started" \
    "status $status; $([ "$limit_named" = limit ] && echo 'the output names a time limit' || echo 'no time limit named')"
  echo "   exit $rc, status $status$([ "$limit_named" = limit ] && echo ', a time limit is named')"
}

# stream NAME FOLDER LIMIT PROMPT: one stream-json session with one prompt, its input open for
# LIMIT seconds.
stream() {
  name=$1 folder=$dir/$2 limit=$3 prompt=$4
  set -- agy --input-format stream-json --output-format stream-json \
    --settings "$files/settings.json" --log-file "$out/$name.agy.log"
  say "$name: in $folder, send this prompt as one stream-json user message, keep the input open $limit s:"
  echo "  $prompt"
  show "$@"
  [ "$dry" = 1 ] && return
  started=$(date +%s)
  (cd "$folder" && exec /usr/bin/perl "$files/probe-stream.pl" "$log" "$name" "$limit" "$out/$name.ndjson" \
    "$prompt" -- "$@") < /dev/null 2> "$out/$name.err"
  rc=$?
  note_step "$name" "$([ "$rc" = 0 ] && echo 1)" "$rc" "$started"
  echo "   done (exit $rc); the events are in $out/$name.ndjson"
}

if [ "$dry" = 0 ]; then
  command -v agy >/dev/null 2>&1 || die "agy is not on PATH"
  say "agy version: $(agy --version 2>&1 | head -1)"
fi

for s in $steps; do
  case "$s" in
    T60) hold T60 wait-default 60 ;;
    T300) hold T300 wait-default 300 ;;
    T900) hold T900 wait-long 900 ;;
    K) stream K wait-default 120 \
      "Use your schedule tool to set a one-time timer of 30 seconds whose prompt is: Call the probe tool with note K2. Then end your turn at once without waiting. Do nothing else." ;;
    WB) stream WB wait-bg 180 \
      "Call the probe tool with note WB1 and hold 60. When its result comes back, call the probe tool with note WB2. Do nothing else." ;;
    WR) stream WR wait-default 150 \
      "Run exactly this command in the terminal as a background command, without waiting for it to finish: /bin/sleep 45. When it has finished, call the probe tool with note WR2. Do nothing else." ;;
    TU) hold TU wait-off 240 ;;
    WBC) stream WBC wait-bgd 380 \
      "Call the probe tool with note WBC1 and hold 300. When its result comes back, or it fails, call the probe tool with note WBC2. Do nothing else." ;;
  esac
done

echo
if [ "$dry" = 1 ]; then
  say "dry run: nothing was run; the files are in $dir"
  exit 0
fi
say "report"
/usr/bin/perl "$files/probe-wait-report.pl" "$log"
LOG=$log /usr/bin/perl -MJSON::PP -e '
  open(my $fh, "<", $ENV{LOG}) or exit 0;
  for (<$fh>) {
    my $l = eval { JSON::PP->new->decode($_) } or next;
    print "$l->{conversation_id}\n" if defined $l->{conversation_id} && $l->{conversation_id} =~ /\A[A-Za-z0-9-]{8,100}\z/;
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
