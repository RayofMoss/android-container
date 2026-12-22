/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * android.graphics for Java apps on Husk's Dalvik runtime: Bitmap, Canvas, Paint's text, Typeface and the shaders, drawn with
 * CoreGraphics and CoreText (the natives of husk.Gfx; the classes themselves are Java, in src/java-framework).
 *
 * A Bitmap is premultiplied RGBA in memory, rows top first, which is what a CGBitmapContext draws into and what GL uploads as is.
 * A Canvas is a CGContext over a bitmap, its CTM flipped once so that y grows down as Android's does. A Paint is an int[] the Java
 * side keeps current (the P_* slots below), so a draw call reads it in one go instead of calling back into Java.
 *
 * Also here: the frame the view system hands over (husk.Native.present) for the GL thread to put on screen.
 */
#define _DARWIN_C_SOURCE
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <ImageIO/ImageIO.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

#include "gpu-comp.h"
#include "skia-bridge-weak.h" /* W27 */
#include "gpu-count.h"
#include "husk-tl-dvm-internal.h"
#include "husk-tl-dvm-javaapp.h"
#include "husk-tl-internal.h"

const char *tl_path_resolve(const char *path, char *buf, size_t n);
void tl_log_line(const char *fmt, ...);
uint64_t tl_log_suppressed_count(void);
int tl_vsync120_enabled(void); /* W39 husk-tl-jni-loop.c */
uint64_t tl_choreo_posted_count(void);

/* W20 GPU 选路计数 + W24 other 细分 + W25 口径修正：Java overlay
 * 的 RenderNode 精确报 beginRecording/huskDraw，native 在 present
 * 帧边界聚合；文字/path/bitmap 在各自 native 绘制入口计时。
 * W24 把已测 other 拆成 erase/drawColor/saveLayer/restore/
 * clipPath/misc 六类，gpu-other 行给出拆分；但 W24 把 build_path
 * 等路径构建从 uncat 移入 path，other%/path% 与 W23 不可直比。
 * W25 恢复 W23 可比口径：路径构建单列 BUILDPATH 类、不进
 * measured（仍落 uncat 残差，gpu-other 另报 buildPath% 为 uncat
 * 子集）。gpu-other 是自启动累计口径（scope=cum，含启动/空闲），
 * 不是滚动窗口拆分。只统计脏带占屏高至少 20% 的滚动样帧
 * （GPU 帧 band 为条目行带并集，命中帧也可能入选，窗口类别%
 * 是聚合值非纯滚动构成），丢弃前 30 帧；60 帧输出一行中位。 */
enum { GPU_CAT_TEXT, GPU_CAT_PATH, GPU_CAT_BITMAP,
       GPU_CAT_ERASE, GPU_CAT_DRAWCOLOR, GPU_CAT_SAVELAYER,
       GPU_CAT_RESTORE, GPU_CAT_CLIPPATH, GPU_CAT_MISC,
       GPU_CAT_BUILDPATH, GPU_CAT_COUNT };
/* 已测 other = ERASE..MISC 六类之和（W23 口径；BUILDPATH 不进
 * measured，落 uncat，与 W23 的 other%/path% 可直比） */
static int64_t gpu_cat_other_measured(const int64_t *cat)
{
    int64_t t = 0;
    for (int i = GPU_CAT_ERASE; i <= GPU_CAT_MISC; i++) t += cat[i];
    return t;
}

static struct {
    pthread_mutex_t lock;
    /* W45: per-op/per-node diag counters are atomics, not
     * mutex-guarded. Every cv* op (~207/frame) took GC.lock
     * in gpu_count_add_category and every node recording/draw
     * (~14/frame) took it in begin_recording/husk_draw, all on
     * the Java main thread inside travMs. Present snapshots
     * them with atomic_exchange; serial/window/cum below stay
     * under GC.lock (present-boundary only). Diag semantics
     * unchanged: same counters, same present aggregation. */
    atomic_int rec_count;
    atomic_llong rec_area;
    atomic_int draw_count;
    atomic_llong draw_area;
    atomic_llong cat_ns[GPU_CAT_COUNT];
    atomic_ullong cat_count[GPU_CAT_COUNT];
    atomic_llong first_ns;
    uint64_t serial;
    bool prev_scroll;
    gpu_count_window window;
    /* W23 累计（不清零）：gpu-count-diag 里程碑输出，短测可得
     * rec/draw/面积/类别构成，不必等滚动窗口攒满。 */
    uint64_t cum_rec, cum_draw, cum_scroll_samples;
    int64_t cum_rec_area, cum_draw_area;
    int64_t cum_cat_ns[GPU_CAT_COUNT];
    uint64_t cum_cat_count[GPU_CAT_COUNT];
    int64_t cum_window_ns;
    /* W24 优化命中计数（累计）：直绘 blit/懒 erase/段均匀。
     * W25：skipLayer 恒 0（跳层已去掉，字段保留作判读）；
     * slowBlit/materialize 补字节口径；计数改原子免热路径加锁。 */
    atomic_uint_fast64_t cum_fast_blit, cum_fast_blit_bytes;
    atomic_uint_fast64_t cum_slow_blit, cum_slow_blit_bytes;
    atomic_uint_fast64_t cum_skip_layer;
    atomic_uint_fast64_t cum_lazy_erase, cum_lazy_erase_bytes;
    atomic_uint_fast64_t cum_materialize, cum_materialize_bytes;
} GC = { .lock = PTHREAD_MUTEX_INITIALIZER };

static int64_t gpu_count_now_ns(void)
{
    /* W25：misc 等热路径每次两次计时，改 mach_absolute_time
     * （用户态读计数器）降低计时本身开销；timebase 只查一次。 */
    static mach_timebase_info_data_t tb;
    static double scale; /* W45: numer/denom once, no 64-bit
                            div twice per canvas op */
    static atomic_bool tb_ready;
    if (!atomic_load(&tb_ready)) {
        mach_timebase_info(&tb);
        scale = (double)tb.numer / (double)tb.denom;
        atomic_store(&tb_ready, true);
    }
    return (int64_t)((double)mach_absolute_time() * scale);
}

static void gpu_count_begin_recording(int w, int h)
{
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    atomic_fetch_add_explicit(&GC.rec_count, 1,
                              memory_order_relaxed);
    atomic_fetch_add_explicit(&GC.rec_area,
                              (int64_t)w * (int64_t)h,
                              memory_order_relaxed);
}

static void gpu_count_husk_draw(int w, int h)
{
    if (w < 0) w = 0;
    if (h < 0) h = 0;
    atomic_fetch_add_explicit(&GC.draw_count, 1,
                              memory_order_relaxed);
    atomic_fetch_add_explicit(&GC.draw_area,
                              (int64_t)w * (int64_t)h,
                              memory_order_relaxed);
}

static void gpu_count_add_category(int cat, int64_t start_ns)
{
    /* GPU 总开关关：overlay 不加载、计数不介入（无 rec=0 的
     * gpu-count 误导行，热路径也不再记类别计时）。 */
    if (!tl_gpu_comp_enabled()) return;
    int64_t end_ns = gpu_count_now_ns();
    if (end_ns < start_ns) end_ns = start_ns;
    /* W45: first_ns is set once per frame window; the common
     * case is a relaxed load + compare, CAS only when this
     * op started earlier than the recorded window start. */
    int64_t first = atomic_load_explicit(&GC.first_ns,
                                         memory_order_relaxed);
    while ((!first || start_ns < first) &&
           !atomic_compare_exchange_weak_explicit(
               &GC.first_ns, &first, start_ns,
               memory_order_relaxed, memory_order_relaxed))
        ;
    atomic_fetch_add_explicit(&GC.cat_ns[cat], end_ns - start_ns,
                              memory_order_relaxed);
    atomic_fetch_add_explicit(&GC.cat_count[cat], 1,
                              memory_order_relaxed);
}

/* W24 优化命中计数（累计诊断，开关关时不计；W25 原子计数
 * 免热路径加锁，skipLayer 无调用方恒 0） */
enum { GPU_OPT_FAST_BLIT, GPU_OPT_SLOW_BLIT,
       GPU_OPT_LAZY_ERASE, GPU_OPT_MATERIALIZE };
static void gpu_opt_count(int kind, uint64_t bytes)
{
    if (!tl_gpu_comp_enabled()) return;
    switch (kind) {
    case GPU_OPT_FAST_BLIT:
        atomic_fetch_add(&GC.cum_fast_blit, 1);
        atomic_fetch_add(&GC.cum_fast_blit_bytes, bytes); break;
    case GPU_OPT_SLOW_BLIT:
        atomic_fetch_add(&GC.cum_slow_blit, 1);
        atomic_fetch_add(&GC.cum_slow_blit_bytes, bytes); break;
    case GPU_OPT_LAZY_ERASE:
        atomic_fetch_add(&GC.cum_lazy_erase, 1);
        atomic_fetch_add(&GC.cum_lazy_erase_bytes, bytes); break;
    case GPU_OPT_MATERIALIZE:
        atomic_fetch_add(&GC.cum_materialize, 1);
        atomic_fetch_add(&GC.cum_materialize_bytes, bytes); break;
    }
}

static void gpu_count_flush_locked(void)
{
    gpu_count_window *w = &GC.window;
    if (w->n <= 0) return;
    int rec[GPU_COUNT_WINDOW_FRAMES], draw[GPU_COUNT_WINDOW_FRAMES];
    float rec_area[GPU_COUNT_WINDOW_FRAMES], draw_area[GPU_COUNT_WINDOW_FRAMES];
    float band[GPU_COUNT_WINDOW_FRAMES];
    for (int i = 0; i < w->n; i++) {
        rec[i] = w->samples[i].rec_count;
        draw[i] = w->samples[i].draw_count;
        rec_area[i] = w->samples[i].rec_area_pct;
        draw_area[i] = w->samples[i].draw_area_pct;
        band[i] = w->samples[i].band_pct;
    }
    double rec_area_med = gpu_count_median_float(rec_area, w->n);
    int64_t denom = w->window_ns;
    int64_t measured = w->text_ns + w->path_ns + w->bitmap_ns + w->other_ns;
    if (denom < measured) denom = measured;
    if (denom < 1) denom = 1;
    tl_log_line("gpu-count: frames=%d rec/frame=%.1f recArea%%=%.1f huskDraw/frame=%.1f drawArea%%=%.1f reuse%%=%.1f text%%=%.1f path%%=%.1f bitmap%%=%.1f other%%=%.1f band%%=%.1f",
                w->n,
                gpu_count_median_int(rec, w->n), rec_area_med,
                gpu_count_median_int(draw, w->n),
                gpu_count_median_float(draw_area, w->n),
                100.0 - rec_area_med,
                100.0 * (double)w->text_ns / (double)denom,
                100.0 * (double)w->path_ns / (double)denom,
                100.0 * (double)w->bitmap_ns / (double)denom,
                100.0 * (double)w->other_ns / (double)denom,
                gpu_count_median_float(band, w->n));
    gpu_count_window_reset(w);
}

static void gpu_count_present(int w, int h, int band_rows, int64_t present_ns)
{
    if (w <= 0 || h <= 0) return;
    if (!tl_gpu_comp_enabled()) {
        /* 开关关不采样不输出，清掉残余计数免得误导。 */
        pthread_mutex_lock(&GC.lock);
        atomic_store(&GC.rec_count, 0);
        atomic_store(&GC.draw_count, 0);
        atomic_store(&GC.rec_area, 0);
        atomic_store(&GC.draw_area, 0);
        for (int i = 0; i < GPU_CAT_COUNT; i++) {
            atomic_store(&GC.cat_ns[i], 0);
            atomic_store(&GC.cat_count[i], 0);
        }
        atomic_store(&GC.first_ns, 0);
        GC.prev_scroll = false;
        pthread_mutex_unlock(&GC.lock);
        return;
    }
    /* W45: snapshot + reset the atomic diag counters; ops on
     * other threads landing after the exchange count into the
     * next frame window (diag only, same class as before). */
    int rec_count = atomic_exchange(&GC.rec_count, 0);
    int draw_count = atomic_exchange(&GC.draw_count, 0);
    int64_t rec_area = atomic_exchange(&GC.rec_area, 0);
    int64_t draw_area = atomic_exchange(&GC.draw_area, 0);
    int64_t cat_ns[GPU_CAT_COUNT];
    uint64_t cat_count[GPU_CAT_COUNT];
    for (int i = 0; i < GPU_CAT_COUNT; i++) {
        cat_ns[i] = atomic_exchange(&GC.cat_ns[i], 0);
        cat_count[i] = atomic_exchange(&GC.cat_count[i], 0);
    }
    int64_t first_ns = atomic_exchange(&GC.first_ns, 0);
    pthread_mutex_lock(&GC.lock);
    GC.serial++;
    /* W23 累计诊断（每 present 都计，含前 30 帧与非滚动帧） */
    GC.cum_rec += (uint64_t)rec_count;
    GC.cum_draw += (uint64_t)draw_count;
    GC.cum_rec_area += rec_area;
    GC.cum_draw_area += draw_area;
    for (int i = 0; i < GPU_CAT_COUNT; i++) {
        GC.cum_cat_ns[i] += cat_ns[i];
        GC.cum_cat_count[i] += cat_count[i];
    }
    if (first_ns && present_ns > first_ns)
        GC.cum_window_ns += present_ns - first_ns;
    bool scroll = GC.serial > GPU_COUNT_SKIP_FRAMES &&
                  band_rows * 5 >= h;
    bool flush = false;
    if (scroll) {
        double frame_area = (double)w * (double)h;
        gpu_count_sample sample = {
            .rec_count = rec_count,
            .rec_area_pct = (float)(100.0 * (double)rec_area / frame_area),
            .draw_count = draw_count,
            .draw_area_pct = (float)(100.0 * (double)draw_area / frame_area),
            .band_pct = (float)(100.0 * (double)band_rows / (double)h),
        };
        int64_t window_ns = first_ns && present_ns > first_ns
                                ? present_ns - first_ns : 0;
        int64_t measured = cat_ns[GPU_CAT_TEXT] + cat_ns[GPU_CAT_PATH] +
                           cat_ns[GPU_CAT_BITMAP] +
                           gpu_cat_other_measured(cat_ns);
        int64_t other_ns = gpu_cat_other_measured(cat_ns);
        if (window_ns > measured) other_ns += window_ns - measured;
        GC.cum_scroll_samples++;
        flush = gpu_count_window_add(&GC.window, sample,
                                     cat_ns[GPU_CAT_TEXT],
                                     cat_ns[GPU_CAT_PATH],
                                     cat_ns[GPU_CAT_BITMAP], other_ns,
                                     window_ns);
    } else if (GC.prev_scroll &&
               GC.window.n >= GPU_COUNT_MIN_FLUSH_FRAMES) {
        flush = true;
    }
    GC.prev_scroll = scroll;
    /* W45: counters already snapshot-reset above. */
    if (flush) gpu_count_flush_locked();
    /* W23 里程碑：10/30/60/120 present，之后每 120。面积%为
     * 累计每 present 平均，reuse% 沿用 gpu-count 定义
     * （100-recArea%）；类别%分母为累计帧窗（与 gpu-count 同
     * 口径，other 含未分类时间）。滚动窗口语义不变。 */
    if (GC.serial == 10 || GC.serial == 30 || GC.serial == 60 ||
        GC.serial == 120 || (GC.serial > 120 && GC.serial % 120 == 0)) {
        double frame_area = (double)w * (double)h;
        double rec_area_pct = 100.0 * (double)GC.cum_rec_area /
                              ((double)GC.serial * frame_area);
        int64_t measured = GC.cum_cat_ns[GPU_CAT_TEXT] +
                           GC.cum_cat_ns[GPU_CAT_PATH] +
                           GC.cum_cat_ns[GPU_CAT_BITMAP] +
                           gpu_cat_other_measured(GC.cum_cat_ns);
        int64_t denom = GC.cum_window_ns;
        int64_t other_ns = gpu_cat_other_measured(GC.cum_cat_ns);
        if (denom < measured) denom = measured;
        if (denom < 1) denom = 1;
        if (GC.cum_window_ns > measured)
            other_ns += GC.cum_window_ns - measured;
        tl_log_line("gpu-count-diag: presents=%llu rec=%llu recArea%%=%.1f huskDraw=%llu drawArea%%=%.1f reuse%%=%.1f text%%=%.1f path%%=%.1f bitmap%%=%.1f other%%=%.1f scrollSamples=%llu",
                    (unsigned long long)GC.serial,
                    (unsigned long long)GC.cum_rec, rec_area_pct,
                    (unsigned long long)GC.cum_draw,
                    100.0 * (double)GC.cum_draw_area /
                        ((double)GC.serial * frame_area),
                    100.0 - rec_area_pct,
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_TEXT] / (double)denom,
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_PATH] / (double)denom,
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_BITMAP] / (double)denom,
                    100.0 * (double)other_ns / (double)denom,
                    (unsigned long long)GC.cum_scroll_samples);
        /* W24/W25: other 拆分（scope=cum 自启动累计，非滚动
         * 窗口；% 为占帧窗比例；uncat = 帧窗-已测 = Java 遍历/
         * 布局/路径构建/未计 native，buildPath% 是其子集；
         * skipLayer 应恒 0）。里程碑值非全会话终值。 */
        int64_t uncat_ns = GC.cum_window_ns > measured
                               ? GC.cum_window_ns - measured : 0;
        tl_log_line("gpu-other: scope=cum presents=%llu windowMs=%.2f erase%%=%.1f(n=%llu) drawColor%%=%.1f(n=%llu) saveLayer%%=%.1f(n=%llu) restore%%=%.1f(n=%llu) clipPath%%=%.1f(n=%llu) misc%%=%.1f(n=%llu) buildPath%%=%.1f(n=%llu) uncat%%=%.1f fastBlit=%llu/%lluKB slowBlit=%llu/%lluKB skipLayer=%llu lazyErase=%llu/%lluKB materialize=%llu/%lluKB",
                    (unsigned long long)GC.serial,
                    (double)GC.cum_window_ns / (double)GC.serial / 1e6,
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_ERASE] / (double)denom,
                    (unsigned long long)GC.cum_cat_count[GPU_CAT_ERASE],
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_DRAWCOLOR] / (double)denom,
                    (unsigned long long)GC.cum_cat_count[GPU_CAT_DRAWCOLOR],
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_SAVELAYER] / (double)denom,
                    (unsigned long long)GC.cum_cat_count[GPU_CAT_SAVELAYER],
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_RESTORE] / (double)denom,
                    (unsigned long long)GC.cum_cat_count[GPU_CAT_RESTORE],
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_CLIPPATH] / (double)denom,
                    (unsigned long long)GC.cum_cat_count[GPU_CAT_CLIPPATH],
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_MISC] / (double)denom,
                    (unsigned long long)GC.cum_cat_count[GPU_CAT_MISC],
                    100.0 * (double)GC.cum_cat_ns[GPU_CAT_BUILDPATH] / (double)denom,
                    (unsigned long long)GC.cum_cat_count[GPU_CAT_BUILDPATH],
                    100.0 * (double)uncat_ns / (double)denom,
                    (unsigned long long)atomic_load(&GC.cum_fast_blit),
                    (unsigned long long)(atomic_load(&GC.cum_fast_blit_bytes) / 1024),
                    (unsigned long long)atomic_load(&GC.cum_slow_blit),
                    (unsigned long long)(atomic_load(&GC.cum_slow_blit_bytes) / 1024),
                    (unsigned long long)atomic_load(&GC.cum_skip_layer),
                    (unsigned long long)atomic_load(&GC.cum_lazy_erase),
                    (unsigned long long)(atomic_load(&GC.cum_lazy_erase_bytes) / 1024),
                    (unsigned long long)atomic_load(&GC.cum_materialize),
                    (unsigned long long)(atomic_load(&GC.cum_materialize_bytes) / 1024));
    }
    pthread_mutex_unlock(&GC.lock);
}

/* ================================================================== the Paint packet (android.graphics.Paint.mP) */

enum {
    P_COLOR, P_STYLE, P_STROKE, P_FLAGS, P_CAP, P_JOIN, P_TEXTSIZE, P_ALIGN, P_MITER, P_SHRAD, P_SHDX, P_SHDY, P_SHCOL,
    P_SCALEX, P_SKEWX, P_LSPACE, P_XFER, P_CFCOLOR, P_CFMODE, P_ALPHA, P_COUNT
};
enum { PF_AA = 1, PF_FILTER = 2, PF_FAKEBOLD = 4, PF_UNDERLINE = 8, PF_STRIKE = 16 };

static float pf(const int32_t *p, int i) { union { int32_t i; float f; } u = { p[i] }; return u.f; }
static const int32_t *paint_of(jobj *a)
{
    static const int32_t k_default[P_COUNT] = { (int32_t)0xFF000000, 0, 0, PF_AA, 0, 0, 0x41400000 /* 12.0f */, 0, 0x40800000, 0, 0, 0, 0,
                                                0x3F800000, 0, 0, 3, 0, -1, 255 };
    if (!a || a->kind != TL_K_PRIM_ARRAY || a->arr.len < P_COUNT) return k_default;
    return a->arr.data;
}

/* ================================================================== bitmaps */

typedef struct gbitmap {
    int w, h;
    size_t stride;
    uint8_t *px;
    CGContextRef ctx;               /* drawn into by a Canvas; also how its pixels become a CGImage */
    /* W24 懒 erase：eraseColor 只记颜色不写像素（整屏 15MB memset
     * 每帧两次：共享位图+根图层位图）。逻辑像素 = pending_color
     * 均匀色；任何读像素或非全覆盖绘制前先 materialize 真写；
     * 全覆盖不透明绘制直接清标记（绘制本身写满每像素）。仅 GPU
     * 开关开时启用，关时走原 memset（W21 路径不变）。 */
    bool pending_erase;
    uint32_t pending_color;         /* ARGB（未预乘，eraseColor 原值） */
    /* W27 2.2 SkImage 缓存身份+内容版本：id 全进程单调不复用，
     * version 在每个像素写入口 bump（审计清单见 REPORT-W27）；
     * exposed=像素指针已外泄（lockPixels/bmAddress），之后每次
     * 作源绘制前强制 bump（指针持有者可随时改写，无入口可拦）。 */
    int64_t sk_id;
    uint64_t sk_version;
    bool sk_exposed;
    /* W36 direct GPU: pixels are stale because the content lives
     * in a Skia display list (node picture + child references),
     * not in this bitmap. Any pixel read materializes from the
     * display list first (skia_materialize_direct). */
    bool direct_stale;
    int64_t direct_node_id;
} gbitmap;

static atomic_uint_least64_t sk_bitmap_id_counter;
static int64_t sk_next_bitmap_id(void)
{
    return (int64_t)(atomic_fetch_add(&sk_bitmap_id_counter, 1) + 1);
}
/* 像素内容已变（或将变）：bump 版本使 SkImage 缓存失效。
 * 逻辑内容口径：懒 erase 在 erase 时 bump，materialize 真写
 * 不 bump（逻辑像素不变）；全覆盖绘制清懒标记由绘制 op bump。 */
static void bm_touch(gbitmap *b)
{
    if (b && ++b->sk_version == 0) b->sk_version = 1;
}
static void bm_expose(gbitmap *b)
{
    if (!b) return;
    b->sk_exposed = true;
    bm_touch(b);
}

static CGColorSpaceRef rgb(void)
{
    static CGColorSpaceRef cs;
    if (!cs) cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    return cs;
}

static gbitmap *bm_new(int w, int h)
{
    if (w <= 0 || h <= 0 || (int64_t)w * h > (1ll << 28)) return NULL;
    gbitmap *b = calloc(1, sizeof(*b));
    b->sk_id = sk_next_bitmap_id();
    b->sk_version = 1;
    b->w = w; b->h = h; b->stride = (size_t)w * 4;
    b->px = calloc((size_t)h, b->stride);
    if (!b->px) { free(b); return NULL; }
    b->ctx = CGBitmapContextCreate(b->px, (size_t)w, (size_t)h, 8, b->stride, rgb(), kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!b->ctx) { free(b->px); free(b); return NULL; }
    return b;
}
/* libjnigraphics: native code reads and writes a Bitmap's pixels in place (Lottie's and Rive's renderers, image decoders). Husk's
 * bitmaps are premultiplied RGBA rows, which is ANDROID_BITMAP_FORMAT_RGBA_8888 as Android lays it out. */
typedef struct { uint32_t width, height, stride; int32_t format; uint32_t flags; } tl_abitmap_info;
static gbitmap *bm_of_java(void *bitmap)
{
    if (!bitmap) return NULL;
    jvalue n = tl_jni_get_field((jobj *)bitmap, "mNative", "J");
    if (tl_jni_pending()) { tl_jni_clear(); return NULL; }
    return (gbitmap *)(uintptr_t)n.j;
}
int tl_AndroidBitmap_getInfo(void *env, void *bitmap, tl_abitmap_info *info)
{
    (void)env;
    gbitmap *b = bm_of_java(bitmap);
    if (!b || !info) return -1;                                 /* ANDROID_BITMAP_RESULT_BAD_PARAMETER */
    info->width = (uint32_t)b->w; info->height = (uint32_t)b->h; info->stride = (uint32_t)b->stride;
    info->format = 1;                                           /* RGBA_8888 */
    info->flags = 0;                                            /* premultiplied */
    return 0;
}
static void bm_materialize(gbitmap *b); /* W24 懒 erase，定义在 bm_image 前 */
static void skia_materialize_direct(gbitmap *b); /* W36 定义在 Skia 节 */
/* W25 阻断4：直写像素入口作用于屏幕位图时降级 complex；
 * exposed=指针外泄（lockPixels/bmAddress），之后每次快照都
 * 强制整幅 complex 捕获（实现见 gpu-comp-impl.inc）。 */
static void gpu_comp_note_direct_write(gbitmap *b, bool exposed);
static void skia_shadow_direct_write(gbitmap *b); /* W26 */
static void skia_bitmap_freed(gbitmap *b); /* W28 */
int tl_AndroidBitmap_lockPixels(void *env, void *bitmap, void **addr)
{
    (void)env;
    gbitmap *b = bm_of_java(bitmap);
    if (!b) return -1;
    bm_materialize(b); /* native 代码直读像素 */
    bm_expose(b); /* W27: 指针外泄，版本失效 */
    gpu_comp_note_direct_write(b, true); /* W25: 指针外泄可直写 */
    skia_shadow_direct_write(b); /* W26 */
    if (addr) *addr = b->px;
    return 0;
}
int tl_AndroidBitmap_unlockPixels(void *env, void *bitmap)
{
    (void)env;
    gbitmap *b = bm_of_java(bitmap);
    if (b) { bm_touch(b); /* W27: lock 期间直写，版本失效 */
             gpu_comp_note_direct_write(b, true); }
    return b ? 0 : -1;
}
int32_t tl_AndroidBitmap_getDataSpace(void *env, void *bitmap) { (void)env; (void)bitmap; return 142671872; /* ADATASPACE_SRGB */ }

static void bm_free(gbitmap *b)
{
    if (!b) return;
    if (&skb_bitmap_forget) skb_bitmap_forget(b->sk_id); /* W27 逐出缓存 */
    skia_bitmap_freed(b); /* W28 节点注册表清指针 */
    CGContextRelease(b->ctx);
    free(b->px);
    free(b);
}
/* 把懒 erase 的均匀色真写进像素（读像素/非全覆盖绘制前调用）。 */
static void bm_materialize(gbitmap *b)
{
    if (!b) return;
    if (b->direct_stale) { skia_materialize_direct(b); return; }
    if (!b->pending_erase) return;
    b->pending_erase = false;
    uint32_t c = b->pending_color;
    uint32_t a = c >> 24, r = (c >> 16) & 255, g = (c >> 8) & 255, bl = c & 255;
    if (a != 255) { r = (r * a + 127) / 255; g = (g * a + 127) / 255; bl = (bl * a + 127) / 255; }
    uint8_t px[4] = { (uint8_t)r, (uint8_t)g, (uint8_t)bl, (uint8_t)a };
    uint32_t v; memcpy(&v, px, 4);
    uint32_t *d = (uint32_t *)b->px;
    size_t n = (size_t)b->w * (size_t)b->h;
    if (!v) memset(d, 0, n * 4);
    else for (size_t i = 0; i < n; i++) d[i] = v;
    gpu_opt_count(GPU_OPT_MATERIALIZE, (uint64_t)n * 4); /* W25 字节口径 */
}
static CGImageRef bm_image(gbitmap *b)
{
    bm_materialize(b); /* CGImage 读像素：先真写懒 erase */
    return CGBitmapContextCreateImage(b->ctx);
}

/* ARGB (unpremultiplied, as Android hands colours) to and from the premultiplied RGBA bytes */
static inline uint32_t to_argb(const uint8_t *p)
{
    uint32_t a = p[3];
    if (!a) return 0;
    uint32_t r = p[0], g = p[1], b = p[2];
    if (a != 255) { r = (r * 255 + a / 2) / a; g = (g * 255 + a / 2) / a; b = (b * 255 + a / 2) / a; if (r > 255) r = 255; if (g > 255) g = 255; if (b > 255) b = 255; }
    return a << 24 | r << 16 | g << 8 | b;
}
static inline void from_argb(uint8_t *p, uint32_t c)
{
    uint32_t a = c >> 24, r = (c >> 16) & 255, g = (c >> 8) & 255, b = c & 255;
    if (a != 255) { r = (r * a + 127) / 255; g = (g * a + 127) / 255; b = (b * a + 127) / 255; }
    p[0] = (uint8_t)r; p[1] = (uint8_t)g; p[2] = (uint8_t)b; p[3] = (uint8_t)a;
}

static gbitmap *bm_from_image(CGImageRef img, int sample)
{
    if (sample < 1) sample = 1;
    int w = (int)CGImageGetWidth(img) / sample, h = (int)CGImageGetHeight(img) / sample;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    gbitmap *b = bm_new(w, h);
    if (!b) return NULL;
    CGContextSetInterpolationQuality(b->ctx, kCGInterpolationHigh);
    CGContextSetBlendMode(b->ctx, kCGBlendModeCopy);
    CGContextDrawImage(b->ctx, CGRectMake(0, 0, w, h), img);
    CGContextSetBlendMode(b->ctx, kCGBlendModeNormal);
    return b;
}

/* ================================================================== typefaces */

typedef struct gface {
    CTFontRef base;                 /* at 12 pt; sized copies are cached below */
    int style;                      /* Typeface.BOLD 1, ITALIC 2 */
    int weight;
} gface;

static CTFontRef roboto(void)
{
    static CTFontRef f; static bool tried;
    if (tried) return f;
    tried = true;
    char buf[1100];
    const char *p = tl_path_resolve("/system/fonts/Roboto-Regular.ttf", buf, sizeof(buf));
    struct stat st;
    if (getenv("TL_SYSFONTS")) { snprintf(buf, sizeof(buf), "%s/fonts/Roboto-Regular.ttf", getenv("TL_SYSFONTS")); p = buf; }
    if (!p || stat(p, &st) != 0 || p[0] != '/' || !strncmp(p, "/system/", 8)) return NULL;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)p, (CFIndex)strlen(p), false);
    CFArrayRef ds = url ? CTFontManagerCreateFontDescriptorsFromURL(url) : NULL;
    if (ds && CFArrayGetCount(ds) > 0) f = CTFontCreateWithFontDescriptor(CFArrayGetValueAtIndex(ds, 0), 12, NULL);
    if (ds) CFRelease(ds);
    if (url) CFRelease(url);
    return f;
}

