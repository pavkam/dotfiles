#!/bin/bash
# Runs every suite the Rex plugins have and prints one PASS/FAIL line each.
# Usage: tests/run-all.sh [lua|py|all] [output file]
cd "$(dirname "$0")/.." || exit 1
which=${1:-all}
out=${2:-/dev/stdout}
log=$(mktemp)
trap 'rm -f "$log"' EXIT
: > "$out"
fails=0
report() { # name status
  if [ "$2" = 0 ]; then echo "PASS $1" >> "$out"
  else fails=$((fails + 1)); echo "FAIL $1 :: $(grep -m3 -E 'rror|assert|traceback|FAIL' "$log" | tr '\n' ' ' | cut -c1-300)" >> "$out"; fi
}
if [ "$which" != py ]; then
  rexdo=" files_actions files_archive files_location files_native files_operations files_replace notes_actions notes_routing plugins plugins_io ui ui_bundle ui_memory ui_read_steps "
  for t in tests/*.lua; do
    name=$(basename "$t" .lua)
    case $name in *_spec|ui_bench|burst) continue ;; esac
    [ "$name" = plugins ] && continue # plugins_io runs all its checks
    if [[ "$rexdo" == *" $name "* ]]; then cmd=(rex "do" "$PWD/$t"); else cmd=(lua "$PWD/$t"); fi
    timeout 300 "${cmd[@]}" > "$log" 2>&1; rc=$?
    if [ $rc = 0 ] && grep -qE '^(lua: |Error)|stack traceback' "$log"; then rc=1; fi
    report "[${cmd[0]}] $name" $rc
  done
  ~/.luarocks/bin/busted > "$log" 2>&1; report "[busted] specs" $?
fi
if [ "$which" != lua ]; then
  for t in tasks task_cli task_reminders task_transport task_coordination task_scheduling; do
    [ -f "tests/$t.py" ] || continue
    timeout 600 python3 -B "tests/$t.py" > "$log" 2>&1; report "[python] $t" $?
  done
  python3 -B -m unittest discover -s backend/tests > "$log" 2>&1; report "[python] backend" $?
fi
exit $((fails > 0))
