#!/bin/sh
# Build the archive to hand to another Mac: a fresh prod release (it carries its own Erlang
# runtime, OpenSSL linked in and SQLite in its NIF, so the receiver installs nothing), packed
# as _build/package/agent-hub-<version>-macos-<arch>.tar.gz with a .sha256 beside it.
# Unpacked, it is one directory, agent-hub-<version>/. Nothing is uploaded or published here.
#
# The version is `git describe --tags` of the commit, without the leading v:
#   git tag v0.1.0-pre.3 && rel/package.sh   ->  agent-hub-0.1.0-pre.3-macos-arm64.tar.gz
#   rel/package.sh on an untagged commit     ->  agent-hub-0.1.0-pre.2-3-g1a2b3c4-macos-arm64.tar.gz
# so a version names exactly one commit. `bin/hub --version` (and `bin/hubctl --version`,
# `bin/hubd version`) print it; BUILD in the release holds the version and the full commit.
#
# Reproducible: two builds of one commit in the same folder give the same archive, byte for
# byte (script/release-build.sh always builds a tag in /tmp/release-build-VERSION). The folder
# matters because macros keep their source file's absolute path in the code (Ecto's queries
# do). Everything is compiled afresh with ERL_COMPILER_OPTIONS=deterministic (Elixir's
# type-check chunk encoded in a fixed order, not the atom table's, which differs from build to
# build; no source path in the modules' compile info); every file's time is the commit's; the
# archive lists its entries sorted, with no owner names, and gzip writes no time. The archive
# is packed twice here, and the two must be equal.
#
#   rel/package.sh
set -eu
cd "$(dirname "$0")/.."

[ "$(uname -s)" = Darwin ] || { echo "package.sh: builds macOS archives only" >&2; exit 1; }

# Built from a commit, or the version would not say what is inside.
if [ -n "$(git status --porcelain)" ]; then
  echo "package.sh: the checkout has changes that are not committed; commit them or build elsewhere" >&2
  exit 1
fi

describe=$(git describe --tags --match 'v[0-9]*' 2>/dev/null) || {
  echo "package.sh: no v* tag before this commit (git fetch --tags, or tag one: git tag v0.1.0-pre.1)" >&2
  exit 1
}
version="${describe#v}"
# The version names files and the archive's top directory (bsdtar's -s rule uses |).
case "$version" in
  *[!0-9A-Za-z.+-]* | "") echo "package.sh: version '$version' (from tag) has characters other than 0-9 A-Z a-z . + -" >&2; exit 1 ;;
esac
commit=$(git rev-parse HEAD)

# Compiled code keeps the path of the folder it was built in: not a home folder, nor one
# named after its owner (rel/check-paths.sh).
rel/check-paths.sh folder .

rel=_build/prod/rel/hubd
# Everything compiled here, deterministic: a module compiled before without it would differ
# (and a release of an earlier version would leave its releases/<vsn> directory).
rm -rf _build/prod
ERL_COMPILER_OPTIONS=deterministic HUB_RELEASE_VERSION="$version" MIX_ENV=prod mix release

# releases/start_erl.data is "<erts version> <release version>"
built=$(cut -d' ' -f2 "$rel/releases/start_erl.data")
[ "$built" = "$version" ] || { echo "package.sh: built $built, expected $version" >&2; exit 1; }
printf 'agent-hub %s (commit %s)\n' "$version" "$commit" > "$rel/BUILD"
# The client starts from the modules compiled into the release (mix.exs, compile_hub_client);
# --help reaches no hub and writes nothing.
"$rel/bin/hub" --help > /dev/null || { echo "package.sh: the release's bin/hub does not start" >&2; exit 1; }
# bin/hub starts the runtime itself (rel/overlays/bin/hub, `direct`) and goes through
# `bin/hubd eval` only when the release is not as it expects. That way works too, so nothing
# else would notice every command losing the direct start's 60 ms: here the direct start alone
# must pass, with bin/hubd not runnable for the moment (its mode is put back as it was).
[ "$(sed -n 2p "$rel/releases/$built/sys.config")" = "%% RUNTIME_CONFIG=false" ] || {
  echo "package.sh: releases/$built/sys.config does not say RUNTIME_CONFIG=false: bin/hub would start through bin/hubd eval" >&2
  exit 1
}
bin_mode=$(stat -f %Lp "$rel/bin/hubd")
chmod a-x "$rel/bin/hubd"
if "$rel/bin/hub" --help > /dev/null 2>&1; then direct=1; else direct=0; fi
chmod "$bin_mode" "$rel/bin/hubd"
[ "$direct" = 1 ] || {
  echo "package.sh: the release's bin/hub starts only through bin/hubd eval, not by itself (rel/overlays/bin/hub, direct)" >&2
  exit 1
}
# Mix writes a cookie at assemble, and every copy of an archive would share it: each install
# makes its own at its first `hubd` or `hubctl` command (rel/env.sh.eex). bin/hub needs none.
rm -f "$rel/releases/COOKIE"

arch=$(uname -m)
# The notes promise Apple Silicon and macOS 15 or newer; an Erlang rebuilt against a
# dynamic OpenSSL (or a newer SDK target) must not ship silently.
rel/check-macho.sh "$rel" "$arch" 15.0
# Use the assembled release, not all of mix.lock (which includes build/test dependencies).
rel/install-notices.sh "$rel"
# ...and whatever else could bring the builder's home in: nothing of it ships.
rel/check-paths.sh release "$rel"

name="agent-hub-$version-macos-$arch"
out=_build/package
mkdir -p "$out"
rm -f "$out/$name.tar.gz" "$out/$name.tar.gz.sha256" "$out/$name.tar" "$out/$name.again.tar.gz"

# Every file, folder and link at the commit's time (UTC both ways), not the build's
stamp=$(TZ=UTC0 git show -s --format=%cd --date=format-local:%Y%m%d%H%M.%S "$commit")
TZ=UTC0 find "$rel" -exec touch -h -t "$stamp" {} +
(cd "$(dirname "$rel")" && find hubd | LC_ALL=C sort) >"$out/$name.list"

# pack FILE: bsdtar, the entries in the list's order (-n: no folder walked on its own); -s
# renames the top directory; no AppleDouble files or extended attributes (a quarantine flag on
# the build machine must not travel inside the archive); owner 0 with no names (the
# builder's login name stays here); then gzip with no name or time in its header.
pack() {
  COPYFILE_DISABLE=1 tar --no-mac-metadata --no-xattrs --uid 0 --gid 0 --numeric-owner \
    -C "$(dirname "$rel")" -n -T "$out/$name.list" -s "|^hubd|agent-hub-$version|" -cf "$out/$name.tar"
  gzip -n -9 -c "$out/$name.tar" >"$1"
  rm -f "$out/$name.tar"
}
pack "$out/$name.tar.gz"
# what makes two builds equal makes two packs of one build equal: a cheap proof of the half
# that is this script's
pack "$out/$name.again.tar.gz"
cmp -s "$out/$name.tar.gz" "$out/$name.again.tar.gz" || {
  echo "package.sh: two packs of the same release differ: the archive is not reproducible ($out/$name.again.tar.gz)" >&2
  exit 1
}
rm -f "$out/$name.again.tar.gz" "$out/$name.list"
# the headers: every entry under agent-hub-$version/, owner 0 with no names
rel/check-paths.sh archive "$out/$name.tar.gz" "agent-hub-$version"

(cd "$out" && shasum -a 256 "$name.tar.gz" > "$name.tar.gz.sha256")
cat "$rel/BUILD"
echo "$out/$name.tar.gz"
cat "$out/$name.tar.gz.sha256"