/* A variable font (Roboto is one) at a weight: its 'wght' axis; others get the bold trait from 700 up. */
static CTFontRef with_weight(CTFontRef f, int weight, bool italic)
{
    CTFontRef out = NULL;
    CFArrayRef axes = CTFontCopyVariationAxes(f);
    if (axes && CFArrayGetCount(axes) > 0 && weight != 400) {
        int tag = 0x77676874; /* 'wght' */
        CFNumberRef k = CFNumberCreate(NULL, kCFNumberIntType, &tag);
        double w = weight;
        CFNumberRef v = CFNumberCreate(NULL, kCFNumberDoubleType, &w);
        CFDictionaryRef var = CFDictionaryCreate(NULL, (const void **)&k, (const void **)&v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        const void *ak[] = { kCTFontVariationAttribute }; const void *av[] = { var };
        CFDictionaryRef attrs = CFDictionaryCreate(NULL, ak, av, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CTFontDescriptorRef d = CTFontDescriptorCreateWithAttributes(attrs);
        out = CTFontCreateCopyWithAttributes(f, 12, NULL, d);
        CFRelease(d); CFRelease(attrs); CFRelease(var); CFRelease(v); CFRelease(k);
    }
    if (axes) CFRelease(axes);
    if (!out) {
        CTFontSymbolicTraits t = (weight >= 600 ? kCTFontBoldTrait : 0) | (italic ? kCTFontItalicTrait : 0);
        if (t) out = CTFontCreateCopyWithSymbolicTraits(f, 12, NULL, t, t);
        if (!out) { CFRetain(f); out = f; }
    } else if (italic) {
        CTFontRef it = CTFontCreateCopyWithSymbolicTraits(out, 12, NULL, kCTFontItalicTrait, kCTFontItalicTrait);
        if (it) { CFRelease(out); out = it; }
    }
    return out;
}

static gface *face_make(CTFontRef base, int style, int weight)
{
    gface *g = calloc(1, sizeof(*g));
    if (!weight) weight = (style & 1) ? 700 : 400;
    g->base = with_weight(base, weight, (style & 2) != 0);
    g->style = style; g->weight = weight;
    return g;
}

static gface *face_family(const char *family, int style)
{
    CTFontRef base = NULL; bool own = false;
    int weight = (style & 1) ? 700 : 400;
    char fam[96]; snprintf(fam, sizeof(fam), "%s", family ? family : "sans-serif");
    for (char *c = fam; *c; c++) if (*c >= 'A' && *c <= 'Z') *c += 32;
    if (strstr(fam, "medium")) weight = (style & 1) ? 800 : 500;
    else if (strstr(fam, "light")) weight = 300;
    else if (strstr(fam, "thin")) weight = 200;
    else if (strstr(fam, "black")) weight = 900;
    if (strstr(fam, "mono")) { base = CTFontCreateWithName(CFSTR("Menlo"), 12, NULL); own = true; }
    else if (strstr(fam, "serif") && !strstr(fam, "sans")) { base = CTFontCreateWithName(CFSTR("Georgia"), 12, NULL); own = true; }
    else if ((base = roboto())) own = false;
    else { base = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 12, NULL); own = true; }
    gface *g = face_make(base, style, weight);
    if (own) CFRelease(base);
    return g;
}

static gface *default_face(void)
{
    static gface *f;
    if (!f) f = face_family("sans-serif", 0);
    return f;
}

/* sized fonts, cached by face and size; the caller releases what it is given */
static CTFontRef sized(gface *g, float size)
{
    static struct { gface *g; int q; CTFontRef f; } cache[512];
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    if (!g) g = default_face();
    if (!(size > 0)) size = 12;
    if (size > 1024) size = 1024; /* W25: 防 lrintf 大值强转 UB */
    int q = (int)lrintf(size * 8);
    unsigned h = ((unsigned)(uintptr_t)g * 2654435761u ^ (unsigned)q * 40503u) % 512;
    pthread_mutex_lock(&lock);
    if (cache[h].g == g && cache[h].q == q) { CTFontRef f = cache[h].f; CFRetain(f); pthread_mutex_unlock(&lock); return f; }
    CTFontRef f = CTFontCreateCopyWithAttributes(g->base, q / 8.0, NULL, NULL);
    if (cache[h].f) CFRelease(cache[h].f);
    cache[h].g = g; cache[h].q = q; cache[h].f = f;
    CFRetain(f);
    pthread_mutex_unlock(&lock);
    return f;
}

/* ================================================================== shaders */

enum { SH_LINEAR, SH_RADIAL, SH_SWEEP, SH_BITMAP };
typedef struct gshader {
    int kind;
    float x0, y0, x1, y1, r;
    CGGradientRef grad;
    int ncolors;
    uint32_t *colors; float *pos;
    int tile;                       /* 0 clamp, 1 repeat, 2 mirror */
    CGImageRef image;               /* SH_BITMAP（创建时快照） */
    int iw, ih;
    CGAffineTransform local;
    /* W27 2.2：bitmap shader 是创建时快照（bm_image），影子
     * 录制须用快照像素而非源位图现状。影子开时创建即拷贝
     * 一份像素 + 独立身份进 SkImage 缓存；影子关不拷贝
     * （开关下次启动才变，届时 shader 重建）。拷贝失败/影子
     * 关时创建的 shader 在影子帧记 unsupShader 整帧回退。 */
    uint8_t *snap_px;
    int64_t snap_id;
} gshader;

static CGColorRef color_of(uint32_t c, float alpha)
{
    CGFloat comp[4] = { ((c >> 16) & 255) / 255.0, ((c >> 8) & 255) / 255.0, (c & 255) / 255.0, (c >> 24) / 255.0 * alpha };
    return CGColorCreate(rgb(), comp);
}

static gshader *shader_new(int kind, const uint32_t *colors, const float *pos, int n, int tile)
{
    gshader *s = calloc(1, sizeof(*s));
    s->kind = kind; s->tile = tile; s->local = CGAffineTransformIdentity;
    if (n < 1) n = 1;
    s->ncolors = n;
    s->colors = malloc(sizeof(uint32_t) * (size_t)n);
    s->pos = malloc(sizeof(float) * (size_t)n);
    CGFloat *comp = malloc(sizeof(CGFloat) * 4 * (size_t)n), *loc = malloc(sizeof(CGFloat) * (size_t)n);
    for (int i = 0; i < n; i++) {
        uint32_t c = colors ? colors[i] : 0xFF000000u;
        s->colors[i] = c;
        s->pos[i] = pos ? pos[i] : (n == 1 ? 0 : (float)i / (n - 1));
        comp[4 * i] = ((c >> 16) & 255) / 255.0; comp[4 * i + 1] = ((c >> 8) & 255) / 255.0; comp[4 * i + 2] = (c & 255) / 255.0; comp[4 * i + 3] = (c >> 24) / 255.0;
        loc[i] = s->pos[i];
    }
    s->grad = CGGradientCreateWithColorComponents(rgb(), comp, loc, (size_t)n);
    free(comp); free(loc);
    return s;
}

/* The colour a sweep gradient has at t in [0, 1] */
static uint32_t sweep_at(const gshader *s, float t)
{
    if (s->ncolors == 1 || t <= s->pos[0]) return s->colors[0];
    for (int i = 1; i < s->ncolors; i++) {
        if (t <= s->pos[i]) {
            float span = s->pos[i] - s->pos[i - 1], k = span > 0 ? (t - s->pos[i - 1]) / span : 0;
            uint32_t a = s->colors[i - 1], b = s->colors[i], out = 0;
            for (int sh = 0; sh < 32; sh += 8) {
                float ca = (a >> sh) & 255, cb = (b >> sh) & 255;
                out |= (uint32_t)lrintf(ca + (cb - ca) * k) << sh;
            }
            return out;
        }
    }
    return s->colors[s->ncolors - 1];
}

/* Fill the current clip with the shader, the paint's alpha applied. The path to fill is already the clip. */
static void shader_fill(CGContextRef c, const gshader *s, float alpha)
{
    CGContextSaveGState(c);
    CGContextSetAlpha(c, alpha);
    CGContextConcatCTM(c, s->local);
    CGGradientDrawingOptions ext = s->tile == 0 ? (kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation) : 0;
    if (s->kind == SH_LINEAR) {
        if (s->tile == 0) CGContextDrawLinearGradient(c, s->grad, CGPointMake(s->x0, s->y0), CGPointMake(s->x1, s->y1), ext);
        else {
            /* repeat or mirror: the gradient laid out again along its axis, over what the clip covers */
            CGRect box = CGContextGetClipBoundingBox(c);
            float dx = s->x1 - s->x0, dy = s->y1 - s->y0, len = sqrtf(dx * dx + dy * dy);
            if (len < 1e-3f) { CGContextRestoreGState(c); return; }
            float reach = (float)(fabs(box.size.width) + fabs(box.size.height) + fabs(box.origin.x - s->x0) + fabs(box.origin.y - s->y0));
            double nrep_d = (double)reach / (double)len + 2; /* W25 先钳制再强转 */
            int nrep = !(nrep_d > 0) ? 0 : nrep_d > 400 ? 400 : (int)nrep_d;
            for (int k = -nrep; k <= nrep; k++) {
                bool flip = s->tile == 2 && (k & 1);
                CGPoint a = CGPointMake(s->x0 + dx * k, s->y0 + dy * k), b = CGPointMake(s->x1 + dx * k, s->y1 + dy * k);
                CGContextSaveGState(c);
                /* the band this repetition covers */
                CGMutablePathRef band = CGPathCreateMutable();
                float nx = -dy / len * reach * 2, ny = dx / len * reach * 2;
                CGPathMoveToPoint(band, NULL, a.x + nx, a.y + ny); CGPathAddLineToPoint(band, NULL, b.x + nx, b.y + ny);
                CGPathAddLineToPoint(band, NULL, b.x - nx, b.y - ny); CGPathAddLineToPoint(band, NULL, a.x - nx, a.y - ny);
                CGPathCloseSubpath(band);
                CGContextAddPath(c, band); CGContextClip(c); CGPathRelease(band);
                if (flip) CGContextDrawLinearGradient(c, s->grad, b, a, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
                else CGContextDrawLinearGradient(c, s->grad, a, b, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
                CGContextRestoreGState(c);
            }
        }
    } else if (s->kind == SH_RADIAL) {
        CGContextDrawRadialGradient(c, s->grad, CGPointMake(s->x0, s->y0), 0, CGPointMake(s->x0, s->y0), s->r, ext);
    } else if (s->kind == SH_SWEEP) {
        /* wedges around the centre; Android's sweep starts at 3 o'clock and turns clockwise (y down) */
        CGRect box = CGContextGetClipBoundingBox(c);
        float R = (float)(fabs(box.size.width) + fabs(box.size.height) + fabs(box.origin.x - s->x0) + fabs(box.origin.y - s->y0)) + 1;
        const int N = 180;
        for (int i = 0; i < N; i++) {
            float a0 = (float)(2 * M_PI * i / N), a1 = (float)(2 * M_PI * (i + 1) / N) + 0.01f;
            CGColorRef col = color_of(sweep_at(s, (i + 0.5f) / N), 1);
            CGContextSetFillColorWithColor(c, col);
            CGColorRelease(col);
            CGContextMoveToPoint(c, s->x0, s->y0);
            CGContextAddLineToPoint(c, s->x0 + R * cosf(a0), s->y0 + R * sinf(a0));
            CGContextAddLineToPoint(c, s->x0 + R * cosf(a1), s->y0 + R * sinf(a1));
            CGContextClosePath(c);
            CGContextFillPath(c);
        }
    } else if (s->kind == SH_BITMAP && s->image) {
        CGRect box = CGContextGetClipBoundingBox(c);
        if (s->tile == 0) {
            CGContextTranslateCTM(c, 0, s->ih); CGContextScaleCTM(c, 1, -1);
            CGContextDrawImage(c, CGRectMake(0, 0, s->iw, s->ih), s->image);
        } else {
            double tx0 = floor(box.origin.x / s->iw) - 1, ty0 = floor(box.origin.y / s->ih) - 1;
            double tx1 = ceil((box.origin.x + box.size.width) / s->iw) + 1, ty1 = ceil((box.origin.y + box.size.height) / s->ih) + 1;
            if (!isfinite(tx0) || !isfinite(ty0) || !isfinite(tx1) || !isfinite(ty1) ||
                fabs(tx0) > 10000 || fabs(ty0) > 10000 || fabs(tx1) > 10000 || fabs(ty1) > 10000) {
                CGContextRestoreGState(c); return; /* W25 大坐标不强转 */
            }
            int x0 = (int)tx0, y0 = (int)ty0, x1 = (int)tx1, y1 = (int)ty1;
            if ((int64_t)(x1 - x0) * (y1 - y0) > 20000) { CGContextRestoreGState(c); return; }
            for (int y = y0; y < y1; y++) for (int x = x0; x < x1; x++) {
                CGContextSaveGState(c);
                CGContextTranslateCTM(c, x * s->iw, (y + 1) * s->ih); CGContextScaleCTM(c, 1, -1);
                CGContextDrawImage(c, CGRectMake(0, 0, s->iw, s->ih), s->image);
                CGContextRestoreGState(c);
            }
        }
    }
    CGContextRestoreGState(c);
}

/* ================================================================== canvases */

typedef struct gcanvas {
    gbitmap *bm;
    CGContextRef c;
    CGAffineTransform base;         /* the flip: Android's identity */
    int depth;                      /* Android's save count - 1 */
    uint64_t layer_bits[4];         /* which save levels are layers (end a transparency layer on restore) */
    uint64_t layer_cg_bits[4];      /* W36: levels where a CG transparency layer was actually begun (direct mode skips it) */
    uint64_t clip_bits[4];          /* W22: saved clip_complex per save level */
    uint8_t layer_alpha_stack[256]; /* W37: saveLayer alpha per level */
    int8_t layer_blend_stack[256];  /* W37: saveLayer blend per level */
    bool clip_complex;              /* W22/W25: current clip is not a plain axis-aligned rect intersection
                                     * (path/difference, or rect/bounds applied under rotation/skew) */
} gcanvas;

/* W22 GPU 合成钩子（实现在下方帧构建器处）。 */
static void gpu_comp_note_base_draw(gcanvas *v, CGRect local, float pad);
static void gpu_comp_note_base_full(gcanvas *v);
static void gpu_comp_note_draw_color(gcanvas *v, int32_t color, int mode,
                                     bool clip_full); /* W24 段均匀跟踪 */
static void gpu_comp_note_bad_blend(gcanvas *v);
static void gpu_comp_note_erase(gbitmap *b, int color);
static bool gpu_comp_present(gbitmap *b, int *band_rows, uint64_t seq);
static void gpu_comp_discard_frame_for_skia(gbitmap *b); /* W28 */
static void gpu_comp_discard_pending(void);

static gcanvas *cv_new(gbitmap *b)
{
    gcanvas *v = calloc(1, sizeof(*v));
    v->bm = b; v->c = b->ctx;
    CGContextSaveGState(v->c);              /* the canvas's own level, undone when it is freed */
    CGContextTranslateCTM(v->c, 0, b->h);
    CGContextScaleCTM(v->c, 1, -1);
    v->base = CGContextGetCTM(v->c);
    CGContextSetTextMatrix(v->c, CGAffineTransformMakeScale(1, -1));
    return v;
}
static void cv_free(gcanvas *v)
{
    if (!v) return;
    while (v->depth > 0) {
        if (v->layer_cg_bits[(v->depth - 1) >> 6] & (1ull << ((v->depth - 1) & 63))) {
            bm_materialize(v->bm);
            CGContextEndTransparencyLayer(v->c);
        }
        CGContextRestoreGState(v->c);
        v->depth--;
    }
    CGContextRestoreGState(v->c);
    free(v);
}
static CGBlendMode blend_of(int mode);
/* W25 阻断2：相对变换是否轴对齐（无旋转/斜切）。clipRect 与
 * saveLayer bounds 在旋转/斜切下施加时，设备 clip 是旋转矩形，
 * 包围盒不是 clip 本身；此时必须置 clip_complex，之后 CTM 回
 * 纯平移也不能按矩形 clip 直绘/全覆盖/scissor。判据保守：
 * b/c 非零或 a/d 近零或非有限都算非轴对齐（90° 旋转也算，
 * 只多回退不误画）。容差 1e-7：轴对齐变换 b/c 精确为 0，
 * 1e-7 在 4000px 上偏差 <0.001px。 */
static bool cv_transform_axis_aligned(gcanvas *v)
{
    CGAffineTransform rel = CGAffineTransformConcat(
        CGContextGetCTM(v->c), CGAffineTransformInvert(v->base));
    return isfinite(rel.a) && isfinite(rel.b) && isfinite(rel.c) &&
           isfinite(rel.d) && fabs(rel.b) <= 1e-7 && fabs(rel.c) <= 1e-7 &&
           fabs(rel.a) > 1e-7 && fabs(rel.d) > 1e-7;
}
static int cv_save_mode(gcanvas *v, bool layer, float alpha, CGRect bounds, int mode, bool skip_cg_layer);
static int cv_save(gcanvas *v, bool layer, float alpha, CGRect bounds) { return cv_save_mode(v, layer, alpha, bounds, 3, false); }
/* a layer is composited on restore with the alpha and blend mode set when it began */
static int cv_save_mode(gcanvas *v, bool layer, float alpha, CGRect bounds, int mode, bool skip_cg_layer)
{
    CGContextSaveGState(v->c);
    if (v->depth < 256) {
        uint64_t bit = 1ull << (v->depth & 63);
        if (v->clip_complex) v->clip_bits[v->depth >> 6] |= bit;
        else v->clip_bits[v->depth >> 6] &= ~bit;
        v->layer_alpha_stack[v->depth] = layer
            ? (uint8_t)lroundf(fmaxf(0, fminf(1, alpha)) * 255.0f) : 255;
        v->layer_blend_stack[v->depth] = layer ? (int8_t)mode : 3;
        if (layer) {
            /* W25 阻断1：去掉 W24 的 alpha=1 跳透明层。结合律只对
             * 组内全部 SRC_OVER 成立，saveLayer 时组内内容未知；
             * 组内 CLEAR/SRC/DST_OVER/DST_IN/SRC_IN 等非 SRC_OVER
             * 绘制在透明层里只作用于组内透明底，跳层直绘会改掉
             * 组外已有内容（反例见 w25_proto）。alpha=1 也建透明
             * 层，组隔离与 W23 一致，跳层收益按 0 计。 */
            v->layer_bits[v->depth >> 6] |= bit;
            if (bounds.size.width > 0 && bounds.size.height > 0 &&
                (!cv_transform_axis_aligned(v) ||
                 !isfinite(bounds.origin.x) || !isfinite(bounds.origin.y) ||
                 !isfinite(bounds.size.width) || !isfinite(bounds.size.height)))
                v->clip_complex = true; /* W25 阻断2: 旋转 bounds */
            if (!skip_cg_layer) {
                /* W36 direct: Skia saveLayer only, no CG layer. */
                bm_materialize(v->bm);
                v->layer_cg_bits[v->depth >> 6] |= bit;
                CGContextSetAlpha(v->c, alpha);
                CGContextSetBlendMode(v->c, blend_of(mode));
                if (bounds.size.width > 0 && bounds.size.height > 0) CGContextBeginTransparencyLayerWithRect(v->c, bounds, NULL);
                else CGContextBeginTransparencyLayer(v->c, NULL);
                CGContextSetAlpha(v->c, 1);
                CGContextSetBlendMode(v->c, kCGBlendModeNormal);
            } else {
                v->layer_cg_bits[v->depth >> 6] &= ~bit;
            }
        } else {
            v->layer_bits[v->depth >> 6] &= ~bit;
            v->layer_cg_bits[v->depth >> 6] &= ~bit;
        }
    }
    return ++v->depth;
}
static void cv_restore(gcanvas *v)
{
    if (v->depth <= 0) return;
    v->depth--;
    bool was_layer = v->depth < 256 && (v->layer_bits[v->depth >> 6] & (1ull << (v->depth & 63)));
    bool was_cg_layer = v->depth < 256 && (v->layer_cg_bits[v->depth >> 6] & (1ull << (v->depth & 63)));
    if (was_cg_layer) {
        bm_materialize(v->bm); /* 层中 erase 的懒标记先真写再合成 */
        CGContextEndTransparencyLayer(v->c);
    }
    if (v->depth < 256)
        v->clip_complex = (v->clip_bits[v->depth >> 6] & (1ull << (v->depth & 63))) != 0;
    CGContextRestoreGState(v->c);
    /* W22: ending a transparency layer composites into the base bitmap;
     * its bounds are not tracked, so mark the full band dirty. */
    if (was_layer) gpu_comp_note_base_full(v);
}

/* W24 绘制入口判定：透明层组内绘制进离屏层，不碰目标像素；
 * clip 是否完整覆盖目标位图（设备坐标）；懒 erase 在非全覆盖
 * 绘制前 materialize，全覆盖不透明绘制直接清标记。 */
static bool cv_in_layer_group(gcanvas *v)
{
    for (int d = 0; d < v->depth && d < 256; d++)
        if (v->layer_bits[d >> 6] & (1ull << (d & 63))) return true;
    return false;
}
/* W37: enclosing transparency-layer state for a dynamic child
 * edge: alpha product of layer levels, innermost non-SRC_OVER
 * blend (approximation of group compositing for the child alone;
 * the W36 alternative was an exact but frozen snapshot). */
static void cv_layer_state(gcanvas *v, int *alpha255, int *blend)
{
    double a = 1.0; int bl = 3;
    for (int d = 0; d < v->depth && d < 256; d++) {
        if (!(v->layer_bits[d >> 6] & (1ull << (d & 63)))) continue;
        a *= v->layer_alpha_stack[d] / 255.0;
        if (v->layer_blend_stack[d] != 3) bl = v->layer_blend_stack[d];
    }
    *alpha255 = (int)lround(a * 255.0);
    *blend = bl;
}
static bool cv_rel_translation(gcanvas *v, double *tx, double *ty)
{
    CGAffineTransform rel = CGAffineTransformConcat(
        CGContextGetCTM(v->c), CGAffineTransformInvert(v->base));
    if (fabs(rel.a - 1) > 0.001 || fabs(rel.d - 1) > 0.001 ||
        fabs(rel.b) > 0.001 || fabs(rel.c) > 0.001) return false;
    *tx = rel.tx; *ty = rel.ty;
    return true;
}
/* clip 包围盒（设备坐标）是否盖满整个目标位图每像素 */
static bool cv_clip_covers_bitmap(gcanvas *v)
{
    double tx, ty;
    if (!cv_rel_translation(v, &tx, &ty)) return false;
    if (v->clip_complex) return false; /* W25: 包围盒≠clip */
    CGRect clip = CGContextGetClipBoundingBox(v->c);
    if (CGRectIsInfinite(clip)) return true;
    if (CGRectIsNull(clip) || CGRectIsEmpty(clip)) return false;
    if (!isfinite(clip.origin.x) || !isfinite(clip.origin.y) ||
        !isfinite(clip.size.width) || !isfinite(clip.size.height) ||
        !isfinite(tx) || !isfinite(ty)) return false;
    return clip.origin.x + tx <= 0 && clip.origin.y + ty <= 0 &&
           clip.origin.x + clip.size.width + tx >= v->bm->w &&
           clip.origin.y + clip.size.height + ty >= v->bm->h;
}
/* 本地矩形（设备坐标整数对齐）是否盖满目标位图且 clip 盖满 */
static bool cv_rect_covers_bitmap(gcanvas *v, CGRect local)
{
    double tx, ty;
    if (!cv_rel_translation(v, &tx, &ty)) return false;
    if (!isfinite(local.origin.x) || !isfinite(local.origin.y) ||
        !isfinite(local.size.width) || !isfinite(local.size.height) ||
        !isfinite(tx) || !isfinite(ty)) return false; /* W25 */
    double x0 = local.origin.x + tx, y0 = local.origin.y + ty;
    double x1 = x0 + local.size.width, y1 = y0 + local.size.height;
    if (x0 > 0 || y0 > 0 || x1 < v->bm->w || y1 < v->bm->h) return false;
    /* 边缘分数时 AA 会与旧像素混合：盖满区域边缘须在位图外或整数 */
    if ((x0 > -1 && fabs(x0 - lrint(x0)) > 0.001) ||
        (y0 > -1 && fabs(y0 - lrint(y0)) > 0.001) ||
        (x1 < v->bm->w + 1 && fabs(x1 - lrint(x1)) > 0.001) ||
        (y1 < v->bm->h + 1 && fabs(y1 - lrint(y1)) > 0.001)) return false;
    return cv_clip_covers_bitmap(v);
}
static void bm_before_draw(gcanvas *v)
{
    if (v && v->bm) bm_materialize(v->bm);
}
/* 全覆盖不透明绘制前：清懒 erase 标记（绘制写满每像素）；
 * 透明层组内绘制不写目标像素，须先 materialize 供 restore 合成。 */
static void bm_before_full_cover(gcanvas *v)
{
    if (!v || !v->bm || !v->bm->pending_erase) return;
    if (cv_in_layer_group(v)) bm_materialize(v->bm);
    else v->bm->pending_erase = false;
}

#include "gpu-comp-impl.inc"

static CGBlendMode blend_of(int mode)
{
    switch (mode) {
    case 0: return kCGBlendModeClear;
    case 1: return kCGBlendModeCopy;
    case 4: return kCGBlendModeDestinationOver;
    case 5: return kCGBlendModeSourceIn;
    case 6: return kCGBlendModeDestinationIn;
    case 7: return kCGBlendModeSourceOut;
    case 8: return kCGBlendModeDestinationOut;
    case 9: return kCGBlendModeSourceAtop;
    case 10: return kCGBlendModeDestinationAtop;
    case 11: return kCGBlendModeXOR;
    case 12: return kCGBlendModePlusLighter;
    case 13: return kCGBlendModeMultiply;
    case 14: return kCGBlendModeScreen;
    case 15: return kCGBlendModeOverlay;
    case 16: return kCGBlendModeDarken;
    case 17: return kCGBlendModeLighten;
    default: return kCGBlendModeNormal;
    }
}

/* Set up the context for one draw with this paint: colour, stroke, blend, shadow. Returns false when nothing would show. */
static bool paint_begin(CGContextRef c, const int32_t *p, bool *layered)
{
    *layered = false;
    if (p[P_XFER] == 2) return false;                               /* DST: leaves the destination as it is */
    CGContextSaveGState(c);
    uint32_t col = (uint32_t)p[P_COLOR];
    CGColorRef cc = color_of(col, 1);
    CGContextSetFillColorWithColor(c, cc);
    CGContextSetStrokeColorWithColor(c, cc);
    CGColorRelease(cc);
    CGContextSetShouldAntialias(c, (p[P_FLAGS] & PF_AA) != 0);
    float sw = pf(p, P_STROKE);
    CGContextSetLineWidth(c, sw > 0 ? sw : 1.0f);    /* hairline: one pixel */
    CGContextSetLineCap(c, p[P_CAP] == 1 ? kCGLineCapRound : p[P_CAP] == 2 ? kCGLineCapSquare : kCGLineCapButt);
    CGContextSetLineJoin(c, p[P_JOIN] == 1 ? kCGLineJoinRound : p[P_JOIN] == 2 ? kCGLineJoinBevel : kCGLineJoinMiter);
    CGContextSetMiterLimit(c, pf(p, P_MITER) > 0 ? pf(p, P_MITER) : 4);
    CGContextSetInterpolationQuality(c, (p[P_FLAGS] & PF_FILTER) ? kCGInterpolationDefault : kCGInterpolationNone);
    if (pf(p, P_SHRAD) > 0) {
        CGColorRef sc = color_of((uint32_t)p[P_SHCOL], 1);
        CGContextSetShadowWithColor(c, CGSizeMake(pf(p, P_SHDX), -pf(p, P_SHDY)), pf(p, P_SHRAD), sc);
        CGColorRelease(sc);
    }
    if (p[P_CFMODE] >= 0) {
        /* a colour filter: the draw goes into a layer, then the filter colour is laid over it with its mode */
        CGContextBeginTransparencyLayer(c, NULL);
        *layered = true;
    } else CGContextSetBlendMode(c, blend_of(p[P_XFER]));
    return true;
}
/* What was drawn, as a clip: MULTIPLY's filter colour is laid only over it (Android keeps the drawing's alpha, Sa*Da; CoreGraphics's
   multiply would fill the whole area -- Telegram's tinted wordmark came out a solid block). */
typedef void (*clip_fn)(CGContextRef c, const void *ctx);
static void paint_end_clip(CGContextRef c, const int32_t *p, bool layered, CGRect area, clip_fn clip, const void *ctx);
static void paint_end(CGContextRef c, const int32_t *p, bool layered, CGRect area) { paint_end_clip(c, p, layered, area, NULL, NULL); }
static void paint_end_clip(CGContextRef c, const int32_t *p, bool layered, CGRect area, clip_fn clip, const void *ctx)
{
    if (layered) {
        CGColorRef fc = color_of((uint32_t)p[P_CFCOLOR], 1);
        CGContextSetFillColorWithColor(c, fc);
        CGColorRelease(fc);
        CGContextSetShadowWithColor(c, CGSizeZero, 0, NULL);
        int m = p[P_CFMODE];
        CGContextSetBlendMode(c, m == 3 ? kCGBlendModeNormal : blend_of(m));
        if (m == 13 && clip) { CGContextSaveGState(c); clip(c, ctx); CGContextFillRect(c, CGRectInset(area, -2, -2)); CGContextRestoreGState(c); }
        else CGContextFillRect(c, CGRectInset(area, -2, -2));
        CGContextEndTransparencyLayer(c);
    }
    CGContextRestoreGState(c);
}

struct path_clip { CGPathRef path; bool even_odd; int style; };
static void clip_path(CGContextRef c, const void *ctx)
{
    const struct path_clip *pc = ctx;
    CGContextAddPath(c, pc->path);
    if (pc->style == 1) { CGContextReplacePathWithStrokedPath(c); CGContextClip(c); }
    else if (pc->even_odd) CGContextEOClip(c); else CGContextClip(c);
}
struct text_clip { CTLineRef line; CGFloat x, y; };
static void clip_text(CGContextRef c, const void *ctx)
{
    const struct text_clip *tc = ctx;
    CGContextSetTextDrawingMode(c, kCGTextClip);
    CGContextSetTextPosition(c, tc->x, tc->y);
    CTLineDraw(tc->line, c);
}
struct image_clip { CGImageRef img; CGAffineTransform t; CGRect r; };
static void clip_image(CGContextRef c, const void *ctx)
{
    const struct image_clip *ic = ctx;
    CGContextConcatCTM(c, ic->t);
    CGContextClipToMask(c, ic->r, ic->img);
    CGContextConcatCTM(c, CGAffineTransformInvert(ic->t));
}

/* Draw the path now in the context with this paint (fill, stroke or both; through the shader when there is one). */
static void draw_path(CGContextRef c, CGPathRef path, const int32_t *p, gshader *sh, bool even_odd)
{
    int64_t gpu_t0 = gpu_count_now_ns();
    bool layered;
    if (!paint_begin(c, p, &layered)) {
        gpu_count_add_category(GPU_CAT_PATH, gpu_t0);
        return;
    }
    int style = p[P_STYLE];
    float alpha = (float)((uint32_t)p[P_COLOR] >> 24) / 255.0f;
    struct path_clip pc = { path, even_odd, style };
    CGRect area = CGPathGetBoundingBox(path);
    area = CGRectInset(area, -pf(p, P_STROKE), -pf(p, P_STROKE));
    if (sh) {
        CGContextSaveGState(c);
        CGContextAddPath(c, path);
        if (style == 1) { CGContextReplacePathWithStrokedPath(c); CGContextClip(c); }
        else if (even_odd) CGContextEOClip(c); else CGContextClip(c);
        shader_fill(c, sh, alpha);
        CGContextRestoreGState(c);
        if (style == 2) {
            CGContextSaveGState(c);
            CGContextAddPath(c, path); CGContextReplacePathWithStrokedPath(c); CGContextClip(c);
            shader_fill(c, sh, alpha);
            CGContextRestoreGState(c);
        }
    } else {
        CGContextAddPath(c, path);
        CGContextDrawPath(c, style == 1 ? kCGPathStroke : style == 2 ? (even_odd ? kCGPathEOFillStroke : kCGPathFillStroke) : (even_odd ? kCGPathEOFill : kCGPathFill));
    }
    paint_end_clip(c, p, layered, area, clip_path, &pc);
    gpu_count_add_category(GPU_CAT_PATH, gpu_t0);
}

/* ---- Path, as husk.Gfx streams it: op codes and their floats */
enum { OP_MOVE, OP_LINE, OP_QUAD, OP_CUBIC, OP_CLOSE, OP_ARC, OP_RECT, OP_OVAL, OP_RRECT, OP_TRANSFORM, OP_RMOVE, OP_RLINE, OP_RQUAD, OP_RCUBIC, OP_RRECT8 };

static void add_rrect8(CGMutablePathRef p, const CGAffineTransform *t, float l, float tp, float r, float b, const float *rad, bool ccw)
{
    /* corners: top-left, top-right, bottom-right, bottom-left, each (rx, ry), as Android's addRoundRect(float[]) */
    float w = r - l, h = b - tp;
    float rx[4], ry[4];
    /* as Skia's SkRRect: a corner with a zero radius is square, and radii too large for a side are all scaled by one factor so
       each side's two fit (a radius larger than the height makes a pill, not an ellipse: Material buttons, Picsart) */
    for (int i = 0; i < 4; i++) {
        rx[i] = fmaxf(rad[2 * i], 0); ry[i] = fmaxf(rad[2 * i + 1], 0);
        if (rx[i] == 0 || ry[i] == 0) rx[i] = ry[i] = 0;
    }
    float sc = 1;
    if (rx[0] + rx[1] > w) sc = fminf(sc, w / (rx[0] + rx[1]));
    if (rx[3] + rx[2] > w) sc = fminf(sc, w / (rx[3] + rx[2]));
    if (ry[0] + ry[3] > h) sc = fminf(sc, h / (ry[0] + ry[3]));
    if (ry[1] + ry[2] > h) sc = fminf(sc, h / (ry[1] + ry[2]));
    if (w <= 0 || h <= 0) sc = 0;
    for (int i = 0; i < 4; i++) { rx[i] *= sc; ry[i] *= sc; }
    const float k = 0.5522847f;
    (void)ccw;
    CGPathMoveToPoint(p, t, l + rx[0], tp);
    CGPathAddLineToPoint(p, t, r - rx[1], tp);
    CGPathAddCurveToPoint(p, t, r - rx[1] + rx[1] * k, tp, r, tp + ry[1] - ry[1] * k, r, tp + ry[1]);
    CGPathAddLineToPoint(p, t, r, b - ry[2]);
    CGPathAddCurveToPoint(p, t, r, b - ry[2] + ry[2] * k, r - rx[2] + rx[2] * k, b, r - rx[2], b);
    CGPathAddLineToPoint(p, t, l + rx[3], b);
    CGPathAddCurveToPoint(p, t, l + rx[3] - rx[3] * k, b, l, b - ry[3] + ry[3] * k, l, b - ry[3]);
    CGPathAddLineToPoint(p, t, l, tp + ry[0]);
    CGPathAddCurveToPoint(p, t, l, tp + ry[0] - ry[0] * k, l + rx[0] - rx[0] * k, tp, l + rx[0], tp);
    CGPathCloseSubpath(p);
}

static void add_arc(CGMutablePathRef p, float l, float t, float r, float b, float start, float sweep, bool move)
{
    float cx = (l + r) / 2, cy = (t + b) / 2, rx = (r - l) / 2, ry = (b - t) / 2;
    if (rx <= 0 || ry <= 0) return;
    CGAffineTransform m = CGAffineTransformMakeTranslation(cx, cy);
    m = CGAffineTransformScale(m, rx, ry);
    double a0 = start * M_PI / 180, a1 = (start + sweep) * M_PI / 180;
    CGPoint s = CGPointApplyAffineTransform(CGPointMake(cos(a0), sin(a0)), m);
    if (move || CGPathIsEmpty(p)) CGPathMoveToPoint(p, NULL, s.x, s.y);
    else CGPathAddLineToPoint(p, NULL, s.x, s.y);
    if (fabsf(sweep) >= 360) {
        CGPathAddEllipseInRect(p, NULL, CGRectMake(l, t, r - l, b - t));
        CGPathMoveToPoint(p, NULL, s.x, s.y);
        return;
    }
    CGPathAddRelativeArc(p, &m, 0, 0, 1, a0, a1 - a0);
}

static CGPathRef build_path(const float *f, int n)
{
    CGMutablePathRef p = CGPathCreateMutable();
    float lx = 0, ly = 0;                       /* the last point, for the relative ops */
    for (int i = 0; i < n; ) {
        int op = (int)f[i++];
        switch (op) {
        case OP_MOVE: CGPathMoveToPoint(p, NULL, f[i], f[i + 1]); lx = f[i]; ly = f[i + 1]; i += 2; break;
        case OP_RMOVE: lx += f[i]; ly += f[i + 1]; CGPathMoveToPoint(p, NULL, lx, ly); i += 2; break;
        case OP_LINE: case OP_RLINE: {
            float x = f[i], y = f[i + 1]; if (op == OP_RLINE) { x += lx; y += ly; }
            if (CGPathIsEmpty(p)) CGPathMoveToPoint(p, NULL, 0, 0);
            CGPathAddLineToPoint(p, NULL, x, y); lx = x; ly = y; i += 2; break; }
        case OP_QUAD: case OP_RQUAD: {
            float ox = op == OP_RQUAD ? lx : 0, oy = op == OP_RQUAD ? ly : 0;
            if (CGPathIsEmpty(p)) CGPathMoveToPoint(p, NULL, 0, 0);
            CGPathAddQuadCurveToPoint(p, NULL, f[i] + ox, f[i + 1] + oy, f[i + 2] + ox, f[i + 3] + oy);
            lx = f[i + 2] + ox; ly = f[i + 3] + oy; i += 4; break; }
        case OP_CUBIC: case OP_RCUBIC: {
            float ox = op == OP_RCUBIC ? lx : 0, oy = op == OP_RCUBIC ? ly : 0;
            if (CGPathIsEmpty(p)) CGPathMoveToPoint(p, NULL, 0, 0);
            CGPathAddCurveToPoint(p, NULL, f[i] + ox, f[i + 1] + oy, f[i + 2] + ox, f[i + 3] + oy, f[i + 4] + ox, f[i + 5] + oy);
            lx = f[i + 4] + ox; ly = f[i + 5] + oy; i += 6; break; }
        case OP_CLOSE: if (!CGPathIsEmpty(p)) { CGPathCloseSubpath(p); CGPoint c = CGPathGetCurrentPoint(p); lx = (float)c.x; ly = (float)c.y; } break;
        case OP_ARC: add_arc(p, f[i], f[i + 1], f[i + 2], f[i + 3], f[i + 4], f[i + 5], f[i + 6] != 0); { CGPoint c = CGPathGetCurrentPoint(p); lx = (float)c.x; ly = (float)c.y; } i += 7; break;
        case OP_RECT: {
            float l = f[i], t = f[i + 1], r = f[i + 2], b = f[i + 3];
            if (f[i + 4] != 0) { CGPathMoveToPoint(p, NULL, l, t); CGPathAddLineToPoint(p, NULL, l, b); CGPathAddLineToPoint(p, NULL, r, b); CGPathAddLineToPoint(p, NULL, r, t); CGPathCloseSubpath(p); }
            else CGPathAddRect(p, NULL, CGRectMake(fminf(l, r), fminf(t, b), fabsf(r - l), fabsf(b - t)));
            lx = l; ly = t; i += 5; break; }
        case OP_OVAL: CGPathAddEllipseInRect(p, NULL, CGRectMake(f[i], f[i + 1], f[i + 2] - f[i], f[i + 3] - f[i + 1])); i += 5; break;
        case OP_RRECT: { float rad[8] = { f[i + 4], f[i + 5], f[i + 4], f[i + 5], f[i + 4], f[i + 5], f[i + 4], f[i + 5] };
            add_rrect8(p, NULL, f[i], f[i + 1], f[i + 2], f[i + 3], rad, f[i + 6] != 0); i += 7; break; }
        case OP_RRECT8: add_rrect8(p, NULL, f[i], f[i + 1], f[i + 2], f[i + 3], f + i + 4, f[i + 12] != 0); i += 13; break;
        case OP_TRANSFORM: {
            CGAffineTransform m = CGAffineTransformMake(f[i], f[i + 3], f[i + 1], f[i + 4], f[i + 2], f[i + 5]);
            CGMutablePathRef q = CGPathCreateMutableCopyByTransformingPath(p, &m);
            CGPathRelease(p); p = q;
            CGPoint c = CGPointApplyAffineTransform(CGPointMake(lx, ly), m); lx = (float)c.x; ly = (float)c.y;
            i += 6; break; }
        default: i = n; break;
        }
    }
    return p;
}

/* ================================================================== text */

static CFStringRef cfstr(jobj *s, int start, int end)
{
    int32_t n = 0;
    const uint16_t *u = s ? tl_dvm_string_chars(s, &n) : NULL;
    if (!u) return CFStringCreateWithCharacters(NULL, NULL, 0);
    if (start < 0) start = 0;
    if (end > n || end < 0) end = n;
    if (end < start) end = start;
    return CFStringCreateWithCharacters(NULL, u + start, end - start);
}

/* CTLine cache: list rows re-measure/re-draw the same
 * strings every traversal; CoreText shaping per call was
 * main-thread cost inside travMs (uncat share). Keyed by
 * face + quantized size + letter-spacing + string content
 * (color/align/scaleX are not baked into the line).
 * Caller releases, as before. */
static CTLineRef make_line_uncached(CFStringRef str,
                                    const int32_t *p, gface *g);
static CTLineRef make_line(CFStringRef str, const int32_t *p,
                           gface *g)
{
    static struct {
        gface *g; int q; int32_t ls; CFStringRef s;
        CTLineRef line;
    } cache[512];
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    float size = pf(p, P_TEXTSIZE);
    if (!(size > 0)) size = 12;
    if (size > 1024) size = 1024;
    int q = (int)lrintf(size * 8);
    unsigned h = ((unsigned)CFHash(str) * 2654435761u ^
                  (unsigned)(uintptr_t)g * 40503u ^
                  (unsigned)q * 65599u ^
                  (unsigned)p[P_LSPACE]) % 512;
    pthread_mutex_lock(&lock);
    if (cache[h].line && cache[h].g == g && cache[h].q == q &&
        cache[h].ls == p[P_LSPACE] &&
        CFEqual(cache[h].s, str)) {
        CTLineRef line = cache[h].line;
        CFRetain(line);
        pthread_mutex_unlock(&lock);
        return line;
    }
    pthread_mutex_unlock(&lock);
    CTLineRef line = make_line_uncached(str, p, g);
    pthread_mutex_lock(&lock);
    if (cache[h].line) CFRelease(cache[h].line);
    if (cache[h].s) CFRelease(cache[h].s);
    cache[h].g = g; cache[h].q = q; cache[h].ls = p[P_LSPACE];
    cache[h].s = CFStringCreateCopy(NULL, str);
    cache[h].line = line;
    CFRetain(line);
    pthread_mutex_unlock(&lock);
    return line;
}

static CTLineRef make_line_uncached(CFStringRef str,
                                    const int32_t *p, gface *g)
{
    CTFontRef f = sized(g, pf(p, P_TEXTSIZE));
    float ls = pf(p, P_LSPACE) * pf(p, P_TEXTSIZE);
    CFNumberRef kern = CFNumberCreate(NULL, kCFNumberFloatType, &ls);
    const void *k[] = { kCTFontAttributeName, kCTForegroundColorFromContextAttributeName, kCTKernAttributeName };
    const void *v[] = { f, kCFBooleanTrue, kern };
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, v, ls != 0 ? 3 : 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef as = CFAttributedStringCreate(NULL, str, attrs);
    CTLineRef line = CTLineCreateWithAttributedString(as);
    CFRelease(as); CFRelease(attrs); CFRelease(kern); CFRelease(f);
    return line;
}

static float line_width(CTLineRef line, const int32_t *p)
{
    return (float)CTLineGetTypographicBounds(line, NULL, NULL, NULL) * (pf(p, P_SCALEX) > 0 ? pf(p, P_SCALEX) : 1);
}

static void draw_text(gcanvas *v, jobj *s, int start, int end, float x, float y, const int32_t *p, gface *g, gshader *sh)
{
    int64_t gpu_t0 = gpu_count_now_ns();
    CFStringRef str = cfstr(s, start, end);
    CTLineRef line = make_line(str, p, g);
    CFRelease(str);
    float w = line_width(line, p);
    if (p[P_ALIGN] == 1) x -= w / 2;
    else if (p[P_ALIGN] == 2) x -= w;
    CGContextRef c = v->c;
    bool layered;
    if (paint_begin(c, p, &layered)) {
        float sx = pf(p, P_SCALEX) > 0 ? pf(p, P_SCALEX) : 1, skew = pf(p, P_SKEWX);
        CGContextSetTextMatrix(c, CGAffineTransformMake(sx, 0, -skew, -1, 0, 0));
        int style = p[P_STYLE];
        bool bold = (p[P_FLAGS] & PF_FAKEBOLD) != 0;
        if (bold || style != 0) {
            CGContextSetLineWidth(c, style != 0 ? pf(p, P_STROKE) : pf(p, P_TEXTSIZE) / 24);
            CGContextSetTextDrawingMode(c, style == 1 ? kCGTextStroke : kCGTextFillStroke);
        } else CGContextSetTextDrawingMode(c, kCGTextFill);
        CGFloat asc = 0, desc = 0;
        CTLineGetTypographicBounds(line, &asc, &desc, NULL);
        CGRect area = CGRectMake(x - 2, y - asc - 2, w + 4, asc + desc + 4);
        if (sh) {
            CGContextSaveGState(c);
            CGContextSetTextDrawingMode(c, kCGTextClip);
            CGContextSetTextPosition(c, x, y);
            CTLineDraw(line, c);
            shader_fill(c, sh, (float)((uint32_t)p[P_COLOR] >> 24) / 255.0f);
            CGContextRestoreGState(c);
        } else {
            CGContextSetTextPosition(c, x, y);
            CTLineDraw(line, c);
        }
        if (p[P_FLAGS] & (PF_UNDERLINE | PF_STRIKE)) {
            float ts = pf(p, P_TEXTSIZE), th = ts / 18 > 1 ? ts / 18 : 1;
            if (p[P_FLAGS] & PF_UNDERLINE) CGContextFillRect(c, CGRectMake(x, y + ts / 9, w, th));
            if (p[P_FLAGS] & PF_STRIKE) CGContextFillRect(c, CGRectMake(x, y - ts * 0.3f, w, th));
        }
        struct text_clip tcl = { line, x, y };
        paint_end_clip(c, p, layered, area, clip_text, &tcl);
    }
    CFRelease(line);
    gpu_count_add_category(GPU_CAT_TEXT, gpu_t0);
}

/* ================================================================== W28 Skia 上屏录制（2.4 第三批，基线 W27）
 * 形态（双录留底 bring-up）：Skia 独立开关开 + GPU 总开关开时，
 * 根屏幕画布与 RenderNode 录制画布的 cv* 绘制在原 CG/gpu-comp
 * 路径之外同步录 SkPicture；huskDraw 在 Skia 帧内变 drawPicture
 * （节点无完整 picture 时位图入画），不走图层位图/staging/上传。
 * present 时仅当 root picture 完整、GL 已就绪、无 app GL/Web
 * 底图冲突才发布 Skia 帧上屏并抑制本帧 gpu-comp/CPU 发布；
 * 其余情况整帧走留底 gpu-comp/CPU，屏幕恒有完整帧。失败锁存
 * 降 gpu-comp→CPU，帧边界生效、不读屏。开关关（默认）或 GPU
 * 总开关关时本节零介入，行为与 W25/W27 一致。桥接符号
 * weak_import：插件进程内缺失即自动关闭（只进模板不进插件）。
 * 帧界：屏幕位图 erase 为帧始，present 为帧终；首帧屏幕位图
 * 未学习不录。节点录制以目标位图为键（嵌套录制按画布选
 * recorder），endRecording 后 picture 按 nodeId+generation
 * 注册，discard/位图直写失效。 */
#include "skia-bridge-weak.h"
static atomic_bool skia_shadow_enabled;
/* W36 direct GPU display list. Root cause of the W31-W35 blank/
 * frozen main area: a parent RenderNode picture/bitmap is a
 * snapshot of its children at parent-record time, but Android
 * display lists are dynamic -- Compose updates/translates/discards
 * child layers without re-recording the parent (device log: root
 * gen stuck at 10 from present 33 to 60 while the candidate went
 * blank and stayed blank; child updates never reached the screen).
 * W36 records child draws as references (edges) resolved at
 * present time against the child's current picture/props, and
 * skips the CG bitmap raster for every op recorded into Skia
 * (direct GPU: Canvas op -> SkPicture -> Ganesh/ANGLE, no CPU
 * bitmap in between). Bitmaps materialize from the display list
 * only when something actually reads pixels. */
typedef struct {
    int64_t child_id;
    int child_gen;          /* child generation at edge creation */
    uint64_t props_seq;     /* child props version at edge creation */
    float canvas_m[6];      /* canvas rel transform at draw time */
    float clip[4]; bool has_clip;   /* canvas clip bounds */
    float m[6]; int alpha;  /* node transform/alpha at draw time */
    float cl[4]; bool has_cl;
    /* W37: canvas state that used to force a frozen snapshot
     * (complex clip / transparency-layer group). The edge now
     * captures it approximately -- clip bounds rect, enclosing
     * saveLayer alpha product + innermost blend -- and stays
     * dynamic, instead of baking the child picture/bitmap into
     * the parent where later child updates never reach screen. */
    int layer_alpha; int layer_blend; bool clip_complex;
} skia_edge;
typedef struct {
    bool active;
    skb_recorder *rec;
    gcanvas *owner;
    bool owner_freed;
    bool multi_noted;
    gbitmap *bm;
    int unsupported;
    int last_reason; /* skb_unsupported_reason, -1 none */
    int64_t id;             /* node id, 0 = root screen ctx */
    skia_edge *edges; int n_edges, cap_edges;
    bool flushed;           /* unsupported op: materialized to bitmap, CG from here */
    int direct_ops;         /* W36 B1: ops recorded direct-only in this ctx
                             * (CG raster skipped: draw ops, child refs,
                             * direct saveLayer). Their pixels exist ONLY
                             * in the display list, so an unsupported note
                             * must flush them into the bitmap before any
                             * CG write, or the CG suffix erases the
                             * direct prefix. direct_ops==0 (incl. the
                             * no-erase ctx_begin, unsupported from the
                             * start, frame-start content unknown) must
                             * NOT flush: rasterizing the incomplete
                             * picture would erase that unknown content;
                             * CG drew everything, bitmap already right. */
} skia_ctx;
static struct {
    skia_ctx root;
    skia_ctx *cur;      /* 当前 op 的 ctx（skia_note/SK.rec 指向它） */
    skb_recorder *rec;  /* = cur->rec，供既有 cv* 调用点 */
    uint64_t presents;
    /* W32 content guard / proof counters. All of these are
     * per-session: reset by skia_guard_reset() on session start
     * (covers GPU/Skia switch toggles, which take effect at launch)
     * and on surface-size change. Retained across sessions: only
     * session_id (monotonic, for log correlation) and the raster
     * scratch buffer capacity. No guard latch: a blank candidate
     * falls back for that frame only, so a legit uniform splash
     * cannot permanently disable Skia for later content. */
    uint64_t session_id;
    int surf_w, surf_h;
    uint64_t candidates; /* complete+GL-ready+size-ok publishable frames */
    int frame_node_pic, frame_node_bmp, frame_large_bmp;
    int frame_large_uniform, frame_silent_skip, frame_no_sess;
    int frame_no_sess_suspect;
    int frame_reason_bits;
    uint64_t cum_skia_only, cum_dual, cum_guard_fb, cum_fallback;
    uint64_t cum_large_bmp, cum_large_uniform, cum_silent_skip;
    uint64_t cum_large_exposed; /* large exposed draws (cache-hit proof) */
    uint64_t cum_no_sess_suspect;
    uint64_t cum_raster_checked, cum_raster_bad, cum_raster_fail;
    uint64_t cum_guard_timeout, cum_guard_busy; /* W33 有界守卫 */
    int64_t cum_raster_ns;
    int healthy_streak;
    uint8_t *raster_buf; size_t raster_cap;
    /* W35 守卫证据/位图救援/冻结升级/内容新鲜度（per-session，
     * skia_guard_reset 清零）。W34 真机：present=240 swaps=239
     * input handled 44/44 不卡死，但 rasterBad=209/240、Skia
     * 只发布 31 帧、gpu-comp hits=196 扛起留底且主内容多半
     * 冻住。守卫阈值极宽（量化色 >2 即过，采样带 12%-88%
     * 避开底栏，1/8 缩放 165x358 不会把列表文字/图标平均成
     * <=2 色），209 帧判 blank 更像候选 picture 主区真空白，
     * 而非采样/阈值误判；且留底 hits 196/uploads 9 说明主
     * 图层代次几乎不变，空白/旧图层被反复复用 = 内容冻住。
     * W35 三件事：(1) 守卫采样证据进里程碑日志（桥接
     * skb_guard_last_stats：distinct/占比/方差/主导色/哈希/
     * 采样矩形）+ 根节点位图主区采样对照，区分 picture 空
     * 白 vs 位图也空白 vs alpha/clip/位置遮没；(2) 位图救援：
     * 候选 blank 但根节点位图主区 varied 时失效该节点
     * picture，下一帧位图入画进 Skia 候选（内容在位图里、
     * picture 缺失/陈旧时自愈，发布占比回升）；(3) 冻结升级：
     * 连续 blank >=120 且位图也均匀且主区哈希全程不变时，
     * 锁存降 CPU 并关 gpu-comp 合成，Compose 回到内联直绘
     * （W21 路径，内容每帧重画），不再把空白/旧图层反复
     * 上屏。合法均匀页（启动页/空页）presents 少、哈希或
     * 内容变化即清 streak，不触发；触发也只降本会话，
     * 下次启动开关重新定版。 */
    int64_t frame_root_id; int frame_root_gen;
    gbitmap *frame_root_bm;
    int frame_root_w, frame_root_h, frame_root_alpha;
    float frame_root_x, frame_root_y;
    int frame_root_pic; /* 本帧根节点走 picture=1/位图=0/无=-1 */
    int64_t frame_root_score; /* 主区覆盖面积，选主根节点 */
    uint64_t cum_rescue, cum_both_blank, cum_escalations;
    int blank_streak, max_blank_streak, streak_rescues;
    uint64_t blank_streak_start_seq, blank_streak_start_hash;
    bool escalated;
    /* 新鲜度：根节点位图（升级后共享屏幕位图）主区网格哈希 */
    uint64_t main_hash, main_hash_changes, main_last_change_seq;
    int main_distinct; double main_opaque_ratio;
    int64_t last_root_id; int last_root_gen;
    float last_root_x, last_root_y;
    uint64_t root_gen_changes, root_pos_changes;
    uint64_t last_skia_seq, last_fallback_seq;
    /* W36 direct-GPU proof counters (per-session). */
    uint64_t cum_direct_frames, cum_direct_ops, cum_child_refs;
    uint64_t cum_child_updated, cum_composed_nodes;
    /* W37 proof: recovered edges (draws W36 captured as frozen
     * bitmap/snapshot or skipped), gen vs props child updates,
     * setter props updates, node recordings and how many ended
     * unreferenced by any stored parent edge (orphan updates:
     * the W36 scroll signature), compose resolution outcomes. */
    uint64_t cum_edge_dyn, cum_child_gen_upd, cum_child_props_upd;
    uint64_t cum_props_updates, cum_node_ends, cum_node_orphan_ends;
    uint64_t cum_compose_pic, cum_compose_bmp, cum_compose_none;
    uint64_t diag_hash_present, node_ends_at_hash, child_upd_at_hash;
    /* Frozen-varied activity window: a static page churns
     * presents at 120Hz with no node/props change (Mihon
     * home: 480 presents, nodeEnds/props flat), then the
     * first interaction's nodeEnds were counted against
     * the hash set minutes of presents earlier and the
     * session latched CPU inline (22fps, freeze stages).
     * Escalation now needs hash frozen through a sustained
     * activity window that starts when activity starts. */
    bool frozen_act_on;
    uint64_t frozen_act_present, frozen_act_node_ends;
    uint64_t frozen_act_props, frozen_act_child_upd;
    uint64_t frozen_last_act_present;
    uint64_t frozen_last_node_ends, frozen_last_props;
    uint64_t cum_materialize_direct, cum_flush;
    uint64_t cum_diag_submitted, diag_last_seq;
    uint64_t diag_hash, diag_hash_changes, diag_blank_streak;
    /* W38 grey-screen recovery + compose cost proof. W37 device:
     * present=180 diagDistinct=1 diagNonDom=0 hashChanges jumped,
     * Moss saw grey; diag ran every 30 presents and blank
     * escalation needed 4 blanks (~120 presents), so the grey
     * frame stayed. W38: diag every 15, urgent diag every
     * present after a first blank, recover (CPU inline) on the
     * 2nd blank when content was varied before and nodes kept
     * recording/updating (lost content, not a legit grey page). */
    bool diag_had_varied, diag_urgent;
    uint64_t cum_recoveries;
    uint64_t grey_first_node_ends, grey_first_child_upd;
    uint64_t grey_first_compose_none;
    uint64_t cum_node_evictions;
    uint64_t cum_compose_cache_hit, cum_compose_cache_miss;
    int64_t cum_compose_ns, max_compose_ns, cum_present_ns;
    uint64_t cum_compose_calls;
    int64_t cum_materialize_ns, cum_flush_ns;
    bool fallback_cpu_once; /* direct frame materialized: CPU present, no gpu-comp segments */
    int64_t session_start_ns; /* W39 present-rate proof */
} SK;
static void skia_ctx_reset(skia_ctx *c);
static void skia_ctx_flush(skia_ctx *c);
static void skia_ctx_flush_if_direct(skia_ctx *c);
static void skia_nodes_clear(void);
static void skia_frame_counters_reset(void)
{
    SK.frame_node_pic = SK.frame_node_bmp = SK.frame_large_bmp = 0;
    SK.frame_large_uniform = SK.frame_silent_skip = SK.frame_no_sess = 0;
    SK.frame_no_sess_suspect = 0;
    SK.frame_reason_bits = 0;
    SK.frame_root_id = 0; SK.frame_root_gen = 0;
    SK.frame_root_bm = NULL;
    SK.frame_root_w = SK.frame_root_h = SK.frame_root_alpha = 0;
    SK.frame_root_x = SK.frame_root_y = 0;
    SK.frame_root_pic = -1;
    SK.frame_root_score = 0;
}
/* B4: full per-session reset. Frame counters are reset here and at
 * each present boundary (never at root erase, which would erase
 * pre-erase nested skips belonging to the frame being presented). */
static void skia_guard_reset(const char *reason, int w, int h)
{
    if (SK.root.active && SK.root.rec && &skb_rec_abandon)
        skb_rec_abandon(SK.root.rec);
    skia_ctx_reset(&SK.root);
    if (&skb_rec_abandon) skia_nodes_clear();
    SK.cur = NULL; SK.rec = NULL; /* sess ctxs moved/cleared above */
    SK.session_id++;
    SK.surf_w = w; SK.surf_h = h;
    SK.presents = 0; SK.candidates = 0;
    SK.cum_skia_only = SK.cum_dual = SK.cum_guard_fb = SK.cum_fallback = 0;
    SK.cum_large_bmp = SK.cum_large_uniform = SK.cum_silent_skip = 0;
    SK.cum_large_exposed = 0;
    SK.cum_no_sess_suspect = 0;
    SK.cum_raster_checked = SK.cum_raster_bad = SK.cum_raster_fail = 0;
    SK.cum_guard_timeout = SK.cum_guard_busy = 0;
    SK.cum_raster_ns = 0;
    SK.healthy_streak = 0;
    SK.cum_rescue = SK.cum_both_blank = SK.cum_escalations = 0;
    SK.blank_streak = SK.max_blank_streak = SK.streak_rescues = 0;
    SK.blank_streak_start_seq = SK.blank_streak_start_hash = 0;
    SK.escalated = false;
    SK.main_hash = SK.main_hash_changes = SK.main_last_change_seq = 0;
    SK.main_distinct = 0; SK.main_opaque_ratio = 0;
    SK.last_root_id = 0; SK.last_root_gen = 0;
    SK.last_root_x = SK.last_root_y = 0;
    SK.root_gen_changes = SK.root_pos_changes = 0;
    SK.last_skia_seq = SK.last_fallback_seq = 0;
    SK.cum_direct_frames = SK.cum_direct_ops = SK.cum_child_refs = 0;
    SK.cum_child_updated = SK.cum_composed_nodes = 0;
    SK.cum_edge_dyn = SK.cum_child_gen_upd = SK.cum_child_props_upd = 0;
    SK.cum_props_updates = SK.cum_node_ends = SK.cum_node_orphan_ends = 0;
    SK.cum_compose_pic = SK.cum_compose_bmp = SK.cum_compose_none = 0;
    SK.diag_hash_present = SK.node_ends_at_hash = SK.child_upd_at_hash = 0;
    SK.frozen_act_on = false;
    SK.frozen_act_present = SK.frozen_act_node_ends = 0;
    SK.frozen_act_props = SK.frozen_act_child_upd = 0;
    SK.frozen_last_act_present = 0;
    SK.frozen_last_node_ends = SK.frozen_last_props = 0;
    SK.cum_materialize_direct = SK.cum_flush = 0;
    SK.cum_diag_submitted = SK.diag_last_seq = 0;
    SK.diag_hash = SK.diag_hash_changes = SK.diag_blank_streak = 0;
    SK.diag_had_varied = SK.diag_urgent = false;
    SK.cum_recoveries = 0;
    SK.grey_first_node_ends = SK.grey_first_child_upd = 0;
    SK.grey_first_compose_none = 0;
    SK.cum_node_evictions = 0;
    SK.cum_compose_cache_hit = SK.cum_compose_cache_miss = 0;
    SK.cum_compose_ns = SK.max_compose_ns = SK.cum_present_ns = 0;
    SK.cum_compose_calls = 0;
    SK.cum_materialize_ns = SK.cum_flush_ns = 0;
    SK.fallback_cpu_once = false;
    SK.session_start_ns = gpu_count_now_ns();
    skia_frame_counters_reset();
    tl_log_line("gpu-skia: session=%llu reset reason=%s size=%dx%d"
                " (guard/presents/candidates/cum cleared; session id and"
                " raster buffer capacity retained)",
                (unsigned long long)SK.session_id, reason, w, h);
}
#define SKIA_MAX_NODES 4096 /* W43: W42 device nodeCount pinned 2048 again (evictions down to 163/2460, compose hit 37%, miss 7.6/present); doubling again retains scroll-back subtrees, LRU+stale-first retained, memory watched on device */
#define SKIA_MAX_SESS 32
static struct {
    int64_t id; int gen; int w, h;
    skb_picture *pic;   /* own-ops picture; NULL = incomplete */
    gbitmap *bm;
    skia_edge *edges; int n_edges;  /* child references (W36) */
    /* current node props, updated by huskDraw + Java setters */
    float props_m[6]; int props_alpha;
    float props_cl[4]; bool props_has_cl, props_valid;
    uint64_t props_seq;
    /* W38: LRU eviction + composed-picture cache. W37 evicted
     * index 0 (oldest inserted) when full: scrolling creates
     * many node ids, the long-lived main node inserted early
     * could be evicted while still referenced by its parent,
     * compose then resolved it to nothing (composeNone jumped
     * +33 in presents 120-180) and only the grey background
     * remained. Eviction is now least-recently-used, preferring
     * contentless props-only entries; compose/draw/props touch. */
    uint64_t last_used;
    uint64_t last_compose_present; /* W40 stale-eviction clock */
    uint64_t stamp_memo; uint64_t stamp_epoch; /* W40 stamp memo */
    uint64_t version;      /* bumped on content/props change */
    skb_picture *cached_pic;
    uint64_t cached_stamp; /* subtree stamp cached_pic was built at */
} skia_nodes[SKIA_MAX_NODES];
static uint64_t skia_node_use_seq;
static void skia_node_touch(int i)
{
    if (i >= 0) skia_nodes[i].last_used = ++skia_node_use_seq;
}
static int skia_n_nodes;
static struct {
    int64_t id; gbitmap *bm; skia_ctx ctx;
} skia_sess[SKIA_MAX_SESS];
static int skia_n_sess;

/* ================================================================== W34 看门狗
 * W33 真机故障（w33 会话）：双开 present(diag)=10、
 * skiaPublished=9 后帧停、fps 峰值 11 后连续 7 次 0、输入无
 * dispatch，watchdog armed 已打但 trigger=0。里程碑只在
 * present=1 打过（submitted=1 taken=0 replayed=0 swaps=1），
 * 其后 submitted/taken/queue/glStage 终态无日志——离线无法
 * 确证 GL 卡在哪、看门狗为何没触发。代码级可证的洞：
 *  (1) 首级判定没有 GL 阶段/心跳口径：GL 卡在 swap/upload/
 *      draw 且队列已空、replay 已 resolve、guard 空闲时，
 *      在途年龄全为 0，永不触发（glStage 只进第二级证据）。
 *  (2) queue-stall 被 gl_ready 门控：gl_ready 镜像一旦为假
 *      （destroy/abandon 未锁存等），队列陈旧永不触发。
 *  (3) 看门狗单线程单点：armed 行无条件打印（pthread_create
 *      失败也打），线程未起/卡在 drain 的 S().mu/卡在 latch
 *      的 S().mu 时无人接替判定，且无心跳面包屑可区分。
 *  (4) 里程碑稀疏（present=1 后 60），短测终态不可见。
 * W34 修复：
 *  - 三路驱动同一判定：看门狗专用线程（250ms）+ Swift poll
 *    （iOS 主线程 0.5s，fps 日志证明其存活）+ present 路径
 *    （Java 主线程，250ms 节流）。任一路存活即可锁存降级。
 *  - 判定只读原子快照（桥接 + GL diag），状态 mutex 只护
 *    判定簿记（外部路 try_lock，绝不阻塞 iOS/Java 主线程）；
 *    锁存走 skb_session_latch_fallback_try（try_lock +
 *    紧急原子降级），drain 走 try_lock 版，判定永不被
 *    S().mu 阻塞。
 *  - 新增 GL 心跳/阶段口径：GL 循环每轮（含 paused）心跳，
 *    静态画面心跳恒新永不误触发；alive 且心跳陈旧 >2s 或
 *    阶段（upload/replay/swap/draw）停留 >2s 即 gl-stall。
 *    app onDrawFrame（客代码）与 between 阶段不作阶段触发，
 *    只靠心跳（循环真卡住才触发）。
 *  - queue-stall 去 gl_ready 门：队列深度>0 且入队年龄>2s
 *    必触发（submitted 未 taken 形态）；queued_since 丢失
 *    时桥接快照以 last_submit 兜底。
 *  - 第二级：首降后 >=4s + swaps 连续不变 >=4s + 卡死证据
 *    仍在才降 CPU（swaps 推进过一次再冻结也接通；gpu-comp
 *    健康出帧 swaps 推进永不误降；静态无证据不降）。
 *    present 证据绑定 swaps 停滞窗口：swaps 变化/首降时记
 *    presents_at_swaps，须其后仍有新 present、最近 present
 *    在 2s 内、且 presents 领先 presents_at_swaps 已持续
 *    >2s（presents_ahead_since，swaps 吸收/首降/grace
 *    清零）。present 入口先记序号随即 eval、帧发布与 GL
 *    swap 在后，健康静态 >=4s 后用户再次点按/滚动的首个
 *    present 在 swap 前只领先一帧、领先时长为零，不误降
 *    CPU；presents 持续 >2s 而 swaps 真冻结仍降。领先
 *    时钟另与 present 流起点取晚者：present 流中断 >2s
 *    后 resume（尾随 present 后静态再点按）领先时钟自
 *    resume 重起，不跨静态累积。paused/ended 时 present
 *    证据不成立且领先时钟清零（宿主挂起时帧合法等待），
 *    解除挂起后仍卡 >2s 才触发。
 *  - eval 间隔 >1.5s（后台/挂起恢复）设 2s 宽限并重置
 *    窗口，防挂起年龄误触发；宽限后证据仍在照常触发。
 *    grace 不得在稀疏/bursty eval 下重复续期：仅当
 *    now > grace_until + 1.5s 且其间出现过 >=4 次连续
 *    正常间隔 eval（持续 dense，grace 重新武装）才新设
 *    （成对 bursty eval 对内仅 1 次正常间隔，永不重新
 *    武装）。grace 对 swaps 不变计时只扣本次 eval 挂起
 *    时长（计时起点前移挂起时长），不清零已积累的不变
 *    时长，bursty 续期也阻断不了第二级；真挂起恢复后
 *    持续 dense eval 重新武装，下次挂起仍可新设。
 *  - 面包屑：armed 行带 create 结果；status 行（异常证据
 *    >500ms 时至多每 5s 一行，含 wdTicks/wdTickAgeMs、
 *    queueDepth/queuedAgeMs、glLoopAgeMs/takeAttempts/
 *    takeHits、presentAgeMs、inputPollAgeMs、paused）；
 *    trigger 行同字段 + source/lockBusy；w34 里程碑
 *    present=1/5/10/30/60… 短测可见终态计数。
 * 保留 W33 二轮口径：replay/队列/未决/guard 在途年龄、
 * guard 窗口多数+忙累积、静态（无在途+心跳新）永不触发。
 * GL 真卡 flush/swap 时降级不能替它返回（诚实上限），但
 * 锁存已生效，GL 一返回后续帧走 gpu-comp/CPU 自动恢复。 */
static atomic_ulong wd_triggers;
static atomic_ulong wd_ticks;      /* 看门狗专用线程 tick 数 */
static atomic_long wd_last_tick_ms;
static atomic_ulong wd_evals;      /* 三路 eval 总数 */
static atomic_long wd_last_eval_ms;
static atomic_uint_least64_t present_seq_counter;
static atomic_long present_last_entry_ms;
static atomic_long present_stream_since_ms; /* 本轮连续 present 流起点 */
static atomic_long present_last_exit_ms;
static atomic_ulong present_entry_count, present_exit_count;
static long wd_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}
static pthread_mutex_t wd_state_mu = PTHREAD_MUTEX_INITIALIZER;
static struct {
    unsigned long session;
    int stage_latched;
    uint64_t last_trigger_ns;
    unsigned long swaps_at_trigger;
    /* swaps 最后变化（或首降/grace 重置）时的 present 序号：
     * 第二级 present 证据须是其后新 present，恢复滚动期间的
     * 旧 present 不得在静态后冒充卡死证据。 */
    uint64_t presents_at_swaps;
    long presents_ahead_since_ms; /* presents 领先起点，0=未领先 */
    uint64_t win_bad[17], win_checked[17];
    int win_n, win_pos;
    long guard_busy_accum_ms;
    uint64_t last_eval_ns;
    uint64_t grace_until_ns;
    bool grace_armed; /* 持续 dense eval 后才重新武装 grace */
    int grace_dense_count; /* 连续正常间隔 eval 数 */
    uint64_t last_window_ns;
    unsigned long last_swaps;
    uint64_t swaps_unchanged_since_ns;
    uint64_t last_status_ns;
} WD;

static void skia_watchdog_eval(const char *source, bool try_only)
{
    if (!&skb_watchdog_snapshot) return;
    atomic_fetch_add(&wd_evals, 1);
    atomic_store(&wd_last_eval_ms, wd_now_ms());
    skb_watchdog_snapshot_t s;
    skb_watchdog_snapshot(&s);
    tl_gl_diag gd;
    memset(&gd, 0, sizeof(gd));
    tl_gl_diag_snapshot(&gd);
    unsigned long sess = (unsigned long)SK.session_id;
    if (try_only) {
        if (pthread_mutex_trylock(&wd_state_mu) != 0) return;
    } else {
        pthread_mutex_lock(&wd_state_mu);
    }
    if (sess != WD.session) {
        memset(&WD, 0, sizeof(WD));
        WD.session = sess;
        WD.last_swaps = gd.swaps;
        WD.swaps_unchanged_since_ns = s.now_ns;
        WD.presents_at_swaps = atomic_load(&present_seq_counter);
        WD.presents_ahead_since_ms = 0;
        WD.grace_armed = true;
        WD.grace_dense_count = 0;
        atomic_store(&wd_triggers, 0);
    }
    /* 挂起/后台恢复宽限：eval 间隔异常大说明判定者本身被
     * 挂起过，各年龄含挂起时长，先宽限 2s 让 GL/队列自愈
     * （取帧/心跳刷新），仍卡才触发。grace 不重复续期：
     * 仅当 now > grace_until + 1.5s 且 grace 已被 >=4 次
     * 连续正常间隔 eval（持续 dense）重新武装才新设；
     * eval 持续稀疏（每 1.6–2.0s）或成对 bursty（对内
     * 0.25s、对间 gap 2.0s，对内仅 1 次正常间隔）时不再
     * 续期，两级均按证据触发，不放过持续卡死。grace 对
     * swaps 不变计时只扣本次挂起时长（起点前移 eval
     * 间隔），已积累的不变时长不清零，续期阻断不了
     * 第二级。 */
    bool eval_gap = WD.last_eval_ns &&
                    s.now_ns > WD.last_eval_ns + 1500000000ull;
    if (!eval_gap) {
        if (WD.grace_dense_count < 4) WD.grace_dense_count++;
        if (WD.grace_dense_count >= 4) WD.grace_armed = true;
    } else {
        WD.grace_dense_count = 0;
    }
    if (eval_gap && WD.grace_armed &&
        s.now_ns > WD.grace_until_ns + 1500000000ull) {
        WD.grace_armed = false;
        WD.grace_dense_count = 0;
        WD.grace_until_ns = s.now_ns + 2000000000ull;
        WD.win_n = 0; WD.win_pos = 0;
        WD.guard_busy_accum_ms = 0;
        uint64_t gap_ns = s.now_ns - WD.last_eval_ns;
        WD.swaps_unchanged_since_ns =
            WD.swaps_unchanged_since_ns &&
            WD.swaps_unchanged_since_ns + gap_ns < s.now_ns
                ? WD.swaps_unchanged_since_ns + gap_ns : s.now_ns;
        WD.presents_at_swaps = atomic_load(&present_seq_counter);
        WD.presents_ahead_since_ms = 0;
        WD.last_window_ns = 0;
    }
    WD.last_eval_ns = s.now_ns;
    if (gd.swaps != WD.last_swaps) {
        WD.last_swaps = gd.swaps;
        WD.swaps_unchanged_since_ns = s.now_ns;
        WD.presents_at_swaps = atomic_load(&present_seq_counter);
        WD.presents_ahead_since_ms = 0;
    }
    const uint64_t stall_ns = 2000000000ull; /* 2s */
    uint64_t replay_age = s.replay_in_progress &&
            s.last_replay_start_ns && s.now_ns > s.last_replay_start_ns
        ? s.now_ns - s.last_replay_start_ns : 0;
    uint64_t queued_age = s.queue_depth > 0 && s.queued_since_ns &&
            s.now_ns > s.queued_since_ns
        ? s.now_ns - s.queued_since_ns : 0;
    uint64_t pending_age = s.taken_pending_since_ns &&
            s.now_ns > s.taken_pending_since_ns
        ? s.now_ns - s.taken_pending_since_ns : 0;
    uint64_t guard_age = s.guard_busy && s.guard_start_ns &&
            s.now_ns > s.guard_start_ns
        ? s.now_ns - s.guard_start_ns : 0;
    /* guard 窗口采样节流到 ~250ms 一样（三路 eval 不重复计数） */
    uint64_t win_bad_d = 0, win_checked_d = 0;
    bool guard_majority = false;
    if (!WD.last_window_ns ||
        s.now_ns >= WD.last_window_ns + 200000000ull) {
        WD.last_window_ns = s.now_ns;
        uint64_t bad_now = s.guard_timeout + s.guard_busy_count;
        WD.win_bad[WD.win_pos] = bad_now;
        WD.win_checked[WD.win_pos] = s.guard_checked;
        WD.win_pos = (WD.win_pos + 1) % 17;
        if (WD.win_n < 17) WD.win_n++;
        int oldest = WD.win_n < 17 ? 0 : WD.win_pos;
        win_bad_d = bad_now >= WD.win_bad[oldest]
            ? bad_now - WD.win_bad[oldest] : 0;
        win_checked_d = s.guard_checked >= WD.win_checked[oldest]
            ? s.guard_checked - WD.win_checked[oldest] : 0;
        guard_majority = win_bad_d >= 5 && win_bad_d > win_checked_d;
        if (guard_majority && s.guard_busy)
            WD.guard_busy_accum_ms += 250;
        else if (WD.guard_busy_accum_ms > 0)
            WD.guard_busy_accum_ms -= 250;
    }
    bool gl_stage_stall = gd.alive && gd.stage >= 1 && gd.stage <= 4 &&
                          gd.stage_age_ms > 2000;
    bool gl_loop_stall = gd.alive && gd.loop_age_ms > 2000;
    bool gl_evidence = gl_stage_stall || gl_loop_stall;
    /* paused/ended 时队列/pending 合法等待（宿主挂起渲染），
     * 不作卡死证据；status 行 paused/ended 字段可区分。 */
    bool gl_suspended = gd.paused || gd.ended;
    /* present 证据：swaps 停滞窗口内仍有新 present、最近
     * present 在 2s 内、且领先已持续 >2s。present 入口
     * 先记序号随即 eval、swap 在后：健康静态 >=4s 后
     * resume 的首个 present 只领先一帧、领先时长为零，
     * 不误降 CPU，swap 到达即吸收清零；presents 持续
     * >2s 而 swaps 真冻结才算证据。领先起点与 present
     * 流起点取晚者，尾随 present 后静态再 resume 时
     * 流起点为 resume 时刻，领先不跨静态累积。paused/
     * ended 时不算证据且领先清零，解除后仍卡 >2s 才
     * 触发。presents 已停的 W33 形靠 queue/gl 等其余
     * 证据降 CPU，不受此条款影响。 */
    long now_ms = wd_now_ms();
    long present_entry_ms = atomic_load(&present_last_entry_ms);
    long present_age_ms = present_entry_ms
        ? now_ms - present_entry_ms : -1;
    bool presents_ahead =
        atomic_load(&present_seq_counter) > WD.presents_at_swaps;
    if (gl_suspended || !presents_ahead || present_age_ms > 2000)
        WD.presents_ahead_since_ms = 0;
    else if (!WD.presents_ahead_since_ms)
        WD.presents_ahead_since_ms = now_ms;
    long ahead_since_ms = WD.presents_ahead_since_ms;
    long stream_since_ms = atomic_load(&present_stream_since_ms);
    if (stream_since_ms > ahead_since_ms)
        ahead_since_ms = stream_since_ms;
    bool present_evidence = WD.stage_latched == 1 &&
        !gl_suspended && presents_ahead &&
        present_age_ms >= 0 && present_age_ms <= 2000 &&
        ahead_since_ms && now_ms - ahead_since_ms > 2000;
    bool stall_evidence = replay_age > stall_ns ||
        (!gl_suspended && queued_age > stall_ns) ||
        (!gl_suspended && pending_age > stall_ns &&
         !s.replay_in_progress) ||
        guard_age > stall_ns || gl_evidence || present_evidence;
    const char *reason = NULL;
    uint64_t age_ms = 0;
    bool in_grace = s.now_ns < WD.grace_until_ns;
    if (!in_grace && s.mode == SKB_MODE_SKIA) {
        if (replay_age > stall_ns) {
            reason = "replay-stall";
            age_ms = replay_age / 1000000;
        } else if (!gl_suspended && queued_age > stall_ns) {
            /* W34 去 gl_ready 门：队列非空陈旧必触发 */
            reason = "queue-stall";
            age_ms = queued_age / 1000000;
        } else if (!gl_suspended && pending_age > stall_ns &&
                   !s.replay_in_progress) {
            reason = "gl-between-stall";
            age_ms = pending_age / 1000000;
        } else if (guard_age > stall_ns) {
            reason = "guard-stall";
            age_ms = guard_age / 1000000;
        } else if (gl_evidence) {
            reason = "gl-stall";
            age_ms = gd.loop_age_ms > gd.stage_age_ms
                         ? gd.loop_age_ms : gd.stage_age_ms;
        } else if (s.guard_busy && guard_age > 40000000ull &&
                   guard_majority && WD.guard_busy_accum_ms >= 2000) {
            reason = "guard-stall";
            age_ms = guard_age / 1000000;
        }
    } else if (!in_grace && s.mode == SKB_MODE_GPU_COMP) {
        uint64_t swaps_still_ms = WD.swaps_unchanged_since_ns &&
                s.now_ns > WD.swaps_unchanged_since_ns
            ? (s.now_ns - WD.swaps_unchanged_since_ns) / 1000000 : 0;
        if (WD.stage_latched == 1 && WD.last_trigger_ns &&
            s.now_ns > WD.last_trigger_ns + 4000000000ull &&
            swaps_still_ms >= 4000 && stall_evidence) {
            reason = "stall-persists";
            age_ms = (s.now_ns - WD.last_trigger_ns) / 1000000;
        } else if (WD.stage_latched == 0 && gl_evidence) {
            /* Skia 关/已被他因降到 gpu-comp 后 GL 仍卡：降 CPU */
            reason = "gl-stall";
            age_ms = gd.loop_age_ms > gd.stage_age_ms
                         ? gd.loop_age_ms : gd.stage_age_ms;
        }
    }
    /* 首级已 claim 但快照 mode 仍 SKIA（锁存在途/快照陈旧）：
     * 4s 内不重复 claim，避免两路 eval 连降两档跳过 gpu-comp
     * 观察期；锁存真失败时 4s 后允许重试。 */
    if (reason && s.mode == SKB_MODE_SKIA && WD.stage_latched >= 1 &&
        WD.last_trigger_ns &&
        s.now_ns < WD.last_trigger_ns + 4000000000ull)
        reason = NULL;
    long wd_tick_age = atomic_load(&wd_last_tick_ms)
        ? wd_now_ms() - atomic_load(&wd_last_tick_ms) : -1;
    /* 健康静态不因看门狗线程陈旧刷 status（里程碑 wdTicks
     * 已可判线程死活）；status 只报在途/GL 异常证据。 */
    bool abnormal = eval_gap || queued_age > 500000000ull ||
        replay_age > 500000000ull || pending_age > 500000000ull ||
        guard_age > 500000000ull ||
        (gd.alive && gd.loop_age_ms > 500) ||
        (gd.alive && gd.stage >= 1 && gd.stage <= 4 &&
         gd.stage_age_ms > 500);
    bool status_due = abnormal && !reason &&
        (!WD.last_status_ns ||
         s.now_ns >= WD.last_status_ns + 5000000000ull);
    if (status_due) WD.last_status_ns = s.now_ns;
    unsigned long trig = 0;
    if (reason) {
        trig = atomic_fetch_add(&wd_triggers, 1) + 1;
        WD.stage_latched++;
        WD.last_trigger_ns = s.now_ns;
        WD.swaps_at_trigger = gd.swaps;
        /* 首降前的 present 不算第二级证据：以首降时刻为界，
         * 其后仍有新 present 才证明 gpu-comp 没接住。 */
        WD.presents_at_swaps = atomic_load(&present_seq_counter);
        WD.presents_ahead_since_ms = 0;
        WD.guard_busy_accum_ms = 0;
    }
    int mode_before = s.mode;
    pthread_mutex_unlock(&wd_state_mu);
    long present_age = atomic_load(&present_last_entry_ms)
        ? wd_now_ms() - atomic_load(&present_last_entry_ms) : -1;
    if (status_due) {
        tl_log_line("gpu-skia: watchdog status session=%lu "
                    "source=%s mode=%d glReady=%d evalGap=%d grace=%d "
                    "submitted=%llu taken=%llu replayed=%llu "
                    "queueDepth=%llu queuedSeq=%llu queuedAgeMs=%llu "
                    "pendingAgeMs=%llu replayAgeMs=%llu guardAgeMs=%llu "
                    "guardChecked=%llu guardTimeout=%llu guardBusy=%llu "
                    "glStage=%d glStageAgeMs=%lu glAlive=%d "
                    "glLoopAgeMs=%lu glLoopCount=%lu takeAttempts=%lu "
                    "takeHits=%lu swaps=%lu paused=%d ended=%d "
                    "presentSeq=%llu presentAgeMs=%ld "
                    "inputPollAgeMs=%lu wdTicks=%lu wdTickAgeMs=%ld "
                    "wdEvals=%lu submitStale=%llu emergencyLatches=%llu",
                    sess, source, mode_before, s.gl_ready ? 1 : 0,
                    eval_gap ? 1 : 0, in_grace ? 1 : 0,
                    (unsigned long long)s.submitted,
                    (unsigned long long)s.taken,
                    (unsigned long long)s.replayed,
                    (unsigned long long)s.queue_depth,
                    (unsigned long long)s.queued_seq,
                    (unsigned long long)(queued_age / 1000000),
                    (unsigned long long)(pending_age / 1000000),
                    (unsigned long long)(replay_age / 1000000),
                    (unsigned long long)(guard_age / 1000000),
                    (unsigned long long)s.guard_checked,
                    (unsigned long long)s.guard_timeout,
                    (unsigned long long)s.guard_busy_count,
                    gd.stage, gd.stage_age_ms, gd.alive,
                    gd.loop_age_ms, gd.loop_count, gd.take_attempts,
                    gd.take_hits, gd.swaps, gd.paused, gd.ended,
                    (unsigned long long)atomic_load(&present_seq_counter),
                    present_age, gd.input_poll_age_ms,
                    atomic_load(&wd_ticks), wd_tick_age,
                    atomic_load(&wd_evals),
                    (unsigned long long)s.submit_stale,
                    (unsigned long long)s.emergency_latches);
    }
    if (!reason) return;
    int lock_busy = 0;
    int after;
    if (&skb_session_latch_fallback_try) {
        after = skb_session_latch_fallback_try(SKB_LATCH_WATCHDOG,
                                               &lock_busy);
    } else if (&skb_session_latch_fallback) {
        after = (int)skb_session_latch_fallback(SKB_LATCH_WATCHDOG);
    } else {
        after = mode_before;
    }
    tl_log_line("gpu-skia: watchdog trigger=%lu session=%lu "
                "reason=%s ageMs=%llu mode %d->%d source=%s lockBusy=%d "
                "submitted=%llu taken=%llu replayed=%llu "
                "queueDepth=%llu queuedSeq=%llu queuedAgeMs=%llu "
                "pendingAgeMs=%llu replayAgeMs=%llu guardAgeMs=%llu "
                "guardChecked=%llu guardTimeout=%llu guardBusy=%llu "
                "winBad=%llu winChecked=%llu replayInProgress=%d "
                "guardBusyNow=%d glStage=%d glStageAgeMs=%lu "
                "glAlive=%d glLoopAgeMs=%lu glLoopCount=%lu "
                "takeAttempts=%lu takeHits=%lu swaps=%lu paused=%d "
                "ended=%d presentSeq=%llu presentAgeMs=%ld "
                "inputPollAgeMs=%lu wdTicks=%lu wdTickAgeMs=%ld "
                "wdEvals=%lu submitStale=%llu emergencyLatches=%llu "
                "glReady=%d (latched degrade, fallback frames take over)",
                trig, sess, reason, (unsigned long long)age_ms,
                mode_before, after, source, lock_busy,
                (unsigned long long)s.submitted,
                (unsigned long long)s.taken,
                (unsigned long long)s.replayed,
                (unsigned long long)s.queue_depth,
                (unsigned long long)s.queued_seq,
                (unsigned long long)(queued_age / 1000000),
                (unsigned long long)(pending_age / 1000000),
                (unsigned long long)(replay_age / 1000000),
                (unsigned long long)(guard_age / 1000000),
                (unsigned long long)s.guard_checked,
                (unsigned long long)s.guard_timeout,
                (unsigned long long)s.guard_busy_count,
                (unsigned long long)win_bad_d,
                (unsigned long long)win_checked_d,
                s.replay_in_progress ? 1 : 0,
                s.guard_busy ? 1 : 0,
                gd.stage, gd.stage_age_ms, gd.alive,
                gd.loop_age_ms, gd.loop_count, gd.take_attempts,
                gd.take_hits, gd.swaps, gd.paused, gd.ended,
                (unsigned long long)atomic_load(&present_seq_counter),
                present_age, gd.input_poll_age_ms,
                atomic_load(&wd_ticks), wd_tick_age,
                atomic_load(&wd_evals),
                (unsigned long long)s.submit_stale,
                (unsigned long long)s.emergency_latches,
                s.gl_ready ? 1 : 0);
}
/* 外部驱动（Swift poll / present）：try_lock 状态、try 锁存，
 * 绝不阻塞调用线程。 */
void tl_skia_watchdog_external_tick(const char *source)
{
    skia_watchdog_eval(source ? source : "external", true);
}
static void *skia_watchdog_main(void *arg)
{
    (void)arg;
    pthread_setname_np("SkiaWatchdog");
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0); /* W40 */
    for (;;) {
        struct timespec ts = { 0, 250000000L };
        nanosleep(&ts, NULL);
        atomic_fetch_add(&wd_ticks, 1);
        atomic_store(&wd_last_tick_ms, wd_now_ms());
        if (&skb_drain_deferred_drop) skb_drain_deferred_drop();
        skia_watchdog_eval("watchdog", false);
    }
    return NULL;
}
/* 返回 1=本次新起线程，0=已在跑，-1=pthread_create 失败
 * （外部 tick 仍驱动判定，armed 行如实记录）。 */
static int skia_watchdog_start(void)
{
    static atomic_bool started;
    bool expected = false;
    if (!atomic_compare_exchange_strong(&started, &expected, true))
        return 0;
    pthread_t th;
    if (pthread_create(&th, NULL, skia_watchdog_main, NULL) == 0) {
        pthread_detach(th);
        return 1;
    }
    atomic_store(&started, false);
    return -1;
}

void tl_skia_session_start(bool gpu_enabled, bool skia_enabled, int w, int h)
{
    /* B4: every launch (incl. GPU/Skia switch change and resize,
     * which are launch-time settings) starts from clean guard state;
     * a previous session's counters can never fall back this one. */
    skia_guard_reset("session-start", w, h);
    if (!&skb_session_init) {
        tl_log_line("gpu-skia: 桥接符号缺失（插件进程），Skia 关闭，走现有 GPU 合成/CPU 路径");
        return;
    }
    skb_session_config cfg = { .gpu_master_enabled = gpu_enabled,
                               .skia_enabled = skia_enabled,
                               .shadow_cpu_consumer = false, /* W28 上屏 */
                               .surface_w = w, .surface_h = h,
                               /* W40: layer/bitmap textures were
                                * evicting under scroll (flushMs
                                * ~11ms); 64/16 -> 96/24MiB. */
                               .resource_cache_bytes = 128u << 20, /* W43: 96->128, fewer texture re-uploads under 120Hz scroll */
                               .glyph_cache_bytes = 24u << 20 };
    skb_session_shutdown(); /* 同进程重开会话先清旧阶梯/队列 */
    if (skb_session_init(&cfg) != SKB_OK) {
        tl_log_line("gpu-skia: 会话初始化失败，走现有 GPU 合成/CPU 路径");
        return;
    }
    atomic_store(&skia_shadow_enabled, gpu_enabled && skia_enabled);
    int wd_create = skia_watchdog_start();
    tl_log_line("gpu-skia: watchdog armed session=%llu tickMs=250 "
                "stallMs=2000 guardTimeoutMs=40 create=%s "
                "drivers=watchdog+swift-poll+present "
                "(skia->gpu-comp->cpu on in-flight/gl stall; "
                "static frame with fresh gl heartbeat never triggers)",
                (unsigned long long)SK.session_id,
                wd_create > 0 ? "started" :
                wd_create == 0 ? "already" : "failed");
    tl_log_line("gpu-skia: 会话 mode=%d latch=%d shadow=0 cache=64/16MB"
                "（GPU 总开关%s，Skia 独立开关%s；双开且完整帧才上屏，"
                "失败锁存降 gpu-comp→CPU，关 Skia 回 GPU 合成，关 GPU 回 CPU）",
                (int)skb_session_mode(), (int)skb_session_latch_reason(),
                gpu_enabled ? "开" : "关", skia_enabled ? "开" : "关");
}
static bool skia_shadow_on(void)
{
    return atomic_load(&skia_shadow_enabled) && &skb_rec_begin &&
           skb_session_recording_mode() == SKB_MODE_SKIA;
}
static void skia_note(skb_unsupported_reason why)
{
    if (!SK.cur || !SK.cur->active) return;
    SK.cur->unsupported++;
    SK.cur->last_reason = (int)why;
    skb_note_unsupported(why);
    /* B1: unsupported 置位即 flush 直调前缀（per-ctx direct_ops
     * 为门）。此前 clipPath gate 失败 / save depth>=256 /
     * draw_node 非有限只置位不 flush，后续 op 全走 CG 写位图，
     * 只在 display list 里的直调前缀被抹掉（缺块/空白且每帧
     * 同形时 diag 不提交、升级永不触发）。flush 后 SK.cur/rec
     * 清空，调用点后续 skb_rec_* 对 NULL 安全（桥接已判空），
     * CG 照常绘制本 op。direct_ops==0 不 flush（见字段注释）。 */
    skia_ctx_flush_if_direct(SK.cur);
}
static void skia_ctx_reset(skia_ctx *c)
{
    c->active = false; c->rec = NULL; c->owner = NULL;
    c->owner_freed = false; c->multi_noted = false; c->bm = NULL;
    c->unsupported = 0; c->last_reason = -1;
    c->flushed = false; c->direct_ops = 0;
    free(c->edges); c->edges = NULL; c->n_edges = c->cap_edges = 0;
    if (SK.cur == c) { SK.cur = NULL; SK.rec = NULL; }
}
static void skia_ctx_begin(skia_ctx *c, gbitmap *bm, bool has_erase,
                           uint32_t erase_color, bool count_fb)
{
    int64_t id = c->id;
    if (c->active && c->rec) { /* 重开：旧录制作废 */
        skb_rec_abandon(c->rec);
        if (count_fb) skb_note_fallback_frame();
    }
    skia_ctx_reset(c);
    c->id = id;
    c->rec = skb_rec_begin(bm->w, bm->h);
    c->active = c->rec != NULL;
    c->bm = bm;
    SK.cur = c; SK.rec = c->rec;
    if (c->active && has_erase)
        skb_rec_draw_color(c->rec, erase_color, 1 /* SRC：erase 均匀色 */);
    if (c->active && !has_erase)
        skia_note(SKB_UNSUP_OTHER); /* 帧始内容未知，picture 不完整 */
}
/* W40 node hash index: find was a linear scan over up to 640
 * entries called per compose edge, per stamp-traversal edge,
 * per props setter and per draw (tens of thousands of scans
 * per session on the Java main thread). Open addressing,
 * rebuilt after memmove eviction/remove (rare); inserts and
 * lookups O(1). Index stores node index+1, 0 = empty. */
#define SKIA_NODE_HASH_SIZE 8192 /* W43: load factor for 4096 nodes */
static int skia_node_hash[SKIA_NODE_HASH_SIZE];
static unsigned skia_node_hash_of(int64_t id)
{
    uint64_t h = (uint64_t)id * 0x9e3779b97f4a7c15ull;
    return (unsigned)(h >> 51) & (SKIA_NODE_HASH_SIZE - 1); /* W43: 13 bits for 8192 */
}
static void skia_node_hash_rebuild(void)
{
    memset(skia_node_hash, 0, sizeof(skia_node_hash));
    for (int i = 0; i < skia_n_nodes; i++) {
        unsigned h = skia_node_hash_of(skia_nodes[i].id);
        while (skia_node_hash[h]) h = (h + 1) & (SKIA_NODE_HASH_SIZE - 1);
        skia_node_hash[h] = i + 1;
    }
}
static int skia_node_find(int64_t id)
{
    unsigned h = skia_node_hash_of(id);
    while (skia_node_hash[h]) {
        int i = skia_node_hash[h] - 1;
        if (i < skia_n_nodes && skia_nodes[i].id == id) return i;
        h = (h + 1) & (SKIA_NODE_HASH_SIZE - 1);
    }
    return -1;
}
static void skia_node_invalidate(int i)
{
    if (i < 0) return;
    if (skia_nodes[i].pic) skb_picture_unref(skia_nodes[i].pic);
    skia_nodes[i].pic = NULL;
    if (skia_nodes[i].cached_pic)
        skb_picture_unref(skia_nodes[i].cached_pic);
    skia_nodes[i].cached_pic = NULL; skia_nodes[i].cached_stamp = 0;
    skia_nodes[i].version++;
    free(skia_nodes[i].edges);
    skia_nodes[i].edges = NULL; skia_nodes[i].n_edges = 0;
}
static void skia_nodes_clear(void)
{
    for (int i = 0; i < skia_n_nodes; i++) {
        if (skia_nodes[i].bm) skia_nodes[i].bm->direct_stale = false;
        skia_node_invalidate(i);
    }
    skia_n_nodes = 0;
    memset(skia_node_hash, 0, sizeof(skia_node_hash)); /* W40 */
    for (int i = 0; i < skia_n_sess; i++) {
        if (skia_sess[i].ctx.active && skia_sess[i].ctx.rec)
            skb_rec_abandon(skia_sess[i].ctx.rec);
        skia_ctx_reset(&skia_sess[i].ctx);
    }
    skia_n_sess = 0;
}
/* Node entry, created on demand (props may arrive via Java setters
 * before the first recording ends). Evicts oldest when full. */
static int skia_node_entry(int64_t id)
{
    int i = skia_node_find(id);
    if (i >= 0) { skia_node_touch(i); return i; }
    if (skia_n_nodes >= SKIA_MAX_NODES) {
        /* W38 victim: least-recently-used contentless entry
         * (props-only, created by setters) first, else LRU
         * overall. A node composed every present is touched
         * every present and is never the victim while in use. */
        /* W42: single pass for all three victim classes
         * (contentless LRU, then stale LRU, then LRU overall);
         * W41 scanned the 1024-entry table up to three times
         * per eviction on the Java main thread. */
        int victim = -1, stale_victim = -1, lru_victim = 0;
        for (int k = 0; k < skia_n_nodes; k++) {
            if (skia_nodes[k].last_used <
                skia_nodes[lru_victim].last_used)
                lru_victim = k;
            if (!skia_nodes[k].pic && skia_nodes[k].n_edges == 0 &&
                !skia_nodes[k].bm &&
                (victim < 0 ||
                 skia_nodes[k].last_used < skia_nodes[victim].last_used))
                victim = k;
            /* W40: stale-first -- a node not composed for
             * >180 presents is dead scroll content; evicting
             * it cannot cause composeNone (content loss) the
             * way evicting a live-but-quiet parent can. */
            if (SK.presents > 180 &&
                skia_nodes[k].last_compose_present + 180 <
                    SK.presents &&
                (stale_victim < 0 ||
                 skia_nodes[k].last_used <
                     skia_nodes[stale_victim].last_used))
                stale_victim = k;
        }
        if (victim < 0) victim = stale_victim;
        if (victim < 0) victim = lru_victim;
        if (skia_nodes[victim].bm)
            skia_nodes[victim].bm->direct_stale = false;
        skia_node_invalidate(victim);
        memmove(&skia_nodes[victim], &skia_nodes[victim + 1],
                sizeof(skia_nodes[0]) *
                    (size_t)(skia_n_nodes - victim - 1));
        skia_n_nodes--;
        SK.cum_node_evictions++;
        skia_node_hash_rebuild(); /* W40 memmove shifted indices */
    }
    i = skia_n_nodes++;
    memset(&skia_nodes[i], 0, sizeof(skia_nodes[i]));
    skia_nodes[i].id = id;
    {   /* W40 hash insert */
        unsigned h = skia_node_hash_of(id);
        while (skia_node_hash[h])
            h = (h + 1) & (SKIA_NODE_HASH_SIZE - 1);
        skia_node_hash[h] = i + 1;
    }
    skia_nodes[i].gen = -1;
    skia_nodes[i].props_alpha = 255;
    skia_nodes[i].version = 1;
    skia_node_touch(i);
    return i;
}
static void skia_node_store(int64_t id, int gen, gbitmap *bm,
                            skb_picture *pic,
                            skia_edge *edges, int n_edges)
{
    int i = skia_node_entry(id);
    skia_node_invalidate(i);
    skia_nodes[i].gen = gen;
    skia_nodes[i].w = bm ? bm->w : skia_nodes[i].w;
    skia_nodes[i].h = bm ? bm->h : skia_nodes[i].h;
    skia_nodes[i].pic = pic; skia_nodes[i].bm = bm;
    skia_nodes[i].edges = edges; skia_nodes[i].n_edges = n_edges;
}
static void skia_node_remove(int64_t id)
{
    int i = skia_node_find(id);
    if (i < 0) return;
    skia_node_invalidate(i);
    memmove(&skia_nodes[i], &skia_nodes[i + 1],
            sizeof(skia_nodes[0]) * (size_t)(skia_n_nodes - i - 1));
    skia_n_nodes--;
    skia_node_hash_rebuild(); /* W40 */
}
static int skia_sess_find_bm(gbitmap *bm)
{
    for (int i = 0; i < skia_n_sess; i++)
        if (skia_sess[i].bm == bm) return i;
    return -1;
}
static void skia_sess_remove(int i)
{
    if (skia_sess[i].ctx.active && skia_sess[i].ctx.rec)
        skb_rec_abandon(skia_sess[i].ctx.rec);
    skia_ctx_reset(&skia_sess[i].ctx);
    if (SK.cur == &skia_sess[i].ctx) { SK.cur = NULL; SK.rec = NULL; }
    memmove(&skia_sess[i], &skia_sess[i + 1],
            sizeof(skia_sess[0]) * (size_t)(skia_n_sess - i - 1));
    skia_n_sess--;
    /* memmove 后 cur 指针可能指向已移位 ctx：保守清掉，下个 op 重选 */
    SK.cur = NULL; SK.rec = NULL;
}
/* ---- W36 display-list composition ---- */
static skb_picture *skia_compose_node(int64_t id, int depth,
                                      int64_t *stack);
static void skia_compose_edge(skb_recorder *rec, const skia_edge *e,
                              int depth, int64_t *stack)
{
    int ci = skia_node_find(e->child_id);
    if (ci < 0) { SK.cum_compose_none++; return; }
    skia_node_touch(ci); /* W38 LRU: in use this present */
    skia_nodes[ci].last_compose_present = SK.presents; /* W40 */
    if (skia_nodes[ci].gen != e->child_gen) {
        SK.cum_child_updated++; SK.cum_child_gen_upd++;
    }
    if (skia_nodes[ci].props_seq != e->props_seq) {
        SK.cum_child_updated++; SK.cum_child_props_upd++;
    }
    float m[6]; int alpha; float cl[4]; bool has_cl;
    if (skia_nodes[ci].props_valid) {
        memcpy(m, skia_nodes[ci].props_m, sizeof(m));
        alpha = skia_nodes[ci].props_alpha;
        memcpy(cl, skia_nodes[ci].props_cl, sizeof(cl));
        has_cl = skia_nodes[ci].props_has_cl;
    } else {
        memcpy(m, e->m, sizeof(m)); alpha = e->alpha;
        memcpy(cl, e->cl, sizeof(cl)); has_cl = e->has_cl;
    }
    skb_picture *child = alpha > 0
        ? skia_compose_node(e->child_id, depth, stack) : NULL;
    /* W42: identity canvas transform + no clip + no layer group
     * needs no save/concat/restore around the child draw
     * (drawPicture applies the child matrix/clip itself);
     * W41 recorded 3 extra ops per such edge (~8.7 edges/frame,
     * opSave=43/frame opMtx=49/frame in the device log). */
    bool canvas_identity = e->canvas_m[0] == 1 && e->canvas_m[1] == 0 &&
        e->canvas_m[2] == 0 && e->canvas_m[3] == 0 &&
        e->canvas_m[4] == 1 && e->canvas_m[5] == 0;
    bool wrap = !canvas_identity || e->has_clip ||
        e->layer_alpha < 255 || e->layer_blend != 3;
    if (wrap) {
        skb_rec_save(rec);
        if (!canvas_identity) skb_rec_concat(rec, e->canvas_m);
        if (e->has_clip)
            skb_rec_clip_rect(rec, e->clip[0], e->clip[1],
                              e->clip[2], e->clip[3], 1);
    }
    /* W37: replay the captured transparency-layer state around
     * the dynamic child (see cv_layer_state). */
    bool layer_wrap = e->layer_alpha < 255 || e->layer_blend != 3;
    if (layer_wrap) {
        /* W40: bound the alpha-group layer to the transformed
         * child bounds+96 (was NULL = full-clip offscreen per
         * edge). Only for SRC_OVER blend: transparent source
         * outside the bounds is identity there; destination
         * blends keep the unbounded layer (transparent source
         * can still alter dst, e.g. DST_IN). */
        float bd[4]; const float *bdp = NULL;
        if (e->layer_blend == 3 && skia_nodes[ci].w > 0 &&
            skia_nodes[ci].h > 0) {
            float cw = (float)skia_nodes[ci].w;
            float ch = (float)skia_nodes[ci].h;
            float xs[4] = {0, cw, 0, cw}, ys[4] = {0, 0, ch, ch};
            bd[0] = bd[1] = 1e30f; bd[2] = bd[3] = -1e30f;
            for (int k = 0; k < 4; k++) {
                float x = m[0] * xs[k] + m[1] * ys[k] + m[2];
                float y = m[3] * xs[k] + m[4] * ys[k] + m[5];
                if (x < bd[0]) bd[0] = x;
                if (y < bd[1]) bd[1] = y;
                if (x > bd[2]) bd[2] = x;
                if (y > bd[3]) bd[3] = y;
            }
            bd[0] -= 96; bd[1] -= 96; bd[2] += 96; bd[3] += 96;
            bdp = bd;
        }
        skb_rec_save_layer(rec, bdp, e->layer_alpha, e->layer_blend);
    }
    if (child) {
        SK.cum_compose_pic++;
        skb_rec_draw_picture(rec, child, m, alpha,
                             has_cl ? cl : NULL);
        skb_picture_unref(child);
    } else if (alpha > 0 && skia_nodes[ci].bm) {
        SK.cum_compose_bmp++;
        /* Incomplete child: bitmap snapshot (materializes first
         * if the child bitmap itself is direct-stale). */
        gbitmap *bm = skia_nodes[ci].bm;
        bm_materialize(bm);
        /* exposed: lock/unlock already bump the version;
         * bumping per draw made the SkImage cache miss
         * every frame (EhViewer large pages copied ~1.2GB
         * with zero large hits). */
        skb_bitmap_ref ref = { bm->sk_id, bm->sk_version, bm->w,
                               bm->h, bm->px, (int)bm->stride };
        int32_t q[20]; memset(q, 0, sizeof(q));
        q[P_COLOR] = (int32_t)(((uint32_t)alpha << 24) | 0x00ffffffu);
        q[P_XFER] = 3; q[P_CFMODE] = -1;
        float dst[4] = { 0, 0, (float)bm->w, (float)bm->h };
        skb_rec_save(rec);
        skb_rec_concat(rec, m);
        if (has_cl) skb_rec_clip_rect(rec, cl[0], cl[1], cl[2], cl[3], 1);
        skb_rec_draw_bitmap(rec, &ref, NULL, dst, q);
        skb_rec_restore(rec);
    } else {
        SK.cum_compose_none++;
    }
    if (layer_wrap) skb_rec_restore(rec);
    if (wrap) skb_rec_restore(rec);
}
/* Compose a node's current display list into one picture: own ops
 * first, then child references resolved NOW (current child gen /
 * props), recursively. Recording drawPicture ops only -- no CPU
 * raster; Ganesh replays it on the GL thread. */
/* W38 subtree stamp for the composed-picture cache: mixes the
 * node's own version/gen/props/bitmap version with every
 * descendant's stamp, so any content or props change anywhere
 * below changes the stamp. Traversal is plain C array scans;
 * a hit skips recorder creation + drawPicture recording for
 * the whole subtree (W37: composedNodes 4363/180 presents =
 * 24 recorders per present, composePic 48 per present). */
static uint64_t skia_stamp_mix(uint64_t h, uint64_t v)
{
    h ^= v + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
    return h * 1099511628211ull;
}
/* W40 stamp memo: stamp traversal re-walked the whole subtree
 * for every compose_node cache check (quadratic in subtree
 * size). Memoized per compose epoch; a mutation mid-compose
 * can only make the stored stamp miss next present (fresh
 * epoch recomputes), never hit stale -- same hazard class as
 * the existing cached_pic stamp comment. */
static uint64_t skia_stamp_epoch;
static bool skia_stamp_cycle_seen;
static uint64_t skia_node_stamp(int i, int depth, int64_t *stack)
{
    if (skia_stamp_epoch != 0 && !skia_stamp_cycle_seen &&
        skia_nodes[i].stamp_epoch == skia_stamp_epoch)
        return skia_nodes[i].stamp_memo;
    uint64_t h = 1469598103934665603ull;
    h = skia_stamp_mix(h, (uint64_t)skia_nodes[i].id);
    h = skia_stamp_mix(h, skia_nodes[i].version);
    h = skia_stamp_mix(h, (uint64_t)(uint32_t)skia_nodes[i].gen);
    /* Own props are applied by the PARENT edge, not inside this
     * node's picture, so they are excluded here (a scrolling
     * node's own cache still hits); each child's props_seq is
     * mixed in below because this node's recorder embeds them. */
    h = skia_stamp_mix(h, skia_nodes[i].bm
                           ? skia_nodes[i].bm->sk_id : 0);
    h = skia_stamp_mix(h, skia_nodes[i].bm
                           ? skia_nodes[i].bm->sk_version : 0);
    h = skia_stamp_mix(h, skia_nodes[i].pic ? 1 : 0);
    if (depth > 32) return h ^ 0xde17ull;
    for (int k = 0; k < depth; k++)
        if (stack[k] == skia_nodes[i].id) {
            skia_stamp_cycle_seen = true; /* memo unsafe, W40 */
            return h ^ 0xc7c1eull;
        }
    stack[depth] = skia_nodes[i].id;
    for (int k = 0; k < skia_nodes[i].n_edges; k++) {
        int ci = skia_node_find(skia_nodes[i].edges[k].child_id);
        if (ci >= 0) {
            h = skia_stamp_mix(h, skia_nodes[ci].props_seq);
            h = skia_stamp_mix(h,
                skia_node_stamp(ci, depth + 1, stack));
        } else {
            h = skia_stamp_mix(h, 0xdeadbeefull);
        }
    }
    if (!skia_stamp_cycle_seen) {
        skia_nodes[i].stamp_memo = h;
        skia_nodes[i].stamp_epoch = skia_stamp_epoch;
    }
    return h;
}
static skb_picture *skia_compose_node(int64_t id, int depth,
                                      int64_t *stack)
{
    if (depth > 32) return NULL;
    for (int k = 0; k < depth; k++)
        if (stack[k] == id) return NULL; /* cycle */
    int i = skia_node_find(id);
    if (i < 0) return NULL;
    skia_node_touch(i); /* W38 LRU */
    if (!skia_nodes[i].pic && skia_nodes[i].n_edges == 0)
        return NULL;
    if (skia_nodes[i].n_edges == 0)
        return skb_picture_ref(skia_nodes[i].pic);
    int w = skia_nodes[i].w, h = skia_nodes[i].h;
    if (w <= 0 || h <= 0) return NULL;
    uint64_t stamp = skia_node_stamp(i, depth, stack);
    if (skia_nodes[i].cached_pic &&
        skia_nodes[i].cached_stamp == stamp) {
        SK.cum_compose_cache_hit++;
        return skb_picture_ref(skia_nodes[i].cached_pic);
    }
    SK.cum_compose_cache_miss++;
    skb_recorder *rec = skb_rec_begin(w, h);
    if (!rec) return NULL;
    SK.cum_composed_nodes++;
    if (skia_nodes[i].pic) {
        float full[4] = { 0, 0, (float)w, (float)h };
        skb_rec_draw_picture(rec, skia_nodes[i].pic, NULL, 255, full);
    }
    /* Copy edges: composing a child may materialize bitmaps and
     * (via flush) mutate the registry. W38: stack buffer for
     * the common small edge count, no malloc per composed node. */
    int n = skia_nodes[i].n_edges;
    skia_edge stack_edges[16];
    skia_edge *edges = n <= 16 ? stack_edges
        : malloc(sizeof(skia_edge) * (size_t)n);
    if (edges) memcpy(edges, skia_nodes[i].edges,
                      sizeof(skia_edge) * (size_t)n);
    stack[depth] = id;
    for (int k = 0; edges && k < n; k++)
        skia_compose_edge(rec, &edges[k], depth + 1, stack);
    if (edges && edges != stack_edges) free(edges);
    skb_picture *pic = skb_rec_finish(rec);
    if (pic) {
        /* Cache only if this entry still is the same node (a
         * flush during compose may have mutated the registry;
         * a stale stamp simply misses next present). */
        int j = skia_node_find(id);
        if (j >= 0) {
            if (skia_nodes[j].cached_pic)
                skb_picture_unref(skia_nodes[j].cached_pic);
            skia_nodes[j].cached_pic = skb_picture_ref(pic);
            skia_nodes[j].cached_stamp = stamp;
        }
    }
    return pic;
}
static skb_picture *skia_compose_ctx(skia_ctx *c)
{
    skia_stamp_epoch++; /* W40 fresh stamp memo per compose */
    skia_stamp_cycle_seen = false;
    skb_picture *own = NULL;
    if (c->active && c->rec) own = skb_rec_finish(c->rec);
    c->rec = NULL; c->active = false;
    if (c->n_edges == 0) return own;
    int w = c->bm ? c->bm->w : SK.surf_w;
    int h = c->bm ? c->bm->h : SK.surf_h;
    if (w <= 0 || h <= 0) return own;
    skb_recorder *rec = skb_rec_begin(w, h);
    if (!rec) return own;
    if (own) {
        float full[4] = { 0, 0, (float)w, (float)h };
        skb_rec_draw_picture(rec, own, NULL, 255, full);
        skb_picture_unref(own);
    }
    int64_t stack[40];
    int depth = 0;
    if (c->id) stack[depth++] = c->id;
    for (int k = 0; k < c->n_edges; k++)
        skia_compose_edge(rec, &c->edges[k], depth, stack);
    return skb_rec_finish(rec);
}
static bool skia_rasterize_to_bitmap(skb_picture *pic, gbitmap *bm)
{
    if (!bm || !bm->px) return false;
    bm->pending_erase = false;
    bm->direct_stale = false;
    /* W40: opaque-erase picture covers all pixels; skip the
     * full-bitmap memset (15MB at screen size) before raster.
     * materializeDirect avg was 16.6ms in W39 (120 on). */
    if (!(pic && &skb_picture_covers_full_opaque &&
          skb_picture_covers_full_opaque(pic)))
        memset(bm->px, 0, bm->stride * (size_t)bm->h);
    bool ok = pic && &skb_picture_rasterize_cpu &&
        skb_picture_rasterize_cpu(pic, bm->px, bm->w, bm->h,
                                  (int)bm->stride) == SKB_OK;
    bm_touch(bm);
    return ok;
}
/* Unsupported op mid-recording: materialize everything recorded
 * so far into the bitmap, then CG draws the rest. Rare path;
 * correctness over speed, counted. */
static void skia_ctx_flush(skia_ctx *c)
{
    if (!c || c->flushed || (!c->active && c->n_edges == 0)) return;
    /* Mark before compose: composing may materialize child
     * bitmaps and re-enter note/flush for this ctx; the outer
     * flush owns the prefix, reentry must be a no-op. */
    c->flushed = true;
    int64_t flush_t0 = gpu_count_now_ns();
    skb_picture *pic = skia_compose_ctx(c);
    if (c->bm) skia_rasterize_to_bitmap(pic, c->bm);
    SK.cum_flush_ns += gpu_count_now_ns() - flush_t0; /* W38 */
    if (pic) skb_picture_unref(pic);
    free(c->edges); c->edges = NULL; c->n_edges = c->cap_edges = 0;
    c->active = false; c->rec = NULL;
    SK.cum_flush++;
    if (SK.cum_flush == 1 || SK.cum_flush % 60 == 0) {
        static const char *reason_names[] = {
            "bitmap", "text", "shader", "shadow", "colorfilter",
            "hairline", "blend13", "inverse-fill", "direction",
            "gpu-layer", "multi-canvas", "direct-write",
            "draw-color-complex", "negative-rect", "depth",
            "other" };
        int r = c->last_reason;
        tl_log_line("gpu-skia-0a894934: flush session=%llu node=%lld "
                    "flush=%llu reason=%s (unsupported op, display "
                    "list materialized to bitmap, CG for the rest)",
                    (unsigned long long)SK.session_id,
                    (long long)c->id,
                    (unsigned long long)SK.cum_flush,
                    (r >= 0 && r < 16) ? reason_names[r] : "none");
    }
    if (SK.cur == c) { SK.cur = NULL; SK.rec = NULL; }
}
/* B1 gate: flush only a ctx that actually recorded direct-only
 * ops. A ctx with direct_ops==0 has nothing pixel-bearing in the
 * display list that CG did not also draw (state ops only, or the
 * no-erase start whose frame-start content is unknown), so
 * rasterizing it would erase bitmap content instead of saving it. */
static void skia_ctx_flush_if_direct(skia_ctx *c)
{
    if (c && c->direct_ops > 0) skia_ctx_flush(c);
}
static void skia_materialize_direct(gbitmap *b)
{
    if (!b || !b->direct_stale) return;
    /* direct_stale means a COMPLETE display list owns the pixels
     * (erase included), so materializing is unconditional here --
     * even an erase-only ctx (direct_ops==0) must rasterize. */
    int i = skia_sess_find_bm(b);
    if (i >= 0 && skia_sess[i].ctx.active) {
        skia_ctx_flush(&skia_sess[i].ctx);
        return;
    }
    if (SK.root.active && SK.root.bm == b) {
        skia_ctx_flush(&SK.root);
        return;
    }
    int64_t mat_t0 = gpu_count_now_ns();
    int64_t stack[40];
    skia_stamp_epoch++; /* W40: memo must not outlive a compose */
    skia_stamp_cycle_seen = false;
    skb_picture *pic = b->direct_node_id
        ? skia_compose_node(b->direct_node_id, 0, stack) : NULL;
    if (!pic) {
        /* W38: node evicted/discarded -- rasterizing NULL would
         * memset the bitmap to transparent (grey/blank). Keep
         * the stale pixels; the next recording redraws. */
        b->direct_stale = false;
        SK.cum_materialize_ns += gpu_count_now_ns() - mat_t0;
        return;
    }
    skia_rasterize_to_bitmap(pic, b);
    skb_picture_unref(pic);
    SK.cum_materialize_direct++;
    SK.cum_materialize_ns += gpu_count_now_ns() - mat_t0;
}
static void skia_shadow_erase(gbitmap *b, uint32_t color)
{
    if (!skia_shadow_on() || !b) return;
    if ((uintptr_t)b == atomic_load(&GP.screen_bm_atomic)) {
        /* B2: frame counters are NOT cleared at erase (see W32). */
        SK.root.id = 0;
        skia_ctx_begin(&SK.root, b, true, color, true);
        return;
    }
    int i = skia_sess_find_bm(b);
    if (i >= 0) /* 节点录制中 erase：picture 同步重启 */
        skia_ctx_begin(&skia_sess[i].ctx, b, true, color, false);
    else {
        /* Erase outside recording: display list no longer matches. */
        for (int k = 0; k < skia_n_nodes; k++)
            if (skia_nodes[k].bm == b) skia_node_invalidate(k);
        b->direct_stale = false;
    }
}
static void skia_shadow_direct_write(gbitmap *b)
{
    if (!b || !atomic_load(&skia_shadow_enabled) || !&skb_rec_begin) return;
    if (SK.root.active && b == SK.root.bm) {
        SK.cur = &SK.root; SK.rec = SK.root.rec;
        skia_note(SKB_UNSUP_DIRECT_WRITE);
        skia_ctx_flush_if_direct(&SK.root);
        return;
    }
    int i = skia_sess_find_bm(b);
    if (i >= 0 && skia_sess[i].ctx.active) {
        SK.cur = &skia_sess[i].ctx; SK.rec = SK.cur->rec;
        skia_note(SKB_UNSUP_DIRECT_WRITE);
        skia_ctx_flush_if_direct(&skia_sess[i].ctx);
        return;
    }
    for (int k = 0; k < skia_n_nodes; k++)
        if (skia_nodes[k].bm == b) skia_node_invalidate(k);
    b->direct_stale = false;
}
static void skia_bitmap_freed(gbitmap *b)
{
    if (!b) return;
    for (int k = 0; k < skia_n_nodes; k++)
        if (skia_nodes[k].bm == b) skia_nodes[k].bm = NULL;
    int i = skia_sess_find_bm(b);
    if (i >= 0) skia_sess_remove(i);
    if (SK.root.bm == b && (SK.root.active || SK.root.flushed)) {
        if (SK.root.rec) skb_rec_abandon(SK.root.rec);
        skia_ctx_reset(&SK.root);
    }
}
/* 本画布绘制录进哪个 ctx。根画布/节点录制画布返回 ctx，
 * 离屏非节点画布恒 NULL 不计数。 */
static skia_ctx *skia_select(gcanvas *v)
{
    SK.cur = NULL; SK.rec = NULL;
    if (!v || !v->bm || !skia_shadow_on()) return NULL;
    skia_ctx *c = NULL;
    if ((uintptr_t)v->bm == atomic_load(&GP.screen_bm_atomic)) {
        c = &SK.root;
        if (c->flushed) return NULL; /* CG for the rest of frame */
        if (!c->active) { c->id = 0; skia_ctx_begin(c, v->bm, false, 0, false); }
        if (!c->active) return NULL;
    } else {
        int i = skia_sess_find_bm(v->bm);
        if (i < 0) return NULL;
        c = &skia_sess[i].ctx;
        if (!c->active) return NULL;
    }
    if (c->rec && &skb_rec_failed && skb_rec_failed(c->rec)) {
        /* Recorder tainted: doom the ctx (unsupported blocks
         * publish) and materialize any direct prefix, CG from
         * here. direct_ops==0: no flush, CG content stands. */
        SK.cur = c; SK.rec = c->rec;
        skia_note(SKB_UNSUP_OTHER);
        skia_ctx_flush_if_direct(c);
        SK.cur = NULL; SK.rec = NULL;
        return NULL;
    }
    if (!c->owner) { c->owner = v; c->owner_freed = false; }
    else if (c->owner != v) {
        if (c->owner_freed) { /* 顺序换画布：新画布恒等状态 */
            skb_rec_restore_to(c->rec, 1);
            c->owner = v; c->owner_freed = false;
        } else {
            if (!c->multi_noted) {
                c->multi_noted = true;
                SK.cur = c; SK.rec = c->rec;
                skia_note(SKB_UNSUP_MULTI_CANVAS);
                skia_ctx_flush_if_direct(c);
            }
            return NULL;
        }
    }
    SK.cur = c; SK.rec = c->rec;
    return c;
}
static bool skia_shadow_canvas(gcanvas *v) { return skia_select(v) != NULL; }
/* W36 direct-GPU op gate: ctx recording cleanly -> record into
 * Skia only, skip the CG raster. Unsupported during the op ->
 * flush display list to bitmap, caller CG-draws the op. */
static skia_ctx *skia_direct_ctx(gcanvas *v)
{
    skia_ctx *c = skia_select(v);
    if (!c || !c->active || c->flushed) return NULL;
    if (c->unsupported != 0) {
        /* B1 belt: note-time flush already ran; if unsupported was
         * set any other way, materialize the direct prefix before
         * the caller CG-draws over the bitmap. No-erase ctx
         * (direct_ops==0) never flushes. */
        skia_ctx_flush_if_direct(c);
        return NULL;
    }
    return c;
}
static bool skia_direct_done(skia_ctx *c, int unsupported_before)
{
    if (!c) return false;
    if (c->unsupported != unsupported_before ||
        (c->rec && &skb_rec_failed && skb_rec_failed(c->rec))) {
        /* Gate failed mid-op (note already flushed any direct
         * prefix) or recorder tainted: flush-if-direct, caller
         * CG-draws this op onto the materialized prefix. */
        skia_ctx_flush_if_direct(c);
        return false;
    }
    c->direct_ops++;
    SK.cum_direct_ops++;
    return true;
}
static void skia_shadow_canvas_free(gcanvas *v)
{
    if (!v) return;
    if (SK.root.active && v == SK.root.owner) SK.root.owner_freed = true;
    for (int i = 0; i < skia_n_sess; i++)
        if (skia_sess[i].ctx.active && v == skia_sess[i].ctx.owner)
            skia_sess[i].ctx.owner_freed = true;
}
/* ---- RenderNode picture 化（GpuCount natives 调用） ---- */
static void skia_node_begin(int64_t id, gbitmap *bm, int w, int h)
{
    (void)w; (void)h;
    if (!bm || !skia_shadow_on()) return;
    int i = skia_sess_find_bm(bm);
    if (i >= 0) skia_sess_remove(i);
    for (i = 0; i < skia_n_sess; i++)
        if (skia_sess[i].id == id) { skia_sess_remove(i); break; }
    if (skia_n_sess >= SKIA_MAX_SESS) skia_sess_remove(0);
    i = skia_n_sess++;
    skia_sess[i].id = id; skia_sess[i].bm = bm;
    memset(&skia_sess[i].ctx, 0, sizeof(skia_ctx));
    skia_sess[i].ctx.id = id;
    bm->direct_stale = false;
    /* beginRecording 已 eraseColor(0)：透明底同口径 */
    skia_ctx_begin(&skia_sess[i].ctx, bm, true, 0, false);
}
static void skia_node_end(int64_t id, int gen, gbitmap *bm)
{
    if (!atomic_load(&skia_shadow_enabled) || !&skb_rec_begin) return;
    SK.cum_node_ends++;
    {
        bool referenced = false;
        for (int k = 0; k < skia_n_nodes && !referenced; k++)
            for (int e = 0; e < skia_nodes[k].n_edges; e++)
                if (skia_nodes[k].edges[e].child_id == id)
                    referenced = true;
        for (int e = 0; e < SK.root.n_edges && !referenced; e++)
            if (SK.root.edges[e].child_id == id) referenced = true;
        if (!referenced) SK.cum_node_orphan_ends++;
    }
    int i = bm ? skia_sess_find_bm(bm) : -1;
    if (i < 0) { /* 录制期 Skia 未开/已锁存：记 incomplete */
        if (skia_shadow_on()) {
            skia_node_store(id, gen, bm, NULL, NULL, 0);
            if (bm) bm->direct_stale = false;
        }
        return;
    }
    skia_ctx *c = &skia_sess[i].ctx;
    skb_picture *pic = NULL;
    skia_edge *edges = NULL; int n_edges = 0;
    bool complete = c->active && !c->flushed && c->unsupported == 0 &&
        !(&skb_rec_failed && skb_rec_failed(c->rec));
    /* B1: incomplete recording (unsupported/tainted) that still
     * holds direct-only ops: materialize the prefix into the node
     * bitmap before abandoning the picture, or the parent bitmap
     * path shows only the CG suffix. Already-flushed ctx: no-op. */
    if (!complete) skia_ctx_flush_if_direct(c);
    if (complete) {
        pic = skb_rec_finish(c->rec);
        if (pic) {
            edges = c->edges; n_edges = c->n_edges;
            c->edges = NULL; c->n_edges = c->cap_edges = 0;
        } else complete = false;
    } else if (c->active && c->rec) {
        skb_rec_abandon(c->rec);
    }
    c->active = false; c->rec = NULL; /* 所有权已移交/作废 */
    skia_sess_remove(i);
    skia_node_store(id, gen, bm, pic, edges, n_edges);
    if (bm) {
        /* Direct: content lives in the display list; bitmap
         * pixels are stale until a read materializes them. */
        bm->direct_stale = complete;
        bm->direct_node_id = id;
        if (complete) bm->pending_erase = false;
    }
}
/* W37: huskSetDisplayListBitmap registers the node's current
 * bitmap as its display-list content. W36 called discardNode,
 * which wiped pic AND bitmap from the registry: a parent edge
 * then resolved to nothing (or, pre-edge, a frozen bitmap
 * snapshot), so view-layer updates never reached the screen.
 * Now compose resolves the CURRENT bitmap each present;
 * bm_touch invalidates the SkImage cache for in-place updates. */
static void skia_node_bitmap(int64_t id, int gen, gbitmap *bm)
{
    if (!atomic_load(&skia_shadow_enabled) || !&skb_rec_begin) return;
    if (!bm) { /* no content: same as discard */
        int ni = skia_node_find(id);
        if (ni >= 0) {
            skia_node_invalidate(ni);
            skia_nodes[ni].gen = -1;
            skia_nodes[ni].bm = NULL;
        }
        return;
    }
    SK.cum_node_ends++;
    int i = skia_node_entry(id);
    skia_node_invalidate(i);
    skia_nodes[i].gen = gen;
    skia_nodes[i].w = bm->w; skia_nodes[i].h = bm->h;
    skia_nodes[i].pic = NULL; skia_nodes[i].bm = bm;
    bm->direct_stale = false;
    bm_touch(bm);
}
static void skia_node_discard(int64_t id)
{
    if (!atomic_load(&skia_shadow_enabled) || !&skb_rec_begin) return;
    /* Keep the entry (props survive; a re-recorded child with the
     * same id must reappear in parents that reference it), drop
     * content. Compose skips it until it re-records. */
    int ni = skia_node_find(id);
    if (ni >= 0) {
        skia_node_invalidate(ni);
        skia_nodes[ni].gen = -1;
        if (skia_nodes[ni].bm) skia_nodes[ni].bm->direct_stale = false;
        skia_nodes[ni].bm = NULL;
    }
    for (int i = 0; i < skia_n_sess; i++)
        if (skia_sess[i].id == id) { skia_sess_remove(i); break; }
}
/* W32: cheap sampled content check for large node bitmaps.
 * Returns true if sampled pixels (grid, main area) are near-uniform
 * (<=2 distinct quantized colors / almost all transparent): the
 * W31 blank-main signature. Rate: grid <= ~64x64 samples. */
static bool skia_bitmap_sample_uniform(gbitmap *bm)
{
    if (!bm || !bm->px || bm->w < 8 || bm->h < 8) return false;
    bm_materialize(bm);
    if (bm->pending_erase) return true;
    int sx = bm->w / 48; if (sx < 1) sx = 1;
    int sy = bm->h / 64; if (sy < 1) sy = 1;
    uint32_t seen[4]; int nseen = 0, total = 0, transparent = 0;
    for (int y = sy / 2; y < bm->h; y += sy) {
        const uint8_t *row = bm->px + (size_t)y * bm->stride;
        for (int x = sx / 2; x < bm->w; x += sx) {
            const uint8_t *px = row + (size_t)x * 4;
            total++;
            if (px[3] < 8) { transparent++; continue; }
            uint32_t q = ((uint32_t)(px[0] >> 4) << 8) |
                         ((uint32_t)(px[1] >> 4) << 4) | (px[2] >> 4);
            bool found = false;
            for (int i = 0; i < nseen; i++) if (seen[i] == q) found = true;
            if (!found && nseen < 4) seen[nseen++] = q;
            if (nseen > 2) return false;
        }
    }
    return total > 0 && (transparent * 20 >= total * 19 || nseen <= 2);
}
/* huskDraw 的 Skia 记录。W37: EVERY child draw becomes a dynamic
 * display-list edge (layerPaint blend/filter excepted: flush +
 * Java CG blit, as before). W36 only edged complete, gen-matching
 * children under simple canvas state; incomplete/gen-mismatch/
 * effect/clipOutline/perspective children were baked as bitmap
 * snapshots, complex-state children as picture snapshots, and
 * not-yet-drawable children (no display list / alpha 0 / no
 * bitmap, reason bit 16) were never reported at all. Device log
 * W36: root gen frozen, one node re-recording per present during
 * scroll, childUpdated=0, hashChanges=1, content frozen -- the
 * updating child was captured non-dynamically (or not captured),
 * so compose never saw its updates. bm may be NULL (bit 16). */
static bool skia_draw_node(gcanvas *v, int64_t id, int gen, gbitmap *bm,
                           float left, float top, const float *matrix,
                           const float *clip, bool has_clip,
                           float alpha, int reason_bits)
{
    if (!v) return false;
    if (!skia_shadow_on()) return false; /* latched/off: not a skip */
    skia_ctx *c = skia_select(v);
    if (!c) {
        /* W32: distinguish expected no-session (view/offscreen bitmap,
         * CPU blit carries content) from a session that exists but
         * could not be selected (multi-canvas/failed/inactive):
         * the latter is a silent-skip suspect and arms the guard.
         * B2: no-session is also a suspect when the target bitmap
         * already has a registered node picture -- the ancestor will
         * be drawn from that picture, which lacks this node, so the
         * CPU blit does NOT carry it into the Skia frame. Only when
         * no picture is registered (ancestor drawn as bitmap) is
         * no-session benign. */
        if (v->bm && skia_sess_find_bm(v->bm) >= 0) {
            SK.frame_silent_skip++; SK.cum_silent_skip++;
        } else {
            SK.frame_no_sess++;
            if (v->bm)
                for (int k = 0; k < skia_n_nodes; k++)
                    if (skia_nodes[k].bm == v->bm && skia_nodes[k].pic) {
                        SK.frame_no_sess_suspect++;
                        SK.cum_no_sess_suspect++;
                        break;
                    }
        }
        return false;
    }
    /* B1: transform/clip/alpha are initialized BEFORE the reason
     * branch. The previous order jumped to the bitmap draw past
     * these initializations (and the non-finite check), so the
     * layer effect/outline/perspective path drew with
     * uninitialized m/cl/a255 (UB; W31 unsupLayer=291 makes it
     * device-reachable and a direct blank-main suspect). */
    float m[6] = { 1, 0, left, 0, 1, top };
    if (matrix) {
        m[0] = matrix[0]; m[1] = matrix[1]; m[2] = matrix[2] + left;
        m[3] = matrix[3]; m[4] = matrix[4]; m[5] = matrix[5] + top;
    }
    for (int k = 0; k < 6; k++)
        if (!isfinite(m[k]) || !isfinite(alpha)) {
            skia_note(SKB_UNSUP_GPU_LAYER); return false;
        }
    int nw = bm ? bm->w
                : (has_clip && clip ? (int)(clip[2] - clip[0]) : 0);
    int nh = bm ? bm->h
                : (has_clip && clip ? (int)(clip[3] - clip[1]) : 0);
    if (nw < 0) nw = 0;
    if (nh < 0) nh = 0;
    float cl[4] = { 0, 0, (float)nw, (float)nh };
    if (has_clip && clip) {
        if (clip[0] > cl[0]) cl[0] = clip[0];
        if (clip[1] > cl[1]) cl[1] = clip[1];
        if (clip[2] < cl[2]) cl[2] = clip[2];
        if (clip[3] < cl[3]) cl[3] = clip[3];
    }
    for (int k = 0; k < 4; k++)
        if (!isfinite(cl[k])) { skia_note(SKB_UNSUP_GPU_LAYER); return false; }
    int a255 = (int)lroundf(alpha * 255.0f);
    if (a255 < 0) a255 = 0;
    if (a255 > 255) a255 = 255;
    if (c == &SK.root) { /* W35 主根节点证据：按与屏幕主区
        * （12%-88% 高）重叠面积选最大者，底栏/FAB 等小节点
        * 后绘制也不覆盖主列表，避免证据/救援打错节点。 */
        float sw = SK.surf_w > 0 ? (float)SK.surf_w : (float)nw;
        float sh = SK.surf_h > 0 ? (float)SK.surf_h : (float)nh;
        float ox0 = fmaxf(m[2], 0), ox1 = fminf(m[2] + nw, sw);
        float oy0 = fmaxf(m[5], sh * 0.12f);
        float oy1 = fminf(m[5] + nh, sh * 0.88f);
        int64_t score = (ox1 > ox0 && oy1 > oy0)
            ? (int64_t)((ox1 - ox0) * (oy1 - oy0)) : 0;
        if (score > SK.frame_root_score) {
            SK.frame_root_score = score;
            SK.frame_root_id = id; SK.frame_root_gen = gen;
            SK.frame_root_bm = bm;
            SK.frame_root_w = nw; SK.frame_root_h = nh;
            SK.frame_root_alpha = a255;
            SK.frame_root_x = m[2]; SK.frame_root_y = m[5];
            SK.frame_root_pic = 0;
        }
    }
    /* W36: current props always tracked (setters update them
     * between parent recordings; compose resolves latest). */
    int ni = skia_node_entry(id);
    if (!skia_nodes[ni].props_valid ||
        memcmp(skia_nodes[ni].props_m, m, sizeof(m)) ||
        skia_nodes[ni].props_alpha != a255 ||
        memcmp(skia_nodes[ni].props_cl, cl, sizeof(cl)))
        skia_nodes[ni].props_seq++;
    memcpy(skia_nodes[ni].props_m, m, sizeof(m));
    skia_nodes[ni].props_alpha = a255;
    memcpy(skia_nodes[ni].props_cl, cl, sizeof(cl));
    skia_nodes[ni].props_has_cl = true;
    skia_nodes[ni].props_valid = true;
    if (!skia_nodes[ni].pic && skia_nodes[ni].n_edges == 0 && bm) {
        /* Bitmap-only / incomplete child: keep bitmap current so
         * compose's bitmap fallback resolves the latest pixels. */
        if (skia_nodes[ni].bm != bm) skia_nodes[ni].version++;
        skia_nodes[ni].bm = bm;
        skia_nodes[ni].w = bm->w; skia_nodes[ni].h = bm->h;
        if (skia_nodes[ni].gen < 0) skia_nodes[ni].gen = gen;
    }
    /* B1: parent ctx already unsupported/flushed -- recording the
     * child here and returning true would skip the Java CG blit
     * into a picture that will be abandoned, losing the child.
     * Flush any direct prefix and let Java CG-blit instead.
     * (Non-finite matrix/alpha/clip above note+flush the same way
     * and return false.) Props were still tracked above. */
    if (c->unsupported != 0 || c->flushed) {
        skia_ctx_flush_if_direct(c);
        return false;
    }
    bool not_drawable = (reason_bits & 16) != 0;
    if (reason_bits & 0x0f) {
        if (&skb_note_layer_reason) skb_note_layer_reason(reason_bits);
        SK.frame_reason_bits |= reason_bits;
        /* layerPaint can carry blend/filter a picture/bitmap
         * resolve cannot reproduce: flush parent to bitmap, Java
         * CG-blits the child (unchanged). Not-drawable reports
         * (bit 16) draw nothing now, so they edge instead: the
         * child appears via props/content when it becomes
         * drawable, without the parent re-recording.
         * effect/clipOutline/perspective: CPU fallback ignores
         * them too, so a dynamic edge is parity, not a snapshot. */
        if ((reason_bits & 1) && !not_drawable) {
            skia_note(SKB_UNSUP_GPU_LAYER);
            skia_ctx_flush_if_direct(c);
            return false;
        }
        if (&skb_note_supported) skb_note_supported(2);
    }
    bool child_complete = skia_nodes[ni].pic ||
                          skia_nodes[ni].n_edges > 0;
    bool dyn_recovered = not_drawable || !child_complete ||
        skia_nodes[ni].gen != gen || (reason_bits & 0x0e) ||
        v->clip_complex || cv_in_layer_group(v);
    {
        /* Dynamic child reference: resolved at present time
         * against the child's CURRENT display list/props, so
         * child updates, translations, discard/re-record and
         * becoming drawable reach the screen without the parent
         * re-recording. Canvas state (rel transform + clip
         * bounds + layer alpha/blend) captured here. */
        if (c->n_edges >= c->cap_edges) {
            int cap = c->cap_edges ? c->cap_edges * 2 : 8;
            skia_edge *ne = realloc(c->edges,
                                    sizeof(skia_edge) * (size_t)cap);
            if (!ne) {
                if (bm && !not_drawable) goto bitmap_path;
                return false;
            }
            c->edges = ne; c->cap_edges = cap;
        }
        skia_edge *e = &c->edges[c->n_edges++];
        memset(e, 0, sizeof(*e));
        e->child_id = id;
        e->child_gen = gen;
        e->props_seq = skia_nodes[ni].props_seq;
        CGAffineTransform rel = CGAffineTransformConcat(
            CGContextGetCTM(v->c), CGAffineTransformInvert(v->base));
        e->canvas_m[0] = (float)rel.a; e->canvas_m[1] = (float)rel.c;
        e->canvas_m[2] = (float)rel.tx; e->canvas_m[3] = (float)rel.b;
        e->canvas_m[4] = (float)rel.d; e->canvas_m[5] = (float)rel.ty;
        CGRect cb = CGContextGetClipBoundingBox(v->c);
        if (!CGRectIsInfinite(cb) && !CGRectIsNull(cb) &&
            !CGRectIsEmpty(cb)) {
            e->has_clip = true;
            e->clip[0] = (float)cb.origin.x;
            e->clip[1] = (float)cb.origin.y;
            e->clip[2] = (float)(cb.origin.x + cb.size.width);
            e->clip[3] = (float)(cb.origin.y + cb.size.height);
        }
        memcpy(e->m, m, sizeof(m));
        e->alpha = a255;
        memcpy(e->cl, cl, sizeof(cl));
        e->has_cl = true;
        cv_layer_state(v, &e->layer_alpha, &e->layer_blend);
        e->clip_complex = v->clip_complex;
        SK.cum_child_refs++;
        if (dyn_recovered) SK.cum_edge_dyn++;
        c->direct_ops++;
        SK.cum_direct_ops++;
        if (&skb_note_node_draw) skb_note_node_draw(true);
        if (c == &SK.root) {
            SK.frame_node_pic++;
            if (SK.frame_root_id == id) SK.frame_root_pic = 1;
        }
        return true;
    }
bitmap_path:
    if (c == &SK.root) {
        SK.frame_node_bmp++;
        int64_t area = (int64_t)bm->w * bm->h;
        int64_t screen = (int64_t)SK.root.bm->w * SK.root.bm->h;
        if (screen > 0 && area * 4 >= screen) {
            SK.frame_large_bmp++; SK.cum_large_bmp++;
            if (skia_bitmap_sample_uniform(bm)) {
                SK.frame_large_uniform++; SK.cum_large_uniform++;
            }
        }
    }
    /* Bitmap into picture (materializes direct-stale first). */
    bm_materialize(bm); /* exposed: see compose path */
    skb_bitmap_ref ref = { bm->sk_id, bm->sk_version, bm->w, bm->h,
                           bm->px, (int)bm->stride };
    int32_t q[20];
    memset(q, 0, sizeof(q));
    q[P_COLOR] = (int32_t)(((uint32_t)a255 << 24) | 0x00ffffffu);
    q[P_XFER] = 3; /* SRC_OVER */
    q[P_CFMODE] = -1;
    float dst[4] = { 0, 0, (float)bm->w, (float)bm->h };
    skb_rec_save(c->rec);
    skb_rec_concat(c->rec, m);
    skb_rec_clip_rect(c->rec, cl[0], cl[1], cl[2], cl[3], 1);
    skb_rec_draw_bitmap(c->rec, &ref, NULL, dst, q);
    skb_rec_restore(c->rec);
    c->direct_ops++;
    SK.cum_direct_ops++;
    if (&skb_note_node_draw) skb_note_node_draw(false);
    return true;
}
/* W27 2.2 shader 门 + 描述填充（W28 修缩放洞）：四种 shader
 * 映射 Skia 原生；
 * 变对项不录、记 unsupShader 整帧回退（标注见 REPORT-W27）：
 * radial tile 非 clamp（主线忽略 tile、半径外不画，Skia
 * repeat/mirror 更符 Android）、bitmap mirror（主线实为
 * repeat）、linear 退化/重复带超主线 400 带上限、bitmap
 * tile 格数超主线 20000 上限（主线整填不画）、bitmap 快照
 * 像素缺失。sweep 录制（主线楔形量化差异标注变对候选）。
 * W28 缩放洞修复：主线带数/格数在 shader local 坐标里算，
 * 旧门用屏幕尺寸估算、未计 local/canvas 缩放（scale<1 时
 * 主线截断/整填不画而 Skia 全画，变对）。新门把目标位图
 * 矩形经 (canvas 相对变换 ∘ local)^-1 映回 local 坐标取
 * AABB（实际 clip 为其子集，reach 单调不减；cells 每轴
 * floor+4 取精确最坏上界，W29 修分数偏移残洞；W30 补
 * repeat 大坐标守卫 AABB 原点/终点项，bitmap clamp 由桥接
 * kDecal 与主线单画对齐不走门回退），再按主线公式判，只多
 * 回退不漏拦。奇异/非有限变换回退。
 * 返回 -1 可录并填 spec。 */
static int skia_shader_spec(gcanvas *v, gshader *sh, skb_shader_spec *spec)
{
    if (!sh || !spec) return SKB_UNSUP_SHADER;
    memset(spec, 0, sizeof(*spec));
    spec->kind = sh->kind;
    spec->x0 = sh->x0; spec->y0 = sh->y0;
    spec->x1 = sh->x1; spec->y1 = sh->y1; spec->r = sh->r;
    spec->colors = sh->colors; spec->pos = sh->pos;
    spec->ncolors = sh->ncolors; spec->tile = sh->tile;
    if (sh->tile < 0 || sh->tile > 2) return SKB_UNSUP_SHADER;
    if (!isfinite(sh->x0) || !isfinite(sh->y0) ||
        !isfinite(sh->x1) || !isfinite(sh->y1) || !isfinite(sh->r))
        return SKB_UNSUP_SHADER;
    CGAffineTransform t = sh->local;
    if (!isfinite(t.a) || !isfinite(t.b) || !isfinite(t.c) ||
        !isfinite(t.d) || !isfinite(t.tx) || !isfinite(t.ty))
        return SKB_UNSUP_SHADER;
    spec->has_local = true;
    spec->local[0] = (float)t.a; spec->local[1] = (float)t.c;
    spec->local[2] = (float)t.tx; spec->local[3] = (float)t.b;
    spec->local[4] = (float)t.d; spec->local[5] = (float)t.ty;
    /* W28：设备矩形（目标位图）-> local 坐标 AABB。
     * M = R·L，R=canvas 相对变换，L=shader local，
     * 均为 [a c tx; b d ty] 形式。 */
    double tw = v && v->bm ? v->bm->w : 1320.0;
    double th = v && v->bm ? v->bm->h : 2868.0;
    CGAffineTransform rel = v ? CGAffineTransformConcat(
        CGContextGetCTM(v->c), CGAffineTransformInvert(v->base))
        : CGAffineTransformIdentity;
    double ma = rel.a * t.a + rel.c * t.b;
    double mc = rel.a * t.c + rel.c * t.d;
    double mtx = rel.a * t.tx + rel.c * t.ty + rel.tx;
    double mb = rel.b * t.a + rel.d * t.b;
    double md = rel.b * t.c + rel.d * t.d;
    double mty = rel.b * t.tx + rel.d * t.ty + rel.ty;
    double det = ma * md - mc * mb;
    if (!isfinite(det) || fabs(det) < 1e-12 ||
        !isfinite(ma) || !isfinite(mb) || !isfinite(mc) ||
        !isfinite(md) || !isfinite(mtx) || !isfinite(mty))
        return SKB_UNSUP_SHADER; /* 奇异变换：退化语义未对照 */
    double lx0 = 1e30, ly0 = 1e30, lx1 = -1e30, ly1 = -1e30;
    const double cx[4] = { 0, tw, 0, tw }, cy[4] = { 0, 0, th, th };
    for (int k = 0; k < 4; k++) {
        double dx = cx[k] - mtx, dy = cy[k] - mty;
        double px = (md * dx - mc * dy) / det;
        double py = (-mb * dx + ma * dy) / det;
        if (!isfinite(px) || !isfinite(py)) return SKB_UNSUP_SHADER;
        if (px < lx0) lx0 = px;
        if (px > lx1) lx1 = px;
        if (py < ly0) ly0 = py;
        if (py > ly1) ly1 = py;
    }
    switch (sh->kind) {
    case SH_LINEAR: {
        float dx = sh->x1 - sh->x0, dy = sh->y1 - sh->y0;
        float len = sqrtf(dx * dx + dy * dy);
        if (!(len > 1e-3f)) return SKB_UNSUP_SHADER; /* 退化 */
        /* repeat/mirror: Skia native tile = Android
         * semantics; CG fallback band cap differs only
         * when a later op forces the whole frame to CPU. */
        break;
    }
    case SH_RADIAL:
        if (!(sh->r > 0)) return SKB_UNSUP_SHADER;
        /* tile repeat/mirror: Skia native (Android). */
        break;
    case SH_SWEEP:
        break; /* 楔形量化差异 raster 量化，标注变对候选 */
    case SH_BITMAP: {
        /* mirror: Skia native tile (Android). */
        if (!sh->snap_px || sh->iw <= 0 || sh->ih <= 0)
            return SKB_UNSUP_SHADER; /* 快照像素缺失 */
        if (false) { /* CG cell caps no longer gate GPU */
            /* 主线 20000 格上限（local 坐标格数，保守取整）：
             * 超限主线整填不画、Skia 会画。W29 阻断2：主线每轴
             * 格数 ceil((x+W)/iw)-floor(x/iw)+2，分数偏移时可比
             * floor(W/iw)+2 多 2（独立校验反例：原点(9,9)尺寸
             * 1395、iw=10 时旧门 141^2 判可录、主线 143^2 整填
             * 不画）；每轴 floor+4 是精确最坏上界，只多回退。 */
            double cells = (floor((lx1 - lx0) / sh->iw) + 4) *
                           (floor((ly1 - ly0) / sh->ih) + 4);
            if (cells > 20000.0) return SKB_UNSUP_SHADER;
            /* W30 阻断2（§3.2）：主线 repeat 在格数判前有大坐标
             * 守卫 |tx0/ty0/tx1/ty1|>10000 整填不画（tx0=floor(
             * box.x/iw)-1、tx1=ceil(box右/iw)+1）。门以 AABB
             * 原点/终点补同守卫：AABB 为实际 clip box 超集，
             * 门 tx 区间恒含主线区间，只多回退不漏拦。 */
            double gtx0 = floor(lx0 / sh->iw) - 1;
            double gty0 = floor(ly0 / sh->ih) - 1;
            double gtx1 = ceil(lx1 / sh->iw) + 1;
            double gty1 = ceil(ly1 / sh->ih) + 1;
            if (!isfinite(gtx0) || !isfinite(gty0) ||
                !isfinite(gtx1) || !isfinite(gty1) ||
                fabs(gtx0) > 10000 || fabs(gty0) > 10000 ||
                fabs(gtx1) > 10000 || fabs(gty1) > 10000)
                return SKB_UNSUP_SHADER;
        }
        spec->bitmap.bitmap_id = sh->snap_id;
        spec->bitmap.content_version = 1; /* 快照不变 */
        spec->bitmap.w = sh->iw; spec->bitmap.h = sh->ih;
        spec->bitmap.premul_rgba = sh->snap_px;
        spec->bitmap.stride_bytes = sh->iw * 4;
        break;
    }
    default:
        return SKB_UNSUP_SHADER;
    }
    if (sh->kind != SH_BITMAP &&
        (!sh->colors || sh->ncolors < 1 || sh->ncolors > 256))
        return SKB_UNSUP_SHADER;
    return -1;
}

/* Paint 门：返回 -1 可录，否则 unsupported 原因（变对/未接项，
 * 不默默改画面；DST 不画与主线 paint_begin 同口径恒可录）。
 * mode: 0 形状 1 位图（style/线宽不作用） 2 文字（fakeBold
 * 描边法可录）。shader 非空时填 spec（调用方栈上持有）。 */
static int skia_paint_gate(gcanvas *v, const int32_t *p, int64_t shader,
                           skb_shader_spec *spec, int mode)
{
    if (p[P_XFER] == 2) return -1;
    /* W32: colorFilter (BlendMode/PorterDuff color+mode slots) and
     * blend13 are recorded: bridge paint_from_slots already maps
     * CF to SkColorFilters::Blend(color, blend_of(mode)) and 13 to
     * kModulate (PorterDuff MULTIPLY / BlendMode MODULATE merged
     * numbering, verified in vendor BlendMode.java/PorterDuff.java;
     * BlendMode.MULTIPLY also folds to 13 in this framework, so
     * separable-multiply intent cannot be distinguished -- same
     * ambiguity the CG path resolves as kCGBlendModeMultiply.
     * Device visual check required, see REPORT-W32). */
    if (p[P_CFMODE] < -1 || p[P_CFMODE] > 17) return SKB_UNSUP_COLORFILTER;
    /* Shadow: bridge maps to DropShadow image filter (GPU).
     * Hairline (stroke style, width 0): bridge strokeWidth
     * 0 is Skia hairline = Android semantics (1 device px;
     * CG fallback draws 1 user unit). Both previously
     * flushed the whole frame to CPU raster every frame. */
    if (pf(p, P_SHRAD) > 0 &&
        (!isfinite(pf(p, P_SHRAD)) ||
         !isfinite(pf(p, P_SHDX)) || !isfinite(pf(p, P_SHDY))))
        return SKB_UNSUP_SHADOW;
    if (p[P_XFER] < 0 || p[P_XFER] > 17) return SKB_UNSUP_OTHER;
    if (&skb_note_supported) {
        if (p[P_CFMODE] >= 0) skb_note_supported(1);
        if (p[P_XFER] == 13) skb_note_supported(0);
    }
    if (shader) {
        int g = skia_shader_spec(v, (gshader *)(uintptr_t)shader, spec);
        if (g >= 0) return g;
        /* W30：bitmap clamp 桥接 kDecal 域外透明。透明源对
         * SRC_OVER/DST_OVER/DST_OUT/SRC_ATOP/XOR/PLUS 及高级
         * 混合恒等（保底，与主线矩形外不画一致）；对 CLEAR(0)/
         * SRC(1)/SRC_IN(5)/DST_IN(6)/SRC_OUT(7)/DST_ATOP(10)
         * 透明源会改底而主线不画，记 unsup 整帧回退。 */
        if (spec && spec->kind == SH_BITMAP && spec->tile == 0 &&
            (p[P_XFER] == 0 || p[P_XFER] == 1 || p[P_XFER] == 5 ||
             p[P_XFER] == 6 || p[P_XFER] == 7 || p[P_XFER] == 10))
            return SKB_UNSUP_SHADER;
    }
    return -1;
}

/* W27 2.2 位图影子录制：源像素先 materialize（主线 bm_image
 * 同样真写懒 erase，不多付）；exposed 源强制 bump 防旧图；
 * src 出界记 unsupBmp（主线 CG 子图裁剪后拉伸口径未对照）。 */
static void skia_shadow_bitmap(gcanvas *v, gbitmap *b, const float *src,
                               const float *dst, const float *matrix,
                               const int32_t *q)
{
    int g = skia_paint_gate(v, q, 0, NULL, 1);
    if (g >= 0) { skia_note((skb_unsupported_reason)g); return; }
    float src_clamped[4], dst_clamped[4];
    if (src && dst) {
        /* Src partly outside the bitmap: clamp src and
         * shrink dst proportionally (same pixels the CG
         * crop-then-stretch path shows), record on GPU
         * instead of flushing the frame. Fully outside or
         * empty src draws nothing, as Android. */
        float sw = src[2] - src[0], sh = src[3] - src[1];
        if (!(sw > 0) || !(sh > 0)) return;
        float cl = fmaxf(src[0], 0), ct = fmaxf(src[1], 0);
        float cr = fminf(src[2], (float)b->w);
        float cb = fminf(src[3], (float)b->h);
        if (cr <= cl || cb <= ct) return;
        src_clamped[0] = cl; src_clamped[1] = ct;
        src_clamped[2] = cr; src_clamped[3] = cb;
        dst_clamped[0] = dst[0] + (dst[2] - dst[0])
            * (cl - src[0]) / sw;
        dst_clamped[2] = dst[0] + (dst[2] - dst[0])
            * (cr - src[0]) / sw;
        dst_clamped[1] = dst[1] + (dst[3] - dst[1])
            * (ct - src[1]) / sh;
        dst_clamped[3] = dst[1] + (dst[3] - dst[1])
            * (cb - src[1]) / sh;
        src = src_clamped;
        dst = dst_clamped;
    }
    bm_materialize(b);
    /* exposed (lockPixels): lock and unlock both bump the
     * version, so pixels are stable between them; the old
     * per-draw bump defeated the bitmap cache for every
     * native-decoded large page (copy every frame). */
    if (b->sk_exposed && (int64_t)b->w * b->h * 4 > (2ll << 20))
        SK.cum_large_exposed++;
    skb_bitmap_ref ref = { b->sk_id, b->sk_version, b->w, b->h,
                           b->px, (int)b->stride };
    if (matrix) {
        float m[6] = { matrix[0], matrix[1], matrix[2],
                       matrix[3], matrix[4], matrix[5] };
        skb_rec_draw_bitmap_matrix(SK.rec, &ref, m, q);
    } else {
        skb_rec_draw_bitmap(SK.rec, &ref, src, dst, q);
    }
}

/* W27 2.3 文字影子录制：CoreText 排版与测量不变（同
 * make_line），CTRun glyph id+位置交桥接组 SkTextBlob。
 * fallback 判定：run 无字体 / 彩色字形（emoji，SkTextBlob
 * 单色口径未对照）/ glyph 0（.notdef）/ 非恒等 run 矩阵
 * 任一成立即整行回退计数（unsupText + textFallback），
 * 不错字。CJK fallback run 有字体即可录（SkMakeTypeface
 * FromCTFont 同源）。 */
static void skia_shadow_text(gcanvas *v, jobj *s, int start, int end,
                             float x, float y, const int32_t *p,
                             gface *g, int64_t shader)
{
    skb_shader_spec spec;
    int gate = skia_paint_gate(v, p, shader, &spec, 2);
    if (gate >= 0) { skia_note((skb_unsupported_reason)gate); return; }
    CFStringRef str = cfstr(s, start, end);
    CTLineRef line = make_line(str, p, g);
    CFRelease(str);
    float w = line_width(line, p);
    if (p[P_ALIGN] == 1) x -= w / 2;
    else if (p[P_ALIGN] == 2) x -= w;
    CFArrayRef runs = CTLineGetGlyphRuns(line);
    CFIndex nruns = runs ? CFArrayGetCount(runs) : 0;
    skb_glyph_run *gruns = calloc((size_t)(nruns > 0 ? nruns : 1),
                                  sizeof(*gruns));
    uint16_t **gids = calloc((size_t)(nruns > 0 ? nruns : 1),
                             sizeof(*gids));
    float **poss = calloc((size_t)(nruns > 0 ? nruns : 1),
                          sizeof(*poss));
    bool fallback = !gruns || !gids || !poss;
    float sx = pf(p, P_SCALEX) > 0 ? pf(p, P_SCALEX) : 1;
    for (CFIndex i = 0; !fallback && i < nruns; i++) {
        CTRunRef run = CFArrayGetValueAtIndex(runs, i);
        CFIndex n = CTRunGetGlyphCount(run);
        CFDictionaryRef attrs = CTRunGetAttributes(run);
        CTFontRef font = attrs ? CFDictionaryGetValue(
                                     attrs, kCTFontAttributeName) : NULL;
        CGAffineTransform tm = CTRunGetTextMatrix(run);
        if (!font || n < 0 ||
            (CTFontGetSymbolicTraits(font) & kCTFontColorGlyphsTrait) ||
            tm.a != 1 || tm.b != 0 || tm.c != 0 || tm.d != 1 ||
            tm.tx != 0 || tm.ty != 0) {
            fallback = true;
            break;
        }
        gids[i] = malloc(sizeof(uint16_t) * (size_t)(n > 0 ? n : 1));
        poss[i] = malloc(sizeof(float) * 2 * (size_t)(n > 0 ? n : 1));
        if (!gids[i] || !poss[i]) { fallback = true; break; }
        const CGGlyph *gp = CTRunGetGlyphsPtr(run);
        const CGPoint *pp = CTRunGetPositionsPtr(run);
        CGGlyph *gtmp = NULL;
        CGPoint *ptmp = NULL;
        if (!gp) {
            gtmp = malloc(sizeof(CGGlyph) * (size_t)(n > 0 ? n : 1));
            if (gtmp) CTRunGetGlyphs(run, CFRangeMake(0, n), gtmp);
            gp = gtmp;
        }
        if (!pp) {
            ptmp = malloc(sizeof(CGPoint) * (size_t)(n > 0 ? n : 1));
            if (ptmp) CTRunGetPositions(run, CFRangeMake(0, n), ptmp);
            pp = ptmp;
        }
        if (!gp || !pp) {
            free(gtmp); free(ptmp);
            fallback = true;
            break;
        }
        for (CFIndex k = 0; k < n; k++) {
            if (gp[k] == 0) fallback = true; /* .notdef：缺字 */
            gids[i][k] = gp[k];
            poss[i][2 * k] = (float)pp[k].x;
            poss[i][2 * k + 1] = (float)pp[k].y;
        }
        free(gtmp); free(ptmp);
        gruns[i].glyph_ids = gids[i];
        gruns[i].positions_xy = poss[i];
        gruns[i].n_glyphs = (int)n;
        gruns[i].ct_font = font;
        gruns[i].font_size = (float)CTFontGetSize(font);
        gruns[i].scale_x = sx;
        gruns[i].skew_x = pf(p, P_SKEWX);
    }
    if (fallback) {
        skia_note(SKB_UNSUP_TEXT);
        if (&skb_note_text_fallback) skb_note_text_fallback();
    } else {
        skb_rec_draw_text(SK.rec, gruns, (int)nruns, x, y, w, p,
                          shader ? &spec : NULL);
    }
    for (CFIndex i = 0; i < nruns; i++) {
        if (gids) free(gids[i]);
        if (poss) free(poss[i]);
    }
    free(gruns); free(gids); free(poss);
    CFRelease(line);
}
/* Path 门：inverse fill 与 ccw 方向（oval/rrect 主线忽略方向、
 * Skia  honours）属变对；未知/截断 op 与主线同截断可录。 */
/* W40 path gate removed: ccw direction is forced CW in the
 * bridge (CG add_rrect8 ignores ccw; oval already ignored --
 * matching current CG visuals) and inverse fill maps to Skia
 * native inverse winding/even-odd. W39 unsupDir=41 forced
 * flush/materialize (avg 7.4ms) for paths Skia draws fine.
 * Unknown/truncated ops truncate identically in both. */
static int skia_path_gate(const float *f, int n, int fill_type)
{
    (void)f; (void)n; (void)fill_type;
    return -1;
}
static bool skia_rect_ok(float l, float t, float r, float b)
{
    /* Empty/inverted rect: Skia drawRect is a no-op, same
     * as Android/CG. Only non-finite stays unsupported. */
    if (!isfinite(l) || !isfinite(t) ||
        !isfinite(r) || !isfinite(b)) {
        skia_note(SKB_UNSUP_NEGATIVE_RECT);
        return false;
    }
    return true;
}

/* W36 freshness: root gen/pos only. Main-area content proof
 * comes from the async diag raster (hash/distinct), never from
 * sampling a direct-stale bitmap (that would materialize it). */
static void skia_freshness_update(gbitmap *screen, uint64_t seq)
{
    (void)screen; (void)seq;
    if (SK.frame_root_id != 0) {
        if (SK.last_root_id != SK.frame_root_id ||
            SK.last_root_gen != SK.frame_root_gen) {
            if (SK.last_root_id != 0) SK.root_gen_changes++;
            SK.last_root_id = SK.frame_root_id;
            SK.last_root_gen = SK.frame_root_gen;
        }
        if (fabsf(SK.frame_root_x - SK.last_root_x) > 0.5f ||
            fabsf(SK.frame_root_y - SK.last_root_y) > 0.5f) {
            SK.root_pos_changes++;
            SK.last_root_x = SK.frame_root_x;
            SK.last_root_y = SK.frame_root_y;
        }
    }
}
/* W36 async diag poll: content proof + last-resort escalation.
 * Diag raster runs on the guard thread off the present path;
 * 4 consecutive blank diags (~120 presents) with no hash change
 * escalates to CPU inline for the session. */
static void skia_diag_poll(uint64_t seq)
{
    if (!&skb_guard_last_stats) return;
    skb_guard_stats_t gs;
    if (!skb_guard_last_stats(&gs) || gs.seq <= SK.diag_last_seq)
        return;
    SK.diag_last_seq = gs.seq;
    SK.cum_raster_checked++;
    SK.main_distinct = gs.distinct_q;
    SK.main_opaque_ratio = gs.opaque_ratio;
    if (gs.hash != SK.diag_hash) {
        if (SK.diag_hash != 0) SK.diag_hash_changes++;
        SK.diag_hash = gs.hash;
        SK.main_hash = gs.hash;
        SK.main_last_change_seq = gs.seq;
        SK.main_hash_changes = SK.diag_hash_changes;
        SK.diag_hash_present = SK.presents;
        SK.node_ends_at_hash = SK.cum_node_ends;
        SK.child_upd_at_hash = SK.cum_child_updated;
        SK.frozen_act_on = false;
    }
    /* Track the activity window (see field comment):
     * activity = node recordings or props updates since
     * the last diag. A quiet gap over 90 presents ends
     * the window; the next interaction starts a fresh
     * one instead of inheriting static churn presents. */
    if (gs.distinct_q > 2) {
        bool activity_now =
            SK.cum_node_ends != SK.frozen_last_node_ends ||
            SK.cum_props_updates != SK.frozen_last_props;
        if (activity_now) {
            if (!SK.frozen_act_on) {
                SK.frozen_act_on = true;
                SK.frozen_act_present = SK.presents;
                SK.frozen_act_node_ends =
                    SK.frozen_last_node_ends;
                SK.frozen_act_props = SK.frozen_last_props;
                SK.frozen_act_child_upd =
                    SK.cum_child_updated;
            }
            SK.frozen_last_act_present = SK.presents;
        } else if (SK.frozen_act_on &&
                   SK.presents -
                       SK.frozen_last_act_present > 90) {
            SK.frozen_act_on = false;
        }
    }
    SK.frozen_last_node_ends = SK.cum_node_ends;
    SK.frozen_last_props = SK.cum_props_updates;
    if (gs.distinct_q > 2) {
        SK.diag_had_varied = true;
        SK.diag_blank_streak = 0;
        SK.blank_streak = 0;
        SK.diag_urgent = false;
    } else {
        if (SK.diag_blank_streak == 0) {
            SK.grey_first_node_ends = SK.cum_node_ends;
            SK.grey_first_child_upd = SK.cum_child_updated;
            SK.grey_first_compose_none = SK.cum_compose_none;
            if (SK.diag_had_varied && SK.presents >= 60 &&
                !SK.escalated)
                tl_log_line("gpu-skia-0a894934: grey-suspect session=%llu "
                            "present=%llu seq=%llu diagDistinct=%d "
                            "diagHash=%llx composeNone=%llu "
                            "nodeEnds=%llu childUpdated=%llu "
                            "(main area uniform after varied "
                            "content; urgent diag, recover on "
                            "confirm)",
                            (unsigned long long)SK.session_id,
                            (unsigned long long)SK.presents,
                            (unsigned long long)seq,
                            gs.distinct_q,
                            (unsigned long long)SK.diag_hash,
                            (unsigned long long)SK.cum_compose_none,
                            (unsigned long long)SK.cum_node_ends,
                            (unsigned long long)SK.cum_child_updated);
        }
        SK.diag_blank_streak++;
        SK.cum_raster_bad++;
        SK.blank_streak = (int)SK.diag_blank_streak;
        if (SK.blank_streak > SK.max_blank_streak)
            SK.max_blank_streak = SK.blank_streak;
        SK.diag_urgent = true; /* diag every present until varied */
    }
    /* Frozen-varied escalation: varied but hash frozen
     * through a sustained activity window (150 presents
     * of node recording since activity started, no child
     * update resolved). Static churn presents before the
     * window do not count (Mihon false latch). */
    bool frozen_varied = !SK.escalated && SK.diag_hash != 0 &&
        gs.distinct_q > 2 && SK.frozen_act_on &&
        SK.presents - SK.frozen_act_present >= 150 &&
        SK.cum_node_ends - SK.frozen_act_node_ends >= 60 &&
        SK.cum_child_updated == SK.frozen_act_child_upd;
    /* W38 grey recovery: W37 ended present=180 diagDistinct=1
     * diagNonDom=0 greyStreak=1, Moss saw grey, and the old
     * 4-blank rule (~120 presents at diag/30) never fired.
     * Content was varied, now uniform, and nodes kept
     * recording/updating since the first blank diag: content
     * is being lost in compose, not a legit grey page (a
     * static grey page records nothing). Recover this session
     * to CPU inline (content correct) on the confirming diag,
     * ~2 presents after the first blank with urgent diag. */
    bool grey = !SK.escalated && SK.diag_had_varied &&
        SK.diag_blank_streak >= 2 && SK.presents >= 60 &&
        (SK.cum_node_ends > SK.grey_first_node_ends ||
         SK.cum_child_updated > SK.grey_first_child_upd ||
         SK.cum_compose_none > SK.grey_first_compose_none);
    bool blank_long = !SK.escalated &&
        SK.diag_blank_streak >= 4 && SK.presents >= 120;
    if (!SK.escalated && (grey || blank_long || frozen_varied)) {
        SK.escalated = true;
        SK.cum_escalations++;
        if (grey) SK.cum_recoveries++;
        if (&skb_session_latch_fallback) {
            skb_session_latch_fallback(SKB_LATCH_WATCHDOG);
            skb_session_latch_fallback(SKB_LATCH_WATCHDOG);
        }
        tl_gpu_comp_set_enabled(false);
        tl_log_line("gpu-skia-0a894934: escalate cpu-inline session=%llu "
                    "seq=%llu reason=%s greyStreak=%llu "
                    "recoveries=%llu diagDistinct=%d diagHash=%llx "
                    "hashChanges=%llu childUpdated=%llu "
                    "nodeEnds=%llu composeNone=%llu "
                    "actPresent=%llu actNodeEnds=%llu "
                    "propsUpdates=%llu "
                    "(skia/gpu-comp off this session, Compose "
                    "inline CPU drawing)",
                    (unsigned long long)SK.session_id,
                    (unsigned long long)seq,
                    grey ? "grey" : frozen_varied
                        ? "frozen-varied" : "blank",
                    (unsigned long long)SK.diag_blank_streak,
                    (unsigned long long)SK.cum_recoveries,
                    gs.distinct_q,
                    (unsigned long long)SK.diag_hash,
                    (unsigned long long)SK.diag_hash_changes,
                    (unsigned long long)SK.cum_child_updated,
                    (unsigned long long)SK.cum_node_ends,
                    (unsigned long long)SK.cum_compose_none,
                    (unsigned long long)SK.frozen_act_present,
                    (unsigned long long)SK.frozen_act_node_ends,
                    (unsigned long long)SK.cum_props_updates);
    }
}
/* W36 present: compose the display list (child references
 * resolved now) and submit straight to Ganesh. No guard raster,
 * no bounded wait on the Java main thread, no dual-recorded
 * fallback bitmap. Fallback materializes the composed picture
 * to the screen bitmap once (GL not ready / underlay / submit
 * rejected) and presents via CPU. Incomplete/flushed root ctx
 * already CG-drew into the screen bitmap: gpu-comp/CPU path. */
static bool skia_present_decide(gbitmap *b, uint64_t seq)
{
    if (!atomic_load(&skia_shadow_enabled) || !&skb_rec_begin) {
        skia_frame_counters_reset();
        return false;
    }
    if (!b || (uintptr_t)b != atomic_load(&GP.screen_bm_atomic)) {
        if (SK.root.active && SK.root.rec) skb_rec_abandon(SK.root.rec);
        skia_ctx_reset(&SK.root);
        skia_frame_counters_reset();
        return false;
    }
    if (SK.surf_w > 0 && (b->w != SK.surf_w || b->h != SK.surf_h))
        skia_guard_reset("resize", b->w, b->h);
    int64_t present_t0 = gpu_count_now_ns(); /* W38 timing */
    SK.presents++;
    SK.fallback_cpu_once = false;
    skia_freshness_update(b, seq);
    skia_diag_poll(seq);
    bool published = false;
    if (skia_shadow_on()) {
        bool complete = SK.root.active && !SK.root.flushed &&
                        SK.root.bm == b &&
                        SK.root.unsupported == 0 &&
                        !(&skb_rec_failed && skb_rec_failed(SK.root.rec));
        bool gl_ready = &skb_session_gl_ready && skb_session_gl_ready();
        bool underlay = complete && gl_ready &&
                        tl_skia_underlay_active();
        if (underlay) {
            skb_session_latch_fallback(SKB_LATCH_UNDERLAY);
            if (atomic_load(&GP.gl_failed))
                skb_session_latch_fallback(SKB_LATCH_GPU_COMP_FAIL);
            tl_log_line("gpu-skia: app GL/Web 底图出现，锁存降级"
                        "（本帧物化走 CPU）");
        }
        if (complete) {
            SK.candidates++;
            int64_t compose_t0 = gpu_count_now_ns();
            skb_picture *pic = skia_compose_ctx(&SK.root);
            int64_t compose_ns = gpu_count_now_ns() - compose_t0;
            SK.cum_compose_ns += compose_ns;
            SK.cum_compose_calls++;
            if (compose_ns > SK.max_compose_ns)
                SK.max_compose_ns = compose_ns;
            if (!pic) {
                skb_note_fallback_frame();
                SK.cum_fallback++;
                SK.healthy_streak = 0;
                /* Screen bitmap has no direct content: clear it
                 * so CPU present does not show a stale frame. */
                skia_rasterize_to_bitmap(NULL, b);
                SK.fallback_cpu_once = true;
            } else if (gl_ready && !underlay) {
                /* Async content diag every 15 presents (W38, was
                 * 30; guard raster ~2.7ms off-path), and every
                 * present while a grey suspect is unconfirmed. */
                skb_picture *diag = NULL;
                if ((SK.presents == 1 || SK.presents % 15 == 0 ||
                     SK.diag_urgent) &&
                    &skb_guard_diag_async && &skb_picture_ref)
                    diag = skb_picture_ref(pic);
                if (skb_present_submit(pic, seq) == SKB_OK) {
                    published = true;
                    SK.cum_direct_frames++;
                    SK.cum_skia_only++;
                    SK.healthy_streak++;
                    SK.last_skia_seq = seq;
                    if (diag) {
                        if (skb_guard_diag_async(diag, seq))
                            SK.cum_diag_submitted++;
                        else
                            skb_picture_unref(diag);
                    }
                } else {
                    if (diag) skb_picture_unref(diag);
                    skia_rasterize_to_bitmap(pic, b);
                    skb_picture_unref(pic);
                    SK.fallback_cpu_once = true;
                    SK.cum_fallback++;
                    SK.healthy_streak = 0;
                    skb_note_fallback_frame();
                }
            } else {
                /* Materialize once, CPU present this frame. */
                skia_rasterize_to_bitmap(pic, b);
                skb_picture_unref(pic);
                SK.fallback_cpu_once = true;
                SK.cum_fallback++;
                SK.healthy_streak = 0;
                skb_note_fallback_frame();
            }
        } else {
            /* B1: incomplete root (unsupported/tainted) holding
             * direct-only ops -- materialize the prefix into the
             * screen bitmap so the CPU present shows prefix + CG
             * suffix, not the suffix alone. */
            skia_ctx_flush_if_direct(&SK.root);
            if (SK.root.active && SK.root.rec)
                skb_rec_abandon(SK.root.rec);
            if (gl_ready) {
                skb_note_fallback_frame();
                SK.cum_fallback++;
                SK.healthy_streak = 0;
            }
        }
    } else {
        if (SK.root.active && SK.root.rec) skb_rec_abandon(SK.root.rec);
        if (skia_n_nodes || skia_n_sess) skia_nodes_clear();
        if (&skb_session_mode && skb_session_mode() == SKB_MODE_GPU_COMP &&
            atomic_load(&GP.gl_failed))
            skb_session_latch_fallback(SKB_LATCH_GPU_COMP_FAIL);
    }
    skia_ctx_reset(&SK.root);
    if (published) SK.last_skia_seq = seq;
    else if (skia_shadow_on() || SK.escalated)
        SK.last_fallback_seq = seq;
    /* W43: legacy diag lines every 240 (was 60): formatting
     * ~6 long lines on the Java thread every 60 presents is
     * frame-path log IO; w43 milestone below stays every 60. */
    if (SK.presents == 1 || SK.presents == 30 ||
        SK.presents % 240 == 0) {
        char buf[2560];
        skb_format_diag(buf, sizeof(buf));
        tl_log_line("%s", buf);
        tl_log_line("gpu-skia: session=%llu present=%llu candidates=%llu rasterChecked=%llu rasterBad=%llu rasterFail=%llu rasterAvgUs=%lld skiaOnlyFrames=%llu dualRecordFrames=%llu fallbackFrames=%llu guardFallback=%llu healthyStreak=%d largeBmp=%llu largeExposed=%llu largeUniform=%llu silentSkip=%llu noSessSuspect=%llu frameNodePic=%d frameNodeBmp=%d frameLargeBmp=%d frameNoSess=%d frameNoSessSuspect=%d reasonBits=%d",
                    (unsigned long long)SK.session_id,
                    (unsigned long long)SK.presents,
                    (unsigned long long)SK.candidates,
                    (unsigned long long)SK.cum_raster_checked,
                    (unsigned long long)SK.cum_raster_bad,
                    (unsigned long long)SK.cum_raster_fail,
                    SK.cum_raster_checked
                        ? (long long)(SK.cum_raster_ns /
                                      (int64_t)SK.cum_raster_checked / 1000)
                        : 0LL,
                    (unsigned long long)SK.cum_skia_only,
                    (unsigned long long)SK.cum_dual,
                    (unsigned long long)SK.cum_fallback,
                    (unsigned long long)SK.cum_guard_fb,
                    SK.healthy_streak,
                    (unsigned long long)SK.cum_large_bmp,
                    (unsigned long long)SK.cum_large_exposed,
                    (unsigned long long)SK.cum_large_uniform,
                    (unsigned long long)SK.cum_silent_skip,
                    (unsigned long long)SK.cum_no_sess_suspect,
                    SK.frame_node_pic, SK.frame_node_bmp,
                    SK.frame_large_bmp, SK.frame_no_sess,
                    SK.frame_no_sess_suspect,
                    SK.frame_reason_bits);
        /* W33 proof counters: guard thread + watchdog, short-test
         * visible at the same milestones (present=1/60/120...). */
        if (&skb_watchdog_snapshot) {
            skb_watchdog_snapshot_t ws;
            skb_watchdog_snapshot(&ws);
            int gl_stage = -1;
            unsigned long gl_age = 0, gl_swaps = 0;
            tl_gl_stage_snapshot(&gl_stage, &gl_age, &gl_swaps);
            tl_log_line("gpu-skia: session=%llu present=%llu "
                        "guardChecked=%llu guardBad=%llu guardFail=%llu "
                        "guardTimeout=%llu guardBusy=%llu "
                        "guardRasterAvgUs=%llu watchdogTriggers=%lu "
                        "submitted=%llu taken=%llu replayed=%llu "
                        "mode=%d glStage=%d swaps=%lu",
                        (unsigned long long)SK.session_id,
                        (unsigned long long)SK.presents,
                        (unsigned long long)ws.guard_checked,
                        (unsigned long long)ws.guard_bad,
                        (unsigned long long)ws.guard_fail,
                        (unsigned long long)SK.cum_guard_timeout,
                        (unsigned long long)SK.cum_guard_busy,
                        ws.guard_checked
                            ? (unsigned long long)(ws.guard_raster_ns_total /
                                                   ws.guard_checked / 1000)
                            : 0ull,
                        atomic_load(&wd_triggers),
                        (unsigned long long)ws.submitted,
                        (unsigned long long)ws.taken,
                        (unsigned long long)ws.replayed,
                        ws.mode, gl_stage, gl_swaps);
        }
    }
    /* W34 里程碑更密（1/5/10/30/60…）：W33 卡死时终态计数
     * 因里程碑稀疏不可见，短测 present=10 即有终态行。 */
    if ((SK.presents == 1 || SK.presents == 5 || SK.presents == 10 ||
         SK.presents == 30 || SK.presents % 240 == 0) &&
        &skb_watchdog_snapshot) {
        skb_watchdog_snapshot_t ws;
        skb_watchdog_snapshot(&ws);
        tl_gl_diag gd;
        memset(&gd, 0, sizeof(gd));
        tl_gl_diag_snapshot(&gd);
        uint64_t queued_age_ms = ws.queue_depth > 0 &&
                ws.queued_since_ns && ws.now_ns > ws.queued_since_ns
            ? (ws.now_ns - ws.queued_since_ns) / 1000000 : 0;
        long wd_tick_age = atomic_load(&wd_last_tick_ms)
            ? wd_now_ms() - atomic_load(&wd_last_tick_ms) : -1;
        tl_log_line("gpu-skia: session=%llu present=%llu "
                    "submitted=%llu taken=%llu replayed=%llu "
                    "queueDepth=%llu queuedSeq=%llu queuedAgeMs=%llu "
                    "takeCalls=%llu takeAttempts=%lu takeHits=%lu "
                    "submitStale=%llu emergencyLatches=%llu "
                    "guardChecked=%llu guardTimeout=%llu guardBusy=%llu "
                    "watchdogTriggers=%lu wdTicks=%lu wdTickAgeMs=%ld "
                    "wdEvals=%lu mode=%d glReady=%d glStage=%d "
                    "glStageAgeMs=%lu glAlive=%d glLoopAgeMs=%lu "
                    "glLoopCount=%lu swaps=%lu paused=%d",
                    (unsigned long long)SK.session_id,
                    (unsigned long long)SK.presents,
                    (unsigned long long)ws.submitted,
                    (unsigned long long)ws.taken,
                    (unsigned long long)ws.replayed,
                    (unsigned long long)ws.queue_depth,
                    (unsigned long long)ws.queued_seq,
                    (unsigned long long)queued_age_ms,
                    (unsigned long long)ws.take_calls,
                    gd.take_attempts, gd.take_hits,
                    (unsigned long long)ws.submit_stale,
                    (unsigned long long)ws.emergency_latches,
                    (unsigned long long)ws.guard_checked,
                    (unsigned long long)SK.cum_guard_timeout,
                    (unsigned long long)SK.cum_guard_busy,
                    atomic_load(&wd_triggers),
                    atomic_load(&wd_ticks), wd_tick_age,
                    atomic_load(&wd_evals),
                    ws.mode, ws.gl_ready ? 1 : 0, gd.stage,
                    gd.stage_age_ms, gd.alive, gd.loop_age_ms,
                    gd.loop_count, gd.swaps, gd.paused);
    }

    /* W38 milestone (1/5/10/30/60...): direct-GPU proof + grey/
     * compose-cost fields (greyStreak/recoveries/cache/timing).
     * directFrames/presents = direct share; directOps = CG
     * rasters skipped; childRefs/childUpdated = display-list
     * references and how often compose resolved a newer child
     * gen/props than the parent recorded; diagDistinct/diagHash
     * + hashChanges = main area varied and changing (async
     * diag); taken/replayed in the w34 line = presenting thread
     * actually took frames. */
    if (SK.presents == 1 || SK.presents == 5 || SK.presents == 10 ||
        SK.presents == 30 || SK.presents % 60 == 0) {
        skb_guard_stats_t gs;
        memset(&gs, 0, sizeof(gs));
        bool has_gs = &skb_guard_last_stats &&
                      skb_guard_last_stats(&gs);
        unsigned long w47_swaps = 0;
        tl_gl_stage_snapshot(NULL, NULL, &w47_swaps);
        tl_log_line("gpu-skia-0a894934: session=%llu present=%llu seq=%llu "
                    "directFrames=%llu gpuSharePct=%.1f "
                    "cpuFrames=%llu directOps=%llu childRefs=%llu "
                    "childUpdated=%llu childGenUpdated=%llu "
                    "childPropsUpdated=%llu edgeDyn=%llu "
                    "propsUpdates=%llu nodeEnds=%llu "
                    "nodeOrphanEnds=%llu composePic=%llu "
                    "composeBmp=%llu composeNone=%llu "
                    "composedNodes=%llu "
                    "materializeDirect=%llu flush=%llu "
                    "candidates=%llu publishedSeq=%llu fallbackSeq=%llu "
                    "diagSubmitted=%llu diagSeq=%llu diagDistinct=%d "
                    "diagNonDom=%.3f diagHash=%llx hashChanges=%llu "
                    "diagBlankStreak=%llu rootId=%lld rootGen=%d "
                    "rootGenChanges=%llu rootPosChanges=%llu "
                    "escalated=%d escalations=%llu logSuppressed=%llu mode=%d "
                    "greyStreak=%llu recoveries=%llu diagUrgent=%d "
                    "composeCacheHit=%llu composeCacheMiss=%llu "
                    "nodeEvictions=%llu nodeCount=%d "
                    "composeMsAvg=%.3f composeMsMax=%.3f "
                    "presentMsAvg=%.3f materializeMsAvg=%.3f "
                    "flushMsAvg=%.3f vsync120=%d choreoPosted=%llu "
                    "sessionMs=%lld presentRate=%.1f "
                    "swaps=%lu swapRate=%.1f fpsSrc=swaps",
                    (unsigned long long)SK.session_id,
                    (unsigned long long)SK.presents,
                    (unsigned long long)seq,
                    (unsigned long long)SK.cum_direct_frames,
                    SK.presents ? 100.0 *
                        (double)SK.cum_direct_frames /
                        (double)SK.presents : 0,
                    (unsigned long long)(SK.presents >
                        SK.cum_direct_frames
                        ? SK.presents - SK.cum_direct_frames
                        : 0),
                    (unsigned long long)SK.cum_direct_ops,
                    (unsigned long long)SK.cum_child_refs,
                    (unsigned long long)SK.cum_child_updated,
                    (unsigned long long)SK.cum_child_gen_upd,
                    (unsigned long long)SK.cum_child_props_upd,
                    (unsigned long long)SK.cum_edge_dyn,
                    (unsigned long long)SK.cum_props_updates,
                    (unsigned long long)SK.cum_node_ends,
                    (unsigned long long)SK.cum_node_orphan_ends,
                    (unsigned long long)SK.cum_compose_pic,
                    (unsigned long long)SK.cum_compose_bmp,
                    (unsigned long long)SK.cum_compose_none,
                    (unsigned long long)SK.cum_composed_nodes,
                    (unsigned long long)SK.cum_materialize_direct,
                    (unsigned long long)SK.cum_flush,
                    (unsigned long long)SK.candidates,
                    (unsigned long long)SK.last_skia_seq,
                    (unsigned long long)SK.last_fallback_seq,
                    (unsigned long long)SK.cum_diag_submitted,
                    (unsigned long long)(has_gs ? gs.seq : 0),
                    has_gs ? gs.distinct_q : -1,
                    has_gs ? gs.non_dominant_ratio : 0,
                    (unsigned long long)SK.diag_hash,
                    (unsigned long long)SK.diag_hash_changes,
                    (unsigned long long)SK.diag_blank_streak,
                    (long long)SK.frame_root_id, SK.frame_root_gen,
                    (unsigned long long)SK.root_gen_changes,
                    (unsigned long long)SK.root_pos_changes,
                    SK.escalated ? 1 : 0,
                    (unsigned long long)SK.cum_escalations,
                    (unsigned long long)tl_log_suppressed_count(),
                    (&skb_session_mode && skb_session_mode)
                        ? (int)skb_session_mode() : -1,
                    (unsigned long long)SK.diag_blank_streak,
                    (unsigned long long)SK.cum_recoveries,
                    SK.diag_urgent ? 1 : 0,
                    (unsigned long long)SK.cum_compose_cache_hit,
                    (unsigned long long)SK.cum_compose_cache_miss,
                    (unsigned long long)SK.cum_node_evictions,
                    skia_n_nodes,
                    SK.cum_compose_calls
                        ? (double)SK.cum_compose_ns / 1e6 /
                              (double)SK.cum_compose_calls : 0,
                    (double)SK.max_compose_ns / 1e6,
                    SK.presents
                        ? (double)SK.cum_present_ns / 1e6 /
                              (double)SK.presents : 0,
                    SK.cum_materialize_direct
                        ? (double)SK.cum_materialize_ns / 1e6 /
                              (double)SK.cum_materialize_direct : 0,
                    SK.cum_flush
                        ? (double)SK.cum_flush_ns / 1e6 /
                              (double)SK.cum_flush : 0,
                    tl_vsync120_enabled(),
                    (unsigned long long)tl_choreo_posted_count(),
                    (long long)((gpu_count_now_ns() -
                                 SK.session_start_ns) / 1000000),
                    SK.session_start_ns &&
                            gpu_count_now_ns() > SK.session_start_ns
                        ? (double)SK.presents * 1e9 /
                              (double)(gpu_count_now_ns() -
                                       SK.session_start_ns)
                        : 0,
                    w47_swaps,
                    /* W47: swapRate = GL swaps/session, beside
                     * presentRate = Java submits/session; the
                     * gap is dropped frames, not a display
                     * clamp (W46: 88.4 vs ~60, flushMs~15). */
                    SK.session_start_ns &&
                            gpu_count_now_ns() > SK.session_start_ns
                        ? (double)w47_swaps * 1e9 /
                              (double)(gpu_count_now_ns() -
                                       SK.session_start_ns)
                        : 0);
    }
    /* B2 frame boundary: per-frame counters reset here, after the
     * decision and log, never at erase. */
    SK.cum_present_ns += gpu_count_now_ns() - present_t0;
    skia_frame_counters_reset();
    return published;
}

/* ================================================================== the natives (husk.Gfx) */

#define NAT(fn) static bool fn(jobj *self, const jvalue *a, jvalue *ret)
static jvalue J(int64_t j) { jvalue v; v.j = j; return v; }
static jvalue Ii(int32_t i) { jvalue v; v.j = (uint32_t)i; return v; }
static jvalue Ff(float f) { jvalue v; v.j = 0; v.f = f; return v; }
static jvalue Ll(void *p) { jvalue v; v.j = 0; v.l = p; return v; }
#define H(T, k) ((T *)(uintptr_t)a[k].j)
static void *arr_data(jobj *x) { return x && x->kind == TL_K_PRIM_ARRAY ? x->arr.data : NULL; }
static uint32_t arr_len(jobj *x) { return x && x->kind == TL_K_PRIM_ARRAY ? x->arr.len : 0; }

/* ---- Bitmap */
NAT(G_bmNew) { (void)self; *ret = J((int64_t)(uintptr_t)bm_new(a[0].i, a[1].i)); return true; }
NAT(G_bmFree) { (void)self; (void)ret; bm_free(H(gbitmap, 0)); return true; }
NAT(G_bmErase)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gbitmap *b = H(gbitmap, 0);
    if (!b) return true;
    if (tl_gpu_comp_enabled()) {
        /* W24 懒 erase：只记均匀色，读像素/非全覆盖绘制前才真写。
         * 整屏位图每帧 erase 两次（共享+根图层）各 15MB memset，
         * 随后背景全覆盖绘制又写一遍——前一遍纯浪费。 */
        b->pending_erase = true;
        b->pending_color = (uint32_t)a[1].i;
        gpu_opt_count(GPU_OPT_LAZY_ERASE, (uint64_t)b->w * (uint64_t)b->h * 4);
    } else {
        uint8_t px[4]; from_argb(px, (uint32_t)a[1].i);
        uint32_t v; memcpy(&v, px, 4);
        uint32_t *d = (uint32_t *)b->px;
        size_t n = (size_t)b->w * b->h;
        if (!v) memset(d, 0, n * 4); else for (size_t i = 0; i < n; i++) d[i] = v;
        b->pending_erase = false;
    }
    bm_touch(b); /* W27 内容版本失效 */
    gpu_comp_note_erase(b, a[1].i); /* W22: 共享位图 erase = 帧起点 */
    skia_shadow_erase(b, (uint32_t)a[1].i); /* W26 影子帧始 */
    gpu_count_add_category(GPU_CAT_ERASE, gpu_t0);
    return true;
}
NAT(G_bmGetPixel)
{
    (void)self;
    gbitmap *b = H(gbitmap, 0); int x = a[1].i, y = a[2].i;
    if (b) bm_materialize(b);
    *ret = Ii(b && x >= 0 && y >= 0 && x < b->w && y < b->h ? (int32_t)to_argb(b->px + (size_t)y * b->stride + (size_t)x * 4) : 0);
    return true;
}
NAT(G_bmSetPixel)
{
    (void)self; (void)ret;
    gbitmap *b = H(gbitmap, 0); int x = a[1].i, y = a[2].i;
    if (b) bm_materialize(b);
    if (b && x >= 0 && y >= 0 && x < b->w && y < b->h) {
        bm_touch(b); /* W27 */
        from_argb(b->px + (size_t)y * b->stride + (size_t)x * 4, (uint32_t)a[3].i);
        gpu_comp_note_direct_write(b, false); /* W25 阻断4 */
        skia_shadow_direct_write(b); /* W26 */
    }
    return true;
}
/* (long bm, int[] px, int offset, int stride, int x, int y, int w, int h, boolean set) */
NAT(G_bmPixels)
{
    (void)self; (void)ret;
    gbitmap *b = H(gbitmap, 0);
    int32_t *px = arr_data(a[1].l); uint32_t len = arr_len(a[1].l);
    int off = a[2].i, stride = a[3].i, x = a[4].i, y = a[5].i, w = a[6].i, h = a[7].i;
    bool set = a[8].z;
    if (b) bm_materialize(b);
    if (b && set) { bm_touch(b); gpu_comp_note_direct_write(b, false); skia_shadow_direct_write(b); } /* W25/W27 */
    if (!b || !px || x < 0 || y < 0 || x + w > b->w || y + h > b->h) return dvm_throw("java/lang/IllegalArgumentException", "pixels out of bounds");
    for (int r = 0; r < h; r++) {
        int64_t base = off + (int64_t)r * stride;
        if (base < 0 || base + w > len) return dvm_throw("java/lang/ArrayIndexOutOfBoundsException", "pixels");
        uint8_t *row = b->px + (size_t)(y + r) * b->stride + (size_t)x * 4;
        for (int k = 0; k < w; k++) {
            if (set) from_argb(row + 4 * k, (uint32_t)px[base + k]);
            else px[base + k] = (int32_t)to_argb(row + 4 * k);
        }
    }
    return true;
}
/* raw premultiplied bytes, for copyPixelsToBuffer / copyPixelsFromBuffer (long bm, byte[] or a buffer's address, boolean set) */
NAT(G_bmRaw)
{
    (void)self; (void)ret;
    gbitmap *b = H(gbitmap, 0);
    uint8_t *d = (uint8_t *)(uintptr_t)a[1].j;
    if (!b || !d) return true;
    if (a[2].z) { b->pending_erase = false; b->direct_stale = false; bm_touch(b); memcpy(b->px, d, b->stride * (size_t)b->h); gpu_comp_note_direct_write(b, false); skia_shadow_direct_write(b); } /* W25/W27 */
    else { bm_materialize(b); memcpy(d, b->px, b->stride * (size_t)b->h); }
    return true;
}
NAT(G_bmAddress) { (void)self; gbitmap *b = H(gbitmap, 0); if (b) { bm_materialize(b); bm_expose(b); gpu_comp_note_direct_write(b, true); skia_shadow_direct_write(b); } /* W25/W27 指针外泄 */ *ret = J(b ? (int64_t)(uintptr_t)b->px : 0); return true; }

