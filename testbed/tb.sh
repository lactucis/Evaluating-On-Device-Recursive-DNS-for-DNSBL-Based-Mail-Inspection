#!/usr/bin/env bash
# DNSBL resolver-placement testbed (WSL2 Ubuntu 22.04, run as root).
#
#   tb.sh up A|B|C [--delay MS] [--loss PCT] [--lan-delay MS] [--access-delay MS]
#                  [--policy block|allow] [--threads N] [--mem MB]
#   tb.sh down
#   tb.sh status
#   tb.sh flush            # flush every resolver cache of the current configuration (cold start)
#   tb.sh run NAME --rate R --duration S [--warmup S] [--pool N] [--deadline S] [--seed N] [--cold]
#                          # one open-loop run; raw data + summary -> results/<time>_<A|B|C>_<NAME>/
#
# Topology (all on one Linux host, separated by network namespaces):
#   A: [insp: Rspamd + local forwarder 127.0.0.1] 10.10.4.2 --ACCESS-- 10.10.4.5 [pub]
#        [pub: emulated public resolver] 10.10.5.5 --UPSTREAM-- 10.10.5.4 [dnsbl]
#   B: [insp] 10.10.1.2 --LAN-- 10.10.1.3 [res] 10.10.2.3 --UPSTREAM-- 10.10.2.4 [dnsbl]
#   C: [insp: Rspamd + resolver 127.0.0.1] 10.10.2.3 --UPSTREAM-- 10.10.2.4 [dnsbl]
#   [dnsbl] hosts a test root server (10.10.9.1) and the test DNSBL zone bl.test (10.10.9.4).
# The recursive resolver (public in A, organization-operated in B/C) uses the same BIND build
# and the same named.conf; only its namespace and listen address differ. B and C share the
# upstream address 10.10.2.3; the emulated public resolver uses 10.10.5.5, and the test DNSBL
# answers it with the policy code 127.255.255.254 unless --policy allow is given.
#
# Resource budget (cgroup v2 slices via systemd; N = --threads, MEM = --mem):
#   B: inspection host N CPUs + MEM, resolver host N CPUs + MEM      (total 2N CPUs, 2*MEM)
#   C: inspection host (Rspamd + resolver) 2N CPUs + 2*MEM
#   A: inspection host (Rspamd + forwarder) 2N CPUs + 2*MEM; public resolver outside the budget
#   CPUs are logical CPUs in sibling pairs from CPU 2 upward (CPU 0-1 left to the system).
#   Outside the budget: test DNSBL CPUs 12-13, load generator 14-15 and 18-19, public resolver 16-17.
#   Rspamd normal workers and BIND threads equal the CPU count of the host they run on.
set -euo pipefail

TB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN=/var/lib/dnsbl-testbed
RSPAMD_ETC=/etc/rspamd
USAGE="tb.sh up A|B|C [--delay MS] [--loss PCT] [--lan-delay MS] [--access-delay MS] [--policy block|allow] [--threads N] [--mem MB]"

