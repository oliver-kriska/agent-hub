#!/bin/sh
# Trial the published bytes, not the build tree. Only the image builds use the
# network. No checkout, data directory or Docker socket is mounted in a trial.
set -eu

refuse() { echo "release-linux-trial: not started: $1" >&2; exit 2; }
usage() { refuse 'usage: script/release-linux-trial.sh [--from OLDER_ARCHIVE] ARCHIVE'; }

from=
if [ "${1:-}" = --from ]; then
  [ "$#" = 3 ] && [ -n "$2" ] || usage
  from=$2
  shift 2
fi
[ "$#" = 1 ] || usage
case $1 in ''|-*) usage ;; esac

here=$(CDPATH='' cd "$(dirname "$0")" && pwd -P)
# shellcheck source=script/linux-platform.sh
. "$here/linux-platform.sh"
tmp=$(mktemp -d)
cleanup() {
  if [ -s "$tmp/cid" ]; then docker rm -f "$(cat "$tmp/cid")" >/dev/null 2>&1 || :; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Check the copy we will actually send. Compare the whole sidecar, including
# the basename, rather than letting a checksum file choose what to read.
stage() {
  name=${1##*/}
  version=${name#agent-hub-}
  version=${version%-linux-"$arch".tar.gz}
  case $version in ''|*[!0-9A-Za-z.+-]*) refuse "bad version in $name" ;; esac
  [ "$name" = "agent-hub-$version-linux-$arch.tar.gz" ] || refuse "not a Linux $arch archive: $name"
  [ -f "$1" ] && [ -f "$1.sha256" ] || refuse "need $1 and $1.sha256"
  [ ! -e "$tmp/$name" ] || refuse 'the older version must differ from the new one'
  cp -- "$1" "$tmp/$name"
  (cd "$tmp" && shasum -a 256 "$name") >"$tmp/check"
  cmp -s "$tmp/check" "$1.sha256" || refuse "$1 does not match $1.sha256"
  mv "$tmp/check" "$tmp/$name.sha256"
  echo "sha256 ok: $name"
}

stage "$1"
new=$version
old=
if [ -n "$from" ]; then
  stage "$from"
  old=$version
else
  echo 'upgrade skipped (no --from archive)'
fi
cp "$here/linux-trial.sh" "$here/mailbox-trial.sh" "$tmp/"
(cd "$tmp" && tar --format=ustar -cf trial.tar linux-trial.sh mailbox-trial.sh agent-hub-*.tar.gz agent-hub-*.tar.gz.sha256)

targets='runtime no-perl no-ps no-tinfo no-cxx unit'
if [ -n "$old" ]; then targets="$targets upgrade"; fi
failed=
for distro in debian12 ubuntu2204 ubuntu2404; do
  for target in $targets; do
    echo "==== $distro $platform: $target"
    image=$(docker build -q --platform "$platform" --build-arg DISTRO="$distro" \
      --target "$target" - <"$here/linux-trial.Dockerfile")
    docker create --platform "$platform" --init --network none --cidfile "$tmp/cid" -i \
      "$image" env -i HOME=/home/tester PATH=/usr/bin:/bin LANG=C.UTF-8 ERL_FLAGS="$vm_flags" \
      timeout -k 10 420 sh -ec 'tar -xf -; exec sh linux-trial.sh "$@"' sh \
      "$target" "$new" "$old" "$arch" >/dev/null
    cid=$(cat "$tmp/cid")
    if ! docker start -ai "$cid" <"$tmp/trial.tar"; then
      failed="$failed $distro/$target"
    fi
    docker rm "$cid" >/dev/null
    rm "$tmp/cid"
  done
done
if [ -n "$failed" ]; then
  echo "==== Linux $arch release trial failed:$failed" >&2
  exit 1
fi
echo "==== Linux $arch release trial passed: $new"