/* (byte[] data, int offset, int length, int sample, int[] outWH, boolean boundsOnly) -> long */
NAT(G_bmDecode)
{
    (void)self;
    uint8_t *d = arr_data(a[0].l); uint32_t len = arr_len(a[0].l);
    int off = a[1].i, n = a[2].i, sample = a[3].i;
    int32_t *wh = arr_data(a[4].l);
    *ret = J(0);
    if (!d || off < 0 || n <= 0 || (uint32_t)off + (uint32_t)n > len) return true;
    CFDataRef data = CFDataCreate(NULL, d + off, n);
    CGImageSourceRef src = CGImageSourceCreateWithData(data, NULL);
    CFRelease(data);
    if (!src) return true;
    if (a[5].z) {
        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
        if (props && wh) {
            int w = 0, h = 0;
            CFNumberRef nw = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth), nh = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
            if (nw) CFNumberGetValue(nw, kCFNumberIntType, &w);
            if (nh) CFNumberGetValue(nh, kCFNumberIntType, &h);
            wh[0] = w / (sample > 1 ? sample : 1); wh[1] = h / (sample > 1 ? sample : 1);
        }
        if (props) CFRelease(props);
        CFRelease(src);
        return true;
    }
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img) return true;
    gbitmap *b = bm_from_image(img, sample);
    CGImageRelease(img);
    if (b && wh) { wh[0] = b->w; wh[1] = b->h; }
    *ret = J((int64_t)(uintptr_t)b);
    return true;
}
/* (long bm, int format 0 jpeg 1 png 2 webp, int quality) -> byte[] */
NAT(G_bmCompress)
{
    (void)self;
    gbitmap *b = H(gbitmap, 0);
    *ret = Ll(NULL);
    if (!b) return true;
    CGImageRef img = bm_image(b);
    CFMutableDataRef out = CFDataCreateMutable(NULL, 0);
    CFStringRef type = a[1].i == 0 ? CFSTR("public.jpeg") : CFSTR("public.png");
    CGImageDestinationRef dst = CGImageDestinationCreateWithData(out, type, 1, NULL);
    if (dst) {
        float q = a[2].i / 100.0f;
        CFNumberRef qn = CFNumberCreate(NULL, kCFNumberFloatType, &q);
        const void *k[] = { kCGImageDestinationLossyCompressionQuality }; const void *v[] = { qn };
        CFDictionaryRef opt = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CGImageDestinationAddImage(dst, img, opt);
        CGImageDestinationFinalize(dst);
        CFRelease(opt); CFRelease(qn); CFRelease(dst);
        jobj *arr = tl_jni_new_prim_array('B', (uint32_t)CFDataGetLength(out));
        memcpy(arr->arr.data, CFDataGetBytePtr(out), (size_t)CFDataGetLength(out));
        *ret = Ll(arr);
    }
    CFRelease(out);
    CGImageRelease(img);
    return true;
}
/* (long src, int x, int y, int w, int h, float[] matrix or null, boolean filter) -> long: a new bitmap of the region, transformed */
NAT(G_bmCopy)
{
    (void)self;
    gbitmap *s = H(gbitmap, 0);
    int x = a[1].i, y = a[2].i, w = a[3].i, h = a[4].i;
    float *m = arr_data(a[5].l);
    *ret = J(0);
    if (!s || w <= 0 || h <= 0) return true;
    CGAffineTransform t = m ? CGAffineTransformMake(m[0], m[3], m[1], m[4], m[2], m[5]) : CGAffineTransformIdentity;
    CGRect box = CGRectApplyAffineTransform(CGRectMake(0, 0, w, h), t);
    if (!isfinite(box.size.width) || !isfinite(box.size.height) ||
        box.size.width > 16384 || box.size.height > 16384 ||
        box.size.width < -16384 || box.size.height < -16384)
        return true; /* W25: 大尺寸不强转（bm_new 上限内） */
    int nw = (int)lrint(box.size.width), nh = (int)lrint(box.size.height);
    gbitmap *d = bm_new(nw > 0 ? nw : 1, nh > 0 ? nh : 1);
    if (!d) return true;
    CGImageRef full = bm_image(s);
    CGImageRef sub = CGImageCreateWithImageInRect(full, CGRectMake(x, y, w, h));
    CGContextRef c = d->ctx;
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 0, d->h); CGContextScaleCTM(c, 1, -1);           /* y down */
    CGContextTranslateCTM(c, -box.origin.x, -box.origin.y);
    CGContextConcatCTM(c, t);
    CGContextSetInterpolationQuality(c, a[6].z ? kCGInterpolationHigh : kCGInterpolationNone);
    CGContextTranslateCTM(c, 0, h); CGContextScaleCTM(c, 1, -1);
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), sub);
    CGContextRestoreGState(c);
    CGImageRelease(sub); CGImageRelease(full);
    *ret = J((int64_t)(uintptr_t)d);
    return true;
}

