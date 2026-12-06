#ifndef PREFETCH_METRICS_H
#define PREFETCH_METRICS_H
#include <stdint.h>
#include <stdio.h>

#ifndef L2_CTRL_BASE
#define L2_CTRL_BASE 0x02010000UL
#endif

/* L2 control-window counters added by the inclusive-cache patches in
 * student-work/Patchs. All are 32-bit, cache-wide, and wrap modulo 2^32.
 * On an unpatched L2 the offsets read as 0. */
#define L2_DEMAND_MISSES 0x008 /* l2-demand-misses.patch: D$ AcquireBlock missing in L2     */
#define L2_PF_ISSUED     0x00c /* l2-prefetch-issued.patch: D$ prefetch Hints accepted      */
#define L2_PF_USEFUL     0x010 /* l2-prefetch-accuracy.patch: demand hit on a prefetched
                                  line ("prefetch hit")                                    */
#define L2_PF_USELESS    0x014 /* prefetched line evicted before any demand use
                                  ("prefetch miss")                                        */
#define L2_PF_FILL       0x018 /* prefetch Hint missed in L2 and fetched the line           */
#define L2_PF_REDUNDANT  0x01c /* prefetch Hint found the line already in L2               */

#if MEASURE_PREFETCH_METRICS || MEASURE_L2_DEMAND_MISSES
static inline uint32_t bench_l2_counter(unsigned offset) {
    const volatile uint32_t *reg = (const volatile uint32_t *)(uintptr_t)(L2_CTRL_BASE + offset);
    asm volatile("fence iorw, iorw" ::: "memory");
    uint32_t count = *reg;
    asm volatile("fence iorw, iorw" ::: "memory");
    return count;
}
#endif

#if MEASURE_PREFETCH_METRICS
typedef struct {
    uint64_t blocked;
    uint64_t l1d_misses;
    uint32_t issued;
    uint32_t useful;
    uint32_t useless;
    uint32_t fill;
    uint32_t redundant;
} PrefetchSample;

/* Read every L2 prefetch counter into one sample. */
static inline void read_l2_prefetch_counters(PrefetchSample *s) {
    s->issued = bench_l2_counter(L2_PF_ISSUED);
    s->useful = bench_l2_counter(L2_PF_USEFUL);
    s->useless = bench_l2_counter(L2_PF_USELESS);
    s->fill = bench_l2_counter(L2_PF_FILL);
    s->redundant = bench_l2_counter(L2_PF_REDUNDANT);
}

static inline void configure_prefetch_metrics(void) {
    // Rocket event set 1, event bit 4 ("D$ blocked"), mask starts at bit 8.
    const unsigned long selector = (1UL << (8 + 4)) | 1UL;
    asm volatile("csrw mhpmevent3, %0" :: "r"(selector) : "memory");
    // Rocket event set 2, event bit 1 ("D$ miss").
    const unsigned long miss_selector = (1UL << (8 + 1)) | 2UL;
    asm volatile("csrw mhpmevent4, %0" :: "r"(miss_selector) : "memory");
    asm volatile("csrci mcountinhibit, 24" ::: "memory");
}

static inline uint64_t read_blocked_cycles(void) {
    uint64_t count;
    asm volatile("csrr %0, mhpmcounter3" : "=r"(count) :: "memory");
    return count;
}

static inline uint64_t read_l1d_misses(void) {
    uint64_t count;
    asm volatile("csrr %0, mhpmcounter4" : "=r"(count) :: "memory");
    return count;
}

/* Prints the original three fields unchanged, then the accuracy counters.
 * pf_accuracy = pf_useful / l2_prefetch_issued, i.e. the share of prefetches
 * that a demand access used. Redundant prefetches and prefetched lines still
 * unused when the sample ends count against it. Coverage needs the demand-miss
 * counter, so the run scripts compute it from the printed fields. */
static inline void print_prefetch_metrics(PrefetchSample start, PrefetchSample end) {
    // Rocket 1.14.0 toolchain target: the HPM register implements 40 bits.
    const uint64_t hpm_mask = (UINT64_C(1) << 40) - 1;
    uint64_t blocked = (end.blocked - start.blocked) & hpm_mask;
    uint64_t misses = (end.l1d_misses - start.l1d_misses) & hpm_mask;
    uint32_t issued = end.issued - start.issued;
    uint32_t useful = end.useful - start.useful;
    printf(" l1d_blocked_cycles=%lu l2_prefetch_issued=%lu l1d_misses=%lu", (unsigned long)blocked,
           (unsigned long)issued, (unsigned long)misses);
    printf(" pf_useful=%lu pf_useless=%lu pf_fill=%lu pf_redundant=%lu", (unsigned long)useful,
           (unsigned long)(uint32_t)(end.useless - start.useless),
           (unsigned long)(uint32_t)(end.fill - start.fill),
           (unsigned long)(uint32_t)(end.redundant - start.redundant));
    if (issued) {
        uint64_t permille = ((uint64_t)useful * 1000 + issued / 2) / issued;
        printf(" pf_accuracy=%lu.%lu%%", (unsigned long)(permille / 10), (unsigned long)(permille % 10));
    } else {
        printf(" pf_accuracy=NA");
    }
}
#endif
#endif
