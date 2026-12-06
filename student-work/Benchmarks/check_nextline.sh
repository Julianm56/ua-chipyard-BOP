#!/bin/bash
# check_nextline.sh - functional check of the NextLine prefetcher (and of the new
# L2 prefetch counters) after the patches in student-work/Patchs.
#
# Run inside the chipyard container:
#   bash /workspace/student-work/Benchmarks/check_nextline.sh           # full check
#   QUICK=1 bash /workspace/student-work/Benchmarks/check_nextline.sh   # skip the mvt run
#
# Builds NoPrefetchRocketConfig and NextLineRocketConfig if needed (slow the first
# time), runs fixed+1, fixed+4 and mvt, then checks:
#   1. every run finished cleanly (and mvt prints PASS: data is still correct)
#   2. NextLine issues prefetches on fixed+4 (upstream wedges in s_done after the
#      first 4 KiB page on any stream, so it issued 0 in every measured run)
#   3. fixed+1: NextLine issues >= 1 prefetch per 2 accesses
#   4. fixed+1: accuracy (pf_useful / pf_issued) >= 75%
#   5. fixed+1: L2 demand misses <= 50% of NoPrefetch's
#   6. fixed+1: cycles/access lower than NoPrefetch
#   7. counters agree: pf_issued == pf_fill + pf_redundant (+-16 in flight)
#   8. NoPrefetch reports no prefetch activity
# Thresholds are deliberately loose. The reference model (student-work/model/prefetch_models.py)
# predicts ~98% issue rate, ~96% accuracy and ~2% of NoPrefetch's misses on fixed+1.
# Exit status 0 = all checks passed.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=prefetch_common.sh
source "$HERE/prefetch_common.sh"

OUT=${OUT:-/workspace/student-work/results/nextline-check}
CONFIGS="NoPrefetchRocketConfig NextLineRocketConfig"
WORKLOADS="fixed+1 fixed+4"
[ "${QUICK:-0}" = 1 ] || WORKLOADS="$WORKLOADS mvt"
ACCESSES=65536

mkdir -p "$OUT"
pf_env
echo "== patches"
pf_patches
echo "== benchmarks"
for w in $WORKLOADS; do build_workload "$w"; done
echo "== simulators"
for c in $CONFIGS; do ensure_sim "$c" "$OUT"; done
echo "== simulations"
pairs=()
for c in $CONFIGS; do for w in $WORKLOADS; do
    [ "$c" = NoPrefetchRocketConfig ] && [ "$w" != fixed+1 ] && continue
    pairs+=("$c $w")
done; done
run_pairs "$OUT" "${pairs[@]}"
collect_csv "$OUT" > "$OUT/nextline-check.csv"

# field <config> <phase> <column-name>
field() {
    awk -F, -v c="$1" -v p="$2" -v k="$3" '
        NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
        $1 == c && $3 == p { print $col[k]; exit }' "$OUT/nextline-check.csv"
}

# wstatus <config> <workload>: run status, also when the run produced no result line
wstatus() {
    awk -F, -v c="$1" -v w="$2" '$1 == c && $2 == w { print $4; exit }' "$OUT/nextline-check.csv"
}

pass=0; fail=0
check() { # <description> <condition expression for awk, using a b c d>
    local desc=$1 expr=$2 a=${3:-0} b=${4:-0} c=${5:-0} d=${6:-0}
    if awk -v a="$a" -v b="$b" -v c="$c" -v d="$d" "BEGIN { exit !($expr) }" 2>/dev/null; then
        printf "  PASS  %s\n" "$desc"; pass=$((pass + 1))
    else
        printf "  FAIL  %s\n" "$desc"; fail=$((fail + 1))
    fi
}

NL=NextLineRocketConfig; NP=NoPrefetchRocketConfig
echo
echo "== NextLine checks (raw numbers in $OUT/nextline-check.csv)"
st_ok=1
for row in "$NP:fixed+1" "$NL:fixed+1" "$NL:fixed+4"; do
    s=$(wstatus "${row%%:*}" "${row#*:}")
    [ "$s" = OK ] || { st_ok=0; echo "        ${row%%:*} ${row#*:}: status '${s:-missing}'"; }
done
if [ "${QUICK:-0}" != 1 ]; then
    s=$(wstatus "$NL" mvt)
    [ "$s" = OK ] || { st_ok=0; echo "        $NL mvt: status '${s:-missing}' (needs a clean exit and a PASS line)"; }
fi
check "1. all runs finished cleanly$( [ "${QUICK:-0}" = 1 ] || echo ', mvt PASS')" "a == 1" "$st_ok"

i4=$(field "$NL" fixed+4 pf_issued)
check "2. fixed+4 prefetches issued > 0 (got ${i4:-?})" "a > 0" "${i4:-0}"

i1=$(field "$NL" fixed+1 pf_issued); u1=$(field "$NL" fixed+1 pf_useful)
check "3. fixed+1 prefetches issued >= $((ACCESSES / 2)) (got ${i1:-?})" "a >= b" "${i1:-0}" "$((ACCESSES / 2))"

acc=$(awk -v u="${u1:-0}" -v i="${i1:-0}" 'BEGIN { if (i > 0) printf "%.1f", 100 * u / i; else print 0 }')
check "4. fixed+1 accuracy >= 75% (got ${acc}% = ${u1:-?} useful / ${i1:-?} issued)" "a >= 75" "$acc"

m_nl=$(field "$NL" fixed+1 l2_demand_misses); m_np=$(field "$NP" fixed+1 l2_demand_misses)
check "5. fixed+1 L2 demand misses <= 50% of NoPrefetch (got ${m_nl:-?} vs ${m_np:-?})" "b > 0 && a <= 0.5 * b" "${m_nl:-999999}" "${m_np:-0}"

c_nl=$(field "$NL" fixed+1 cyc_per_access); c_np=$(field "$NP" fixed+1 cyc_per_access)
check "6. fixed+1 cycles/access below NoPrefetch (got ${c_nl:-?} vs ${c_np:-?})" "a > 0 && a < b" "${c_nl:-0}" "${c_np:-0}"

f1=$(field "$NL" fixed+1 pf_fill); r1=$(field "$NL" fixed+1 pf_redundant)
check "7. pf_issued == pf_fill + pf_redundant within 16 (${i1:-?} vs ${f1:-?} + ${r1:-?})" "(a - b - c) <= 16 && (b + c - a) <= 16" "${i1:-0}" "${f1:-0}" "${r1:-0}"

ni=$(field "$NP" fixed+1 pf_issued); nu=$(field "$NP" fixed+1 pf_useful)
check "8. NoPrefetch shows no prefetch activity (issued ${ni:-?}, useful ${nu:-?})" "a == 0 && b == 0" "${ni:-1}" "${nu:-1}"

echo
echo "NextLine check: $pass passed, $fail failed (patch stack $PATCH_HASH)"
[ "$fail" -eq 0 ]
