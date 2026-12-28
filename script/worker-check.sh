#!/bin/sh
# What a worker runs before a push: the static checks, and the test files this diff must run.
#
#   script/worker-check.sh [--base REF] [--run] [--all]
#
# The diff is HEAD and the worktree (staged, unstaged and untracked files) against the
# merge-base with REF (default origin/main, as of the last fetch: this fetches nothing).
#
# 1. Static checks, one line each, ok or FAIL with the command that shows more:
#    - format: mix format --check-formatted (the whole tree);
#    - compile: MIX_ENV=test mix compile --warnings-as-errors ("dependencies are not current"
#      when mix says the lock does not match: mix deps.get);
#    - client: script/hub-client-check.sh, when the diff touches priv/hub/ or
#      rel/hub_client_compile.exs;
#    - shell: sh -n, and shellcheck -x -S warning when it is installed, on each changed shell
#      script (*.sh, or a first line naming sh or bash);
#    - names: the diff's added lines hold no login name (id -un, as a word), no home path
#      ($HOME, or any folder under /Users) and no /private/tmp/claude- scratch path (worker-check: allow), nor a match of a line
#      of the local names file: $WORKER_CHECK_NAMES, else
#      $(git rev-parse --git-common-dir)/info/worker-check-names, one extended regex a line,
#      a file git never sees. A hit is named by file, line and kind, never by its text. A line
#      that must hold such a string carries the words "worker-check: allow". awk reads the
#      file: \b \w \d \s mean other things there, so a line holding one is refused; write a
#      whole word as (^|[^A-Za-z])name([^A-Za-z]|$). The repository's own owner/repo (from
#      origin's URL) is taken out of a line before the names file is matched;
#    - tree: script/names-check.sh on the whole tracked tree (the names rule above, for every
#      file outside .claude/, not only the added lines);
#    - secrets: script/secrets-scan.sh (gitleaks on the tracked tree), once it is on the branch;
#    - main: REF is an ancestor of HEAD ("merge main first" otherwise).
# 2. The test files the diff must run, as one script/test-lock.sh line: the changed test
#    files; the test files that name a module the diff changes (lib/, test/support/, the
#    client's priv/hub/); and the
#    guards from the table below (a path pattern, the tests it needs, and why). A change
#    under the Amp or OpenCode plugin or its tests adds both Bun suites to the same line.
#    Over 25 files in all, the files found only by a module name are left to the gate: listed
#    apart, not in the line (a change to lib/hub.ex names most hub tests); --all keeps them.
# 3. With --run, it runs that line (only when the static checks passed) and ends with one
#    summary block; without, it prints the line and the summary. A run that fails keeps its
#    log, and the summary names it.
#
# Exit: 0 every check passed (and with --run, the tests); 1 a check or the tests failed; 2 a
# command line it cannot run, or test-lock did not start the run. It takes no lock itself
# (test-lock does), starts nothing that listens and changes nothing in the checkout.
#
# Settings for tests: WORKER_CHECK_SKIP_MIX=1 leaves out the format and compile checks.
set -u
cd "$(dirname "$0")/.." || exit 2

usage() {
  echo "usage: script/worker-check.sh [--base REF] [--run] [--all]" >&2
  exit 2
}

base=origin/main
run=0
all=0
while [ $# -gt 0 ]; do
  case $1 in
    --base) [ $# -ge 2 ] || usage; base=$2; shift 2 ;;
    --run) run=1; shift ;;
    --all) all=1; shift ;;
    *) usage ;;
  esac
done

