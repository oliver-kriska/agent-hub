#!/bin/sh
# The release cut up to publishing, as one command: build the archive for a tag in a clone
# under /tmp, stage its Homebrew formula, try it with script/release-trial.sh, and print what
# is left for a person to do.
#
#   script/release-build.sh [--from OLDER_ARCHIVE | --import-from CHIEF_ARCHIVE] [--out DIR] [--keep] TAG
#
# It NEVER publishes, pushes, tags or installs: no `gh release`, no `git push`, no `brew`, and
# nothing under ~/.local/agent-hub. The steps that do are printed at the end, for a person.
#
# 1. It refuses (exit 2) unless TAG exists in this checkout, is annotated, and points at a
#    commit that is an ancestor of origin/main as this checkout last fetched it (it does not
#    fetch), and unless origin is the GitHub repository rel/make-formula.sh's repo= names at
#    TAG: a release published from here goes to origin, and the formula installs from repo=.
# 2. It waits while the gate runs (the lock /tmp/chief-gate.lock says "GATE running"), at most
#    30 minutes: a build takes every core for a minute or two.
# 3. A clone of this checkout in the new folder /tmp/release-build-VERSION, at TAG (a path without
#    the builder's home or login name, which rel/check-paths.sh refuses; always the same one,
#    because the build's path stays in the code: Ecto's queries and other macros keep their
#    source file's absolute path, so only builds of a tag in the same path give the same
#    archive, byte for byte; rel/package.sh), then
#    `MIX_ENV=prod mix deps.get --only prod` and `MIX_ENV=prod sh rel/package.sh`, their output
#    in build.log. Mise's versions: MISE_ERLANG_VERSION (default 29.0.5) and
#    MISE_ELIXIR_VERSION (default 1.20.4-otp-29), as a folder outside a checkout needs them.
# 4. `rel/make-formula.sh --public ARCHIVE` stages the formula, agent-hub.rb.staged: the public
#    form, which downloads the asset by its plain URL (no GitHub login for an install).
# 5. script/release-trial.sh on the archive (with --from OLDER_ARCHIVE: the upgrade from that
#    release too; with --import-from CHIEF_ARCHIVE: the import of a chief install's data folder
#    into this release before its first start; one or the other), its output in trial.log.
# The archive, its .sha256, the staged formula and the logs go to the output folder (--out DIR,
# new or empty; default a new /tmp/release-VERSION.XXXXXX). The clone is removed, kept
# with --keep. Then one summary block, "==== RELEASE BUILD SUMMARY", with the commands left.
# Exit 0 when the build, the formula and the trial all passed, 1 when one did not, 2 refused.
#
# Settings for tests: HUB_BUILD_BASE (where the folders are made, default /tmp),
# HUB_BUILD_MIX (default mix), HUB_BUILD_TRIAL (default script/release-trial.sh beside this),
# CHIEF_GATE_LOCK (default /tmp/chief-gate.lock).
set -u

usage() {
  echo "usage: script/release-build.sh [--from OLDER_ARCHIVE | --import-from CHIEF_ARCHIVE] [--out DIR] [--keep] TAG" >&2
  exit 2
}
refuse() {
  echo "release-build: not started: $1" >&2
  exit 2
}
# OWNER/REPO of a github.com remote URL (https, ssh or scp form), empty for any other URL
github_repo() {
  printf '%s\n' "$1" |
    sed -n -E 's#^(https://github\.com/|ssh://git@github\.com/|git@github\.com:)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$#\2#p' |
    sed 's/\.git$//'
}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

from=
import_from=
out=
keep=
tag=
while [ $# -gt 0 ]; do
  case $1 in
    --from) [ $# -ge 2 ] || usage; from=$2; shift 2 ;;
    --import-from) [ $# -ge 2 ] || usage; import_from=$2; shift 2 ;;
    --out) [ $# -ge 2 ] || usage; out=$2; shift 2 ;;
    --keep) keep=1; shift ;;
    -*) usage ;;
    *) [ -z "$tag" ] || usage; tag=$1; shift ;;
  esac
done
[ -n "$tag" ] || usage
[ -z "$from" ] || [ -z "$import_from" ] || usage

here=$(CDPATH='' cd "$(dirname "$0")" && pwd -P)
src=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null) || refuse "$here is not in a git checkout"
trial=${HUB_BUILD_TRIAL:-$here/release-trial.sh}
mix=${HUB_BUILD_MIX:-mix}
base=${HUB_BUILD_BASE:-/tmp}
lock=${CHIEF_GATE_LOCK:-/tmp/chief-gate.lock}

# -- the tag ------------------------------------------------------------------------------------
git -C "$src" rev-parse -q --verify "refs/tags/$tag" >/dev/null || refuse "no tag $tag in $src"
[ "$(git -C "$src" cat-file -t "refs/tags/$tag")" = tag ] || refuse "$tag is not an annotated tag"
commit=$(git -C "$src" rev-parse "refs/tags/$tag^{commit}")
git -C "$src" rev-parse -q --verify refs/remotes/origin/main >/dev/null || refuse "no origin/main in $src: fetch first"
git -C "$src" merge-base --is-ancestor "$commit" refs/remotes/origin/main ||
  refuse "$tag ($(printf '%.7s' "$commit")) is not on origin/main as last fetched"