die() { echo "error: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "run as root (wsl -u root)"

ns_exists() { ip netns list | awk '{print $1}' | grep -qx "$1"; }

kill_pidfile() {
  local f=$1
  [[ -f $f ]] || return 0
  local pid; pid=$(cat "$f" 2>/dev/null || true)
  [[ -n ${pid:-} ]] && kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  rm -f "$f"
}

down() {
  kill_pidfile /run/rspamd/rspamd.pid
  kill_pidfile "$RUN/forwarder/named.pid"
  kill_pidfile "$RUN/resolver/named.pid"
  kill_pidfile "$RUN/dnsbl/named.pid"
  systemctl stop 'tb-*.scope' 2>/dev/null || true
  for ns in insp res pub dnsbl; do ns_exists $ns && ip netns del $ns; done
  rm -f "$RUN/config"
  echo "testbed down"
}

netem() { # ns dev delay_ms loss_pct
  local ns=$1 dev=$2 d=$3 l=$4
  if [[ $d == 0 && $l == 0 ]]; then return; fi
  ip netns exec "$ns" tc qdisc replace dev "$dev" root netem delay "${d}ms" loss "${l}%"
}

cpu_range() { # first count -> "first-last"
  echo "$1-$(( $1 + $2 - 1 ))"
}

slice() { # name cpus mem_mb : set the resource limits of a host slice
  systemctl set-property --runtime "tb-$1.slice" AllowedCPUs="$2" MemoryMax="${3}M" \
    CPUAccounting=yes MemoryAccounting=yes
}

run_in() { # slice unit netns cmd... : start a daemon inside a host slice and namespace
  local sl=$1 unit=$2 ns=$3; shift 3
  systemd-run --scope --quiet --collect --slice="tb-$sl.slice" --unit="tb-$unit" \
    ip netns exec "$ns" "$@" </dev/null >"$RUN/$unit-start.log" 2>&1
}

veth() { # nsA devA addrA nsB devB addrB
  ip link add "$2" type veth peer name "$5"
  ip link set "$2" netns "$1"; ip link set "$5" netns "$4"
  ip netns exec "$1" ip addr add "$3/24" dev "$2"; ip netns exec "$1" ip link set "$2" up
  ip netns exec "$4" ip addr add "$6/24" dev "$5"; ip netns exec "$4" ip link set "$5" up
}

prepare_runtime() { # policy
  mkdir -p "$RUN/dnsbl" "$RUN/resolver" "$RUN/forwarder" "$RUN/maps" /run/rspamd
  cp "$TB/conf/dnsbl/named.conf" "$TB/conf/dnsbl/root.zone" "$TB/conf/dnsbl/bl.test.policy.zone" "$RUN/dnsbl/"
  [[ -f $RUN/dnsbl/bl.test.zone ]] || python3 "$TB/tools/gen_zone.py" --out "$RUN/dnsbl"
  # the public view needs its own copy of the zone file when listings are allowed
  cp "$RUN/dnsbl/bl.test.zone" "$RUN/dnsbl/bl.test.public.zone"
  if [[ $1 == block ]]; then
    sed -i 's/@PUBLIC_ZONE@/bl.test.policy.zone/' "$RUN/dnsbl/named.conf"
  else
    sed -i 's/@PUBLIC_ZONE@/bl.test.public.zone/' "$RUN/dnsbl/named.conf"
  fi
  cp "$TB/conf/resolver/named.conf" "$TB/conf/resolver/root.hints" "$RUN/resolver/"
  cp "$TB/conf/forwarder/named.conf" "$RUN/forwarder/"
  [[ -f $RUN/resolver/rndc.key ]] || rndc-confgen -a -k tb-key -c "$RUN/resolver/rndc.key" >/dev/null 2>&1
  chown -R bind:bind "$RUN/dnsbl" "$RUN/resolver" "$RUN/forwarder"
  chown _rspamd:_rspamd /run/rspamd
  # Rspamd: testbed-only overrides
  cp "$TB"/conf/rspamd/local.d/*.conf "$TB"/conf/rspamd/local.d/*.inc "$RSPAMD_ETC/local.d/"
  cp "$TB"/conf/rspamd/override.d/*.conf "$RSPAMD_ETC/override.d/"
}

up() {
  local cfg=${1:-} delay=0 loss=0 lan_delay=0 access_delay=10 policy=block threads=2 mem=2048
  [[ $cfg == A || $cfg == B || $cfg == C ]] || die "usage: $USAGE"
  shift
  while [[ $# -gt 0 ]]; do
    case $1 in
      --delay) delay=$2; shift 2;;
      --loss) loss=$2; shift 2;;
      --lan-delay) lan_delay=$2; shift 2;;
      --access-delay) access_delay=$2; shift 2;;
      --policy) policy=$2; shift 2;;
      --threads) threads=$2; shift 2;;
      --mem) mem=$2; shift 2;;
      *) die "unknown option $1";;
    esac
  done
  [[ $policy == block || $policy == allow ]] || die "--policy must be block or allow"
  (( threads >= 1 && 2 + 2 * threads <= 12 )) || die "--threads must keep CPUs within 2-11"
  down >/dev/null
  # host slices outlive down, and file cache stays charged to the slice that created it.
  # Drop it so every run starts with the same, empty memory account.
  sync; echo 1 > /proc/sys/vm/drop_caches
  prepare_runtime "$policy"

  for ns in insp dnsbl; do ip netns add $ns; ip netns exec $ns ip link set lo up; done
  local res_ns listen ns_addr flush_ns
  case $cfg in
    A)
      ip netns add pub; ip netns exec pub ip link set lo up
      veth insp a0 10.10.4.2  pub p0 10.10.4.5
      veth pub  p1 10.10.5.5  dnsbl d0 10.10.5.4
      ip netns exec pub ip route add 10.10.9.0/24 via 10.10.5.4
      netem insp a0 "$access_delay" 0; netem pub p0 "$access_delay" 0
      netem pub p1 "$delay" "$loss"
      res_ns=pub; listen=10.10.4.5; ns_addr=127.0.0.1; flush_ns="insp pub";;
    B)
      ip netns add res; ip netns exec res ip link set lo up
      veth insp i0 10.10.1.2  res r0 10.10.1.3
      veth res  r1 10.10.2.3  dnsbl d0 10.10.2.4
      ip netns exec res ip route add 10.10.9.0/24 via 10.10.2.4
      netem insp i0 "$lan_delay" 0; netem res r0 "$lan_delay" 0
      netem res r1 "$delay" "$loss"
      res_ns=res; listen=10.10.1.3; ns_addr=10.10.1.3; flush_ns=res;;
    C)
      veth insp r1 10.10.2.3  dnsbl d0 10.10.2.4
      ip netns exec insp ip route add 10.10.9.0/24 via 10.10.2.4
      netem insp r1 "$delay" "$loss"
      res_ns=insp; listen=127.0.0.1; ns_addr=127.0.0.1; flush_ns=insp;;
  esac
  netem dnsbl d0 "$delay" "$loss"
  ip netns exec dnsbl ip addr add 10.10.9.1/32 dev lo
  ip netns exec dnsbl ip addr add 10.10.9.4/32 dev lo

  sed -i "s/@LISTEN@/$listen/" "$RUN/resolver/named.conf"
  sed "s/@NAMESERVER@/$ns_addr:53/" "$TB/conf/rspamd/local.d/options.inc" > "$RSPAMD_ETC/local.d/options.inc"

  # resource budget: equal total CPUs and memory on the organization side in A, B and C
  local insp_cpus res_cpus="" insp_n insp_mem res_n
  if [[ $cfg == B ]]; then
    insp_n=$threads; insp_mem=$mem; res_n=$threads
    insp_cpus=$(cpu_range 2 "$threads"); res_cpus=$(cpu_range $(( 2 + threads )) "$threads")
    slice res "$res_cpus" "$mem"
  else
    insp_n=$(( 2 * threads )); insp_mem=$(( 2 * mem )); res_n=$insp_n
    insp_cpus=$(cpu_range 2 "$insp_n")
  fi
  [[ $cfg == A ]] && { res_n=$threads; slice pub 16-17 "$mem"; }
  slice insp "$insp_cpus" "$insp_mem"
  slice dnsbl 12-13 1024
  printf '# generated by tb.sh: one normal worker per CPU of the inspection host\ncount = %s;\n' \
    "$insp_n" > "$RSPAMD_ETC/local.d/worker-normal.inc"

  # daemons run in their host slice; they must not hold the caller's stdout/stderr open
  run_in dnsbl dnsbl-named dnsbl named -u bind -n 2 -c "$RUN/dnsbl/named.conf"
  case $cfg in
    A) run_in pub  resolver-named pub  named -u bind -n "$res_n" -c "$RUN/resolver/named.conf"
       run_in insp forwarder-named insp named -u bind -n "$insp_n" -c "$RUN/forwarder/named.conf";;
    B) run_in res  resolver-named res  named -u bind -n "$res_n" -c "$RUN/resolver/named.conf";;
    C) run_in insp resolver-named insp named -u bind -n "$res_n" -c "$RUN/resolver/named.conf";;
  esac
  # RSPAMD_MAPS_MIRROR points the default remote maps (maps.rspamd.com) to an empty local
  # directory, so Rspamd sends no background DNS queries unrelated to the DNSBL check.
  run_in insp rspamd insp env RSPAMD_MAPS_MIRROR="file://$RUN/maps" rspamd -u _rspamd -g _rspamd

  local monitor_slices
  case $cfg in A) monitor_slices=insp,pub,dnsbl;; B) monitor_slices=insp,res,dnsbl;; C) monitor_slices=insp,dnsbl;; esac
  {
    printf 'config=%s\ndelay_ms=%s\nloss_pct=%s\n' "$cfg" "$delay" "$loss"
    [[ $cfg == B ]] && printf 'lan_delay_ms=%s\n' "$lan_delay"
    [[ $cfg == A ]] && printf 'access_delay_ms=%s\npublic_policy=%s\n' "$access_delay" "$policy"
    printf 'resolver_ns=%s\nresolver_addr=%s\nrspamd_nameserver=%s\nflush_ns="%s"\nmonitor_slices=%s\n' \
      "$res_ns" "$listen" "$ns_addr" "$flush_ns" "$monitor_slices"
    printf 'insp_cpus=%s\ninsp_mem_mb=%s\nrspamd_workers=%s\n' "$insp_cpus" "$insp_mem" "$insp_n"
    case $cfg in
      A) printf 'forwarder_threads=%s\npublic_resolver_cpus=16-17\npublic_resolver_threads=%s\n' "$insp_n" "$res_n";;
      B) printf 'res_cpus=%s\nres_mem_mb=%s\nresolver_threads=%s\n' "$res_cpus" "$mem" "$res_n";;
      C) printf 'resolver_threads=%s\nresolver_shares_inspection_host=yes\n' "$res_n";;
    esac
  } > "$RUN/config"
  sleep 2
  status
}

status() {
  [[ -f $RUN/config ]] || { echo "testbed is down"; return; }
  cat "$RUN/config"
  # shellcheck disable=SC1091
  source "$RUN/config"
  echo "--- processes"
  pgrep -a named | sed 's/^/  /' || true
  pgrep -a rspamd | head -1 | sed 's/^/  /' || true
  echo "--- host slices (CPU set, memory limit, current memory)"
  for s in ${monitor_slices//,/ }; do
    printf '  %-6s %s\n' "$s" "$(systemctl show "tb-$s.slice" -p AllowedCPUs -p MemoryMax -p MemoryCurrent | tr '\n' ' ')"
  done
  for p in $(pgrep -x named) $(pgrep -f 'rspamd: main'); do
    printf '  pid %-6s %-30s cpus=%s\n' "$p" "$(cut -d/ -f3- /proc/$p/cgroup)" "$(awk '/Cpus_allowed_list/{print $2}' /proc/$p/status)"
  done
  echo "--- probes from insp to the nameserver Rspamd uses ($rspamd_nameserver)"
  local gt=$RUN/dnsbl/ground_truth.csv rev_l rev_u
  rev_l=$(awk -F, '$2==1{print $1; exit}' "$gt" | awk -F. '{print $4"."$3"."$2"."$1}')
  rev_u=$(awk -F, '$2==0{print $1; exit}' "$gt" | awk -F. '{print $4"."$3"."$2"."$1}')
  if [[ $config == A && ${public_policy:-} == block ]]; then
    echo "  (expected: both = policy code 127.255.255.254)"
  else
    echo "  (expected: first = listed 127.0.0.2, second = NXDOMAIN)"
  fi
  for q in "$rev_l.bl.test" "$rev_u.bl.test"; do
    printf '  %-24s ' "$q"
    { ip netns exec insp dig +tries=1 +time=2 @"$rspamd_nameserver" "$q" A +noall +comments +answer \
      || echo "status: no-answer"; } \
      | awk '/status:/{s=$NF} /status: no-answer/{s="NO-ANSWER"} /IN[[:space:]]+A/{a=$NF} END{gsub(",","",s); print s, a}'
  done
}

flush() {
  # shellcheck disable=SC1091
  source "$RUN/config"
  for ns in $flush_ns; do
    ip netns exec "$ns" rndc -k "$RUN/resolver/rndc.key" -s 127.0.0.1 flush
  done
  echo "caches flushed ($flush_ns)"
}

run_exp() {
  [[ -f $RUN/config ]] || die "testbed is down (run: tb.sh up A|B|C first)"
  # shellcheck disable=SC1091
  source "$RUN/config"
  local name=${1:-}
  [[ -n $name && $name != --* ]] || die "usage: tb.sh run NAME --rate R --duration S [--warmup S] [--pool N] [--deadline S] [--seed N] [--cold]"
  shift
  local cold=0 args=()
  while [[ $# -gt 0 ]]; do
    case $1 in --cold) cold=1; shift;; *) args+=("$1"); shift;; esac
  done
  local id out
  id="$(date +%Y%m%d-%H%M%S)_${config}_${name}"
  out="$RUN/results/$id"
  mkdir -p "$out"
  { cat "$RUN/config"
    echo "rspamd=$(rspamd --version 2>/dev/null | grep -m1 -i version)"
    echo "bind=$(named -v)"
    echo "kernel=$(uname -r)"
    echo "started=$(date -Is)"
    echo "loadgen_args=${args[*]}"
    echo "cold_start=$cold"
  } > "$out/testbed_config.txt"
  [[ $cold == 1 ]] && flush >/dev/null
  # generator (up to 4 processes) and monitor run on CPUs 14-15,18-19, outside the resource budget
  slice load 14-15,18-19 4096
  systemd-run --scope --quiet --collect --slice=tb-load.slice --unit=tb-monitor \
    python3 "$TB/tools/monitor.py" --out "$out/resources.csv" --slices "$monitor_slices" \
    </dev/null >/dev/null 2>&1 &
  sleep 1
  systemd-run --scope --quiet --collect --slice=tb-load.slice --unit=tb-loadgen \
    ip netns exec insp python3 "$TB/tools/loadgen.py" --run-id "$id" --out "$out" "${args[@]}"
  sleep 1
  systemctl stop tb-monitor.scope 2>/dev/null || true
  wait 2>/dev/null || true
  python3 "$TB/tools/summarize.py" "$out" > /dev/null
  # keep raw data and summary in the project folder (Windows-visible)
  mkdir -p "$TB/../results"
  cp -r "$out" "$TB/../results/"
  echo "results: results/$id"
  python3 - "$out/summary.json" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
print(f"  offered {s['offered_rate_per_s']}/s for {s['measure_s']} s, eligible checks {s['eligible_checks']}")
print(f"  outcomes {s['outcomes']}")
print(f"  C_r {s['C_r_verified_completion']}, misclassified {s['misclassified_vs_ground_truth']}")
print(f"  latency ms {s['latency_ms']}")
for k, v in s.get('resources', {}).items():
    print(f"  {k:6s} cpu busy {v['avg_cpus_busy']} cores, memory max {v['memory_mb_max']} MB")
EOF
}

case ${1:-} in
  run) shift; run_exp "$@";;
  up) shift; up "$@";;
  down) down;;
  status) status;;
  flush) flush;;
  *) sed -n '2,10p' "$0"; exit 1;;
esac
