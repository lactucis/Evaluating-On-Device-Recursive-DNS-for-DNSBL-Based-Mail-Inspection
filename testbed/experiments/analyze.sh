#!/usr/bin/env bash
# Turn the raw run folders in results/ into the tables and figures of the manuscript.
# Run after run_all.sh and run_lpu.sh. Raw run folders are only read.
#
#   bash testbed/experiments/analyze.sh
#
# Output (in results/):
#   aggregate_runs.csv, aggregate_conditions.csv  E1-E3 per run / per condition (Figs. 4-6, Table 4)
#   first_seen.csv                                share of checks for new sender addresses (Section 3)
#   lpu_summary.csv                               latency components L, P, U (Table 5)
#   printed rows of Table 6
# and figures/fig4..fig6 *.svg.
set -euo pipefail
TB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$TB/.." && pwd)"
RES="$ROOT/results"
echo "== E1-E3 summary";            python3 "$TB/tools/aggregate.py" "$RES" | head -1
echo "== first appearances";        python3 "$TB/tools/first_seen.py" "$RES" > /dev/null; echo "results/first_seen.csv"
echo "== latency decomposition";    python3 "$TB/tools/lpu.py" "$RES"
echo "== Table 6 rows";             python3 "$TB/tools/e3_table.py"
echo "== figures";                  python3 "$ROOT/figures/make_result_figs.py"
