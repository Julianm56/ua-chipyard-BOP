#!/bin/bash
# run_matrix.sh - run every workload on every prefetcher and tabulate performance,
# prefetch accuracy and coverage.
#
# Run inside the chipyard container:
#   bash /workspace/student-work/Benchmarks/run_matrix.sh             # everything
#   bash /workspace/student-work/Benchmarks/run_matrix.sh --report    # re-print from existing logs
#   CONFIGS="NoPrefetchRocketConfig AMPMRocketConfig" WORKLOADS="fixed+1 mvt" \
#       JOBS=3 bash /workspace/student-work/Benchmarks/run_matrix.sh
#
# Workloads : fixed+4 alt mixed interleaved random fixed+1 (pf_patterns4.c), mvt, bfs
# Configs   : NoPrefetch NextLine Strided AMPM BOP BOPNoPageLimit (all *RocketConfig)
# Settings  : JOBS (parallel sims, default 2), MAKE_JOBS (build -j, default 4),
#             CAP (max cycles per run, default 200M), OUT (results directory)
#
# What it does: applies/verifies the patch stack, compiles the workloads with the L2
# counters enabled, builds any simulator that is missing or was not built with the
# current patch stack, runs every (config, workload) pair, and writes
#   $OUT/<config>/<workload>.log   raw simulator output
#   $OUT/matrix.csv                one row per measured phase, with derived metrics
#   $OUT/matrix.txt                the table printed at the end
# The first full run rebuilds all six simulators and runs 48 simulations: hours.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=prefetch_common.sh
source "$HERE/prefetch_common.sh"

OUT=${OUT:-/workspace/student-work/results/matrix}
CONFIGS=${CONFIGS:-$ALL_CONFIGS}
WORKLOADS=${WORKLOADS:-$ALL_WORKLOADS}
mkdir -p "$OUT"

report() {
    collect_csv "$OUT" > "$OUT/matrix.csv"
    print_table "$OUT/matrix.csv" "$WORKLOADS" "$CONFIGS" | tee "$OUT/matrix.txt"
    echo "CSV: $OUT/matrix.csv"
}

if [ "${1:-}" = "--report" ]; then report; exit 0; fi
if [ $# -gt 0 ]; then echo "usage: $0 [--report]  (select with CONFIGS=... WORKLOADS=...)" >&2; exit 2; fi
for w in $WORKLOADS; do workload_spec "$w" >/dev/null; done   # fail early on typos

pf_env
echo "== patches"
pf_patches
{
    echo "date: $(date)"
    echo "patch stack: $PATCH_HASH"
    echo "configs: $CONFIGS"
    echo "workloads: $WORKLOADS"
    echo "cap cycles: $CAP"
} > "$OUT/manifest.txt"

echo "== benchmarks"
for w in $WORKLOADS; do build_workload "$w"; done

echo "== simulators"
for c in $CONFIGS; do ensure_sim "$c" "$OUT"; done

echo "== simulations ($JOBS at a time)"
pairs=()
for c in $CONFIGS; do for w in $WORKLOADS; do pairs+=("$c $w"); done; done
run_pairs "$OUT" "${pairs[@]}"

echo
report
