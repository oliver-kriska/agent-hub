#!/bin/sh
# Install the reviewed third-party texts into a freshly assembled release. No downloads.
set -eu
export LC_ALL=C
root=$(cd "$(dirname "$0")/.." && pwd)
src=$root/rel/notices
cd "${1:?usage: rel/install-notices.sh RELEASE_DIR}"
dest=THIRD-PARTY-NOTICES
fail() { echo "notices: $*" >&2; exit 1; }
[ ! -e "$dest" ] || fail "$dest already exists; use a fresh release"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

inventory=$src
components=$src/components.tsv
if [ "$(uname -s)" = Linux ]; then
  case $(uname -m) in
    aarch64) linux='linux-arm64' ;;
    x86_64) linux='linux-x86_64' ;;
    *) fail 'unsupported Linux architecture' ;;
  esac
  inventory=$src/$linux
  # Only the Mac runtime embeds OpenSSL 3.5. The Linux runtime bundles a
  # separate libcrypto and links zlib into ERTS. Share the rest of the index.
  awk -F '\t' '$2 !~ /^openssl\//' "$components" > "$tmp/components.tsv"
  cat "$inventory/runtime.tsv" >> "$tmp/components.tsv"
  components=$tmp/components.tsv
fi

# A component can have several rows (e.g. SQLite inside exqlite). Only the hub's own application is ours.
for path in erts-* lib/*; do
  case "$path" in lib/hub-[0-9]*) [ ! -f "$path/ebin/hub.app" ] || continue ;; esac
  printf '%s\n' "$path"
done | sort > "$tmp/actual"
awk -F '\t' '!/^#/ && NF {print $1}' "$components" | sort -u > "$tmp/expected"
diff -u "$tmp/expected" "$tmp/actual" || fail 'release inventory changed; review rel/notices'

# Names/versions alone cannot distinguish two crypto.so builds with different OpenSSL.
# Also catch *new* native objects or time-zone datasets, not just changed known files.
find . -type f -exec file -N {} + > "$tmp/file-types"
sed -nE 's#^\./(.*): +(Mach-O|ELF) .*#\1#p' "$tmp/file-types" > "$tmp/inputs"
find lib -type f -path '*/priv/release_ets/*.ets' >> "$tmp/inputs"
sort "$tmp/inputs" | while IFS= read -r path; do shasum -a 256 "$path"; done > "$tmp/native.sha256"
diff -u "$inventory/native.sha256" "$tmp/native.sha256" || fail 'native code or data changed; review rel/notices'

# Use the original texts from the locked Hex packages where available. The other
# entries are checked-in snapshots: source notices do not all make it into tarballs.
awk -F '\t' '!/^#/ && NF {print $2}' "$components" | tr ' ' '\n' | sort -u > "$tmp/texts"
if [ "$inventory" != "$src" ]; then
  # Both have shared OTP rows too, so comparing directories alone misses a lost notice.
  for text in "$linux/libssl3-copyright" "$linux/zlib.txt"; do
    grep -Fxq "$text" "$tmp/texts" || fail "missing Linux notice entry: $text"
  done
  if grep -q '^openssl/' "$tmp/texts"; then fail 'unexpected macOS OpenSSL notice'; fi
fi
mkdir "$tmp/$dest"
while IFS= read -r text; do
  case "$text" in deps/*) from=$root/$text ;; *) from=$src/$text ;; esac
  [ -s "$from" ] || fail "missing or empty notice: $text"
  mkdir -p "$tmp/$dest/$(dirname "$text")"
  cp "$from" "$tmp/$dest/$text"
done < "$tmp/texts"
cp "$inventory/README.md" "$components" "$inventory/native.sha256" "$tmp/$dest/"
mv "$tmp/$dest" "$dest"
echo "notices: installed $dest/README.md and $(wc -l < "$tmp/texts" | tr -d ' ') upstream texts"
