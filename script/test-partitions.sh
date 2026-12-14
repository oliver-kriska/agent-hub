#!/bin/sh
# The test suite as N partitions side by side: `mix test --partitions N`, one BEAM for each
# MIX_TEST_PARTITION from 1 to N, each with its own folder, database and socket (by OS pid:
# config/test.exs). Waits for all of them, prints a line for each and the failing tests, and
# exits 1 when any partition failed (or did not finish), else 0.
#
#   script/test-partitions.sh [-n N] [--failed] [-- mix test options]
#
#   -n N       how many partitions (default 5, or TEST_PARTITIONS)
#   --failed   only what failed in the last run: partition I reruns the failures in its own
#              list (config/test.exs keeps one per MIX_TEST_PARTITION), with the last run's N
#              unless -n says otherwise
#   -- ...     passed to every partition's `mix test` (for example --slowest 30)
#
# Each partition's output: tmp/test-partitions/N-I.log. A partition runs whole test files, so
# it takes at least as long as its slowest one. With script/test-partitions.times (seconds
# for the slowest files, and one "*" line for every other file), a whole-suite run deals the
# files out itself: heaviest first, each to the partition with the least so far, written to
# N-plan.txt. Without that file, or when anything but options follows -- (test files), mix
# deals them out round-robin by name (`--partitions N`).
#
# It checks neither the machine's load nor a gate's lock file: that is the caller's part. Two
# runs with the same N at once write the same logs and lists: run one at a time. The failed
# list is read from ExUnit's footer (the FILE:LINE line under each failure); an ExUnit that
# prints it otherwise leaves the list empty, while the exit status still says which failed.
set -u
cd "$(dirname "$0")/.." || exit 2

n=
failed=

while [ $# -gt 0 ]; do
  if [ "$1" = "-n" ] && [ $# -ge 2 ]; then
    n=$2
    shift 2
  elif [ "$1" = "--failed" ]; then
    failed=--failed
    shift
  elif [ "$1" = "--" ]; then
    shift
    break
  else
    echo "usage: script/test-partitions.sh [-n N] [--failed] [-- mix test options]" >&2
    exit 2
  fi
done

logs=tmp/test-partitions

# --failed goes by the last run's N unless told otherwise: partition I's list holds what
# partition I of that run failed
if [ -z "$n" ] && [ -n "$failed" ] && [ -f "$logs/last-n" ]; then
  read -r n <"$logs/last-n"
fi
n=${n:-${TEST_PARTITIONS:-5}}

case $n in
  '' | *[!0-9]* | 0)
    echo "test-partitions: -n takes a whole number from 1 up, not '$n'" >&2
    exit 2
    ;;
esac

mkdir -p "$logs" || exit 1
[ -n "$failed" ] || echo "$n" >"$logs/last-n"

# compiled once, before the partitions start: N BEAMs compiling the same build at once would
# race on it
# shellcheck disable=SC2209 # an environment for mix, not an assignment
if ! MIX_ENV=test mix compile >"$logs/compile.log" 2>&1; then
  cat "$logs/compile.log" >&2
  echo "test-partitions: the test build did not compile" >&2
  exit 1
fi

# an interrupt ends every partition and its test VM, not only this script (and not a caller
# that shares its process group, as kill 0 would)
pids=
# shellcheck disable=SC2154 # p is the trap's own loop variable
trap 'trap - INT TERM; for p in $pids; do pkill -TERM -P "$p"; kill "$p"; done 2>/dev/null; exit 130' INT TERM

# --failed: each partition reruns the failures in its own manifest, without --partitions: mix
# deals the files out after narrowing them to the failed ones, so with --partitions a
# partition would keep only every Nth of its own failed files
split="--partitions $n"
[ -n "$failed" ] && split=

# the files dealt out by their measured time (see the top); not for --failed, nor for files
# given after --
times=script/test-partitions.times
balanced=
given=
# anything after -- that is not an option may be a path (an option's value too): then mix deals
for a in "$@"; do
  case $a in -*) ;; *) given=1 ;; esac