/* ---- Canvas */
NAT(G_cvNew) { (void)self; gbitmap *b = H(gbitmap, 0); *ret = J(b ? (int64_t)(uintptr_t)cv_new(b) : 0); return true; }
NAT(G_cvFree) { (void)self; (void)ret; skia_shadow_canvas_free(H(gcanvas, 0)); if (H(gcanvas, 0)) bm_touch(H(gcanvas, 0)->bm); cv_free(H(gcanvas, 0)); return true; }
NAT(G_cvSave) { (void)self; int64_t gpu_t0 = gpu_count_now_ns(); gcanvas *v = H(gcanvas, 0); if (skia_shadow_canvas(v)) { if (SK.rec) skb_rec_save(SK.rec); } /* B1: note may flush prefix, SK.rec=NULL, CG save below still runs */
    *ret = Ii(v ? cv_save(v, false, 1, CGRectNull) : 1); gpu_count_add_category(GPU_CAT_MISC, gpu_t0); return true; }
/* (long, l, t, r, b, int alpha) */
NAT(G_cvSaveLayer)
{
    (void)self;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    CGRect r = CGRectMake(a[1].f, a[2].f, a[3].f - a[1].f, a[4].f - a[2].f);
    skia_ctx *dc = v ? skia_direct_ctx(v) : NULL;
    if (dc) { float bd[4] = { a[1].f, a[2].f, a[3].f, a[4].f };
        skb_rec_save_layer(SK.rec, (a[3].f > a[1].f && a[4].f > a[2].f) ? bd : NULL, a[5].i, 3);
        dc->direct_ops++; /* CG transparency layer skipped */ }
    *ret = Ii(v ? cv_save_mode(v, true, a[5].i / 255.0f, r, 3, dc != NULL) : 1);
    gpu_count_add_category(GPU_CAT_SAVELAYER, gpu_t0);
    return true;
}
NAT(G_cvSaveLayerMode)
{
    (void)self;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    CGRect r = CGRectMake(a[1].f, a[2].f, a[3].f - a[1].f, a[4].f - a[2].f);
    skia_ctx *dc = v ? skia_direct_ctx(v) : NULL;
    if (!dc && v && a[6].i != 3) gpu_comp_note_bad_blend(v);
    if (dc) { float bd[4] = { a[1].f, a[2].f, a[3].f, a[4].f };
        if (a[6].i == 13 && &skb_note_supported) skb_note_supported(0);
        skb_rec_save_layer(SK.rec, (a[3].f > a[1].f && a[4].f > a[2].f) ? bd : NULL,
                           a[5].i, a[6].i);
        dc->direct_ops++; /* CG transparency layer skipped */ }
    *ret = Ii(v ? cv_save_mode(v, true, a[5].i / 255.0f, r, a[6].i, dc != NULL) : 1);
    gpu_count_add_category(GPU_CAT_SAVELAYER, gpu_t0);
    return true;
}
NAT(G_cvRestore) { (void)self; (void)ret; int64_t gpu_t0 = gpu_count_now_ns(); gcanvas *v = H(gcanvas, 0); if (skia_shadow_canvas(v)) skb_rec_restore(SK.rec); if (v) { bm_touch(v->bm); cv_restore(v); } gpu_count_add_category(GPU_CAT_RESTORE, gpu_t0); return true; }
NAT(G_cvRestoreTo) { (void)self; (void)ret; int64_t gpu_t0 = gpu_count_now_ns(); gcanvas *v = H(gcanvas, 0); int n = a[1].i; if (skia_shadow_canvas(v)) skb_rec_restore_to(SK.rec, n < 1 ? 1 : n); if (v) bm_touch(v->bm); if (v) while (v->depth + 1 > n && v->depth > 0) cv_restore(v); gpu_count_add_category(GPU_CAT_RESTORE, gpu_t0); return true; }
NAT(G_cvSaveCount) { (void)self; int64_t gpu_t0 = gpu_count_now_ns(); gcanvas *v = H(gcanvas, 0); *ret = Ii(v ? v->depth + 1 : 1); gpu_count_add_category(GPU_CAT_MISC, gpu_t0); return true; }
/* (long, float[6] affine: sx kx tx ky sy ty, boolean set) */
NAT(G_cvMatrix)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); float *m = arr_data(a[1].l);
    if (!v || !m) return true;
    CGAffineTransform t = CGAffineTransformMake(m[0], m[3], m[1], m[4], m[2], m[5]);
    if (skia_shadow_canvas(v)) { float mm[6] = { m[0], m[1], m[2], m[3], m[4], m[5] };
        if (a[2].z) skb_rec_set_matrix(SK.rec, mm); else skb_rec_concat(SK.rec, mm); }
    if (a[2].z) {
        CGAffineTransform cur = CGContextGetCTM(v->c);
        CGContextConcatCTM(v->c, CGAffineTransformInvert(cur));
        CGContextConcatCTM(v->c, CGAffineTransformConcat(t, v->base));
    } else CGContextConcatCTM(v->c, t);
    gpu_count_add_category(GPU_CAT_MISC, gpu_t0);
    return true;
}
NAT(G_cvGetMatrix)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); float *m = arr_data(a[1].l);
    if (!v || !m) return true;
    CGAffineTransform t = CGAffineTransformConcat(CGContextGetCTM(v->c), CGAffineTransformInvert(v->base));
    m[0] = (float)t.a; m[1] = (float)t.c; m[2] = (float)t.tx; m[3] = (float)t.b; m[4] = (float)t.d; m[5] = (float)t.ty;
    gpu_count_add_category(GPU_CAT_MISC, gpu_t0);
    return true;
}
/* (long, l, t, r, b, int op: 1 intersect, 0 difference) -> boolean */
NAT(G_cvClipRect)
{
    (void)self;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    *ret = Ii(1);
    if (!v) return true;
    if (skia_shadow_canvas(v))
        skb_rec_clip_rect(SK.rec, a[1].f, a[2].f, a[3].f, a[4].f, a[5].i);
    CGRect r = CGRectMake(a[1].f, a[2].f, a[3].f - a[1].f, a[4].f - a[2].f);
    if (a[5].i == 0) {
        v->clip_complex = true; /* W22: difference clip 不是矩形 */
        CGRect all = CGContextGetClipBoundingBox(v->c);
        CGContextAddRect(v->c, CGRectInset(all, -1, -1));
        CGContextAddRect(v->c, r);
        CGContextEOClip(v->c);
    } else {
        /* W25 阻断2：旋转/斜切下施加的 rect clip 是旋转矩形，
         * 包围盒不能当矩形 clip；置 complex（save/restore 栈
         * 保存恢复 clip_complex，restore 后回到施加前状态）。 */
        if (!cv_transform_axis_aligned(v) ||
            !isfinite(r.origin.x) || !isfinite(r.origin.y) ||
            !isfinite(r.size.width) || !isfinite(r.size.height))
            v->clip_complex = true;
        CGContextClipToRect(v->c, r);
    }
    *ret = Ii(!CGRectIsEmpty(CGContextGetClipBoundingBox(v->c)));
    gpu_count_add_category(GPU_CAT_MISC, gpu_t0);
    return true;
}
/* (long, float[] path, int n, int fill (1 even-odd), int op) */
NAT(G_cvClipPath)
{
    (void)self;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); float *f = arr_data(a[1].l);
    *ret = Ii(1);
    if (!v || !f) return true;
    v->clip_complex = true; /* W22: path clip 不是矩形 */
    if (skia_shadow_canvas(v)) { int g = skia_path_gate(f, a[2].i, a[3].i);
        if (g >= 0) skia_note((skb_unsupported_reason)g);
        /* B1: gate-fail note flushes any direct prefix first
         * (SK.rec=NULL); CG clip below still applies. */
        if (SK.rec) { skb_path_ops po = { f, a[2].i, a[3].i }; /* W40 raw fill */
            skb_rec_clip_path(SK.rec, &po, a[4].i); } }
    CGPathRef p = build_path(f, a[2].i);
    if (a[4].i == 0) {
        CGRect all = CGContextGetClipBoundingBox(v->c);
        CGContextAddRect(v->c, CGRectInset(all, -1, -1));
        CGContextAddPath(v->c, p);
        CGContextEOClip(v->c);
    } else {
        CGContextAddPath(v->c, p);
        if (a[3].i == 1) CGContextEOClip(v->c); else CGContextClip(v->c);
    }
    CGPathRelease(p);
    *ret = Ii(!CGRectIsEmpty(CGContextGetClipBoundingBox(v->c)));
    gpu_count_add_category(GPU_CAT_CLIPPATH, gpu_t0);
    return true;
}
NAT(G_cvClipBounds)
{
    (void)self;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); int32_t *o = arr_data(a[1].l);
    *ret = Ii(0);
    if (!v || !o) return true;
    CGRect r = CGContextGetClipBoundingBox(v->c);
    if (CGRectIsNull(r) || CGRectIsEmpty(r)) { o[0] = o[1] = o[2] = o[3] = 0; return true; }
    /* W25: 先钳制 double 再强转，大 clip 坐标不 UB */
    double bx0 = floor(r.origin.x), by0 = floor(r.origin.y);
    double bx1 = ceil(r.origin.x + r.size.width), by1 = ceil(r.origin.y + r.size.height);
    o[0] = (int32_t)fmax(-1e9, fmin(1e9, isfinite(bx0) ? bx0 : 0));
    o[1] = (int32_t)fmax(-1e9, fmin(1e9, isfinite(by0) ? by0 : 0));
    o[2] = (int32_t)fmax(-1e9, fmin(1e9, isfinite(bx1) ? bx1 : 0));
    o[3] = (int32_t)fmax(-1e9, fmin(1e9, isfinite(by1) ? by1 : 0));
    *ret = Ii(1);
    gpu_count_add_category(GPU_CAT_MISC, gpu_t0);
    return true;
}
/* (long, int color, int mode) */
NAT(G_cvDrawColor)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    if (!v) return true;
    int mode = a[2].i;
    uint32_t color = (uint32_t)a[1].i;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) {
        if (mode < 0 || mode > 17) skia_note(SKB_UNSUP_OTHER);
        else { /* clip (rect/path/difference) is recorded;
                  drawColor respects it on GPU */ if (mode == 13 && &skb_note_supported) skb_note_supported(0);
               skb_rec_draw_color(SK.rec, color, mode); }
    }
    bm_touch(v->bm); /* W27 */
    if (skia_direct_done(dc, dc_before)) return true;
    if (mode != 3) gpu_comp_note_bad_blend(v); /* W22 */
    bool clip_full = !v->clip_complex && !cv_in_layer_group(v) &&
                     cv_clip_covers_bitmap(v);
    /* W24: 段均匀跟踪（屏幕基础段只剩背景色时快照免 memcmp） */
    gpu_comp_note_draw_color(v, (int32_t)color, mode, clip_full);
    if (clip_full && tl_gpu_comp_enabled()) {
        if (mode == 0) {
            /* CLEAR 盖满 = 懒 erase 透明，不写像素 */
            v->bm->pending_erase = true;
            v->bm->pending_color = 0;
            gpu_count_add_category(GPU_CAT_DRAWCOLOR, gpu_t0);
            return true;
        }
        if (mode == 3 && (color >> 24) == 255) {
            if (v->bm->pending_erase && v->bm->pending_color == color) {
                /* 逻辑像素已是该均匀色：整屏填充免写 */
                gpu_count_add_category(GPU_CAT_DRAWCOLOR, gpu_t0);
                return true;
            }
            bm_before_full_cover(v);
            /* 不透明盖满：直写像素行（与 CG FillRect 同结果，
             * 省 CG 状态/颜色对象；clip 盖满每像素无 AA 边） */
            uint8_t px[4]; from_argb(px, color);
            uint32_t word; memcpy(&word, px, 4);
            uint32_t *d = (uint32_t *)v->bm->px;
            size_t n = (size_t)v->bm->w * (size_t)v->bm->h;
            for (size_t i = 0; i < n; i++) d[i] = word;
            gpu_count_add_category(GPU_CAT_DRAWCOLOR, gpu_t0);
            return true;
        }
    }
    bm_before_draw(v); /* 非全覆盖/半透明：先真写懒 erase */
    CGContextRef c = v->c;
    CGContextSaveGState(c);
    CGRect all = CGContextGetClipBoundingBox(c);
    if (mode == 0) CGContextClearRect(c, all);
    else {
        CGColorRef col = color_of(color, 1);
        CGContextSetFillColorWithColor(c, col);
        CGColorRelease(col);
        CGContextSetBlendMode(c, blend_of(mode));
        CGContextFillRect(c, all);
    }
    CGContextRestoreGState(c);
    gpu_count_add_category(GPU_CAT_DRAWCOLOR, gpu_t0);
    return true;
}
/* shapes: (long, l, t, r, b, [extra...], int[] paint, long shader) */
static void shape(gcanvas *v, CGPathRef p, jobj *paint, int64_t shader)
{
    const int32_t *pp = paint_of(paint);
    if (gpu_paint_bad_blend(pp)) gpu_comp_note_bad_blend(v); /* W22 */
    gpu_comp_note_base_draw(v, CGPathGetBoundingBox(p), gpu_paint_pad(pp));
    bm_before_draw(v); /* W24: 非全覆盖绘制前真写懒 erase */
    draw_path(v->c, p, pp, (gshader *)(uintptr_t)shader, false);
}
NAT(G_cvDrawRect)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    if (!v) return true;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) { const int32_t *sp = paint_of(a[5].l);
        skb_shader_spec spec;
        int g = skia_paint_gate(v, sp, a[6].j, &spec, 0);
        if (g >= 0) skia_note((skb_unsupported_reason)g);
        else if (skia_rect_ok(a[1].f, a[2].f, a[3].f, a[4].f))
            skb_rec_draw_rect(SK.rec, a[1].f, a[2].f, a[3].f, a[4].f, sp,
                              a[6].j ? &spec : NULL); }
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    CGRect r = CGRectMake(a[1].f, a[2].f, a[3].f - a[1].f, a[4].f - a[2].f);
    const int32_t *p = paint_of(a[5].l);
    if (gpu_paint_bad_blend(p)) gpu_comp_note_bad_blend(v); /* W22 */
    /* W24: 不透明全覆盖 rect（窗口背景）按均匀段跟踪，不降级 */
    bool full_cover = !a[6].j && p[P_STYLE] == 0 && p[P_CFMODE] < 0 &&
                      pf(p, P_SHRAD) <= 0 && p[P_XFER] == 3 &&
                      ((uint32_t)p[P_COLOR] >> 24) == 255 &&
                      !v->clip_complex && !cv_in_layer_group(v) &&
                      cv_rect_covers_bitmap(v, r);
    if (full_cover)
        gpu_comp_note_draw_color(v, p[P_COLOR], 3, true);
    else
        gpu_comp_note_base_draw(v, r, gpu_paint_pad(p));
    if (!a[6].j && p[P_STYLE] == 0 && p[P_CFMODE] < 0 && pf(p, P_SHRAD) <= 0 && p[P_XFER] == 3) {
        /* W24: 不透明盖满目标位图时懒 erase 免写；同色整填免写 */
        if (tl_gpu_comp_enabled() && full_cover) {
            if (v->bm->pending_erase &&
                v->bm->pending_color == (uint32_t)p[P_COLOR]) {
                gpu_count_add_category(GPU_CAT_PATH, gpu_t0);
                return true;
            }
            bm_before_full_cover(v);
        } else bm_before_draw(v);
        /* the common case, without a path */
        CGContextSaveGState(v->c);
        CGColorRef cc = color_of((uint32_t)p[P_COLOR], 1);
        CGContextSetFillColorWithColor(v->c, cc);
        CGColorRelease(cc);
        CGContextSetShouldAntialias(v->c, (p[P_FLAGS] & PF_AA) != 0);
        CGContextFillRect(v->c, r);
        CGContextRestoreGState(v->c);
        gpu_count_add_category(GPU_CAT_PATH, gpu_t0);
        return true;
    }
    CGPathRef path = CGPathCreateWithRect(r, NULL);
    shape(v, path, a[5].l, a[6].j);
    CGPathRelease(path);
    return true;
}
NAT(G_cvDrawRRect)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    if (!v) return true;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) { const int32_t *sp = paint_of(a[7].l);
        skb_shader_spec spec;
        int g = skia_paint_gate(v, sp, a[8].j, &spec, 0);
        if (g >= 0) skia_note((skb_unsupported_reason)g);
        else if (skia_rect_ok(a[1].f, a[2].f, a[3].f, a[4].f))
            skb_rec_draw_rrect(SK.rec, a[1].f, a[2].f, a[3].f, a[4].f,
                               a[5].f > 0 ? a[5].f : 0, a[6].f > 0 ? a[6].f : 0, sp,
                               a[8].j ? &spec : NULL); }
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    if (a[5].f <= 0 && a[6].f <= 0) {
        /* W24: 零圆角圆角矩形就是矩形，走 rect 快路（像素一致） */
        CGRect r = CGRectMake(a[1].f, a[2].f, a[3].f - a[1].f, a[4].f - a[2].f);
        const int32_t *pp = paint_of(a[7].l);
        if (gpu_paint_bad_blend(pp)) gpu_comp_note_bad_blend(v);
        bool full_cover = !a[8].j && pp[P_STYLE] == 0 &&
                          pp[P_CFMODE] < 0 && pf(pp, P_SHRAD) <= 0 &&
                          pp[P_XFER] == 3 &&
                          ((uint32_t)pp[P_COLOR] >> 24) == 255 &&
                          !v->clip_complex && !cv_in_layer_group(v) &&
                          cv_rect_covers_bitmap(v, r);
        if (full_cover)
            gpu_comp_note_draw_color(v, pp[P_COLOR], 3, true);
        else
            gpu_comp_note_base_draw(v, r, gpu_paint_pad(pp));
        if (!a[8].j && pp[P_STYLE] == 0 && pp[P_CFMODE] < 0 &&
            pf(pp, P_SHRAD) <= 0 && pp[P_XFER] == 3) {
            if (tl_gpu_comp_enabled() && full_cover) {
                if (v->bm->pending_erase &&
                    v->bm->pending_color == (uint32_t)pp[P_COLOR]) {
                    gpu_count_add_category(GPU_CAT_PATH, gpu_t0);
                    return true;
                }
                bm_before_full_cover(v);
            } else bm_before_draw(v);
            CGContextSaveGState(v->c);
            CGColorRef cc = color_of((uint32_t)pp[P_COLOR], 1);
            CGContextSetFillColorWithColor(v->c, cc);
            CGColorRelease(cc);
            CGContextSetShouldAntialias(v->c, (pp[P_FLAGS] & PF_AA) != 0);
            CGContextFillRect(v->c, r);
            CGContextRestoreGState(v->c);
            gpu_count_add_category(GPU_CAT_PATH, gpu_t0);
            return true;
        }
        CGPathRef rp = CGPathCreateWithRect(r, NULL);
        gpu_count_add_category(GPU_CAT_PATH, gpu_t0);
        shape(v, rp, a[7].l, a[8].j);
        CGPathRelease(rp);
        return true;
    }
    float rad[8]; for (int i = 0; i < 8; i++) rad[i] = (i & 1) ? a[6].f : a[5].f;
    CGMutablePathRef p = CGPathCreateMutable();
    add_rrect8(p, NULL, a[1].f, a[2].f, a[3].f, a[4].f, rad, false);
    gpu_count_add_category(GPU_CAT_BUILDPATH, gpu_t0); /* W25 路径构建单列，落 uncat 恢复 W23 口径 */
    shape(v, p, a[7].l, a[8].j);
    CGPathRelease(p);
    return true;
}
NAT(G_cvDrawOval)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    if (!v) return true;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) { const int32_t *sp = paint_of(a[5].l);
        skb_shader_spec spec;
        int g = skia_paint_gate(v, sp, a[6].j, &spec, 0);
        if (g >= 0) skia_note((skb_unsupported_reason)g);
        else if (skia_rect_ok(a[1].f, a[2].f, a[3].f, a[4].f))
            skb_rec_draw_oval(SK.rec, a[1].f, a[2].f, a[3].f, a[4].f, sp,
                              a[6].j ? &spec : NULL); }
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    CGPathRef p = CGPathCreateWithEllipseInRect(CGRectMake(a[1].f, a[2].f, a[3].f - a[1].f, a[4].f - a[2].f), NULL);
    gpu_count_add_category(GPU_CAT_BUILDPATH, gpu_t0); /* W25 */
    shape(v, p, a[5].l, a[6].j);
    CGPathRelease(p);
    return true;
}
/* (long, l, t, r, b, float start, float sweep, boolean useCenter, int[] paint, long shader) */
NAT(G_cvDrawArc)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0);
    if (!v) return true;
    CGMutablePathRef p = CGPathCreateMutable();
    float l = a[1].f, t = a[2].f, r = a[3].f, b = a[4].f;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) { const int32_t *sp = paint_of(a[8].l);
        skb_shader_spec spec;
        int g = skia_paint_gate(v, sp, a[9].j, &spec, 0);
        if (g >= 0) skia_note((skb_unsupported_reason)g);
        else if (skia_rect_ok(l, t, r, b))
            skb_rec_draw_arc(SK.rec, l, t, r, b, a[5].f, a[6].f, a[7].z, sp,
                             a[9].j ? &spec : NULL); }
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) { CGPathRelease(p); return true; }
    if (a[7].z) {
        CGPathMoveToPoint(p, NULL, (l + r) / 2, (t + b) / 2);
        add_arc(p, l, t, r, b, a[5].f, a[6].f, false);
        CGPathCloseSubpath(p);
    } else add_arc(p, l, t, r, b, a[5].f, a[6].f, true);
    gpu_count_add_category(GPU_CAT_BUILDPATH, gpu_t0); /* W25 */
    shape(v, p, a[8].l, a[9].j);
    CGPathRelease(p);
    return true;
}
/* (long, float[] path, int n, int fill, int[] paint, long shader) */
NAT(G_cvDrawPath)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); float *f = arr_data(a[1].l);
    if (!v || !f) return true;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) { const int32_t *sp = paint_of(a[4].l);
        skb_shader_spec spec;
        int g = skia_paint_gate(v, sp, a[5].j, &spec, 0);
        if (g < 0) g = skia_path_gate(f, a[2].i, a[3].i);
        if (g >= 0) skia_note((skb_unsupported_reason)g);
        else { skb_path_ops po = { f, a[2].i, a[3].i }; /* W40 raw fill */
               skb_rec_draw_path(SK.rec, &po, sp,
                                 a[5].j ? &spec : NULL); } }
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    CGPathRef p = build_path(f, a[2].i);
    const int32_t *pp = paint_of(a[4].l);
    if (gpu_paint_bad_blend(pp)) gpu_comp_note_bad_blend(v); /* W22 */
    gpu_comp_note_base_draw(v, CGPathGetBoundingBox(p), gpu_paint_pad(pp));
    gpu_count_add_category(GPU_CAT_BUILDPATH, gpu_t0); /* W25 build_path 单列 */
    bm_before_draw(v);
    draw_path(v->c, p, pp, (gshader *)(uintptr_t)a[5].j, a[3].i == 1);
    CGPathRelease(p);
    return true;
}
/* (long, float[] pts, int offset, int count (floats), int[] paint, long shader, boolean points) */
NAT(G_cvDrawLines)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); float *f = arr_data(a[1].l);
    if (!v || !f) return true;
    int off = a[2].i, n = a[3].i;
    if (off < 0 || (uint32_t)(off + n) > arr_len(a[1].l)) return true;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) { const int32_t *sp = paint_of(a[4].l);
        skb_shader_spec spec;
        int g = skia_paint_gate(v, sp, a[5].j, &spec, 1);
        /* points 模式主线方块/圆不走 hairline 门（线宽<=0 按 1）；
         * lines 模式主线强制描边，线宽<=0 是 hairline 变对 */
        if (g < 0 && !a[6].z && !(pf(sp, P_STROKE) > 0)) g = SKB_UNSUP_HAIRLINE;
        if (g >= 0) skia_note((skb_unsupported_reason)g);
        else skb_rec_draw_points(SK.rec, f + off, n / 2, a[6].z ? 0 : 1, sp,
                                 a[5].j ? &spec : NULL); }
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    const int32_t *p = paint_of(a[4].l);
    if (gpu_paint_bad_blend(p)) gpu_comp_note_bad_blend(v); /* W22 */
    {
        float mnx = 1e30f, mny = 1e30f, mxx = -1e30f, mxy = -1e30f;
        for (int i = off; i + 1 < off + n; i += 2) {
            if (f[i] < mnx) mnx = f[i];
            if (f[i] > mxx) mxx = f[i];
            if (f[i + 1] < mny) mny = f[i + 1];
            if (f[i + 1] > mxy) mxy = f[i + 1];
        }
        if (mxx >= mnx)
            gpu_comp_note_base_draw(v, CGRectMake(mnx, mny, mxx - mnx, mxy - mny),
                                    gpu_paint_pad(p) + pf(p, P_STROKE));
    }
    int32_t q[P_COUNT]; memcpy(q, p, sizeof(q));
    q[P_STYLE] = 1;
    CGMutablePathRef path = CGPathCreateMutable();
    if (a[6].z) {
        float sw = pf(p, P_STROKE) > 0 ? pf(p, P_STROKE) : 1;
        q[P_STYLE] = 0;
        for (int i = off; i + 1 < off + n; i += 2) {
            if (p[P_CAP] == 1) CGPathAddEllipseInRect(path, NULL, CGRectMake(f[i] - sw / 2, f[i + 1] - sw / 2, sw, sw));
            else CGPathAddRect(path, NULL, CGRectMake(f[i] - sw / 2, f[i + 1] - sw / 2, sw, sw));
        }
    } else for (int i = off; i + 3 < off + n; i += 4) { CGPathMoveToPoint(path, NULL, f[i], f[i + 1]); CGPathAddLineToPoint(path, NULL, f[i + 2], f[i + 3]); }
    gpu_count_add_category(GPU_CAT_BUILDPATH, gpu_t0); /* W25 */
    bm_before_draw(v);
    draw_path(v->c, path, q, (gshader *)(uintptr_t)a[5].j, false);
    CGPathRelease(path);
    return true;
}
/* W24 直绘 blit（W25 坐标门+舍入）：整数平移 1:1 的 drawBitmap
 * 绕过 CGImage 创建+CG alpha 合成，直写预乘 SRC_OVER。条件任一
 * 不满足返回 false 走原 CG 路径：变换非整数平移/缩放、clip
 * 非矩形（clip_complex，含旋转 clip）或分数边、透明层组内
 * （含 alpha=1 组，W25 已恢复透明层）、坏混合/颜色过滤/阴影、
 * 源矩形出界、自 blit、坐标超安全范围（W25 阻断3：强转前按
 * 源/目标尺寸+平移做范围门，1e30/近 INT_MAX 回退 CG，检查
 * 本身用 roundf 不用 lrintf 强转）。混合用四舍五入除法
 * (x*ia+127)/255，与精确预乘公式误差 <=1（原型量化；W24
 * 截断误差最大约 1.87/255）。标量逐像素循环成本未建模，
 * 收益以 fastBlit 字节与 bitmap% 真机变化为准。 */
