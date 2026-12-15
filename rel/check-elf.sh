#!/bin/sh
# Check the shipped ELF objects without running their code. Jammy has glibc 2.35
# and a current libstdc++6 exports GLIBCXX_3.4.30. The pinned build needs 2.34.
set -eu
export LC_ALL=C
cd "${1:?usage: rel/check-elf.sh RELEASE_DIR}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "check-elf: $f: $1" >&2; exit 1; }
find . -type f -exec file -N {} + > "$tmp/types"
sed -nE 's#^\./(.*): +ELF .*#\1#p' "$tmp/types" > "$tmp/files"
[ -s "$tmp/files" ] || { echo 'check-elf: no ELF files' >&2; exit 1; }
while IFS= read -r f; do
  readelf -WhldV "$f" > "$tmp/header"
  grep -Eq 'Machine: +AArch64$' "$tmp/header" && grep -Eq 'Class: +ELF64$' "$tmp/header" || fail 'not arm64'
  if grep 'Requesting program interpreter:' "$tmp/header" | grep -qvF ' /lib/ld-linux-aarch64.so.1]'; then
    fail 'unexpected ELF interpreter'
  fi
  sed -nE 's/.*\(NEEDED\).*\[(.*)\]/\1/p' "$tmp/header" > "$tmp/needed"
  while IFS= read -r lib; do
    case $lib in
      ld-linux-aarch64.so.1|libc.so.6|libm.so.6|libtinfo.so.6|libstdc++.so.6|libgcc_s.so.1) ;;
      libhubcrypto.so.3) [ -f "${f%/*}/$lib" ] || fail "missing $lib" ;;
      *) fail "links $lib" ;;
    esac
  done < "$tmp/needed"
  paths=$(sed -nE 's/.*\(R(UN)?PATH\).*\[(.*)\]/\2/p' "$tmp/header")
  if grep -Fxq libhubcrypto.so.3 "$tmp/needed"; then
    # shellcheck disable=SC2016
    [ "$paths" = '$ORIGIN' ] || fail 'crypto must load its sibling library'
  elif grep -Eq '\(R(UN)?PATH\)' "$tmp/header"; then
    fail "unexpected library search path: $paths"
  fi
  sed -nE 's/.*Name: (GLIBC(X|XX)?_[^ ]+).*/\1/p' "$tmp/header" > "$tmp/versions"
  while IFS= read -r version; do
    case $version in
      GLIBC_[0-9]*) max=GLIBC_2.34 ;;
      GLIBCXX_[0-9]*) max=GLIBCXX_3.4.30 ;;
      *) fail "unexpected symbol version $version" ;;
    esac
    [ "$(printf '%s\n' "$version" "$max" | sort -V | tail -1)" = "$max" ] || fail "needs $version (maximum $max)"
  done < "$tmp/versions"
done < "$tmp/files"
echo "check-elf: $(wc -l < "$tmp/files") arm64 objects, glibc <= 2.34, checked dependencies and search paths"
