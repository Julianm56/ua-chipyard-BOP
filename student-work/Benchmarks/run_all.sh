#!/bin/bash
# Usage (inside the chipyard container, after `source env.sh`):
#   bash /workspace/student-work/Benchmarks/run_all.sh NoPrefetchRocketConfig BOPRocketConfig ...
#   bash /workspace/student-work/Benchmarks/run_all.sh summary      # just reprint the table
#
# For each config it runs pf_0..pf_4.riscv (fixed, alt, mixed, interleaved, random).
# make builds the simulator for a config automatically if it does not exist yet (slow, once).
# Logs go to /workspace/student-work/results/<Config>_<n>.log

BENCH=/workspace/student-work/Benchmarks
OUT=/workspace/student-work/results
CAP=${CAP:-200000000}          # max simulated cycles per run
mkdir -p "$OUT"

summary() {
  printf "%-24s %-12s %-12s %-12s\n" CONFIG PATTERN CYC/ACCESS BOP_LAST_D
  for log in "$OUT"/*.log; do
    [ -f "$log" ] || continue
    name=$(basename "$log" .log)
    cfg=${name%_*}
    line=$(grep "cyc/access" "$log" | tail -1)
    [ -z "$line" ] && line="(no result - timeout or error)"
    pat=$(echo "$line" | awk '{print $1}')
    val=$(echo "$line" | sed -n 's/.*cyc\/access=\([0-9.]*\).*/\1/p')
    bop=$(grep "\[BOP" "$log" | tail -1 | sed -n 's/.* D=\(-\?[0-9]*\) score=\([0-9]*\).*prefetch=\([A-Z]*\).*/D=\1 score=\2 \3/p')
    printf "%-24s %-12s %-12s %-12s\n" "$cfg" "$pat" "$val" "$bop"
  done
}

if [ "$1" = "summary" ]; then summary; exit 0; fi
if [ $# -eq 0 ]; then echo "give at least one config name, or 'summary'"; exit 1; fi

cd /workspace/chipyard/sims/verilator || exit 1
for C in "$@"; do
  for n in 0 1 2 3 4; do
    if [ ! -f "$BENCH/pf$n.riscv" ]; then echo "missing $BENCH/pf$n.riscv"; exit 1; fi
    echo "=== $C pattern $n ($(date +%H:%M:%S)) ==="
    make -j4 CONFIG=$C run-binary-fast LOADMEM=1 TIMEOUT_CYCLES=$CAP \
         BINARY=$BENCH/pf$n.riscv > "$OUT/${C}_$n.log" 2>&1
    grep "cyc/access" "$OUT/${C}_$n.log" || echo "  no result line; check $OUT/${C}_$n.log"
  done
done
summary
