#!/bin/sh
# Scans the tracked tree for secrets with gitleaks:
#
#   script/secrets-scan.sh [REV]      (REV: default HEAD)
#
# - What it scans: the files git tracks at REV (git archive into a temporary folder), without
#   .claude/. _build, deps, var and untracked files stay out.
# - Rules: .gitleaks.toml at the top of this checkout: gitleaks' default rules, the shape of a hub
#   name's secret, and allowlists for false positives only, each with its reason.
# - Exit codes:
#   - 0, with one line, when gitleaks is not installed (brew install gitleaks);
#   - 0 when nothing is found;
#   - 1 on a finding, with each finding's rule and file:line. Values stay redacted: never copy
#     a value from a run into a note, a commit or a log. A real one comes out of the tree and is
#     rotated; a person decides the rest.
#   - 2 when git or gitleaks itself fails.
set -u

if ! command -v gitleaks >/dev/null 2>&1; then
  echo "secrets-scan: gitleaks is not installed: nothing scanned (brew install gitleaks)"
  exit 0
fi

rev=${1:-HEAD}
root=$(git rev-parse --show-toplevel) || exit 2
config="$root/.gitleaks.toml"
[ -f "$config" ] || { echo "secrets-scan: no $config" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/secrets-scan.XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT
trap 'exit 2' INT TERM HUP

git -C "$root" archive "$rev" | tar -x -C "$tmp" || { echo "secrets-scan: cannot export $rev" >&2; exit 2; }
rm -rf "$tmp/.claude"

start=$(date +%s)
cd "$tmp" || exit 2
gitleaks dir . --config "$config" --redact --no-banner --no-color --verbose --exit-code 1 2>&1
code=$?
took=$(( $(date +%s) - start ))

case $code in
  0) echo "secrets-scan: $rev: no findings (${took}s)" ;;
  1) echo "secrets-scan: $rev: findings above (values redacted; ${took}s)" ;;
  *) echo "secrets-scan: gitleaks failed (exit $code)" >&2; exit 2 ;;
esac
exit $code