static bool try_direct_blit(gcanvas *v, gbitmap *b,
                            float sl, float st, float sr, float sb,
                            float dl, float dt, float dr, float db,
                            const int32_t *q)
{
    if (!tl_gpu_comp_enabled() || v->bm == b) return false;
    if (q[P_XFER] != 3 || q[P_CFMODE] >= 0 || pf(q, P_SHRAD) > 0)
        return false;
    if (v->clip_complex || cv_in_layer_group(v)) return false;
    double tx, ty;
    if (!cv_rel_translation(v, &tx, &ty)) return false;
    if (!isfinite(tx) || !isfinite(ty) ||
        fabs(tx - round(tx)) > 0.001 || fabs(ty - round(ty)) > 0.001)
        return false;
    float vals[8] = { sl, st, sr, sb, dl, dt, dr, db };
    for (int i = 0; i < 8; i++)
        if (!isfinite(vals[i]) || fabsf(vals[i] - roundf(vals[i])) > 0.001f)
            return false;
    /* W25 阻断3 安全范围门（强转/减法之前）：源矩形须在源位图
     * 范围量级内，目标坐标与平移须在目标+源尺寸量级内；位图
     * 宽高各 <=2^28（bm_new），门内强转与 int 加法恒不溢出。
     * 超范围回退 CG（CG 对大坐标只是裁掉）。 */
    double lim_x = (double)v->bm->w + (double)b->w + 1024.0;
    double lim_y = (double)v->bm->h + (double)b->h + 1024.0;
    if (sl < 0 || sr < 0 || sl > b->w || sr > b->w ||
        st < 0 || sb < 0 || st > b->h || sb > b->h ||
        fabs((double)dl) > lim_x || fabs((double)dr) > lim_x ||
        fabs((double)dt) > lim_y || fabs((double)db) > lim_y ||
        fabs(tx) > lim_x || fabs(ty) > lim_y)
        return false;
    int sx = (int)lrintf(sl), sy = (int)lrintf(st);
    int sw = (int)lrintf(sr - sl), sh = (int)lrintf(sb - st);
    int dx = (int)lrintf(dl) + (int)lrint(tx);
    int dy = (int)lrintf(dt) + (int)lrint(ty);
    if (sw <= 0 || sh <= 0 || (int)lrintf(dr - dl) != sw ||
        (int)lrintf(db - dt) != sh) return false;
    if (sx < 0 || sy < 0 || sx + sw > b->w || sy + sh > b->h) return false;
    /* clip 矩形（设备坐标，须整数边或无穷）∩ 目标位图 */
    int cx0 = 0, cy0 = 0, cx1 = v->bm->w, cy1 = v->bm->h;
    CGRect clip = CGContextGetClipBoundingBox(v->c);
    if (CGRectIsNull(clip) || CGRectIsEmpty(clip)) return true; /* 画不出 */
    if (!CGRectIsInfinite(clip)) {
        double kx0 = clip.origin.x + tx, ky0 = clip.origin.y + ty;
        double kx1 = kx0 + clip.size.width, ky1 = ky0 + clip.size.height;
        if (!isfinite(kx0) || !isfinite(ky0) || !isfinite(kx1) ||
            !isfinite(ky1)) return false;
        /* W25：clip 边先在 double 域钳到目标范围再查整数边/强转；
         * 边在位图外时分数部分不影响交集，边在位图内须整数。 */
        if ((kx0 > 0 && kx0 < v->bm->w && fabs(kx0 - round(kx0)) > 0.001) ||
            (ky0 > 0 && ky0 < v->bm->h && fabs(ky0 - round(ky0)) > 0.001) ||
            (kx1 > 0 && kx1 < v->bm->w && fabs(kx1 - round(kx1)) > 0.001) ||
            (ky1 > 0 && ky1 < v->bm->h && fabs(ky1 - round(ky1)) > 0.001))
            return false;
        cx0 = (int)lrint(fmax(0.0, fmin((double)v->bm->w, kx0)));
        cy0 = (int)lrint(fmax(0.0, fmin((double)v->bm->h, ky0)));
        cx1 = (int)lrint(fmax(0.0, fmin((double)v->bm->w, kx1)));
        cy1 = (int)lrint(fmax(0.0, fmin((double)v->bm->h, ky1)));
    }
    int x0 = dx > cx0 ? dx : cx0, y0 = dy > cy0 ? dy : cy0;
    int x1 = dx + sw < cx1 ? dx + sw : cx1;
    int y1 = dy + sh < cy1 ? dy + sh : cy1;
    if (x1 <= x0 || y1 <= y0) return true; /* 全被 clip 裁掉 */
    bm_materialize(v->bm);
    bm_materialize(b);
    unsigned alpha = (uint32_t)q[P_COLOR] >> 24;
    for (int y = y0; y < y1; y++) {
        const uint8_t *src = b->px + (size_t)(sy + y - dy) * b->stride +
                             (size_t)(sx + x0 - dx) * 4;
        uint8_t *dst = v->bm->px + (size_t)y * v->bm->stride +
                       (size_t)x0 * 4;
        if (alpha == 255) {
            for (int x = x0; x < x1; x++, src += 4, dst += 4) {
                unsigned sa = src[3];
                if (sa == 255) memcpy(dst, src, 4);
                else if (sa) {
                    unsigned ia = 255 - sa;
                    dst[0] = (uint8_t)(src[0] + (dst[0] * ia + 127) / 255);
                    dst[1] = (uint8_t)(src[1] + (dst[1] * ia + 127) / 255);
                    dst[2] = (uint8_t)(src[2] + (dst[2] * ia + 127) / 255);
                    dst[3] = (uint8_t)(sa + (dst[3] * ia + 127) / 255);
                }
            }
        } else if (alpha) {
            for (int x = x0; x < x1; x++, src += 4, dst += 4) {
                unsigned sa = ((unsigned)src[3] * alpha + 127) / 255;
                if (!sa) continue;
                unsigned ia = 255 - sa;
                dst[0] = (uint8_t)(((unsigned)src[0] * alpha + 127) / 255 +
                                   (dst[0] * ia + 127) / 255);
                dst[1] = (uint8_t)(((unsigned)src[1] * alpha + 127) / 255 +
                                   (dst[1] * ia + 127) / 255);
                dst[2] = (uint8_t)(((unsigned)src[2] * alpha + 127) / 255 +
                                   (dst[2] * ia + 127) / 255);
                dst[3] = (uint8_t)(sa + (dst[3] * ia + 127) / 255);
            }
        }
    }
    gpu_opt_count(GPU_OPT_FAST_BLIT,
                  (uint64_t)(x1 - x0) * (uint64_t)(y1 - y0) * 4);
    return true;
}
/* (long, long bm, sl, st, sr, sb, dl, dt, dr, db, int[] paint or null) */
NAT(G_cvDrawBitmap)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); gbitmap *b = H(gbitmap, 1);
    if (!v || !b) return true;
    const int32_t *p = paint_of(a[10].l);
    int32_t q[P_COUNT]; memcpy(q, p, sizeof(q));
    if (!a[10].l) q[P_FLAGS] |= PF_FILTER;
    float sl = a[2].f, st = a[3].f, sr = a[4].f, sb = a[5].f, dl = a[6].f, dt = a[7].f, dr = a[8].f, db = a[9].f;
    if (sr - sl <= 0 || sb - st <= 0 || dr - dl == 0 || db - dt == 0) {
        gpu_count_add_category(GPU_CAT_BITMAP, gpu_t0);
        return true;
    }
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc) {
        float srcr[4] = { sl, st, sr, sb };
        float dstr[4] = { dl, dt, dr, db };
        skia_shadow_bitmap(v, b, srcr, dstr, NULL, q);
    }
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    if (gpu_paint_bad_blend(q)) gpu_comp_note_bad_blend(v);
    gpu_comp_note_base_draw(v, CGRectMake(dl, dt, dr - dl, db - dt), gpu_paint_pad(q));
    if (try_direct_blit(v, b, sl, st, sr, sb, dl, dt, dr, db, q)) {
        gpu_count_add_category(GPU_CAT_BITMAP, gpu_t0);
        return true;
    }
    {   /* W25 slowBlit 字节口径：目标矩形面积（钳到目标位图量级） */
        double dw = fabs((double)dr - dl), dh = fabs((double)db - dt);
        double area = (isfinite(dw) && isfinite(dh)) ? dw * dh : 0;
        double cap = (double)v->bm->w * (double)v->bm->h * 4.0;
        if (area > cap) area = cap;
        gpu_opt_count(GPU_OPT_SLOW_BLIT, (uint64_t)(area * 4.0));
    }
    bm_before_draw(v);
    CGImageRef full = bm_image(b);
    bool whole = sl == 0 && st == 0 && sr == b->w && sb == b->h;
    CGImageRef img = whole ? full : CGImageCreateWithImageInRect(full, CGRectMake(sl, st, sr - sl, sb - st));
    CGContextRef c = v->c;
    bool layered;
    if (img && paint_begin(c, q, &layered)) {
        CGContextSetFillColorWithColor(c, CGColorGetConstantColor(kCGColorBlack));
        CGContextSetAlpha(c, (float)((uint32_t)q[P_COLOR] >> 24) / 255.0f);
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, dl, db); CGContextScaleCTM(c, 1, -1);
        CGContextDrawImage(c, CGRectMake(0, 0, dr - dl, db - dt), img);
        CGContextRestoreGState(c);
        struct image_clip icl = { img, CGAffineTransformMake(1, 0, 0, -1, dl, db), CGRectMake(0, 0, dr - dl, db - dt) };
        paint_end_clip(c, q, layered, CGRectMake(dl, dt, dr - dl, db - dt), clip_image, &icl);
    }
    if (img && !whole) CGImageRelease(img);
    CGImageRelease(full);
    gpu_count_add_category(GPU_CAT_BITMAP, gpu_t0);
    return true;
}
/* (long, long bm, float[6] matrix, int[] paint or null) */
NAT(G_cvDrawBitmapM)
{
    (void)self; (void)ret;
    int64_t gpu_t0 = gpu_count_now_ns();
    gcanvas *v = H(gcanvas, 0); gbitmap *b = H(gbitmap, 1); float *m = arr_data(a[2].l);
    if (!v || !b || !m) return true;
    const int32_t *p = paint_of(a[3].l);
    int32_t q[P_COUNT]; memcpy(q, p, sizeof(q));
    if (!a[3].l) q[P_FLAGS] |= PF_FILTER;
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc)
        skia_shadow_bitmap(v, b, NULL, NULL, m, q);
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    if (gpu_paint_bad_blend(q)) gpu_comp_note_bad_blend(v);
    gpu_comp_note_base_draw(v, CGRectApplyAffineTransform(
        CGRectMake(0, 0, b->w, b->h),
        CGAffineTransformMake(m[0], m[3], m[1], m[4], m[2], m[5])),
        gpu_paint_pad(q));
    if (m[0] == 1 && m[1] == 0 && m[3] == 0 && m[4] == 1 &&
        try_direct_blit(v, b, 0, 0, (float)b->w, (float)b->h,
                        m[2], m[5], m[2] + b->w, m[5] + b->h, q)) {
        gpu_count_add_category(GPU_CAT_BITMAP, gpu_t0);
        return true;
    }
    gpu_opt_count(GPU_OPT_SLOW_BLIT,
                  (uint64_t)b->w * (uint64_t)b->h * 4); /* W25 字节 */
    bm_before_draw(v);
    CGImageRef img = bm_image(b);
    CGContextRef c = v->c;
    bool layered;
    if (paint_begin(c, q, &layered)) {
        CGContextSetAlpha(c, (float)((uint32_t)q[P_COLOR] >> 24) / 255.0f);
        CGContextSaveGState(c);
        CGContextConcatCTM(c, CGAffineTransformMake(m[0], m[3], m[1], m[4], m[2], m[5]));
        CGContextTranslateCTM(c, 0, b->h); CGContextScaleCTM(c, 1, -1);
        CGContextDrawImage(c, CGRectMake(0, 0, b->w, b->h), img);
        CGContextRestoreGState(c);
        struct image_clip icl = { img, CGAffineTransformConcat(CGAffineTransformMake(1, 0, 0, -1, 0, b->h), CGAffineTransformMake(m[0], m[3], m[1], m[4], m[2], m[5])), CGRectMake(0, 0, b->w, b->h) };
        paint_end_clip(c, q, layered, CGRectApplyAffineTransform(CGRectMake(0, 0, b->w, b->h), CGAffineTransformMake(m[0], m[3], m[1], m[4], m[2], m[5])), clip_image, &icl);
    }
    CGImageRelease(img);
    gpu_count_add_category(GPU_CAT_BITMAP, gpu_t0);
    return true;
}
/* (long, String, int start, int end, float x, float y, int[] paint, long typeface, long shader) */
NAT(G_cvDrawText)
{
    (void)self; (void)ret;
    gcanvas *v = H(gcanvas, 0);
    if (!v || !a[1].l) return true;
    const int32_t *pp = paint_of(a[6].l);
    skia_ctx *dc = skia_direct_ctx(v);
    int dc_before = dc ? dc->unsupported : 0;
    if (dc)
        skia_shadow_text(v, a[1].l, a[2].i, a[3].i, a[4].f, a[5].f, pp,
                         (gface *)(uintptr_t)a[7].j, a[8].j);
    bm_touch(v->bm);
    if (skia_direct_done(dc, dc_before)) return true;
    if (gpu_paint_bad_blend(pp)) gpu_comp_note_bad_blend(v); /* W22 */
    {
        float ts = pf(pp, P_TEXTSIZE);
        if (!(ts > 0)) ts = 12;
        /* 行带过近似：基线上下各留足字高+阴影 */
        gpu_comp_note_base_draw(v, CGRectMake(a[4].f - ts, a[5].f - ts * 2.2f,
                                              ts * 4, ts * 3.4f),
                                gpu_paint_pad(pp));
    }
    bm_before_draw(v);
    draw_text(v, a[1].l, a[2].i, a[3].i, a[4].f, a[5].f, pp, (gface *)(uintptr_t)a[7].j, (gshader *)(uintptr_t)a[8].j);
    return true;
}

