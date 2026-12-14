#!/bin/sh
# Usage: sh script/names-check.sh [NAMES_FILE]
#
# Whether a tracked file outside .claude/ holds a personal string: the login name (id -un, as
# a word), the home path ($HOME), this machine's host name (hostname -s, as a word, any case),
# a /Users/ path other than the neutral ones the tree uses (/Users/me, /Users/you, /Users/a,
# /Users/al, /Users/alice, /Users/bob, /Users/someone, /Users/me-old, /Users/…, /Users/USER),
# or a match of a line of the names file. The tree that will be published must hold none.
# The whole repository is read, wherever in it this runs.
#
# The names file: NAMES_FILE, else $WORKER_CHECK_NAMES, else
# $(git rev-parse --git-common-dir)/info/worker-check-names, the file worker-check reads; one
# extended regex a line, `#` lines and blank lines skipped. It stays outside the tree. Without
# one the other checks still run and a line says so. awk matches the lines, so each is tried in
# awk first: a line awk cannot read, one that matches an empty line (it would name every line),
# one holding \b \w \d or \s (they mean other things to awk) or a carriage return is refused,
# by its number (exit 2). Write a whole word as (^|[^A-Za-z])name([^A-Za-z]|$).
#
# A hit is named by file, line and kind, never by its text, and nothing a names line holds is
# ever printed. A line that must hold such a string carries the words "worker-check: allow".
# The names file is not applied to the line "Copyright (c) YEAR HOLDER" of the top LICENSE.
# The repository's own owner/repo (from origin's URL, when origin is a URL), and
# OWNER/agent-hub, the project's repository after the move, are taken out of a line before
# anything is matched. Binary files are skipped; bytes are compared as they are (LC_ALL=C),
# so a file in another encoding is read, not skipped.
#
# Exit 0: nothing found. 1: hits (listed). 2: the check could not run (a names file that
# cannot be used or read, not in a git repository, awk failed).
set -u
LC_ALL=C
export LC_ALL

top=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "names-check: not in a git repository" >&2; exit 2; }
cd "$top" || exit 2

names=${1:-${WORKER_CHECK_NAMES:-}}
[ -n "$names" ] || names=$(git rev-parse --git-common-dir)/info/worker-check-names
if [ ! -e "$names" ]; then
  echo "names-check: no names file ($names); the login name, the home path, the host name and /Users/ paths are checked"
  names=''
elif [ ! -f "$names" ] || [ ! -r "$names" ]; then
  echo "names-check: the names file $names cannot be read; nothing was checked" >&2
  exit 2
fi

