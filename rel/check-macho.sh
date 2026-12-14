#!/bin/sh
# Fail unless every Mach-O file under DIR is portable to the Macs the archive promises:
#   * built for ARCH only (default arm64);
#   * links nothing outside the system (/usr/lib, /System) or the release itself
#     (@loader_path, @executable_path): an Erlang rebuilt against Homebrew's OpenSSL
#     would link /opt/homebrew/... and fail on a Mac without Homebrew;
#   * needs no newer macOS than MIN_MACOS (default 15.0).
#
#   rel/check-macho.sh DIR [ARCH] [MIN_MACOS]
set -eu

dir="${1:?usage: rel/check-macho.sh DIR [ARCH] [MIN_MACOS]}"
arch="${2:-arm64}"
min_macos="${3:-15.0}"

list=$(mktemp)
trap 'rm -f "$list"' EXIT
find "$dir" -type f -exec sh -c 'file -b "$1" | grep -q "^Mach-O" && printf "%s\n" "$1"' _ {} \; > "$list"

count=0
bad=0
problem() { echo "check-macho: ${f#"$dir"/}: $1" >&2; bad=$((bad + 1)); }

# 1 when version $1 is newer than version $2 (major.minor.patch)
newer() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 }
    exit 1 }'
}

while IFS= read -r f; do
  count=$((count + 1))

  archs=$(lipo -archs "$f" 2>/dev/null || echo "?")
  [ "$archs" = "$arch" ] || problem "built for '$archs', not '$arch' only"

  # A dylib's first entry is its own install name, not a dependency.
  id=$(otool -D "$f" | sed -n 2p)
  for lib in $(otool -L "$f" | tail -n +2 | awk '{print $1}'); do
    [ "$lib" = "$id" ] && continue
    case "$lib" in
      /usr/lib/* | /System/* | @loader_path/* | @executable_path/*) ;;
      *) problem "links $lib" ;;
    esac
  done

  minos=$(otool -l "$f" | awk '
    /LC_BUILD_VERSION/ { b = 1 } b && $1 == "minos" { print $2; exit }
    /LC_VERSION_MIN_MACOSX/ { v = 1 } v && $1 == "version" { print $2; exit }')
  if [ -z "$minos" ]; then
    problem "records no minimum macOS"
  elif newer "$minos" "$min_macos"; then
    problem "needs macOS $minos, newer than $min_macos"
  fi
done < "$list"

if [ "$count" -eq 0 ]; then
  echo "check-macho: no Mach-O files under $dir" >&2
  exit 1
fi

if [ "$bad" -gt 0 ]; then
  echo "check-macho: $bad problem(s) in $count Mach-O file(s) under $dir" >&2
  exit 1
fi

echo "check-macho: $count Mach-O file(s), all $arch, system libraries only, macOS $min_macos or older"
