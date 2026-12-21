#ifndef APKCONTAINER_GPU_COUNT_H
#define APKCONTAINER_GPU_COUNT_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* W20 GPU 选路计数：纯聚合逻辑，graphics.c 在 present 帧边界喂样本。
 * 只读计数，不改变绘制路径。窗口满 60 个滚动样帧输出一行；滚动
 * 停下时若已攒够 20 帧也输出，避免 Moss 滑十几秒却没有日志。 */
#define GPU_COUNT_WINDOW_FRAMES 60
#define GPU_COUNT_MIN_FLUSH_FRAMES 20
#define GPU_COUNT_SKIP_FRAMES 30

typedef struct {
    int rec_count;
    float rec_area_pct;
    int draw_count;
    float draw_area_pct;
    float band_pct;
} gpu_count_sample;

typedef struct {
    int n;
    gpu_count_sample samples[GPU_COUNT_WINDOW_FRAMES];
    int64_t text_ns;
    int64_t path_ns;
    int64_t bitmap_ns;
    int64_t other_ns;
    int64_t window_ns;
} gpu_count_window;

static inline void gpu_count_window_reset(gpu_count_window *w)
{
    memset(w, 0, sizeof(*w));
}

static inline int gpu_count_window_add(gpu_count_window *w,
                                       gpu_count_sample sample,
                                       int64_t text_ns, int64_t path_ns,
                                       int64_t bitmap_ns, int64_t other_ns,
                                       int64_t window_ns)
{
    if (w->n < GPU_COUNT_WINDOW_FRAMES) w->samples[w->n++] = sample;
    w->text_ns += text_ns;
    w->path_ns += path_ns;
    w->bitmap_ns += bitmap_ns;
    w->other_ns += other_ns;
    w->window_ns += window_ns;
    return w->n >= GPU_COUNT_WINDOW_FRAMES;
}

static inline int gpu_count_cmp_float(const void *a, const void *b)
{
    float x = *(const float *)a, y = *(const float *)b;
    return x < y ? -1 : x > y ? 1 : 0;
}

static inline int gpu_count_cmp_int(const void *a, const void *b)
{
    int x = *(const int *)a, y = *(const int *)b;
    return x < y ? -1 : x > y ? 1 : 0;
}

static inline double gpu_count_median_float(const float *values, int n)
{
    if (n <= 0) return 0;
    float tmp[GPU_COUNT_WINDOW_FRAMES];
    if (n > GPU_COUNT_WINDOW_FRAMES) n = GPU_COUNT_WINDOW_FRAMES;
    memcpy(tmp, values, (size_t)n * sizeof(float));
    qsort(tmp, (size_t)n, sizeof(float), gpu_count_cmp_float);
    return n & 1 ? tmp[n / 2]
                 : ((double)tmp[n / 2 - 1] + (double)tmp[n / 2]) / 2.0;
}

static inline double gpu_count_median_int(const int *values, int n)
{
    if (n <= 0) return 0;
    int tmp[GPU_COUNT_WINDOW_FRAMES];
    if (n > GPU_COUNT_WINDOW_FRAMES) n = GPU_COUNT_WINDOW_FRAMES;
    memcpy(tmp, values, (size_t)n * sizeof(int));
    qsort(tmp, (size_t)n, sizeof(int), gpu_count_cmp_int);
    return n & 1 ? tmp[n / 2]
                 : ((double)tmp[n / 2 - 1] + (double)tmp[n / 2]) / 2.0;
}

#endif