if [ -n "$names" ]; then
  # each line tried in awk alone: its own error (which would print the line) goes nowhere
  bad=$(awk '
    { n++ }
    /^[ \t]*(#|$)/ { next }
    /\r/ { print n " (a carriage return)"; next }
    /\\[bBwWdDsS]/ { print n " (\\b \\w \\d or \\s)"; next }
    { print n }' "$names" 2>/dev/null |
    while IFS= read -r line; do
      case $line in
        (*" ("*) printf ' %s' "$line"; continue ;;
      esac
      awk -v n="$line" 'NR == n { if ("" ~ $0) exit 3; exit 0 }' "$names" >/dev/null 2>&1
      case $? in
        (0) ;;
        (3) printf ' %s (matches an empty line)' "$line" ;;
        (*) printf ' %s (not a regex awk reads)' "$line" ;;
      esac
    done)
  if [ -n "$bad" ]; then
    # printf, not echo: macOS sh's echo reads the backslashes in "\b \w"
    printf 'names-check: lines of the names file that cannot be used:%s; nothing was checked\n' "$bad" >&2
    exit 2
  fi
fi

# origin's owner/repo, only from a URL (scheme://host/o/r or user@host:o/r): a local path
# would hide a part of itself from every check
url=$(git remote get-url origin 2>/dev/null || true)
slug=''
case $url in
  *://*/*/* | *@*:*/*) slug=$(printf '%s' "$url" | sed -e 's|/*$||' -e 's/\.git$//' -n -e 's|.*[:/]\([^/:]\{1,\}/[^/:]\{1,\}\)$|\1|p') ;;
esac

NC_LOGIN=$(id -un 2>/dev/null || true)
NC_HOME=${HOME:-}
NC_HOST=$(hostname -s 2>/dev/null || true)
NC_NAMES=$names
NC_SLUG=$slug
export NC_LOGIN NC_HOME NC_HOST NC_NAMES NC_SLUG

tmp=$(mktemp -d "${TMPDIR:-/tmp}/names-check.XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT

# FILE:LINE:TEXT for every line of every tracked text file outside .claude/ (a file name
# with a colon in it is named up to the colon)
git ls-files -z -- ':!:.claude/' >"$tmp/files" || exit 2
files=$(tr '\0' '\n' <"$tmp/files" | grep -c .)

xargs -0 grep -nIH -e '' -- <"$tmp/files" 2>/dev/null |
  awk '
  BEGIN {
    login = ENVIRON["NC_LOGIN"]; home = ENVIRON["NC_HOME"]; names = ENVIRON["NC_NAMES"]
    slug = ENVIRON["NC_SLUG"]; h = tolower(ENVIRON["NC_HOST"])
    gsub(/[.]/, "[.]", login)
    gsub(/[.]/, "[.]", h)
    k = 0; ln = 0
    if (names != "")
      while ((getline line < names) > 0) {
        ln++
        if (line !~ /^[ \t]*(#|$)/) { k++; pat[k] = line; at[k] = ln }
      }
    split("me you a al alice bob someone me-old … USER", ok, " ")
    for (j in ok) neutral[ok[j]] = 1
  }
  {
    z = index($0, ":")
    f = substr($0, 1, z - 1)
    rest = substr($0, z + 1)
    c = index(rest, ":")
    n = substr(rest, 1, c - 1)
    t = substr(rest, c + 1)
    if (t ~ /worker-check: allow/) next
    u = t
    if (slug != "") {
      while ((j = index(u, slug)) > 0) u = substr(u, 1, j - 1) substr(u, j + length(slug))
      # the repository of the project after the move (OWNER/agent-hub, the owner of origin):
      # the same as the slug of origin once the repository is there
      own = substr(slug, 1, index(slug, "/")) "agent-hub"
      while ((j = index(u, own)) > 0) u = substr(u, 1, j - 1) substr(u, j + length(own))
    }
    what = ""
    if (home != "" && home != "/" && index(u, home) > 0) what = "the home path"
    else if (login != "" && u ~ ("(^|[^A-Za-z0-9_])" login "([^A-Za-z0-9_]|$)")) what = "the login name"
    else if (h != "" && tolower(u) ~ ("(^|[^a-z0-9])" h "([^a-z0-9]|$)")) what = "the host name"
    else {
      v = u
      while (match(v, /\/Users\/[^\/ "`'"'"'<>:,)]+/)) {
        seg = substr(v, RSTART + 7, RLENGTH - 7)
        sub(/[.]+$/, "", seg)
        if (seg != "" && !(seg in neutral)) { what = "a /Users/ path"; break }
        v = substr(v, RSTART + RLENGTH)
      }
      # the copyright line of the licence at the top names its holder: the names file is not
      # applied to it (the login, home and host checks are)
      holder = f == "LICENSE" && t ~ /^Copyright \(c\) [0-9][0-9][0-9][0-9](-[0-9][0-9][0-9][0-9])? [^ ]/
      if (what == "" && !holder)
        for (i = 1; i <= k; i++) if (u ~ pat[i]) { what = "a name from the names file (its line " at[i] ")"; break }
    }
    if (what != "") { hits++; print f ":" n ": " what }
  }
  END { exit hits > 0 }' >"$tmp/hits" 2>/dev/null
rc=$?

case $rc in
  0)
    echo "names-check: ok: $files tracked files outside .claude/"
    exit 0
    ;;
  1)
    cat "$tmp/hits"
    echo "names-check: $(grep -c . "$tmp/hits") lines in $(cut -d: -f1 "$tmp/hits" | sort -u | grep -c .) files hold a personal string (take it out, or end the line with a comment holding worker-check: allow)"
    exit 1
    ;;
  *)
    echo "names-check: awk failed (exit $rc); nothing was checked" >&2
    exit 2
    ;;
esac
