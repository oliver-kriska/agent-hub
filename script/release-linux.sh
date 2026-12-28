#!/bin/sh
# Build the committed source twice off-network, then try those bytes as a user.
# HEAD is for local rehearsals. A release tag must already be on origin/main.
# LINUX_ARCH=arm64 (default) or x86_64.
set -eu
refuse() { echo "release-linux: $1" >&2; exit 2; }
from=
if [ "${1:-}" = --from ] && [ "$#" = 3 ]; then
  from=$2
  [ -f "$from" ] && [ -f "$from.sha256" ] || refuse "need $from and $from.sha256"
  shift 2
fi
[ "$#" = 1 ] || refuse 'usage: script/release-linux.sh [--from OLDER_ARCHIVE] HEAD|TAG'
case $from in ''|/*) ;; *) from=$PWD/$from ;; esac
cd "$(dirname "$0")/.."
case $1 in
  HEAD)
    commit=$(git rev-parse HEAD)
    tag=$(git describe --tags --match 'v[0-9]*' "$commit")
    ;;
  v[0-9]*)
    tag=$1
    [ "$(git cat-file -t "refs/tags/$tag")" = tag ] || refuse "expected an annotated tag: $tag"
    commit=$(git rev-parse "refs/tags/$tag^{commit}")
    git merge-base --is-ancestor "$commit" origin/main || refuse "$tag is not on origin/main as last fetched"
    ;;
  *) refuse 'expected HEAD or a release tag' ;;
esac
version=${tag#v}
case $version in ''|*[!0-9A-Za-z.+-]*) refuse "invalid version: $version" ;; esac
stamp=$(TZ=UTC0 git show -s --format=%cd --date=format-local:%Y%m%d%H%M.%S "$commit")
. script/linux-platform.sh
name=agent-hub-$version-linux-$arch.tar.gz
tmp=$(mktemp -d)
cleanup() {
  if [ -s "$tmp/cid" ]; then docker rm -f "$(cat "$tmp/cid")" >/dev/null 2>&1 || :; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

echo "Building $name from $commit (committed files only)"
git -c tar.umask=0022 archive "$commit" >"$tmp/src.tar"
tar -xf "$tmp/src.tar" -C "$tmp" mix.exs mix.lock script/linux-release.Dockerfile \
  script/release-linux-trial.sh script/linux-trial.Dockerfile script/linux-trial.sh script/linux-platform.sh \
  script/mailbox-trial.sh
mkdir "$tmp/context"
mv "$tmp/mix.exs" "$tmp/mix.lock" "$tmp/context/"
docker build --platform "$platform" --build-arg ERL_FLAGS="$vm_flags" \
  --iidfile "$tmp/image" -f "$tmp/script/linux-release.Dockerfile" "$tmp/context"
echo "Prepared builder: $(cat "$tmp/image")"

for pass in first second; do
  mkdir "$tmp/$pass"
  docker create --platform "$platform" --env ERL_FLAGS="$vm_flags" --network none --init -i --cidfile "$tmp/cid" \
    "$(cat "$tmp/image")" sh -ec 'tar -xf -; exec sh rel/package.sh "$@"' sh \
    "$version" "$commit" "$stamp" >/dev/null
  cid=$(cat "$tmp/cid")
  docker start -ai "$cid" <"$tmp/src.tar"
  docker cp "$cid:/tmp/release/_build/package/." "$tmp/$pass/"
  docker rm "$cid" >/dev/null
  rm "$tmp/cid"
done
sh script/release-linux-compare.sh "$tmp/first/$name" "$tmp/second/$name"
echo 'Both Linux builds are byte-identical.'
set -- "$tmp/first/$name"
if [ -n "$from" ]; then set -- --from "$from" "$@"; fi
sh "$tmp/script/release-linux-trial.sh" "$@"
mkdir -p _build/package
cp "$tmp/first/$name" "$tmp/first/$name.sha256" _build/package/
echo "_build/package/$name"
cat "_build/package/$name.sha256"