done
if [ -z "$failed" ] && [ -z "$given" ] && [ "$n" -gt 1 ] && [ -f "$times" ]; then
  find test -name '*_test.exs' | LC_ALL=C sort | awk -v n="$n" -v times="$times" '
    BEGIN {
      rest = 1
      while ((getline line < times) > 0) {
        if (line ~ /^#/ || line !~ /[^ ]/) continue
        split(line, f, " ")
        if (f[2] == "*") rest = f[1]; else w[f[2]] = f[1]
      }
    }
    { k++; file[k] = $0; wt[$0] = ($0 in w) ? w[$0] : rest }
    END {
      for (i = 2; i <= k; i++) {
        x = file[i]
        for (j = i - 1; j >= 1 && wt[file[j]] < wt[x]; j--) file[j + 1] = file[j]
        file[j + 1] = x
      }
      for (i = 1; i <= k; i++) {
        best = 1
        for (p = 2; p <= n; p++) if (load[p] < load[best]) best = p
        load[best] += wt[file[i]]
        print best, file[i]
      }
      for (p = 1; p <= n; p++) printf "%s%d", (p > 1 ? " / " : ""), load[p] > "/dev/stderr"
      print "" > "/dev/stderr"
    }' >"$logs/$n-plan.txt" 2>"$logs/$n-plan-load.txt"
  if [ $? != 0 ] || [ ! -s "$logs/$n-plan.txt" ]; then
    cat "$logs/$n-plan-load.txt" >&2
    echo "test-partitions: no plan from $times (see above)" >&2
    exit 1
  fi
  balanced=1
  echo "dealt out by $times: about $(cat "$logs/$n-plan-load.txt") s; files in $logs/$n-plan.txt"
fi

started=$(date +%s)
i=1
while [ "$i" -le "$n" ]; do
  rm -f "$logs/$n-$i.status"
  (
    s=$(date +%s)
    if [ -n "$balanced" ]; then
      files=$(awk -v p="$i" '$1 == p { print $2 }' "$logs/$n-plan.txt")
      if [ -n "$files" ]; then
        # shellcheck disable=SC2086 # one word per file; test paths hold no spaces
        MIX_TEST_PARTITION=$i mix test $files "$@" >"$logs/$n-$i.log" 2>&1
        code=$?
      else
        echo "There are no tests to run" >"$logs/$n-$i.log"
        code=0
      fi
    else
      MIX_TEST_PARTITION=$i mix test $split $failed "$@" >"$logs/$n-$i.log" 2>&1
      code=$?
    fi
    echo "$code $(($(date +%s) - s))" >"$logs/$n-$i.status"
  ) &
  pids="$pids $!"
  i=$((i + 1))
done
wait

status=0
empty=0
i=1
while [ "$i" -le "$n" ]; do
  if [ -f "$logs/$n-$i.status" ]; then
    read -r code secs <"$logs/$n-$i.status"
  else
    code=none secs='?'
  fi
  # "Result: 782 passed, 5 skipped" (Elixir 1.20), "780 tests, 0 failures" before it
  summary=$(grep -E '^Result: |^[0-9]+ (doctests?, )?tests?, [0-9]+ failures?' "$logs/$n-$i.log" | tail -n 1)
  # files given on the command line: mix deals them out too, and a partition that gets none
  # of them exits 1 with this line; only when every partition does is a path wrong
  if [ "$code" = 1 ] && [ -z "$summary" ] &&
    grep -q 'Paths given to "mix test" did not match any directory/file' "$logs/$n-$i.log"; then
    summary="none of the given files in this partition"
    code=0
    empty=$((empty + 1))
  fi
  echo "partition $i of $n: exit $code after $secs s: ${summary:-no summary line (see $logs/$n-$i.log)}"
  [ "$code" = 0 ] || status=1
  i=$((i + 1))
done

if [ "$empty" = "$n" ]; then
  echo "test-partitions: no partition found the given files" >&2
  status=1
fi

# the failing tests, as `mix test FILE:LINE` takes them
cat "$logs/$n"-*.log | grep -E '^ +test/[^ ]+\.exs:[0-9]+$' | sed 's/^ *//' | sort -u >"$logs/$n-failed.txt"
if [ -s "$logs/$n-failed.txt" ]; then
  echo "failed (also in $logs/$n-failed.txt):"
  sed 's/^/  /' "$logs/$n-failed.txt"
fi

echo "$n partitions: $(($(date +%s) - started)) s in all; logs in $logs"
exit $status
