# prefetch_common.sh - shared helpers for run_matrix.sh and check_nextline.sh.
# Source it; do not run it. Every setting can be overridden from the environment.

BENCH=${BENCH:-/workspace/student-work/Benchmarks}
PATCHES=${PATCHES:-/workspace/student-work/Patchs}
CHIPYARD=${CHIPYARD:-/workspace/chipyard}
SIMDIR=${SIMDIR:-$CHIPYARD/sims/verilator}
BUILD=${BUILD:-$BENCH/build}                 # compiled .riscv binaries
CAP=${CAP:-200000000}                        # max simulated cycles per run
JOBS=${JOBS:-2}                              # simulations run in parallel
MAKE_JOBS=${MAKE_JOBS:-4}                    # make -j for simulator builds

ALL_CONFIGS="NoPrefetchRocketConfig NextLineRocketConfig StridedRocketConfig AMPMRocketConfig BOPRocketConfig BOPNoPageLimitRocketConfig"
ALL_WORKLOADS="fixed+4 alt mixed interleaved random fixed+1 mvt bfs"

# Flags mirror course/benchmarks/Makefile (same toolchain, htif linker script, libc).
RV_CFLAGS="-std=gnu99 -O2 -Wall -Wextra -fno-common -fno-builtin-printf -march=rv64imafd -mabi=lp64d -mcmodel=medany -specs=htif_nano.specs"
RV_LDFLAGS="-static -T htif.ld"
RV_METRICS="-DMEASURE_L2_DEMAND_MISSES=1 -DMEASURE_PREFETCH_METRICS=1"

pf_env() {
    if ! command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
        # env.sh is not written for `set -u`
        set +u
        # shellcheck disable=SC1091
        source "$CHIPYARD/env.sh" >/dev/null 2>&1
        set -u
    fi
    command -v riscv64-unknown-elf-gcc >/dev/null 2>&1 || {
        echo "riscv64-unknown-elf-gcc not found; run inside the chipyard container" >&2; return 1; }
}

# Apply / verify the patch stack and remember its hash (PATCH_HASH).
pf_patches() {
    bash "$PATCHES/apply_patches.sh" || {
        echo "Patch stack is not in place; fix that before simulating." >&2; return 1; }
    PATCH_HASH=$(bash "$PATCHES/apply_patches.sh" --hash)
}

# workload -> "<binary name> <source> <extra flags>"
workload_spec() {
    case "$1" in
        fixed+4)     echo "pf4-fixed4 pf_patterns4.c -DONLY=0" ;;
        alt)         echo "pf4-alt pf_patterns4.c -DONLY=1" ;;
        mixed)       echo "pf4-mixed pf_patterns4.c -DONLY=2" ;;
        interleaved) echo "pf4-interleaved pf_patterns4.c -DONLY=3" ;;
        random)      echo "pf4-random pf_patterns4.c -DONLY=4" ;;
        fixed+1)     echo "pf4-fixed1 pf_patterns4.c -DONLY=5" ;;
        mvt)         echo "mvt mvt.c" ;;
        bfs)         echo "bfs bfs.c" ;;
        *) echo "unknown workload '$1' (known: $ALL_WORKLOADS)" >&2; return 1 ;;
    esac
}

workload_binary() {
    local spec
    spec=$(workload_spec "$1") || return 1
    echo "$BUILD/${spec%% *}.riscv"
}

# Compile a workload if the binary is missing or older than any benchmark source.
build_workload() {
    local spec name src extra out
    spec=$(workload_spec "$1") || return 1
    read -r name src extra <<< "$spec"
    out="$BUILD/$name.riscv"
    mkdir -p "$BUILD"
    if [ ! -f "$out" ] || [ -n "$(find "$BENCH" -maxdepth 1 \( -name "$src" -o -name '*.h' -o -name '*.inc' \) -newer "$out" -print -quit)" ]; then
        echo "  compiling $1 -> $out"
        # shellcheck disable=SC2086
        riscv64-unknown-elf-gcc $RV_CFLAGS $RV_METRICS $extra -I"$BENCH" "$BENCH/$src" -o "$out" $RV_LDFLAGS
    fi
}