/* W20: husk.GpuCount natives, called only by the RenderNode overlay. */
NAT(G_gpuBeginRecording)
{
    (void)self; (void)ret;
    gpu_count_begin_recording(a[0].i, a[1].i);
    return true;
}
/* W28: beginRecording(nodeId, bitmap, w, h) 节点 picture 录制开始 */
NAT(G_gpuNodeBegin)
{
    (void)self; (void)ret;
    gpu_count_begin_recording(a[2].i, a[3].i);
    skia_node_begin(a[0].j, H(gbitmap, 1), a[2].i, a[3].i);
    return true;
}
/* W28: endRecording(nodeId, generation, bitmap) 注册节点 picture */
NAT(G_gpuNodeEnd)
{
    (void)self; (void)ret;
    skia_node_end(a[0].j, a[1].i, H(gbitmap, 2));
    return true;
}
/* W28: discardNode(nodeId) 节点 picture 失效 */
/* W37: nodeBitmap(nodeId, generation, bitmap) registers
 * bitmap-only node content dynamically (see skia_node_bitmap). */
NAT(G_gpuNodeBitmap)
{
    (void)self; (void)ret;
    skia_node_bitmap(a[0].j, a[1].i, H(gbitmap, 2));
    return true;
}
NAT(G_gpuNodeDiscard)
{
    (void)self; (void)ret;
    skia_node_discard(a[0].j);
    return true;
}
/* W28: skiaDraw(canvas, nodeId, generation, bitmap, left, top,
 * matrix[6]|null, clipL, clipT, clipR, clipB, hasClip, alpha,
 * reasonBits) -> boolean 已记录。只记录不跳过留底：Java 随后
 * 仍走 gpuDraw/CPU blit，Skia 不发布时屏幕由留底帧保证。 */