version=${tag#v}
case $tag in
  v[0-9]*) ;;
  *) refuse "$tag is not a release tag (v and a version)" ;;
esac
case $version in
  *[!0-9A-Za-z.+-]*) refuse "$tag has characters a release version does not" ;;
esac
# -- where a release from here goes ------------------------------------------------------------
formula_repo=$(git -C "$src" show "$commit:rel/make-formula.sh" 2>/dev/null | sed -n 's/^repo=\([^ ]*\)$/\1/p' | head -n 1)
[ -n "$formula_repo" ] || refuse "rel/make-formula.sh at $tag names no repository (repo=)"
origin_url=$(git -C "$src" remote get-url origin 2>/dev/null) || refuse "no origin remote in $src"
origin_repo=$(github_repo "$origin_url")
[ "$(lower "$origin_repo")" = "$(lower "$formula_repo")" ] ||
  refuse "origin is ${origin_repo:-$origin_url}, but the formula installs from $formula_repo (repo= in rel/make-formula.sh at $tag): a release published from here would not be where the formula looks"
if [ -n "$from" ]; then
  [ -f "$from" ] || refuse "no older archive $from"
  from=$(CDPATH='' cd "$(dirname "$from")" && pwd -P)/$(basename "$from")
fi
if [ -n "$import_from" ]; then
  [ -f "$import_from" ] || refuse "no chief archive $import_from"
  import_from=$(CDPATH='' cd "$(dirname "$import_from")" && pwd -P)/$(basename "$import_from")
fi
if [ -n "$out" ]; then
  mkdir -p "$out" 2>/dev/null || refuse "cannot make $out"
  [ -z "$(ls -A "$out")" ] || refuse "$out is not empty"
  out=$(CDPATH='' cd "$out" && pwd -P)
else
  out=$(mktemp -d "$base/release-$version.XXXXXX") || refuse "no output folder in $base"
  out=$(CDPATH='' cd "$out" && pwd -P)
fi

clone=
child=
summary=$out/summary
: >"$summary"
failed=0
ok() { printf '%-9s ok   %s\n' "$1" "$2" >>"$summary"; }
fail() {
  printf '%-9s FAIL %s\n' "$1" "$2" >>"$summary"
  failed=1
}

finish() {
  trap '' INT TERM HUP
  trap - EXIT
  code=$1
  # a build or a trial still running: it is stopped too (the trial cleans up after itself)
  if [ -n "$child" ] && kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null
    wait "$child" 2>/dev/null
  fi
  [ "$failed" = 0 ] || [ "$code" != 0 ] || code=1
  if [ -n "$clone" ]; then
    if [ -n "$keep" ]; then where="$clone (kept)"; else rm -rf "$clone"; where="$clone (removed)"; fi
  else
    where="none made"
  fi
  {
    echo "==== RELEASE BUILD SUMMARY"
    printf '%-9s %s\n' tag "$tag (commit $commit)"
    printf '%-9s %s\n' clone "$where"
    printf '%-9s %s\n' out "$out"
    cat "$summary"
    if [ -n "${name:-}" ] && [ -f "$out/$name" ]; then
      printf '%-9s %s\n' archive "$out/$name"
      printf '%-9s %s\n' sha256 "$(awk '{ print $1 }' "$out/$name.sha256" 2>/dev/null)"
    fi
    [ ! -s "$out/agent-hub.rb.staged" ] || printf '%-9s %s\n' formula "$out/agent-hub.rb.staged"
    if [ "$code" = 0 ]; then
      pre=
      case $version in *-*) pre=" --prerelease" ;; esac
      linux="$src/_build/package/agent-hub-$version-linux"
      echo "Left for a person (this script ran none of them):"
      echo "  # First build and try both Linux archives from $tag with script/release-linux.sh (see docs/developing.md)."
      echo "  git push origin $tag"
      echo "  gh release create $tag$pre --verify-tag --title \"agent-hub $tag\" --notes-file NOTES.md \\"
      echo "    '$out/$name' '$out/$name.sha256' \\"
      echo "    '$linux-arm64.tar.gz' '$linux-arm64.tar.gz.sha256' \\"
      echo "    '$linux-x86_64.tar.gz' '$linux-x86_64.tar.gz.sha256'"
      echo "  # then in a checkout at origin/main (cmp differs only if rel/make-formula.sh changed since the tag):"
      echo "  sh rel/make-formula.sh $version && cmp Formula/agent-hub.rb '$out/agent-hub.rb.staged' && sh rel/make-formula.sh --check"
      echo "  git commit -m \"Formula: install the $version release\" Formula/agent-hub.rb && git push origin HEAD:main"
      echo "  # then, as a stranger would (no GitHub login; brew upgrade in place of install where it is installed):"
      echo "  curl -fsSIL -o /dev/null https://github.com/$formula_repo/releases/download/$tag/$name && echo the asset is public"
      echo "  brew tap $formula_repo https://github.com/$formula_repo.git && brew install $formula_repo/agent-hub"
    fi
    printf '%-9s %s\n' exit "$code"
  }
  exit "$code"
}
trap 'finish 130' INT
trap 'finish 143' TERM
trap 'finish 129' HUP
trap 'finish 1' EXIT

