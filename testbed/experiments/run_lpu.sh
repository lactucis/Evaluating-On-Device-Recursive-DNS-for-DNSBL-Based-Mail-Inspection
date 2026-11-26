#!/usr/bin/env bash
# L/P/U decomposition runs (Equation 1 of the manuscript): packet captures at the client side
# and at the upstream side of the resolver while the normal load generator runs.
#
#   run_lpu.sh [--rates "100 1000 3000 6000"] [--reps 3] [--duration 60] [--warmup 10]
#
# Capture points (tcpdump, UDP port 53, nanosecond timestamps):
#   B: insp:i0 (inspector side of the LAN), res:r0 (resolver side of the LAN), res:r1 (upstream)
#   C: insp:lo (inspector <-> resolver on 127.0.0.1),                     insp:r1 (upstream)
# tcpdump runs in the load slice (CPUs outside the resource budget).
# Run folders: results/<id>_LPU-<cfg>-r<rate>-rep<k>/ with summary.json from the generator and
# pcap/ with the captures. Analysis: tools/lpu.py. Resumable like run_all.sh.
set -uo pipefail
TB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # the testbed folder
RESULTS=$TB/../results
RUN=/var/lib/dnsbl-testbed
RATES="100 1000 3000 6000" REPS=3 DURATION=60 WARMUP=10
while [[ $# -gt 0 ]]; do
  case $1 in
    --rates) RATES=$2; shift 2;;
    --reps) REPS=$2; shift 2;;
    --duration) DURATION=$2; shift 2;;
    --warmup) WARMUP=$2; shift 2;;
    *) echo "unknown option $1"; exit 1;;
  esac
done
mkdir -p "$RESULTS"; LOG=$RESULTS/lpu_runs.log
runs=()
for cfg in B C; do for r in $RATES; do for k in $(seq 1 "$REPS"); do runs+=("$cfg|$r|$k"); done; done; done
mapfile -t runs < <(printf '%s\n' "${runs[@]}" | python3 -c "import sys,random; l=sys.stdin.read().splitlines(); random.Random(2027).shuffle(l); print('\n'.join(l))")
echo "$(date -Is) lpu_runs: ${#runs[@]} runs" | tee -a "$LOG"

cap() { # ns dev file
  systemd-run --scope --quiet --collect --slice=tb-load.slice --unit="tb-cap-$1-$2" \
    ip netns exec "$1" tcpdump -i "$2" -n -s 160 -B 32768 --time-stamp-precision=nano \
    -w "$3" udp port 53 </dev/null >"$3.log" 2>&1 &
}

for r in "${runs[@]}"; do
  IFS='|' read -r cfg rate k <<< "$r"
  name="LPU-$cfg-r$rate-rep$k"
  if compgen -G "$RESULTS/*_$name/pcap" > /dev/null; then echo "skip $name"; continue; fi
  echo "$(date -Is) $name" | tee -a "$LOG"
  if ! timeout 200 bash "$TB/tb.sh" up "$cfg" --delay 20 > /tmp/lpu_up.log 2>&1; then
    echo "  UP FAILED" | tee -a "$LOG"; continue
  fi
  pc=$RUN/lpu/$name; rm -rf "$pc"; mkdir -p "$pc"
  if [[ $cfg == B ]]; then
    cap insp i0 "$pc/client.pcap"; cap res r0 "$pc/resolver_client.pcap"; cap res r1 "$pc/upstream.pcap"
  else
    cap insp lo "$pc/client.pcap"; cap insp r1 "$pc/upstream.pcap"
  fi
  sleep 2
  timeout $(( DURATION + WARMUP + 300 )) bash "$TB/tb.sh" run "$name" --rate "$rate" --pool 65536 \
    --seed "$k" --duration "$DURATION" --warmup "$WARMUP" --cold > /tmp/lpu_run.log 2>&1
  sleep 1
  systemctl stop 'tb-cap-*.scope' 2>/dev/null || true
  sleep 1
  dir=$(awk '/^results:/{print $2}' /tmp/lpu_run.log)
  if [[ -z $dir ]]; then echo "  RUN FAILED" | tee -a "$LOG"; tail -5 /tmp/lpu_run.log >> "$LOG"; continue; fi
  cp -r "$pc" "$TB/../$dir/pcap"
  grep -h 'dropped by kernel' "$pc"/*.log | sed "s/^/  $name /" | tee -a "$LOG"
  grep -E 'C_r|latency' /tmp/lpu_run.log | sed 's/^/  /' | tee -a "$LOG"
done
bash "$TB/tb.sh" down > /dev/null
echo "$(date -Is) lpu_runs: finished" | tee -a "$LOG"
