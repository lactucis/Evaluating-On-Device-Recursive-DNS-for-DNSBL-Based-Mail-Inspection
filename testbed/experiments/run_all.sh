#!/usr/bin/env bash
# Run the planned DNSBL experiments E1-E3 (conditions: Section 3.4 and Table 2 of the manuscript).
#
#   run_all.sh [--only E1|E2|E3] [--reps N] [--duration S] [--warmup S] [--tag T] [--dry-run]
#   --tag T prefixes run names (e.g. a short pipeline test), so they never count as planned runs.
#
# - Every run starts a fresh testbed (tb.sh up) and a cold resolver cache, so repetitions are
#   independent. Repetition k uses --seed k.
# - The order of all runs is shuffled with a fixed seed, so slow drift of the host does not
#   line up with one configuration.
# - Resumable: a run whose result folder (..._<run name>) already has summary.json is skipped.
set -uo pipefail
TB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # the testbed folder
RESULTS=$TB/../results
REPS=3 DURATION=60 WARMUP=10 ONLY="" DRY=0 TAG=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --only) ONLY=$2; shift 2;;
    --reps) REPS=$2; shift 2;;
    --duration) DURATION=$2; shift 2;;
    --warmup) WARMUP=$2; shift 2;;
    --tag) TAG="$2-"; shift 2;;
    --dry-run) DRY=1; shift;;
    *) echo "unknown option $1"; exit 1;;
  esac
done

MISS=65536   # sender-IP pool: mostly new names (cache misses)
HIT=1000     # sender-IP pool: names repeat often (cache hits)

# name | tb.sh up arguments | tb.sh run arguments (without duration/warmup/seed)
plan() {
  # E1 (RQ1): resolution path vs check completion, light load
  echo "E1-A-block|A --delay 20|--rate 100 --pool $MISS"
  echo "E1-A-allow|A --delay 20 --policy allow|--rate 100 --pool $MISS"
  echo "E1-B|B --delay 20|--rate 100 --pool $MISS"
  echo "E1-C|C --delay 20|--rate 100 --pool $MISS"
  # E2 (RQ2): B vs C under equal resources, offered load x cache reuse
  for cfg in B C; do
    for rate in 500 1000 2000 3000 4000 5000 6000; do
      echo "E2-$cfg-r$rate-miss|$cfg --delay 20|--rate $rate --pool $MISS"
      echo "E2-$cfg-r$rate-hit|$cfg --delay 20|--rate $rate --pool $HIT"
    done
  done
  # E3 (RQ3): one environment factor at a time, 1000 msg/s, mostly cache misses
  # (delay 20 ms / loss 0 / LAN 0 / 4 CPUs is the E2 point E2-*-r1000-miss)
  for cfg in B C; do
    for d in 0 10 50; do echo "E3-$cfg-delay$d|$cfg --delay $d|--rate 1000 --pool $MISS"; done
    for l in 1 5; do echo "E3-$cfg-loss$l|$cfg --delay 20 --loss $l|--rate 1000 --pool $MISS"; done
    for t in 1 4; do echo "E3-$cfg-cpu$((2 * t))|$cfg --delay 20 --threads $t --mem $((1024 * t))|--rate 1000 --pool $MISS"; done
  done
  for lan in 0.25 1; do echo "E3-B-lan$lan|B --delay 20 --lan-delay $lan|--rate 1000 --pool $MISS"; done
}

mkdir -p "$RESULTS"
LOG=$RESULTS/run_all.log
runs=()
while IFS='|' read -r name upargs runargs; do
  [[ -n $ONLY && $name != "$ONLY"-* ]] && continue
  for k in $(seq 1 "$REPS"); do runs+=("$TAG$name-rep$k|$upargs|$runargs --seed $k"); done
done < <(plan)
mapfile -t runs < <(printf '%s\n' "${runs[@]}" | python3 -c "import sys,random; l=sys.stdin.read().splitlines(); random.Random(2026).shuffle(l); print('\n'.join(l))")

[[ $DRY == 1 ]] || echo "$(date -Is) run_all: ${#runs[@]} runs, reps=$REPS, duration=${DURATION}s, warmup=${WARMUP}s" | tee -a "$LOG"
i=0
for r in "${runs[@]}"; do
  i=$((i + 1))
  IFS='|' read -r name upargs runargs <<< "$r"
  if compgen -G "$RESULTS/*_$name/summary.json" > /dev/null; then
    echo "[$i/${#runs[@]}] skip $name (done)"; continue
  fi
  if [[ $DRY == 1 ]]; then echo "[$i/${#runs[@]}] $name :: up $upargs :: run $runargs"; continue; fi
  echo "$(date -Is) [$i/${#runs[@]}] $name :: up $upargs :: run $runargs" | tee -a "$LOG"
  # shellcheck disable=SC2086
  if ! timeout 200 bash "$TB/tb.sh" up $upargs > /tmp/run_all_up.log 2>&1; then
    echo "  UP FAILED" | tee -a "$LOG"; tail -5 /tmp/run_all_up.log >> "$LOG"; continue
  fi
  # shellcheck disable=SC2086
  timeout $(( DURATION + WARMUP + 300 )) bash "$TB/tb.sh" run "$name" $runargs \
    --duration "$DURATION" --warmup "$WARMUP" --cold 2>&1 | sed 's/^/  /' | tee -a "$LOG"
done
bash "$TB/tb.sh" down > /dev/null
echo "$(date -Is) run_all: finished" | tee -a "$LOG"
