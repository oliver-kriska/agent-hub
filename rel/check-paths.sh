#!/bin/sh
# Fail when a release would carry its builder's private paths. Compiled code keeps the full
# path of the source files it was built from: Logger's file metadata, the line tables of
# Erlang dependencies, @external_resource attributes. In a clone under /tmp that path is a
# neutral one; in a home folder, or a folder named after one, it holds the builder's name.
#
#   rel/check-paths.sh folder DIR    before a build: DIR's path holds neither $HOME nor the
#                                    login name
#   rel/check-paths.sh release DIR   after a build: no file under DIR, binary or not, holds
#                                    $HOME
#   rel/check-paths.sh archive FILE TOP
#                                    the packed archive: every entry is TOP or under TOP/
#                                    (no absolute path, no ..), and its header carries no
#                                    owner or group name and uid and gid 0. A tar header
#                                    keeps the packer's login name unless told otherwise,
#                                    and no file check sees it.
#
# It prints only paths on the machine it runs on, and only to its terminal.
set -eu

usage="usage: rel/check-paths.sh folder|release DIR, or archive FILE TOP"
mode="${1:?$usage}"
dir="${2:?$usage}"
advice="Build in a clone under /tmp instead: git clone REPOSITORY /tmp/release-build, then
rel/package.sh there."

# $HOME as given and with its links resolved; nothing for an empty or root home
homes() {
  [ -n "${HOME:-}" ] && [ "$HOME" != / ] || return 0
  printf '%s\n' "$HOME"
  real=$(cd "$HOME" 2>/dev/null && pwd -P) || return 0
  [ "$real" = "$HOME" ] || printf '%s\n' "$real"
}

# one per line, so a home with spaces stays one path
hf=$(mktemp)
list=$(mktemp)
trap 'rm -f "$hf" "$list"' EXIT
homes > "$hf"

case "$mode" in
  folder)
    user="${USER:-$(id -un)}"
    real=$(cd "$dir" && pwd -P)
    held=""
    for path in "$(cd "$dir" && pwd -L)" "$real"; do
      case "$path/" in /home/*|/root/*) held="a home folder" ;; esac
      while IFS= read -r home; do
        case "$path/" in "$home"/*) held="your home folder" ;; esac
      done < "$hf"
      if [ -z "$held" ] && [ -n "$user" ]; then
        case "$path" in *"$user"*) held="your login name" ;; esac
      fi
    done
    if [ -n "$held" ]; then
      echo "check-paths: this folder's path holds $held, and every compiled file of the release would keep it ($real)." >&2
      echo "$advice" >&2
      exit 1
    fi
    ;;
  release)
    while IFS= read -r home; do
      grep -rlF -- "$home" "$dir" >> "$list" || true
    done < "$hf"
    if [ "$(uname -s)" = Linux ]; then
      # The upstream Hex Elixir build has two public source prefixes in BEAM
      # line tables. No other home, including root's, belongs in a release.
      export LC_ALL=C
      grep -ralP '/root/|/home/(?!runner/work/(elixir/elixir/lib/|_temp/\.setup-beam/otp/))' "$dir" >> "$list" || [ "$?" = 1 ]
      # BEAMs carry neutral line tables, but no text file should need the checkout.
      grep -rIlF -- "$(pwd -P)/" "$dir" >> "$list" || [ "$?" = 1 ]
    fi
    count=$(sort -u "$list" | wc -l | tr -d ' ')
    if [ "$count" -gt 0 ]; then
      echo "check-paths: $count file(s) of the release hold your home folder's path, for example:" >&2
      sort -u "$list" | head -5 | while IFS= read -r f; do echo "  ${f#"$dir"/}" >&2; done
      echo "$advice" >&2
      exit 1
    fi
    echo "check-paths: no file of the release holds your home folder's path"
    ;;
  archive)
    top="${3:?$usage}"
    tree=$(mktemp)
    trap 'rm -f "$hf" "$list" "$tree"' EXIT
    # the entries' names as stored (an mtree listing drops a leading / and skips ..)
    if ! tar -tzf "$dir" >"$list" 2>"$tree"; then
      echo "check-paths: the archive does not read: $(head -n 1 "$tree")" >&2
      exit 1
    fi
    outside=$(awk -v top="$top" '
      ($0 != top && $0 != top "/" && index($0, top "/") != 1) || $0 ~ /(^|\/)\.\.(\/|$)/' "$list")
    # the owners, as bsdtar reads every header (pax ones too): one line an entry, names cut
    # out so that nothing here prints a login name
    if [ -n "$outside" ]; then
      echo "check-paths: $(printf '%s\n' "$outside" | wc -l | tr -d ' ') of $(wc -l <"$list" | tr -d ' ') entries of the archive are not under $top/, for example:" >&2
      printf '%s\n' "$outside" | head -5 | sed 's/^/  /' >&2
      # (and no owner check: bsdtar's listing below may crash on an entry with ..)
      echo "Pack it with bsdtar, every entry under $top/ (rel/package.sh)." >&2
      exit 1
    fi
    if ! tar -cf - --format=mtree --options='!all,type,uid,gid,uname,gname' "@$dir" >"$tree" 2>/dev/null; then
      echo "check-paths: the archive's headers do not read" >&2
      exit 1
    fi
    owned=$(awk '
      /^#/ { next }
      {
        why = ""
        if ($0 ~ / uname=/) why = why ", an owner name"
        if ($0 ~ / gname=/) why = why ", a group name"
        if (match($0, / uid=[0-9]+/) && substr($0, RSTART + 5, RLENGTH - 5) != "0") why = why ", uid " substr($0, RSTART + 5, RLENGTH - 5)
        else if ($0 !~ / uid=/) why = why ", no uid"
        if (match($0, / gid=[0-9]+/) && substr($0, RSTART + 5, RLENGTH - 5) != "0") why = why ", gid " substr($0, RSTART + 5, RLENGTH - 5)
        else if ($0 !~ / gid=/) why = why ", no gid"
        if (why != "") print $1 ": " substr(why, 3)
      }' "$tree")
    entries=$(wc -l <"$list" | tr -d ' ')
    if [ -n "$owned" ]; then
      echo "check-paths: $(printf '%s\n' "$owned" | wc -l | tr -d ' ') of $entries entries of the archive carry an owner or group name, or an id other than 0, for example:" >&2
      printf '%s\n' "$owned" | head -5 | sed 's/^/  /' >&2
    fi
    if [ -n "$owned" ]; then
      echo "Pack it with bsdtar's --uid 0 --gid 0 --numeric-owner (rel/package.sh)." >&2
      exit 1
    fi
    echo "check-paths: all $entries entries of the archive are under $top/, owner 0:0 with no names"
    ;;
  *)
    echo "$usage" >&2
    exit 2
    ;;
esac
