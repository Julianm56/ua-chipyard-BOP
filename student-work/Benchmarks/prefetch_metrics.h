#ifndef PREFETCH_METRICS_H
#define PREFETCH_METRICS_H
#include <stdint.h>
#include <stdio.h>

#ifndef L2_CTRL_BASE
#define L2_CTRL_BASE 0x02010000UL
#endif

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
} PrefetchSample;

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

static inline void print_prefetch_metrics(PrefetchSample start, PrefetchSample end) {
    // Rocket 1.14.0 toolchain target: the HPM register implements 40 bits.
    const uint64_t hpm_mask = (UINT64_C(1) << 40) - 1;
    uint64_t blocked = (end.blocked - start.blocked) & hpm_mask;
    uint64_t misses = (end.l1d_misses - start.l1d_misses) & hpm_mask;
    printf(" l1d_blocked_cycles=%lu l2_prefetch_issued=%lu l1d_misses=%lu", (unsigned long)blocked,
           (unsigned long)(uint32_t)(end.issued - start.issued), (unsigned long)misses);
}
#endif
#endif
