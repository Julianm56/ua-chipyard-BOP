/* PolyBench/C 4.2.1-beta MVT. Initialization and both loop nests follow
 * linear-algebra/kernels/mvt/mvt.c.*/
#include "bench.h"
#include "mvt_reference.inc"

static double a[N][N], x1[N], x2[N], y1[N], y2[N];

int main(void) {
#if MEASURE_PREFETCH_METRICS
    configure_prefetch_metrics();
#endif
    for (int i = 0; i < N; ++i) {
        x1[i] = (double)i / N;
        x2[i] = (double)((i + 1) % N) / N;
        y1[i] = (double)((i + 3) % N) / N;
        y2[i] = (double)((i + 4) % N) / N;
        for (int j = 0; j < N; ++j) a[i][j] = (double)((i * j) % N) / N;
    }

    Sample row_start = begin_sample();
    for (int i = 0; i < N; ++i)
        for (int j = 0; j < N; ++j)
            x1[i] += a[i][j] * y1[j];
    Sample row_end = end_sample();

    Sample column_start = begin_sample();
    for (int i = 0; i < N; ++i)
        for (int j = 0; j < N; ++j)
            x2[i] += a[j][i] * y2[j];
    Sample column_end = end_sample();

    report("mvt_row", row_start, row_end, (uint64_t)N * N, "matrix_element");
    report("mvt_column", column_start, column_end, (uint64_t)N * N, "matrix_element");
    for (int i = 0; i < N; ++i) {
        double err1 = x1[i] - (double)row_numerator[i] / (N * N);
        double err2 = x2[i] - (double)column_numerator[i] / (N * N);
        if (!(err1 >= -1e-9 && err1 <= 1e-9 && err2 >= -1e-9 && err2 <= 1e-9)) {
            printf("FAIL mvt index=%d\n", i);
            return 1;
        }
    }
    printf("PASS mvt N=%d\n", N);
    return 0;
}
