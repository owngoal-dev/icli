#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for process enumeration via proc_listpids + proc_pidinfo.
# Verifies inline libproc struct layouts against Darwin headers, tests buffer
# growth and liveness checks, and guards against reintroducing KERN_PROC_ALL.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun clang -std=c11 -Wall -Wextra -Werror -ISources/IcliSystemPrivate \
  Tests/ProcessList/main.c -o "$work/process-list-tests"
"$work/process-list-tests"

# KERN_PROC_ALL invokes XNU's proc_iterate without PROC_NOWAITTRANS and sleeps
# uninterruptibly on P_LINTRANSIT processes; keep it out of Sources.
hits="$(grep -rn 'KERN_PROC_ALL' Sources | grep -v '^[^:]*:[0-9]*: *//' || true)"
if [ -n "$hits" ]; then
  echo "FAIL: KERN_PROC_ALL found in Sources (use icli_list_pids / proc_listpids instead):" >&2
  echo "$hits" >&2
  exit 1
fi
echo "process list guard: no KERN_PROC_ALL in Sources"
