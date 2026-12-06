// pf_patterns4.c - synthetic access-pattern microbenchmarks for prefetcher evaluation
// (pf_patterns3.c + the fixed+1 pattern + L2 prefetch accuracy counters)
// Strides are in CACHE LINES (64B), since offset prefetchers work on line addresses.
//
// Target: Chipyard Rocket (RocketConfig-style, ~16KB L1D, ~512KB L2) on Verilator.
// Build (Chipyard bare-metal tests flow, htif specs):
//   riscv64-unknown-elf-gcc -O2 -static -specs=htif_nano.specs
//       pf_patterns.c -o pf_patterns.riscv
// Options:
//   -DITERS=200000UL     restore the original measured length per pattern
//   -DWARMUP_ITERS=n     override the default 20000 warm-up accesses
//   -DMEASURE_L2_DEMAND_MISSES=1  read the patched inclusive-cache MMIO counter
//   -DMEASURE_PREFETCH_METRICS=1  also read L1D HPM counters and the L2 prefetch
//                    counters (issued/useful/useless/fill/redundant, accuracy)
//   -DONLY=n         run just one pattern (0 fixed+4, 1 alt, 2 mixed, 3 interleaved,
//                    4 random, 5 fixed+1) so you can launch Verilator sims in parallel
//   -DDEP=1          dependent loads (next address depends on loaded data)
//   -DNLINES_LOG2=k  array = 2^k lines (default 17 = 8MB)
//
// Footprint must exceed the L2. Stride-4 touches 1/4 of the array (2MB by default),
// stride-1 touches ITERS lines (4MB by default); both are > a 512KB L2.
// Raise NLINES_LOG2 / ITERS if your L2 is bigger.

#include <stdint.h>
#include <stdio.h>
#include "prefetch_metrics.h"

#define LINE 64
#ifndef NLINES_LOG2
#define NLINES_LOG2 17
#endif
#define NLINES (1UL << NLINES_LOG2)
#define MASK   (NLINES - 1)
#ifndef ITERS
#define ITERS 65536UL
#endif
#ifndef WARMUP_ITERS
#define WARMUP_ITERS 20000UL
#endif
#ifndef DEP
#define DEP 0
#endif

// Pattern parameters (in lines)
#define FIXED_STRIDE 4
#define FIXED1_STRIDE 1
#define ALT_A 4
#define ALT_B 5
#define INTER_A 4
#define INTER_B 7

typedef struct { uint64_t w[LINE / 8]; } line_t;
static line_t buf[NLINES] __attribute__((aligned(4096)));

static inline uint64_t rdcycle(void)  { uint64_t c; asm volatile("rdcycle %0"  : "=r"(c) :: "memory"); return c; }
static inline uint64_t rdinstret(void){ uint64_t c; asm volatile("rdinstret %0": "=r"(c) :: "memory"); return c; }

// Real hardware data dependence that always yields 0 (AND with x0).
static inline uint64_t dep(uint64_t x) {
#if DEP
    uint64_t z; asm volatile("and %0, %1, zero" : "=r"(z) : "r"(x)); return z;
#else
    (void)x; return 0;
#endif
}

#define LOAD(idx) (*(volatile uint64_t *)&buf[(idx)].w[0])

#define XORSHIFT(s) do { s ^= s << 13; s ^= s >> 7; s ^= s << 17; } while (0)

#define KERNEL(NAME, STEP_EXPR)                                   \
static uint64_t NAME(uint64_t n) {                                \
    uint64_t p = 0, sum = 0, s = 0x9E3779B97F4A7C15ULL;           \
    for (uint64_t i = 0; i < n; i++) {                            \
        uint64_t x = LOAD(p);                                     \
        sum += x;                                                 \
        XORSHIFT(s);                                              \
        p = (p + (STEP_EXPR) + dep(x)) & MASK;                    \
    }                                                             \
    return sum;                                                   \
}

