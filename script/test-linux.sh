#!/bin/sh
# Test a copy of the tracked working tree, without the host's .git, deps, _build or home.
set -eu
cd "$(dirname "$0")/.."
. script/linux-platform.sh
tmp=$(mktemp -d)
cleanup() {
  if [ -s "$tmp/cid" ]; then docker rm -f "$(cat "$tmp/cid")" >/dev/null; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# Only dependency installation needs network access. Keep the build context small.
mkdir "$tmp/config"
cp mix.exs mix.lock "$tmp/"
cp config/config.exs config/test.exs "$tmp/config/"
docker build --platform "$platform" --build-arg ERL_FLAGS="$vm_flags" --iidfile "$tmp/image" -f script/linux.Dockerfile "$tmp"
git ls-files -z >"$tmp/files"
COPYFILE_DISABLE=1 tar --no-xattrs -cf "$tmp/tree.tar" --null -T "$tmp/files"

docker create --platform "$platform" --env ERL_FLAGS="$vm_flags" --init --network none --cidfile "$tmp/cid" -i \
  "$(cat "$tmp/image")" sh -ec '
    tar -xf -
    git init -q -b main
    git add .
    git -c user.name=Tester -c user.email=test@example.invalid commit -qm snapshot
    elixir --version
    bun --version
    rc=0
    script/test-partitions.sh || { rc=1; cat tmp/test-partitions/*.log; }
    bun test test/amp test/opencode || rc=1
    exit "$rc"
  ' >/dev/null

script/test-lock.sh --wait-max 15m --what "Linux $arch suite" -- \
  sh -c 'exec docker start -ai "$1" <"$2"' sh "$(cat "$tmp/cid")" "$tmp/tree.tar"