git rev-parse -q --verify "$base^{commit}" >/dev/null || {
  echo "worker-check: no commit $base (fetch it, or name another with --base)" >&2
  exit 2
}
mb=$(git merge-base "$base" HEAD) || {
  echo "worker-check: $base and HEAD have no common commit" >&2
  exit 2
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/worker-check.XXXXXX") || exit 2
# kept when a run failed: its log is there
keep_tmp=''
trap '[ -n "$keep_tmp" ] || rm -rf "$tmp"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
summary=$tmp/summary
: >"$summary"
note() { printf '%-9s %s\n' "$1" "$2" >>"$summary"; }
failed=0

# The guards: path patterns (shell patterns; * crosses /), a tab, then the tests they need,
# each row with its reason in the comment above it. A test the table names that is not there
# fails the check (and test/hub/worker_check_test.exs).
table() {
  cat <<'EOF'
# these read the whole tree for names it must not hold (the last one: every test file, for a
# call of the client's modules without loading them), so no changed path or module leads to
# them: the gate went red on the first on 12-28, for a word in a test file
*	test/hub/word_boundary_test.exs test/hub/name_boundary_test.exs test/hub/env_boundary_test.exs test/hub/command_boundary_test.exs test/hub/client_loaded_test.exs
# the tests that read a page under docs/: the commands and paths it names, and its sections
docs/*	test/hub/docs_cli_drift_test.exs test/hub/ledger_import_test.exs test/hub/make_formula_test.exs test/hub/setup_test.exs
# the sweep, agents and inbox read no hub table whole (an index lost, or a query that no
# longer fits one): the gate went red on exactly this twice on 12-10
lib/hub.ex lib/hub/tools.ex lib/hub/socket.ex lib/hub/schemas.ex lib/hub/presence.ex priv/repo/migrations/*	test/hub/ledger_plans_test.exs
# the client is compiled from priv/hub/hub.exs and its part files, as the release does
priv/hub/* rel/hub_client_compile.exs script/hub-client-check.sh	test/hub/hub_client_build_test.exs test/script/antigravity_hub_trial_test.exs
# a tool description, the listen tool, an MCP instruction or Codex's addition that changes
# re-pins @texts_sha256 in the same commit (a gate went red on it on 12-10)
priv/hub/client/mcp.exs priv/hub/client/antigravity.exs priv/hub/client/codex.exs lib/hub/setup/allow.ex	test/hub/setup/allow_test.exs
# the release archive, its trial and the build that runs both
rel/* script/release-*	test/hub/check_paths_test.exs test/hub/release_trial_test.exs test/hub/release_build_test.exs
# the formula and the notices read rel/ files and the README's sections
rel/make-formula.sh Formula/*	test/hub/make_formula_test.exs
rel/install-notices.sh rel/notices/*	test/hub/install_notices_test.exs
README.md	test/hub/install_notices_test.exs test/hub/make_formula_test.exs test/hub/docs_cli_drift_test.exs
# the gate, the lock, the partitions and this script run in a fake checkout there
script/gate.sh script/gate-lock.sh script/test-lock.sh script/test-partitions.sh script/test-partitions.times script/worker-check.sh	test/hub/gate_script_test.exs test/hub/worker_check_test.exs
# a migration: the upgrade from older databases, and the tests that migrate one; the fixture
# the old databases are built from (chief proper's migrations included)
priv/repo/migrations/* test/fixtures/migrations_before_extraction/*	test/hub/upgrade_path_test.exs test/hub/release_cli_test.exs test/hub/migrations_after_extraction_test.exs test/hub/release_migrate_test.exs test/hub/ledger_import/normalize_test.exs
# setup, doctor and the harnesses' files: what one writes, the others read
lib/hub/setup.ex lib/hub/setup/hooks.ex lib/hub/setup/codex_config.ex lib/hub/setup/allow.ex lib/hub/setup/codex.ex lib/hub/setup/antigravity.ex	test/hub/setup_test.exs test/hub/setup/allow_test.exs test/hub/doctor_test.exs test/hub/setup/antigravity_test.exs test/hub/setup/codex_test.exs test/hub/setup/codex_config_test.exs test/hub/hub_doctor_test.exs
# pgrun is run as a program by Hub.Proc
priv/bin/*	test/hub/proc_test.exs
# the runtime config is read as a file there
config/runtime.exs config/config.exs	test/hub/hub_only_test.exs test/hub/wake_cap_test.exs
# the build, the test config and the helpers every test uses: no list of files is smaller
# than the whole suite (ALL: a line in the summary, nothing added to the run)
mix.exs mix.lock config/test.exs test/test_helper.exs test/support/*	ALL
# scripts with a test of their own
script/antigravity-probe/*	test/script/antigravity_hub_trial_test.exs
EOF
}

# --- the diff ---------------------------------------------------------------------------
# a rename is its old path and its new one; paths as they are, not quoted
g() { git -c core.quotePath=false "$@"; }
{
  g diff --name-only --no-renames "$mb"
  g ls-files --others --exclude-standard
} | sort -u >"$tmp/files"
count=$(grep -c . "$tmp/files")
note base "$base (merge-base $(git rev-parse --short "$mb")); $count files changed"

# the added lines, as FILE<TAB>LINE<TAB>TEXT: the diff against the merge-base, and every line
# of an untracked file
{
  # the file name from "+++ b/NAME" in a file's header only (a body line "+++" is an added
  # line "++"); git ends a name holding a space with a tab
  g diff -U0 --no-color --no-ext-diff --no-renames --src-prefix=a/ --dst-prefix=b/ "$mb" | awk '
    /^diff --git / { head = 1; next }
    head && /^\+\+\+ / { f = substr($0, 7); sub(/\t$/, "", f); next }
    /^@@ / { head = 0; split($3, a, ","); n = substr(a[1], 2) + 0; next }
    !head && /^\+/ { print f "\t" n "\t" substr($0, 2); n++ }'
  g ls-files --others --exclude-standard | while IFS= read -r f; do
    [ -f "$f" ] && awk -v f="$f" '{ print f "\t" NR "\t" $0 }' "$f"
  done
} >"$tmp/added"

# --- 1. static checks ---------------------------------------------------------------------
check() {
  name=$1 see=$2
  shift 2
  if "$@" >"$tmp/$name.log" 2>&1; then
    note "$name" ok
  else
    note "$name" "FAIL: see $see"
    failed=1
  fi
}

if [ -n "${WORKER_CHECK_SKIP_MIX:-}" ]; then
  note format "left out (WORKER_CHECK_SKIP_MIX)"
  note compile "left out (WORKER_CHECK_SKIP_MIX)"
else
  check format "mix format --check-formatted" mix format --check-formatted
  if env MIX_ENV=test mix compile --warnings-as-errors >"$tmp/compile.log" 2>&1; then
    note compile ok
  elif grep -Eq 'lock mismatch|mix deps\.get' "$tmp/compile.log"; then
    note compile "FAIL: dependencies are not current: mix deps.get"
    failed=1
  else
    note compile "FAIL: see MIX_ENV=test mix compile --warnings-as-errors"
    failed=1
  fi
fi

if grep -Eq '^(priv/hub/|rel/hub_client_compile\.exs$)' "$tmp/files"; then
  check client "sh script/hub-client-check.sh" sh script/hub-client-check.sh
else
  note client "not needed: no change under priv/hub/"
fi

: >"$tmp/scripts"
while IFS= read -r f; do
  [ -f "$f" ] || continue
  case $f in
    # a .sh whose #! names another interpreter (test/support/fake_amp.sh is perl) is not one
    *.sh)
      if ! head -n 1 "$f" 2>/dev/null | grep -q '^#!' ||
        head -n 1 "$f" 2>/dev/null | grep -Eq '^#!.*[/ ](sh|bash)( |$)'; then
        echo "$f" >>"$tmp/scripts"
      fi
      ;;
    *) head -n 1 "$f" 2>/dev/null | grep -Eq '^#!.*[/ ](sh|bash)( |$)' && echo "$f" >>"$tmp/scripts" ;;
  esac
done <"$tmp/files"
n=$(grep -c . "$tmp/scripts")
if [ "$n" = 0 ]; then
  note shell "not needed: no shell script changed"
else
  bad=''
  sc=''
  command -v shellcheck >/dev/null 2>&1 && sc=1
  while IFS= read -r f; do
    shell='sh'
    head -n 1 "$f" | grep -q bash && shell=bash
    if ! "$shell" -n "$f" >/dev/null 2>&1; then
      bad="$bad $f"
    elif [ -n "$sc" ] && ! shellcheck -x -S warning "$f" >/dev/null 2>&1; then
      bad="$bad $f"
    fi
  done <"$tmp/scripts"
  how="sh -n (bash -n for bash)"
  [ -z "$sc" ] || how="$how, shellcheck -x -S warning"
  if [ -z "$bad" ]; then
    note shell "ok: $n scripts ($how)"
  else
    note shell "FAIL:$bad; see $how FILE"
    failed=1
  fi
fi

# names: the kind of each hit, never its text
names=${WORKER_CHECK_NAMES:-}
[ -n "$names" ] || names=$(git rev-parse --git-common-dir)/info/worker-check-names
[ -f "$names" ] || names=''
# a line of the names file that is not an extended regex: named by its number, never shown
badnames='' escnames=''
if [ -n "$names" ]; then
  i=0
  while IFS= read -r p || [ -n "$p" ]; do
    i=$((i + 1))
    printf '%s' "$p" | grep -Eq '^[[:space:]]*(#|$)' && continue
    # \b \w \d \s (and \B \W \D \S): a word boundary to a person, a backspace or a plain
    # letter to awk, so the line would never match
    if printf '%s' "$p" | grep -Eq '\\[bBwWdDsS]'; then
      escnames="$escnames $i"
      continue
    fi
    printf '' | grep -Eq -e "$p" 2>/dev/null
    [ $? -le 1 ] || badnames="$badnames $i"
  done <"$names"
fi
# the repository's own owner/repo (origin's URL, git@host:o/r.git or https://host/o/r): taken out
# of a line before the names file is matched, so a release link or the tap name never counts
slug=$(git remote get-url origin 2>/dev/null | sed -e 's|/*$||' -e 's/\.git$//' -n -e 's|.*[:/]\([^/:]\{1,\}/[^/:]\{1,\}\)$|\1|p')
awk -F '\t' -v login="$(id -un)" -v home="$HOME" -v names="$names" -v slug="$slug" '
  BEGIN {
    gsub(/[.]/, "[.]", login)
    k = 0
    if (names != "")
      while ((getline line < names) > 0)
        if (line !~ /^[ \t]*(#|$)/) { k++; pat[k] = line }
  }
  {
    t = $0
    sub(/^[^\t]*\t[^\t]*\t/, "", t)
    if (t ~ /worker-check: allow/) next
    what = ""
    # the home path first: it holds the login name
    if (home != "" && home != "/" && index(t, home) > 0) what = "the home path"
    else if (login != "" && t ~ ("(^|[^A-Za-z0-9_])" login "([^A-Za-z0-9_]|$)")) what = "the login name"
    else if (t ~ /\/Users\/[^\/ ]+\//) what = "a /Users/ path"
    else if (t ~ /\/private\/tmp\/claude-/) what = "a scratch path"
    else {
      u = t
      if (slug != "") {
        while ((j = index(u, slug)) > 0) u = substr(u, 1, j - 1) substr(u, j + length(slug))
        # OWNER/agent-hub, the repository of the project after the move (as names-check.sh)
        own = substr(slug, 1, index(slug, "/")) "agent-hub"
        while ((j = index(u, own)) > 0) u = substr(u, 1, j - 1) substr(u, j + length(own))
      }
      for (i = 1; i <= k; i++) if (u ~ pat[i]) { what = "a name from the local names file (its line " i ")"; break }
    }
    if (what != "") { hits++; if (hits <= 20) print $1 ":" $2 ": " what }
  }
  END { if (hits > 20) print "(" hits - 20 " more)" }' "$tmp/added" >"$tmp/names.hits" 2>/dev/null
namesrc=$?
lines=$(grep -c . "$tmp/added")
if [ "$lines" = 1 ]; then lines="1 added line"; else lines="$lines added lines"; fi
if [ -n "$escnames" ]; then
  note names "FAIL: lines of the local names file with \\b, \\w, \\d or \\s, which awk reads otherwise:$escnames (write a whole word as (^|[^A-Za-z])name([^A-Za-z]|$); nothing was checked)"
  failed=1
elif [ -n "$badnames" ]; then
  note names "FAIL: lines of the local names file that are not an extended regex:$badnames (nothing was checked)"
  failed=1
elif [ "$namesrc" != 0 ]; then
  note names "FAIL: the check did not run (awk exit $namesrc)"
  failed=1
elif [ -s "$tmp/names.hits" ]; then
  note names "FAIL: in the added lines (take it out, or end the line with a comment holding worker-check: allow):"
  sed 's/^/  /' "$tmp/names.hits" >>"$summary"
  failed=1
elif [ -n "$names" ]; then
  note names "ok: $lines; the login name, paths and the local names file checked"
else
  note names "ok: $lines; no local names file: only the login name and paths were checked"
fi

# The whole tracked tree, not only the diff: one line each. A check whose script is not on this
# branch yet says so and passes (secrets-scan.sh comes in through the manager's merge).
# Exit 0: its last line; 1: FAIL with what it printed (file:line and kind, never a value);
# anything else: FAIL, could not run.
tree_check() { # LABEL SCRIPT
  if [ ! -f "$2" ]; then
    note "$1" "not here: $2 is not on this branch"
    return
  fi
  out=$(sh "$2" 2>&1)
  rc=$?
  last=$(printf '%s\n' "$out" | tail -n 1)
  case $rc in
    0) note "$1" "ok: $last" ;;
    1)
      note "$1" "FAIL: sh $2"
      printf '%s\n' "$out" | sed 's/^/  /' >>"$summary"
      failed=1
      ;;
    *)
      note "$1" "FAIL: could not run (exit $rc): $last"
      failed=1
      ;;
  esac
}
tree_check tree script/names-check.sh
tree_check secrets script/secrets-scan.sh

if git merge-base --is-ancestor "$base" HEAD; then
  note main "ok: $base is in HEAD"
else
  note main "FAIL: merge main first (git merge $base)"
  failed=1
fi

# --- 2. the tests -------------------------------------------------------------------------
: >"$tmp/tests"
# the changed test files
grep -E '^test/.*_test\.exs$' "$tmp/files" | while IFS= read -r f; do
  [ -f "$f" ] && printf '%s\tchanged\n' "$f"
done >>"$tmp/tests"

# the test files that name a module the diff changes (a top-level defmodule): its full name,
# not as the start of a longer one (Hub, not Hub.Tools; Hub.call counts), or its last part in
# a multi-alias of its parent, over as many lines as it takes (alias Hub.{Setup, ...})
grep -E '^(lib|test/support|priv/hub)/.*\.exs?$' "$tmp/files" | while IFS= read -r f; do
  if [ -f "$f" ]; then cat "$f"; else git show "$mb:$f" 2>/dev/null; fi |
    sed -n 's/^defmodule[[:space:]]\{1,\}\([A-Za-z0-9_.]\{1,\}\).*/\1/p'
done | sort -u >"$tmp/modules"
while IFS= read -r m; do
  {
    re=$(printf '%s' "$m" | sed 's/\./\\./g')
    grep -rlE --include='*_test.exs' "(^|[^A-Za-z0-9_.])$re([^A-Za-z0-9_.]|\.[a-z_]|$)" test
    case $m in
      *.*)
        parent=${m%.*}
        last=${m##*.}
        grep -rlF --include='*_test.exs' "$parent.{" test | while IFS= read -r t; do
          awk -v p="$parent.{" -v w="$last" '
            index($0, p) { on = 1; s = "" }
            on { s = s " " $0; if (index($0, "}")) { on = 0; if (s ~ ("[{ ,]" w "[ ,}]")) hit = 1 } }
            END { exit !hit }' "$t" && echo "$t"
        done
        ;;
    esac
  } | while IFS= read -r t; do printf '%s\tnames %s\n' "$t" "$m"; done
done <"$tmp/modules" >>"$tmp/tests"

# the guards
set -f
table | grep -v '^#' | while IFS="$(printf '\t')" read -r globs needs; do
  hit=''
  while IFS= read -r f; do
    for g in $globs; do
      # shellcheck disable=SC2254 # the pattern is the table's
      case $f in $g) hit=$f; break ;; esac
    done
    [ -z "$hit" ] || break
  done <"$tmp/files"
  [ -n "$hit" ] || continue
  for t in $needs; do
    if [ "$t" = ALL ]; then
      echo "$hit" >>"$tmp/all-tests"
    else
      printf '%s\ttable: %s\n' "$t" "$hit"
    fi
  done
done >>"$tmp/tests"
set +f
if [ -s "$tmp/all-tests" ]; then
  note whole "this change touches every test ($(head -n 1 "$tmp/all-tests")): the gate covers it"
fi
missing=$(cut -f 1 "$tmp/tests" | sort -u | while IFS= read -r t; do [ -f "$t" ] || printf ' %s' "$t"; done)
if [ -n "$missing" ]; then
  note table "FAIL: names test files that are not there:$missing (script/worker-check.sh)"
  failed=1
fi

cut -f 1 "$tmp/tests" | sort -u | while IFS= read -r t; do [ -f "$t" ] && echo "$t"; done >"$tmp/all"
# a test path is passed on as it is: only letters, digits and _ . / -
grep -E '^[A-Za-z0-9_./-]+$' "$tmp/all" >"$tmp/run"
odd=$(grep -cvE '^[A-Za-z0-9_./-]+$' "$tmp/all")
if [ "$odd" != 0 ]; then
  note paths "FAIL: $odd test paths hold other characters than letters, digits and _ . / - (rename them)"
  failed=1
fi
# over 25 files: those found only by a module name are left to the gate, unless --all
gate_left=0
if [ "$all" = 0 ] && [ "$(grep -c . "$tmp/run")" -gt 25 ]; then
  awk -F '\t' '$2 !~ /^names / { print $1 }' "$tmp/tests" | sort -u >"$tmp/direct"
  grep -vxF -f "$tmp/direct" "$tmp/run" >"$tmp/by-module"
  grep -xF -f "$tmp/direct" "$tmp/run" >"$tmp/run.capped"
  mv "$tmp/run.capped" "$tmp/run"
  gate_left=$(grep -c . "$tmp/by-module")
fi
bun=''
grep -Eq '^((priv|test)/(amp|opencode)/|package\.json$|bun\.lock)' "$tmp/files" && bun=1
nt=$(grep -c . "$tmp/run")

echo "== the tests this diff must run, and why"
sort -u "$tmp/tests" | grep -F -f "$tmp/run" | awk -F '\t' '
  { why[$1] = why[$1] (why[$1] == "" ? "" : "; ") $2 }
  END { for (t in why) print "  " t "  (" why[t] ")" }' | sort
if [ "$gate_left" != 0 ]; then
  echo "== named by module, left to the gate ($gate_left files; --all lists and runs them too)"
  sed 's/^/  /' "$tmp/by-module"
fi
[ -z "$bun" ] || echo "  bun test test/amp test/opencode  (the diff touches a plugin or its tests)"

line=''
if [ "$nt" = 0 ] && [ -z "$bun" ]; then
  note tests "none: no test file is changed, names a changed module or is in the table"
else
  files=$(tr '\n' ' ' <"$tmp/run" | sed 's/ $//')
  if [ -z "$bun" ]; then
    cmd="mix test $files"
  elif [ "$nt" = 0 ]; then
    cmd="bun test test/amp test/opencode"
  else
    cmd="sh -c 'mix test $files && bun test test/amp test/opencode'"
  fi
  line="script/test-lock.sh --wait-max 15m --what worker-check -- $cmd"
  what="$nt files"
  [ "$nt" != 1 ] || what="1 file"
  [ -z "$bun" ] || what="$what, and bun test test/amp test/opencode"
  note tests "$what"
  [ "$gate_left" = 0 ] || note gate "$gate_left files named only by a module, left to the gate (over 25 in all; --all runs them)"
  note run "$line"
fi

code=$failed
if [ "$run" = 1 ] && [ -n "$line" ]; then
  if [ "$failed" != 0 ]; then
    note ran "not run: a check above failed"
  else
    echo "== $line"
    s=$(date +%s)
    # the files as arguments, never through the shell's parser
    set --
    while IFS= read -r t; do set -- "$@" "$t"; done <"$tmp/run"
    {
      if [ -z "$bun" ]; then
        sh script/test-lock.sh --wait-max 15m --what worker-check -- mix test "$@"
      elif [ "$nt" = 0 ]; then
        sh script/test-lock.sh --wait-max 15m --what worker-check -- bun test test/amp test/opencode
      else
        # shellcheck disable=SC2016 # "$@" is the inner shell's
        sh script/test-lock.sh --wait-max 15m --what worker-check -- \
          sh -c 'mix test "$@" && bun test test/amp test/opencode' sh "$@"
      fi
      echo $? >"$tmp/rc"
    } 2>&1 | tee "$tmp/run.log"
    rc=$(cat "$tmp/rc")
    secs=$(($(date +%s) - s))
    if [ "$rc" = 0 ]; then
      note ran "ok ($secs s)"
    elif grep -q '^test-lock: not started' "$tmp/run.log"; then
      note ran "not started: test-lock refused (see above)"
      code=2
    else
      keep_tmp=1
      why="the tests failed"
      [ "$rc" != 124 ] || why="test-lock's time limit"
      note ran "exit $rc ($secs s): $why; log: $tmp/run.log"
      code=1
    fi
  fi
fi

echo
echo "==== WORKER CHECK SUMMARY"
cat "$summary"
case $code in
  0) printf '%-9s %s\n' exit "0 (ok)" ;;
  2) printf '%-9s %s\n' exit "2" ;;
  *) printf '%-9s %s\n' exit "1 (a check failed)"; code=1 ;;
esac
exit "$code"
