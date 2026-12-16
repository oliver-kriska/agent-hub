#!/bin/sh
# Check the shipped ELF objects without running their code. Jammy has glibc 2.35
# and a current libstdc++6 exports GLIBCXX_3.4.30. The pinned build needs 2.34.
set -eu
export LC_ALL=C
cd "${1:?usage: rel/check-elf.sh RELEASE_DIR ARCH}"
arch=$2
case $arch in
  arm64) machine=AArch64; interpreter=/lib/ld-linux-aarch64.so.1 ;;
  x86_64) machine='Advanced Micro Devices X86-64'; interpreter=/lib64/ld-linux-x86-64.so.2 ;;
  *) echo "check-elf: unknown architecture $arch" >&2; exit 1 ;;
esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "check-elf: $f: $1" >&2; exit 1; }
find . -type f -exec file -N {} + > "$tmp/types"
sed -nE 's#^\./(.*): +ELF .*#\1#p' "$tmp/types" > "$tmp/files"
[ -s "$tmp/files" ] || { echo 'check-elf: no ELF files' >&2; exit 1; }
while IFS= read -r f; do
  readelf -WhldVn "$f" > "$tmp/header"
  grep -Eq "Machine: +$machine\$" "$tmp/header" && grep -Eq 'Class: +ELF64$' "$tmp/header" || fail "not $arch"
  if grep -Eq 'ISA needed: .*x86-64-v[234]' "$tmp/header"; then fail 'requires more than baseline x86-64'; fi
  if [ "$arch" = x86_64 ] && [ "${f##*/}" = beam.smp ]; then
    grep -Fq 'x86 ISA needed: x86-64-baseline' "$tmp/header" || fail 'missing baseline ISA note'
  fi
  if grep 'Requesting program interpreter:' "$tmp/header" | grep -qvF " $interpreter]"; then
    fail 'unexpected ELF interpreter'
  fi
  sed -nE 's/.*\(NEEDED\).*\[(.*)\]/\1/p' "$tmp/header" > "$tmp/needed"
  while IFS= read -r lib; do
    case $lib in
      "${interpreter##*/}"|libc.so.6|libm.so.6|libtinfo.so.6|libstdc++.so.6|libgcc_s.so.1) ;;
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
echo "check-elf: $(wc -l < "$tmp/files") $arch objects, glibc <= 2.34, libstdc++ <= 3.4.30, checked dependencies and search paths"