NAT(G_gpuSkiaDraw)
{
    (void)self;
    float clip[4] = { a[7].f, a[8].f, a[9].f, a[10].f };
    bool ok = skia_draw_node(H(gcanvas, 0), a[1].j, a[2].i,
                             H(gbitmap, 3), a[4].f, a[5].f,
                             arr_data(a[6].l), clip, a[11].z,
                             a[12].f, a[13].i);
    *ret = Ii(ok ? 1 : 0);
    return true;
}
/* W31: Java 侧 Skia native 缺失/异常报告（GpuCount 安全包装捕获
 * UnsatisfiedLinkError 后调用）：锁存降级 gpu-comp，本帧起 present
 * 走留底帧，绝不发布缺节点的 Skia 帧、绝不杀主线程。gpu-comp
 * 再失败由既有阶梯补降 CPU。 */
/* W36: nodeProps(nodeId, matrix[6]|null, left, top, alpha,
 * clipL, clipT, clipR, clipB, hasClip) -- Java RenderNode
 * setters report current props so compose resolves the latest
 * transform/alpha/clip without the parent re-recording. */
NAT(G_gpuNodeProps)
{
    (void)self; (void)ret;
    if (!atomic_load(&skia_shadow_enabled) || !&skb_rec_begin)
        return true;
    float *matrix = arr_data(a[1].l);
    float left = a[2].f, top = a[3].f, alpha = a[4].f;
    float m[6] = { 1, 0, left, 0, 1, top };
    if (matrix) {
        m[0] = matrix[0]; m[1] = matrix[1]; m[2] = matrix[2] + left;
        m[3] = matrix[3]; m[4] = matrix[4]; m[5] = matrix[5] + top;
    }
    for (int k = 0; k < 6; k++)
        if (!isfinite(m[k]) || !isfinite(alpha)) return true;
    int a255 = (int)lroundf(alpha * 255.0f);
    if (a255 < 0) a255 = 0;
    if (a255 > 255) a255 = 255;
    int ni = skia_node_entry(a[0].j);
    float cl[4] = { a[5].f, a[6].f, a[7].f, a[8].f };
    bool has_cl = a[9].z;
    if (!skia_nodes[ni].props_valid ||
        memcmp(skia_nodes[ni].props_m, m, sizeof(m)) ||
        skia_nodes[ni].props_alpha != a255 ||
        skia_nodes[ni].props_has_cl != has_cl ||
        (has_cl && memcmp(skia_nodes[ni].props_cl, cl, sizeof(cl)))) {
        skia_nodes[ni].props_seq++;
        SK.cum_props_updates++;
    }
    memcpy(skia_nodes[ni].props_m, m, sizeof(m));
    skia_nodes[ni].props_alpha = a255;
    memcpy(skia_nodes[ni].props_cl, cl, sizeof(cl));
    skia_nodes[ni].props_has_cl = has_cl;
    skia_nodes[ni].props_valid = true;
    return true;
}
NAT(G_gpuSkiaNativeFailed)
{
    (void)self; (void)ret; (void)a;
    if (&skb_session_latch_fallback)
        skb_session_latch_fallback(SKB_LATCH_NATIVE_MISSING);
    tl_log_line("gpu-skia: native 缺失/异常，锁存降级 gpu-comp"
                "（Java 安全包装报告，本帧起走留底，gpu-comp 失败再降 CPU）");
    return true;
}
NAT(G_gpuHuskDraw)
{
    (void)self; (void)ret;
    gpu_count_husk_draw(a[0].i, a[1].i);
    return true;
}
/* W23: husk.GpuCount.isScreenCanvas(canvas) -> boolean。overlay
 * Canvas.isHardwareAccelerated() 只报这个结果：屏幕位图画布且
 * GL 合成器就绪才 true，Compose 才把根图层交给 drawRenderNode。 */
