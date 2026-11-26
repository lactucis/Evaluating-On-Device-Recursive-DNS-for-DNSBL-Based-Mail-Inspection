#!/usr/bin/env bash
# Acceptance test of the whole testbed: every configuration and the failure cases.
# Each case is a short open-loop run (results are device checks, not paper results).
#   case            expectation
#   A block         every check -> policy_error (public resolver refused by the DNSBL)
#   A allow         listed / not_listed, all matching the ground truth
#   B, C            listed / not_listed, all matching the ground truth
#   C loss 100%     upstream unreachable -> must NOT be counted as not_listed
#   C stopped res.  resolver process killed -> must NOT be counted as not_listed
# Usage: acceptance.sh [case ...]   (default: all cases)
set -uo pipefail
TB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # the testbed folder
RUNARGS=(--rate 10 --duration 10 --warmup 2 --pool 1000)

symbols() { # print the distinct outcome / test-DNSBL symbol sets of the given run
  echo "  outcome | tb_symbols:"
  awk -F, 'NR>1 && $3=="measure" {print $13" | "$15}' "$1/messages.csv" \
    | sed -E 's/\[[0-9.]+:/[/' | sort | uniq -c | sed 's/^/   /'
}

run_case() { # name up-args... -- extra
  local name=$1; shift
  echo; echo "===== $name"
  if ! timeout 150 bash "$TB/tb.sh" up "$@" > /tmp/tb-up.log 2>&1; then
    echo "  up failed:"; tail -3 /tmp/tb-up.log; return
  fi
  if [[ $name == C-resolver-stopped ]]; then
    kill "$(cat /var/lib/dnsbl-testbed/resolver/named.pid)"; sleep 1
    timeout 300 bash "$TB/tb.sh" run "accept-$name" "${RUNARGS[@]}" > /tmp/tb-run.log 2>&1
  else
    timeout 300 bash "$TB/tb.sh" run "accept-$name" "${RUNARGS[@]}" --cold > /tmp/tb-run.log 2>&1
  fi
  local dir; dir=/var/lib/dnsbl-testbed/$(awk '/^results:/{print $2}' /tmp/tb-run.log)
  grep -E 'outcomes|C_r|latency' /tmp/tb-run.log
  [[ -d $dir ]] && symbols "$dir"
}

cases=("$@")
[[ ${#cases[@]} -eq 0 ]] && cases=(A-block A-allow B C C-loss100 C-resolver-stopped)
for c in "${cases[@]}"; do
  case $c in
    A-block) run_case "$c" A --delay 20;;
    A-allow) run_case "$c" A --delay 20 --policy allow;;
    B) run_case "$c" B --delay 20;;
    C) run_case "$c" C --delay 20;;
    C-loss100) run_case "$c" C --delay 20 --loss 100;;
    C-resolver-stopped) run_case "$c" C --delay 20;;
    *) echo "unknown case $c";;
  esac
done
bash "$TB/tb.sh" down > /dev/null