# Build (or confirm) the simulator for one config with the current patch stack.
# A simulator whose stamp does not match PATCH_HASH may have been elaborated from
# unpatched sources, so its generated files are removed and it is rebuilt.
ensure_sim() {
    local cfg=$1 logdir=$2
    local sim="$SIMDIR/simulator-chipyard.harness-$cfg"
    local stamp="$SIMDIR/.prefetch-patch-stamp-$cfg"
    if [ "$(cat "$stamp" 2>/dev/null)" != "$PATCH_HASH" ]; then
        if [ -e "$sim" ] || [ -d "$SIMDIR/generated-src/chipyard.harness.TestHarness.$cfg" ]; then
            echo "  [$cfg] existing build not stamped with patch stack $PATCH_HASH: removing its generated files and simulator"
            rm -rf "$SIMDIR/generated-src/chipyard.harness.TestHarness.$cfg" "$sim" "$sim-debug"
        fi
    fi
    echo "  [$cfg] make (slow the first time; log: $logdir/build-$cfg.log)"
    if ! (cd "$SIMDIR" && make -j"$MAKE_JOBS" CONFIG="$cfg") > "$logdir/build-$cfg.log" 2>&1; then
        echo "  [$cfg] BUILD FAILED. Last lines of $logdir/build-$cfg.log:" >&2
        tail -25 "$logdir/build-$cfg.log" >&2
        return 1
    fi
    echo "$PATCH_HASH" > "$stamp"
}

# Run one workload on one config; output in <logdir>/<config>/<workload>.log
run_one() {
    local cfg=$1 wl=$2 logdir=$3 bin log rc
    bin=$(workload_binary "$wl") || return 1
    mkdir -p "$logdir/$cfg"
    log="$logdir/$cfg/$wl.log"
    echo "  run $cfg $wl ($(date +%H:%M:%S))"
    set +e
    (cd "$SIMDIR" && make -s CONFIG="$cfg" run-binary-fast LOADMEM=1 TIMEOUT_CYCLES="$CAP" BINARY="$bin") > "$log" 2>&1
    rc=$?
    set -e
    echo "RUN_EXIT_STATUS=$rc" >> "$log"
}

# Run "<config> <workload>" pairs with at most JOBS simulations at once.
run_pairs() {
    local logdir=$1; shift
    local running=0 pair
    for pair in "$@"; do
        # shellcheck disable=SC2086
        run_one $pair "$logdir" &
        running=$((running + 1))
        if [ "$running" -ge "$JOBS" ]; then wait -n || true; running=$((running - 1)); fi
    done
    wait || true
}