NAT(G_gpuIsScreenCanvas)
{
    (void)self;
    *ret = Ii(gpu_comp_is_screen_canvas(H(gcanvas, 0)) ? 1 : 0);
    return true;
}
/* W22/W23: husk.GpuCount.gpuDraw(canvas, bitmap, nodeId,
 * generation, x, y, alpha, w, h, javaReason, hwCanvas) -> boolean
 * handled (skip CPU blit)。javaReason != 0 表示 Java 侧已判定
 * 不合格（变换/效果/层 Paint 等），native 只计数并回退；
 * hwCanvas 只作根/嵌套/离屏诊断分流。 */
NAT(G_gpuDraw)
{
    (void)self;
    bool handled = gpu_comp_try_layer(H(gcanvas, 0), H(gbitmap, 1),
                                      a[2].j, a[3].i, a[4].f, a[5].f,
                                      a[6].f, a[7].i, a[8].i, a[9].i,
                                      a[10].i);
    /* W28：图层内容已由 skiaDraw 以 drawPicture/位图入画记录
     * （或记 unsup），gpuDraw 只负责留底合成，不再重复计数。 */
    if (handled && H(gcanvas, 0)) bm_touch(H(gcanvas, 0)->bm); /* W27 */
    *ret = Ii(handled ? 1 : 0);
    return true;
}
dvm_native_fn tl_gpu_count_native(const char *name, const char *sig);
dvm_native_fn tl_gpu_count_native(const char *name, const char *sig)
{
    if (!strcmp(name, "beginRecording") && !strcmp(sig, "(II)V"))
        return G_gpuBeginRecording;
    if (!strcmp(name, "beginRecording") && !strcmp(sig, "(JJII)V"))
        return G_gpuNodeBegin;
    if (!strcmp(name, "endRecording") && !strcmp(sig, "(JIJ)V"))
        return G_gpuNodeEnd;
    if (!strcmp(name, "discardNode") && !strcmp(sig, "(J)V"))
        return G_gpuNodeDiscard;
    if (!strcmp(name, "nodeBitmap") && !strcmp(sig, "(JIJ)V"))
        return G_gpuNodeBitmap;
    /* W31 修 W30 真机崩溃：Java 签名 (JJIJFF[FFFFFZFI)Z
     * （canvas J, nodeId J, generation I, bitmap J, left/top FF,
     * matrix [F, clip FFFF, hasClip Z, alpha F, reasonBits I）；
     * W30 注册表误写多一个 J（generation 前多 J），dvm 查无
     * native 抛 UnsatisfiedLinkError 杀主线程。逐字符对齐 dex，
     * check-native-registry.py 自动核对防再漏。 */
    if (!strcmp(name, "skiaDraw") &&
        !strcmp(sig, "(JJIJFF[FFFFFZFI)Z"))
        return G_gpuSkiaDraw;
    if (!strcmp(name, "skiaNativeFailed") && !strcmp(sig, "()V"))
        return G_gpuSkiaNativeFailed;
    if (!strcmp(name, "nodeProps") &&
        !strcmp(sig, "(J[FFFFFFFFZ)V"))
        return G_gpuNodeProps;
    if (!strcmp(name, "huskDraw") && !strcmp(sig, "(II)V"))
        return G_gpuHuskDraw;
    if (!strcmp(name, "isScreenCanvas") && !strcmp(sig, "(J)Z"))
        return G_gpuIsScreenCanvas;
    if (!strcmp(name, "gpuDraw") && !strcmp(sig, "(JJJIFFFIIII)Z"))
        return G_gpuDraw;
    return NULL;
}

/* ---- text measuring: (String, int start, int end, int[] paint, long typeface, ...) */
NAT(G_txMeasure)
{
    (void)self;
    CFStringRef s = cfstr(a[0].l, a[1].i, a[2].i);
    const int32_t *p = paint_of(a[3].l);
    CTLineRef line = make_line(s, p, (gface *)(uintptr_t)a[4].j);
    *ret = Ff(line_width(line, p));
    CFRelease(line); CFRelease(s);
    return true;
}
/* (int[] paint, long typeface, float[] out: top ascent descent bottom leading) -> float spacing */
NAT(G_txMetrics)
{
    (void)self;
    const int32_t *p = paint_of(a[0].l);
    CTFontRef f = sized((gface *)(uintptr_t)a[1].j, pf(p, P_TEXTSIZE));
    float *o = arr_data(a[2].l);
    float asc = (float)CTFontGetAscent(f), desc = (float)CTFontGetDescent(f), lead = (float)CTFontGetLeading(f);
    CGRect bb = CTFontGetBoundingBox(f);
    if (o && arr_len(a[2].l) >= 5) {
        o[0] = -(float)fmax(bb.origin.y + bb.size.height, asc);
        o[1] = -asc; o[2] = desc;
        o[3] = (float)fmax(-bb.origin.y, desc);
        o[4] = lead;
    }
    *ret = Ff(asc + desc + lead);
    CFRelease(f);
    return true;
}
/* (String, int start, int end, int[] paint, long typeface, int[] outRect) */
NAT(G_txBounds)
{
    (void)self; (void)ret;
    CFStringRef s = cfstr(a[0].l, a[1].i, a[2].i);
    const int32_t *p = paint_of(a[3].l);
    CTLineRef line = make_line(s, p, (gface *)(uintptr_t)a[4].j);
    int32_t *o = arr_data(a[5].l);
    if (o) {
        CGRect r = CTLineGetImageBounds(line, NULL);
        if (CGRectIsNull(r) || CGRectIsEmpty(r)) { o[0] = o[1] = o[2] = o[3] = 0; }
        else {
            float sx = pf(p, P_SCALEX) > 0 ? pf(p, P_SCALEX) : 1;
            o[0] = (int32_t)floor(r.origin.x * sx); o[2] = (int32_t)ceil((r.origin.x + r.size.width) * sx);
            o[1] = (int32_t)floor(-(r.origin.y + r.size.height)); o[3] = (int32_t)ceil(-r.origin.y);
        }
    }
    CFRelease(line); CFRelease(s);
    return true;
}
/* (String, int start, int end, float maxWidth, int[] paint, long typeface, boolean words) -> chars that fit */
NAT(G_txBreak)
{
    (void)self;
    CFStringRef s = cfstr(a[0].l, a[1].i, a[2].i);
    const int32_t *p = paint_of(a[4].l);
    CTFontRef f = sized((gface *)(uintptr_t)a[5].j, pf(p, P_TEXTSIZE));
    const void *k[] = { kCTFontAttributeName }; const void *v[] = { f };
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef as = CFAttributedStringCreate(NULL, s, attrs);
    CTTypesetterRef ts = CTTypesetterCreateWithAttributedString(as);
    float sx = pf(p, P_SCALEX) > 0 ? pf(p, P_SCALEX) : 1;
    double w = a[3].f / sx;
    CFIndex n = a[6].z ? CTTypesetterSuggestLineBreak(ts, 0, w) : CTTypesetterSuggestClusterBreak(ts, 0, w);
    *ret = Ii((int32_t)n);
    CFRelease(ts); CFRelease(as); CFRelease(attrs); CFRelease(s); CFRelease(f);
    return true;
}
/* (String, int start, int end, int[] paint, long typeface, float[] out) -> advances per UTF-16 unit */
NAT(G_txWidths)
{
    (void)self; (void)ret;
    CFStringRef s = cfstr(a[0].l, a[1].i, a[2].i);
    const int32_t *p = paint_of(a[3].l);
    float *o = arr_data(a[5].l);
    CFIndex n = CFStringGetLength(s);
    if (o && (CFIndex)arr_len(a[5].l) >= n) {
        CTLineRef line = make_line(s, p, (gface *)(uintptr_t)a[4].j);
        float sx = pf(p, P_SCALEX) > 0 ? pf(p, P_SCALEX) : 1;
        double prev = 0;
        for (CFIndex i = 0; i < n; i++) {
            double x = CTLineGetOffsetForStringIndex(line, i + 1, NULL);
            o[i] = (float)((x - prev) * sx);
            prev = x;
        }
        CFRelease(line);
    }
    CFRelease(s);
    return true;
}

/* ---- Typeface */
NAT(G_tfCreate) { (void)self; const char *fam = a[0].l ? tl_jni_string(a[0].l) : NULL; *ret = J((int64_t)(uintptr_t)face_family(fam, a[1].i)); return true; }
NAT(G_tfDefault) { (void)self; (void)a; *ret = J((int64_t)(uintptr_t)default_face()); return true; }
NAT(G_tfDerive)
{
    (void)self;
    gface *g = H(gface, 0);
    if (!g) g = default_face();
    int style = a[1].i, weight = a[2].i;
    *ret = J((int64_t)(uintptr_t)face_make(g->base, style, weight > 0 ? weight : ((style & 1) ? 700 : 400)));
    return true;
}
/* (byte[] data) -> long, 0 when it is not a font */
NAT(G_tfFromData)
{
    (void)self;
    uint8_t *d = arr_data(a[0].l); uint32_t n = arr_len(a[0].l);
    *ret = J(0);
    if (!d || !n) return true;
    CFDataRef data = CFDataCreate(NULL, d, n);
    CTFontDescriptorRef desc = CTFontManagerCreateFontDescriptorFromData(data);
    CFRelease(data);
    if (!desc) return true;
    CTFontRef f = CTFontCreateWithFontDescriptor(desc, 12, NULL);
    CFRelease(desc);
    gface *g = calloc(1, sizeof(*g));
    g->base = f; g->weight = 400;
    *ret = J((int64_t)(uintptr_t)g);
    return true;
}
NAT(G_tfWeight) { (void)self; gface *g = H(gface, 0); *ret = Ii(g ? g->weight : 400); return true; }

/* ---- shaders */
static gshader *grad_shader(int kind, jobj *colors, jobj *pos, int tile)
{
    int n = (int)arr_len(colors);
    const float *p = pos && (int)arr_len(pos) >= n ? arr_data(pos) : NULL;
    return shader_new(kind, arr_data(colors), p, n, tile);
}
/* (x0, y0, x1, y1, int[] colors, float[] pos, int tile) */
NAT(G_shLinear)
{
    (void)self;
    gshader *s = grad_shader(SH_LINEAR, a[4].l, a[5].l, a[6].i);
    s->x0 = a[0].f; s->y0 = a[1].f; s->x1 = a[2].f; s->y1 = a[3].f;
    *ret = J((int64_t)(uintptr_t)s);
    return true;
}
/* (cx, cy, r, int[] colors, float[] pos, int tile) */
NAT(G_shRadial)
{
    (void)self;
    gshader *s = grad_shader(SH_RADIAL, a[3].l, a[4].l, a[5].i);
    s->x0 = a[0].f; s->y0 = a[1].f; s->r = a[2].f;
    *ret = J((int64_t)(uintptr_t)s);
    return true;
}
/* (cx, cy, int[] colors, float[] pos) */
NAT(G_shSweep)
{
    (void)self;
    gshader *s = grad_shader(SH_SWEEP, a[2].l, a[3].l, 0);
    s->x0 = a[0].f; s->y0 = a[1].f;
    *ret = J((int64_t)(uintptr_t)s);
    return true;
}
/* (long bm, int tile) */
NAT(G_shBitmap)
{
    (void)self;
    gbitmap *b = H(gbitmap, 0);
    gshader *s = calloc(1, sizeof(*s));
    s->kind = SH_BITMAP; s->tile = a[1].i; s->local = CGAffineTransformIdentity;
    if (b) { s->image = bm_image(b); s->iw = b->w; s->ih = b->h;
        /* W27 快照像素拷贝（影子开时；bm_image 已 materialize） */
        if (atomic_load(&skia_shadow_enabled) &&
            (int64_t)b->w * b->h <= (64ll << 20) / 4) {
            s->snap_px = malloc((size_t)b->w * (size_t)b->h * 4);
            if (s->snap_px) {
                for (int y = 0; y < b->h; y++)
                    memcpy(s->snap_px + (size_t)y * (size_t)b->w * 4,
                           b->px + (size_t)y * b->stride,
                           (size_t)b->w * 4);
                s->snap_id = sk_next_bitmap_id();
            }
        }
    }
    *ret = J((int64_t)(uintptr_t)s);
    return true;
}
NAT(G_shMatrix)
{
    (void)self; (void)ret;
    gshader *s = H(gshader, 0); float *m = arr_data(a[1].l);
    if (s) s->local = m ? CGAffineTransformMake(m[0], m[3], m[1], m[4], m[2], m[5]) : CGAffineTransformIdentity;
    return true;
}
NAT(G_shFree)
{
    (void)self; (void)ret;
    gshader *s = H(gshader, 0);
    if (!s) return true;
    if (s->grad) CGGradientRelease(s->grad);
    if (s->image) CGImageRelease(s->image);
    if (s->snap_px && &skb_bitmap_forget)
        skb_bitmap_forget(s->snap_id); /* W27 逐出快照缓存 */
    free(s->snap_px);
    free(s->colors); free(s->pos); free(s);
    return true;
}

/* ---- Path queries: (float[] path, int n, ...) */
NAT(G_pathBounds)
{
    (void)self; (void)ret;
    float *f = arr_data(a[0].l), *o = arr_data(a[2].l);
    if (!f || !o) return true;
    CGPathRef p = build_path(f, a[1].i);
    CGRect r = CGPathIsEmpty(p) ? CGRectZero : CGPathGetPathBoundingBox(p);
    o[0] = (float)r.origin.x; o[1] = (float)r.origin.y; o[2] = (float)(r.origin.x + r.size.width); o[3] = (float)(r.origin.y + r.size.height);
    CGPathRelease(p);
    return true;
}
NAT(G_pathContains)
{
    (void)self;
    float *f = arr_data(a[0].l);
    *ret = Ii(0);
    if (!f) return true;
    CGPathRef p = build_path(f, a[1].i);
    *ret = Ii(CGPathContainsPoint(p, NULL, CGPointMake(a[3].f, a[4].f), a[2].i == 1));
    CGPathRelease(p);
    return true;
}
/* (float[] path, int n, float[] out) -> length of the first contour, and out[0..1] its first point (for PathMeasure) */
NAT(G_pathLength)
{
    (void)self;
    float *f = arr_data(a[0].l);
    *ret = Ff(0);
    if (!f) return true;
    CGPathRef p = build_path(f, a[1].i);
    /* flatten by dashing-free stroke approximation: sample the path's elements */
    __block struct st { CGPoint last, first; double len; bool started; } st = { 0 };
    CGPathApplyWithBlock(p, ^(const CGPathElement *e) {
        CGPoint *pt = e->points;
        switch (e->type) {
        case kCGPathElementMoveToPoint: if (!st.started) { st.first = pt[0]; st.started = true; } st.last = pt[0]; break;
        case kCGPathElementAddLineToPoint: st.len += hypot(pt[0].x - st.last.x, pt[0].y - st.last.y); st.last = pt[0]; break;
        case kCGPathElementAddQuadCurveToPoint: case kCGPathElementAddCurveToPoint: {
            int np = e->type == kCGPathElementAddQuadCurveToPoint ? 2 : 3;
            CGPoint p0 = st.last, prev = p0;
            for (int i = 1; i <= 16; i++) {
                double t = i / 16.0, u = 1 - t; CGPoint q;
                if (np == 2) { q.x = u * u * p0.x + 2 * u * t * pt[0].x + t * t * pt[1].x; q.y = u * u * p0.y + 2 * u * t * pt[0].y + t * t * pt[1].y; }
                else { q.x = u * u * u * p0.x + 3 * u * u * t * pt[0].x + 3 * u * t * t * pt[1].x + t * t * t * pt[2].x; q.y = u * u * u * p0.y + 3 * u * u * t * pt[0].y + 3 * u * t * t * pt[1].y + t * t * t * pt[2].y; }
                st.len += hypot(q.x - prev.x, q.y - prev.y); prev = q;
            }
            st.last = pt[np - 1]; break; }
        case kCGPathElementCloseSubpath: st.len += hypot(st.first.x - st.last.x, st.first.y - st.last.y); st.last = st.first; break;
        }
    });
    *ret = Ff((float)st.len);
    CGPathRelease(p);
    return true;
}

/* ================================================================== the frame on screen */

static struct {
    pthread_mutex_t lock;
    uint8_t *px; int w, h;          /* the latest frame the view system drew */
    /* W18: rows of px that changed since the GL thread last took a frame
     * (union over presents it has not taken yet; empty when band_y1 <=
     * band_y0). The GL texture holds px as of the last take, so uploading
     * exactly this band brings it current -- no dirty rect ever reaches
     * native code (ViewRoot redraws the whole tree into one bitmap and
     * present() gets only the bitmap), so the band is found by comparing
     * rows here. Scrolling changes nearly every row and stays a full
     * upload; a small change (spinner, caret, one row) copies and uploads
     * only its band instead of the whole 1320x2868 frame. */
    int band_y0, band_y1;
    int last_band_rows; /* scroll: skip row diff, copy full */
    int skip_streak;    /* re-measure band every 30 frames */
    uint64_t seq;                   /* 本 CPU 帧的 present 序号（与 GPU 帧同计数器） */
    atomic_bool fresh;
    atomic_bool any;
} S = { .lock = PTHREAD_MUTEX_INITIALIZER };

/* CPU/GPU 帧共用 present 序号：GL 同轮取到两帧时画序号大的，
 * 旧 CPU 帧不再盖掉新 GPU 帧造成一帧倒退。 */

static int64_t perf_now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000ll + ts.tv_nsec;
}

/* husk.Native.present(long bitmap): the window's views, drawn; the GL thread puts them on screen. */
/* W34 present 心跳：entry/exit 计数与时刻，status 行据此
 * 区分 Java 卡在 present 内还是 present 之间。 */
static bool present_ret(bool v)
{
    atomic_store(&present_last_exit_ms, wd_now_ms());
    atomic_fetch_add(&present_exit_count, 1);
    return v;
}
NAT(G_present)
{
    (void)self; (void)ret;
    gbitmap *b = H(gbitmap, 0);
    uint64_t seq = atomic_fetch_add(&present_seq_counter, 1) + 1;
    {
        /* W34 看门狗簿记：present 流中断 >2s 后 resume，
         * 流起点重记，present 领先时钟不跨静态累积。 */
        long entry_ms = wd_now_ms();
        long prev_entry_ms = atomic_load(&present_last_entry_ms);
        if (!prev_entry_ms || entry_ms - prev_entry_ms > 2000)
            atomic_store(&present_stream_since_ms, entry_ms);
        atomic_store(&present_last_entry_ms, entry_ms);
    }
    atomic_fetch_add(&present_entry_count, 1);
    /* W34 present 路驱动看门狗（250ms 节流）：Java 还在
     * present 而 GL 不取帧时，即使看门狗线程/Swift poll
     * 都失效，本路也能锁存降级；判定 try_lock 不阻塞。 */
    {
        static atomic_long last_present_eval_ms;
        long now_ms = wd_now_ms();
        long last = atomic_load(&last_present_eval_ms);
        if (now_ms - last >= 250 &&
            atomic_compare_exchange_strong(&last_present_eval_ms,
                                           &last, now_ms))
            tl_skia_watchdog_external_tick("present");
    }
    if (!b) {
        gpu_comp_discard_pending(); /* W22: 无窗口帧清 GPU 待合成帧 */
        pthread_mutex_lock(&S.lock);
        S.seq = seq;
        pthread_mutex_unlock(&S.lock);
        atomic_store(&S.any, false); atomic_store(&S.fresh, true); return present_ret(true);
    }
    int64_t t0 = perf_now_ns();
    /* gpu-cat window clock is mach_absolute_time based;
     * present_ns must use the same clock or the category
     * denominator is garbage (windowMs huge, shares 0). */
    int64_t gt0 = gpu_count_now_ns();
    /* W28：Skia 完整帧发布上屏则抑制本帧 gpu-comp/CPU 发布
     * （留底条目丢弃不重构，S.px/ov 纹理保持上一 CPU 帧同步，
     * 后续 CPU 帧 band diff 仍正确）；否则原路径不变。 */
    if (skia_present_decide(b, seq)) {
        gpu_comp_discard_frame_for_skia(b);
        gpu_count_present(b->w, b->h, 0, gt0);
        atomic_store(&S.any, true);
        return present_ret(true);
    }
    bool full = false;
    int band_rows = 0;
    /* W22 路线 A：本帧有 GPU 图层时发布分段合成帧，跳过整帧拷贝；
     * GL 线程取帧上传变化段/图层并按序合成。无图层/回退时走原路径
     * （gpu_comp_present 内部已把未发布条目重构回共享位图）。 */
    /* W36: direct frame materialized to the screen bitmap has no
     * gpu-comp segments; present it via the CPU copy path. */
    if (!SK.fallback_cpu_once && gpu_comp_present(b, &band_rows, seq)) {
        gpu_count_present(b->w, b->h, band_rows, gt0);
        atomic_store(&S.any, true);
        /* 不置 S.fresh：基础纹理不是本帧，GL 走 gpu 帧取帧路径 */
        static uint64_t g_frames, g_band_rows;
        static int64_t g_ns;
        g_frames++;
        g_band_rows += (uint64_t)band_rows;
        g_ns += perf_now_ns() - t0;
        if (g_frames >= 60) { /* W23: 短测可达 */
            tl_log_line("perf: present-gpu %llu frames avg %.2fms band %llu/%d rows",
                        (unsigned long long)g_frames,
                        (double)g_ns / (double)g_frames / 1e6,
                        (unsigned long long)(g_band_rows / g_frames), b->h);
            g_frames = g_band_rows = 0;
            g_ns = 0;
        }
        return present_ret(true);
    }
    bm_materialize(b); /* W24: CPU 帧拷贝读像素，先真写懒 erase */
    pthread_mutex_lock(&S.lock);
    if (S.px && S.w == b->w && S.h == b->h &&
        b->stride == (size_t)b->w * 4 &&
        S.last_band_rows > b->h / 3 && S.skip_streak < 30) {
        /* Scrolling: row-diff memcmp of the whole frame plus
         * band memcpy moves more bytes on the Java main
         * thread than one full memcpy (band was >1/3 of the
         * frame). Copy full, upload full; content identical. */
        memcpy(S.px, b->px, b->stride * (size_t)b->h);
        S.band_y0 = 0; S.band_y1 = b->h;
        full = true;
        band_rows = b->h;
        S.skip_streak++;
        static uint64_t skip_diff;
        skip_diff++;
        if (skip_diff % 240 == 0)
            tl_log_line("perf: present-skipdiff %llu frames src=0a894934",
                        (unsigned long long)skip_diff);
    } else if (S.w != b->w || S.h != b->h || !S.px || b->stride != (size_t)b->w * 4) {
        /* First frame, a resize, or an unexpected stride: whole frame. */
        if (S.w != b->w || S.h != b->h || !S.px) {
            free(S.px);
            S.px = malloc(b->stride * (size_t)b->h);
            S.w = b->w; S.h = b->h;
        }
        if (!S.px) {
            S.seq = seq;
            pthread_mutex_unlock(&S.lock);
            atomic_store(&S.any, false);
            atomic_store(&S.fresh, true);
            return present_ret(true);
        }
        memcpy(S.px, b->px, b->stride * (size_t)b->h);
        S.band_y0 = 0; S.band_y1 = b->h;
        full = true;
        band_rows = b->h;
    } else {
        /* Row diff against the frame the GL thread will upload from:
         * copy only the changed band, and widen the pending band so
         * presents the GL thread has not taken yet are not lost. */
        size_t stride = b->stride;
        int y0 = b->h, y1 = 0;
        for (int y = 0; y < b->h; y++) {
            if (memcmp(S.px + (size_t)y * stride, b->px + (size_t)y * stride, stride)) {
                if (y < y0) y0 = y;
                y1 = y + 1;
            }
        }
        if (y1 > y0) {
            memcpy(S.px + (size_t)y0 * stride, b->px + (size_t)y0 * stride,
                   (size_t)(y1 - y0) * stride);
            if (S.band_y1 <= S.band_y0) { S.band_y0 = y0; S.band_y1 = y1; }
            else {
                if (y0 < S.band_y0) S.band_y0 = y0;
                if (y1 > S.band_y1) S.band_y1 = y1;
            }
            band_rows = y1 - y0;
        }
    }
    S.seq = seq;
    if (!full || S.skip_streak >= 30) {
        /* diff-measured band (or full for resize): trust it */
        S.last_band_rows = band_rows;
        S.skip_streak = 0;
    }
    pthread_mutex_unlock(&S.lock);
    /* W20: frame boundary for GPU route counting; t0 is present entry,
     * so present diff/copy itself stays out of the raster window. */
    gpu_count_present(b->w, b->h, band_rows, gt0);
    atomic_store(&S.any, true);
    atomic_store(&S.fresh, true);
    /* W18 perf: where the frame time goes, from the device log. Present
     * runs on the Java main thread, so its diff+copy is serial with the
     * next frame's drawing; band rows say how much of the frame moved. */
    static uint64_t n_frames, n_full, n_band_rows;
    static int64_t n_ns;
    n_frames++; n_full += full ? 1 : 0; n_band_rows += (uint64_t)band_rows;
    n_ns += perf_now_ns() - t0;
    if (n_frames >= 240) {
        tl_log_line("perf: present %llu frames avg %.2fms band %llu/%d rows full %llu",
                    (unsigned long long)n_frames,
                    (double)n_ns / (double)n_frames / 1e6,
                    (unsigned long long)(n_band_rows / n_frames), b->h,
                    (unsigned long long)n_full);
        n_frames = n_full = n_band_rows = 0;
        n_ns = 0;
    }
    return present_ret(true);
}

/* For the GL thread: when there is a new frame, its pixels (locked until
 * tl_ui_frame_done) and the changed-row band since the last take. */
bool tl_ui_frame_take(const uint8_t **px, int *w, int *h, bool *any,
                      int *band_y0, int *band_y1, uint64_t *seq)
{
    if (!atomic_exchange(&S.fresh, false)) return false;
    pthread_mutex_lock(&S.lock);
    *px = S.px; *w = S.w; *h = S.h; *any = atomic_load(&S.any);
    *band_y0 = S.band_y0; *band_y1 = S.band_y1;
    *seq = S.seq;
    S.band_y0 = S.band_y1 = 0;
    return true;
}
void tl_ui_frame_done(void) { pthread_mutex_unlock(&S.lock); }
bool tl_ui_has_frame(void) { return atomic_load(&S.any); }

static const struct { const char *name, *sig; dvm_native_fn fn; } k_gfx[] = {
    { "bmNew", "(II)J", G_bmNew },
    { "bmFree", "(J)V", G_bmFree },
    { "bmErase", "(JI)V", G_bmErase },
    { "bmGetPixel", "(JII)I", G_bmGetPixel },
    { "bmSetPixel", "(JIII)V", G_bmSetPixel },
    { "bmPixels", "(J[IIIIIIIZ)V", G_bmPixels },
    { "bmRaw", "(JJZ)V", G_bmRaw },
    { "bmAddress", "(J)J", G_bmAddress },
    { "bmDecode", "([BIII[IZ)J", G_bmDecode },
    { "bmCompress", "(JII)[B", G_bmCompress },
    { "bmCopy", "(JIIII[FZ)J", G_bmCopy },
    { "cvNew", "(J)J", G_cvNew },
    { "cvFree", "(J)V", G_cvFree },
    { "cvSave", "(J)I", G_cvSave },
    { "cvSaveLayer", "(JFFFFI)I", G_cvSaveLayer }, { "cvSaveLayerMode", "(JFFFFII)I", G_cvSaveLayerMode },
    { "cvRestore", "(J)V", G_cvRestore },
    { "cvRestoreTo", "(JI)V", G_cvRestoreTo },
    { "cvSaveCount", "(J)I", G_cvSaveCount },
    { "cvMatrix", "(J[FZ)V", G_cvMatrix },
    { "cvGetMatrix", "(J[F)V", G_cvGetMatrix },
    { "cvClipRect", "(JFFFFI)Z", G_cvClipRect },
    { "cvClipPath", "(J[FIII)Z", G_cvClipPath },
    { "cvClipBounds", "(J[I)Z", G_cvClipBounds },
    { "cvDrawColor", "(JII)V", G_cvDrawColor },
    { "cvDrawRect", "(JFFFF[IJ)V", G_cvDrawRect },
    { "cvDrawRRect", "(JFFFFFF[IJ)V", G_cvDrawRRect },
    { "cvDrawOval", "(JFFFF[IJ)V", G_cvDrawOval },
    { "cvDrawArc", "(JFFFFFFZ[IJ)V", G_cvDrawArc },
    { "cvDrawPath", "(J[FII[IJ)V", G_cvDrawPath },
    { "cvDrawLines", "(J[FII[IJZ)V", G_cvDrawLines },
    { "cvDrawBitmap", "(JJFFFFFFFF[I)V", G_cvDrawBitmap },
    { "cvDrawBitmapM", "(JJ[F[I)V", G_cvDrawBitmapM },
    { "cvDrawText", "(JLjava/lang/String;IIFF[IJJ)V", G_cvDrawText },
    { "txMeasure", "(Ljava/lang/String;II[IJ)F", G_txMeasure },
    { "txMetrics", "([IJ[F)F", G_txMetrics },
    { "txBounds", "(Ljava/lang/String;II[IJ[I)V", G_txBounds },
    { "txBreak", "(Ljava/lang/String;IIF[IJZ)I", G_txBreak },
    { "txWidths", "(Ljava/lang/String;II[IJ[F)V", G_txWidths },
    { "tfCreate", "(Ljava/lang/String;I)J", G_tfCreate },
    { "tfDefault", "()J", G_tfDefault },
    { "tfDerive", "(JII)J", G_tfDerive },
    { "tfFromData", "([B)J", G_tfFromData },
    { "tfWeight", "(J)I", G_tfWeight },
    { "shLinear", "(FFFF[I[FI)J", G_shLinear },
    { "shRadial", "(FFF[I[FI)J", G_shRadial },
    { "shSweep", "(FF[I[F)J", G_shSweep },
    { "shBitmap", "(JI)J", G_shBitmap },
    { "shMatrix", "(J[F)V", G_shMatrix },
    { "shFree", "(J)V", G_shFree },
    { "pathBounds", "([FI[F)V", G_pathBounds },
    { "pathContains", "([FIIFF)Z", G_pathContains },
    { "pathLength", "([FI[F)F", G_pathLength },
    { "present", "(J)V", G_present },
    { NULL, NULL, NULL },
};

dvm_native_fn tl_gfx_native(const char *name, const char *sig);
dvm_native_fn tl_gfx_native(const char *name, const char *sig)
{
    for (int i = 0; k_gfx[i].name; i++) if (!strcmp(k_gfx[i].name, name) && !strcmp(k_gfx[i].sig, sig)) return k_gfx[i].fn;
    return NULL;
}
