/* Single-core C adaptation of the GAPBS top-down traversal.*/
#include "bench.h"
#include "graph.inc"

static int32_t parent[VERTICES];
static uint32_t queue[VERTICES];

int main(void) {
#if MEASURE_PREFETCH_METRICS
    configure_prefetch_metrics();
#endif
    for (uint32_t v = 0; v < VERTICES; ++v) parent[v] = -1;
    parent[SOURCE] = SOURCE;
    queue[0] = SOURCE;
    uint32_t tail = 1;
    Sample start = begin_sample();
    for (uint32_t head = 0; head < tail; ++head) {
        uint32_t u = queue[head];
        for (uint32_t edge = offsets[u]; edge < offsets[u + 1]; ++edge) {
            uint32_t v = neighbors[edge];
            if (parent[v] == -1) {
                parent[v] = (int32_t)u;
                queue[tail++] = v;
            }
        }
    }
    Sample end = end_sample();
    /* Sum the scanned rows after the measurement to avoid work in the traversal. */
    uint64_t entries = 0;
    for (uint32_t i = 0; i < tail; ++i) {
        uint32_t u = queue[i];
        entries += offsets[u + 1] - offsets[u];
    }
    report("bfs_top_down", start, end, entries, "neighbor_entry");

    /* Verify reachability and a shortest-path parent edge for every vertex.
     * The graph is undirected, so the parent must occur in v's own row. */
    for (uint32_t v = 0; v < VERTICES; ++v) {
        int32_t p = parent[v];
        if (expected_depth[v] == 255 && p == -1) continue;
        if (v == SOURCE && p == SOURCE) continue;
        if (expected_depth[v] == 255 || p < 0 || p >= VERTICES ||
            expected_depth[p] + 1 != expected_depth[v]) {
            printf("FAIL bfs vertex=%u\n", v);
            return 1;
        }
        uint32_t edge = offsets[v];
        while (edge < offsets[v + 1] && neighbors[edge] != (uint32_t)p) ++edge;
        if (edge == offsets[v + 1]) {
            printf("FAIL bfs parent edge vertex=%u\n", v);
            return 1;
        }
    }
    printf("PASS bfs reached=%u vertices=%u\n", tail, (unsigned)VERTICES);
    return 0;
}