# Turn every result line in <logdir>/<config>/<workload>.log into CSV rows with
# derived accuracy / coverage / speedup (vs NoPrefetchRocketConfig, same phase).
#   accuracy = pf_useful / pf_issued                       (share of prefetches used)
#   coverage = pf_useful / (pf_useful + l2_demand_misses)  (share of would-be misses removed)
collect_csv() {
    local logdir=$1 cfg wl log
    {
        for cfg in $(ls -1 "$logdir" 2>/dev/null); do
            [ -d "$logdir/$cfg" ] || continue
            for log in "$logdir/$cfg"/*.log; do
                [ -f "$log" ] || continue
                wl=$(basename "$log" .log)
                awk -v cfg="$cfg" -v wl="$wl" '
                    /^RUN_EXIT_STATUS=/ { split($0, a, "="); rc = a[2] }
                    /^PASS / { pass = 1 }
                    /^FAIL / { fail = 1 }
                    /cyc\/access=/ {
                        n++; phase[n] = $1; line[n] = $0
                    }
                    END {
                        if (n == 0) { printf "%s,%s,-,%s\n", cfg, wl, (rc == "" ? "NO_RESULT" : "NO_RESULT(rc=" rc ")"); exit }
                        status = (rc == "0" && !fail) ? "OK" : "FAIL(rc=" rc ")"
                        if ((wl == "mvt" || wl == "bfs") && !pass) status = "FAIL(no PASS line)"
                        for (i = 1; i <= n; i++) {
                            delete kv; m = split(line[i], tok, " ")
                            for (j = 2; j <= m; j++) { e = index(tok[j], "="); if (e) kv[substr(tok[j], 1, e - 1)] = substr(tok[j], e + 1) }
                            printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n", cfg, wl, phase[i], status,
                                kv["cycles"], kv["instret"], kv["cyc/access"], kv["l2_demand_misses"], kv["l1d_misses"],
                                kv["l1d_blocked_cycles"], kv["l2_prefetch_issued"], kv["pf_useful"], kv["pf_useless"],
                                kv["pf_fill"], kv["pf_redundant"]
                        }
                    }' "$log"
            done
        done
    } | awk -F, -v OFS=, '
        BEGIN { print "config,workload,phase,status,cycles,instret,cyc_per_access,l2_demand_misses,l1d_misses,l1d_blocked_cycles,pf_issued,pf_useful,pf_useless,pf_fill,pf_redundant,accuracy_pct,coverage_pct,speedup_vs_noprefetch" }
        { row[NR] = $0; if ($1 == "NoPrefetchRocketConfig" && $7 != "") base[$3] = $7 }
        END {
            for (i = 1; i <= NR; i++) {
                $0 = row[i]
                if (NF < 15) { print $1, $2, $3, $4, "", "", "", "", "", "", "", "", "", "", "", "", "", ""; continue }
                acc = ($11 != "" && $11 > 0 && $12 != "") ? sprintf("%.1f", 100 * $12 / $11) : "NA"
                cov = ($12 != "" && $8 != "" && ($12 + $8) > 0) ? sprintf("%.1f", 100 * $12 / ($12 + $8)) : "NA"
                spd = (($3 in base) && $7 > 0) ? sprintf("%.3f", base[$3] / $7) : "NA"
                print $0, acc, cov, spd
            }
        }'
}

# Pretty-print selected CSV columns, grouped by workload, configs in the given order.
#   print_table <csv> [workload order] [config order]
print_table() {
    awk -F, -v W="${2:-$ALL_WORKLOADS}" -v C="${3:-$ALL_CONFIGS}" '
        BEGIN {
            nw = split(W, wl, " "); for (i = 1; i <= nw; i++) wi[wl[i]] = i
            nc = split(C, cl, " "); for (i = 1; i <= nc; i++) ci[cl[i]] = i
            printf "%-27s %-12s %-13s %-9s %8s %10s %9s %9s %9s %8s %8s %8s\n", "CONFIG", "WORKLOAD", "PHASE", "STATUS", "CYC/ACC", "L2_DMISS", "PF_ISSUE", "PF_HIT", "PF_MISS", "ACC%", "COV%", "SPEEDUP"
        }
        NR == 1 { next }
        {
            key = sprintf("%03d %s %03d", ($2 in wi) ? wi[$2] : 999, $3, ($1 in ci) ? ci[$1] : 999)
            out[key] = sprintf("%-27s %-12s %-13s %-9s %8s %10s %9s %9s %9s %8s %8s %8s", $1, $2, $3, substr($4, 1, 9), $7, $8, $11, $12, $13, $16, $17, $18)
            keys[++n] = key; prevw[key] = $2
        }
        END {
            # insertion sort is plenty for ~60 rows
            for (i = 2; i <= n; i++) { k = keys[i]; j = i - 1; while (j > 0 && keys[j] > k) { keys[j + 1] = keys[j]; j-- } keys[j + 1] = k }
            for (i = 1; i <= n; i++) {
                if (i > 1 && prevw[keys[i]] != prevw[keys[i - 1]]) print ""
                print out[keys[i]]
            }
        }' "$1"
    echo "PF_HIT = pf_useful (demand hit on a prefetched line), PF_MISS = pf_useless (prefetched line evicted unused)."
    echo "ACC% = PF_HIT / PF_ISSUE. COV% = PF_HIT / (PF_HIT + L2_DMISS). SPEEDUP = NoPrefetch cyc/access / this config's."
}
