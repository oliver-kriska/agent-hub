# shellcheck shell=sh
# Sourced before the VM starts. Leave a higher limit alone and never change the hard limit.
# A login service can inherit only 256 files; 200 sessions already needed 351 in the trial.
rel_soft=$(ulimit -S -n 2>/dev/null) || rel_soft=''
if [ "$rel_soft" -lt 4096 ] 2>/dev/null; then
  rel_hard=$(ulimit -H -n 2>/dev/null) || rel_hard=''
  case $rel_hard in
    unlimited) rel_hard=4096 ;;
    '' | *[!0-9]*) rel_hard=$rel_soft ;;
  esac
  if [ "$rel_hard" -gt 4096 ]; then rel_hard=4096; fi
  ulimit -S -n "$rel_hard" 2>/dev/null || true
fi