// 1. Fixed stride: +4 all the way
KERNEL(k_fixed, FIXED_STRIDE)
// 1b. Fixed stride: +1 all the way (every access is the next line; the
//     NextLine prefetcher's best case and a sanity check for any prefetcher)
KERNEL(k_fixed1, FIXED1_STRIDE)
// 2. Alternating: +4, +5, +4, +5 ... (average 4.5; ideal offset = 9)
KERNEL(k_alt, ALT_A + (i & 1) * (ALT_B - ALT_A))
// 3a. Mixed: each step drawn randomly from {1,2,4,8}
KERNEL(k_mixed, 1UL << ((s >> 33) & 3))
// 4. Random: uniformly random line in the whole array
KERNEL(k_random, (s & MASK) - p)

// 3b. Mixed: two interleaved streams with different strides (+4 and +7)
static uint64_t k_interleaved(uint64_t n) {
    uint64_t p = 0, q = NLINES / 2, sum = 0;
    for (uint64_t i = 0; i < n; i += 2) {
        uint64_t x = LOAD(p);
        uint64_t y = LOAD(q);
        sum += x + y;
        p = (p + INTER_A + dep(x)) & MASK;
        q = (q + INTER_B + dep(y)) & MASK;
    }
    return sum;
}

typedef uint64_t (*kern_t)(uint64_t);

static void bench(const char *name, kern_t k) {
    volatile uint64_t sink;
    sink = k(WARMUP_ITERS);                 // warm-up (TLB, caches, predictor)
#if MEASURE_L2_DEMAND_MISSES
    uint32_t misses_before = bench_l2_counter(L2_DEMAND_MISSES);
#endif
#if MEASURE_PREFETCH_METRICS
    PrefetchSample start, end;
    read_l2_prefetch_counters(&start);
    start.l1d_misses = read_l1d_misses();
    start.blocked = read_blocked_cycles();
#endif
    uint64_t c0 = rdcycle(), i0 = rdinstret();
    sink = k(ITERS);
    uint64_t c1 = rdcycle(), i1 = rdinstret();
#if MEASURE_PREFETCH_METRICS
    end.blocked = read_blocked_cycles();
    end.l1d_misses = read_l1d_misses();
    read_l2_prefetch_counters(&end);
#endif
#if MEASURE_L2_DEMAND_MISSES
    uint32_t misses = bench_l2_counter(L2_DEMAND_MISSES) - misses_before;
#endif
    (void)sink;
    printf("%-12s cycles=%lu instret=%lu cyc/access=%lu.%02lu", name,
           (unsigned long)(c1 - c0), (unsigned long)(i1 - i0),
           (unsigned long)((c1 - c0) / ITERS),
           (unsigned long)(((c1 - c0) * 100 / ITERS) % 100));
#if MEASURE_L2_DEMAND_MISSES
    printf(" l2_demand_misses=%lu", (unsigned long)misses);
#endif
#if MEASURE_PREFETCH_METRICS
    print_prefetch_metrics(start, end);
#endif
    printf("\n");
}

int main(void) {
#if MEASURE_PREFETCH_METRICS
    configure_prefetch_metrics();
#endif
    // buf is in .bss (zero-initialised DRAM), so no memset: it would cost
    // millions of simulated cycles under Verilator.
    printf("footprint=%luMB iters=%lu dep=%d\n",
           (unsigned long)(NLINES * LINE >> 20), (unsigned long)ITERS, DEP);
#ifdef ONLY
    static const struct { const char *n; kern_t k; } t[] = {
        {"fixed+4", k_fixed}, {"alt+4/+5", k_alt}, {"mixed-rand", k_mixed},
        {"interleaved", k_interleaved}, {"random", k_random}, {"fixed+1", k_fixed1}};
    bench(t[ONLY].n, t[ONLY].k);
#else
    bench("fixed+4",     k_fixed);
    bench("alt+4/+5",    k_alt);
    bench("mixed-rand",  k_mixed);
    bench("interleaved", k_interleaved);
    bench("random",      k_random);
    bench("fixed+1",     k_fixed1);
#endif
    return 0;
}
