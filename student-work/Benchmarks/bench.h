#ifndef CHIPYARD_BENCH_SAMPLE_H
#define CHIPYARD_BENCH_SAMPLE_H
#include <stdint.h>
#include <stdio.h>

#if defined(BENCH_L2_MISSES) && !defined(MEASURE_L2_DEMAND_MISSES)
#define MEASURE_L2_DEMAND_MISSES BENCH_L2_MISSES
#endif
#include "prefetch_metrics.h"

typedef struct {
    uint64_t cycles;
    uint64_t instret;
#if MEASURE_L2_DEMAND_MISSES
    uint32_t misses;
#endif
#if MEASURE_PREFETCH_METRICS
    PrefetchSample prefetch;
#endif
} Sample;

static inline uint64_t cycle_read(void) {
#ifdef __riscv
    uint64_t value;
    asm volatile("rdcycle %0" : "=r"(value) :: "memory");
    return value;
#else
    /* Functional verification on a non-RISC-V host. */
    return 0;
#endif
}

static inline uint64_t instret_read(void) {
#ifdef __riscv
    uint64_t value;
    asm volatile("rdinstret %0" : "=r"(value) :: "memory");
    return value;
#else
    return 0;
#endif
}

static inline Sample begin_sample(void) {
    Sample s;
#if MEASURE_L2_DEMAND_MISSES
    s.misses = bench_l2_counter(L2_DEMAND_MISSES);
#endif
#if MEASURE_PREFETCH_METRICS
    read_l2_prefetch_counters(&s.prefetch);
    s.prefetch.l1d_misses = read_l1d_misses();
    s.prefetch.blocked = read_blocked_cycles();
#endif
    s.instret = instret_read();
    s.cycles = cycle_read();
    return s;
}

static inline Sample end_sample(void) {
    Sample s;
    s.cycles = cycle_read();
    s.instret = instret_read();
#if MEASURE_PREFETCH_METRICS
    s.prefetch.blocked = read_blocked_cycles();
    s.prefetch.l1d_misses = read_l1d_misses();
    read_l2_prefetch_counters(&s.prefetch);
#endif
#if MEASURE_L2_DEMAND_MISSES
    s.misses = bench_l2_counter(L2_DEMAND_MISSES);
#endif
    return s;
}

static inline void report(const char *phase, Sample start, Sample end,
                          uint64_t accesses, const char *unit) {
    uint64_t cycles = end.cycles - start.cycles;
    printf("%-12s cycles=%lu instret=%lu cyc/access=", phase, (unsigned long)cycles,
           (unsigned long)(end.instret - start.instret));
    if (accesses) {
        printf("%lu.%02lu", (unsigned long)(cycles / accesses),
               (unsigned long)(((cycles % accesses) * 100) / accesses));
    } else {
        printf("NA");
    }
    printf(" accesses=%lu unit=%s", (unsigned long)accesses, unit);
#if MEASURE_L2_DEMAND_MISSES
    printf(" l2_demand_misses=%lu", (unsigned long)(uint32_t)(end.misses - start.misses));
#endif
#if MEASURE_PREFETCH_METRICS
    print_prefetch_metrics(start.prefetch, end.prefetch);
#endif
    printf("\n");
}
#endif