# -- not while the gate runs -------------------------------------------------------------------
# a gate's lock names its pid: one whose process is gone is left over, and not waited for
gate_runs() {
  [ "$(awk '{ print $1, $2; exit }' "$lock" 2>/dev/null)" = "GATE running" ] || return 1
  p=$(sed -n '1s/.*(pid \([0-9][0-9]*\)).*/\1/p' "$lock" 2>/dev/null)
  [ -z "$p" ] || kill -0 "$p" 2>/dev/null
}
waited=0
said=
while gate_runs && [ "$waited" -lt 1800 ]; do
  [ -n "$said" ] || echo "release-build: waiting for the gate to end (at most 30 min): $(head -n 1 "$lock")" >&2
  said=1
  sleep 10 &
  child=$!
  wait "$child"
  child=
  waited=$((waited + 10))
done
if gate_runs; then
  fail gate "still running after 30 min: $(head -n 1 "$lock")"
  finish 1
fi

# -- the build ---------------------------------------------------------------------------------
if ! mkdir -m 700 "$base/release-build-$version" 2>/dev/null; then
  fail clone "$base/release-build-$version is there already (an earlier build kept, or one running): remove it first"
  finish 1
fi
clone=$base/release-build-$version
clone=$(CDPATH='' cd "$clone" && pwd -P)
log=$out/build.log
if ! { git clone -q "$src" "$clone" && git -C "$clone" -c advice.detachedHead=false checkout -q "$commit"; } >"$log" 2>&1; then
  fail clone "$(tail -n 1 "$log")"
  finish 1
fi
ok clone "$tag at $(printf '%.7s' "$commit") in $clone"
export MISE_ERLANG_VERSION="${MISE_ERLANG_VERSION:-29.0.5}"
export MISE_ELIXIR_VERSION="${MISE_ELIXIR_VERSION:-1.20.4-otp-29}"
# the caller's own build paths would take the build out of the clone
unset MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE ERL_LIBS
started=$(date +%s)
# long steps run as a child that a stop can reach (a trap waits for a foreground one)
(cd "$clone" && MIX_ENV=prod "$mix" deps.get --only prod && MIX_ENV=prod sh rel/package.sh) >>"$log" 2>&1 &
child=$!
if ! wait "$child"; then
  fail build "see $log: $(tail -n 1 "$log")"
  finish 1
fi
archive=
for a in "$clone"/_build/package/agent-hub-"$version"-macos-*.tar.gz; do
  [ -f "$a" ] && archive=$a && break
done
if [ -z "$archive" ] || [ ! -f "$archive.sha256" ]; then
  fail build "no _build/package/agent-hub-$version-macos-*.tar.gz with its .sha256 (see $log)"
  finish 1
fi
name=$(basename "$archive")
built=$(tar -xOzf "$archive" "agent-hub-$version/BUILD" 2>/dev/null)
case $built in
  "agent-hub $version (commit $commit)"*) ;;
  *)
    fail build "the archive's BUILD is not agent-hub $version (commit $commit): $built"
    finish 1
    ;;
esac
cp "$archive" "$archive.sha256" "$out/"
(cd "$out" && shasum -a 256 -c "$name.sha256" >/dev/null 2>&1) || { fail build "the copy in $out does not match its .sha256"; finish 1; }
ok build "$name in $(($(date +%s) - started)) s"

if (cd "$clone" && sh rel/make-formula.sh --public "$archive") >"$out/agent-hub.rb.staged" 2>"$out/formula.log" && [ -s "$out/agent-hub.rb.staged" ]; then
  ok formula "staged from the archive (agent-hub.rb.staged)"
else
  fail formula "rel/make-formula.sh --public failed: $(tail -n 1 "$out/formula.log")"
fi

# -- the trial ---------------------------------------------------------------------------------
if [ -n "$from" ]; then
  sh "$trial" --from "$from" "$out/$name" >"$out/trial.log" 2>&1 &
elif [ -n "$import_from" ]; then
  sh "$trial" --import-from "$import_from" "$out/$name" >"$out/trial.log" 2>&1 &
else
  sh "$trial" "$out/$name" >"$out/trial.log" 2>&1 &
fi
child=$!
wait "$child"
rc=$?
child=
if [ "$rc" = 0 ]; then ok trial "exit 0 (trial.log)"; else fail trial "exit $rc: $(grep -c ' FAIL ' "$out/trial.log") failed (trial.log)"; fi
sed -n '/^==== RELEASE TRIAL SUMMARY/,$p' "$out/trial.log"
finish 0
