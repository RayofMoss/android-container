/* skia-bridge.cpp — Skia 阶段 2 整合实现（W28 第三批 2.4，只链进模板）
 *
 * 两后端共用同一份会话/阶梯/队列/计数逻辑，只在录制与回放处分叉：
 *   - 默认 stub：无 Skia 头文件即可编译跑通队列/锁存/计数（本机自检）。
 *     stub picture 只记命令数+校验和，不做真光栅，计时不代表 GPU 性能。
 *   - SKB_REAL_SKIA：真 Skia（SkPictureRecorder 录制、Ganesh GL 回放、
 *     CPU raster 供 2.1 对照）。需 -I skia-src 并链 libskia.a（整库未编，
 *     骨架期只做语法检查，见 Makefile real-syntax 目标）。
 *
 * Paint 槽位序与 Path op 序逐字对齐主线 husk-tl-dvm-graphics.c
 * （P_* 枚举 :305、OP_* 枚举与 build_path 参数个数 :986 起），整合时
 * 若主线枚举变动，本文件须同步——这是 C ABI 契约的一部分。
 */
#include "skia-bridge.h"

#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <list>
#include <map>
#include <unordered_map>
#include <mutex>
#include <pthread.h>
#include <pthread/qos.h>
#include <new>
#include <thread>
#include <utility>
#include <vector>

#ifdef SKB_REAL_SKIA
#include "include/core/SkCanvas.h"
#include "include/core/SkColorFilter.h"
#include "include/core/SkImage.h"
#include "include/core/SkImageInfo.h"
#include "include/core/SkMatrix.h"
#include "include/core/SkPaint.h"
#include "include/core/SkPath.h"
#include "include/core/SkPathBuilder.h"
#include "include/core/SkPicture.h"
#include "include/core/SkPictureRecorder.h"
#include "include/core/SkRRect.h"
#include "include/core/SkRect.h"
#include "include/core/SkSamplingOptions.h"
#include "include/core/SkShader.h"
#include "include/core/SkSurface.h"
#include "include/core/SkTextBlob.h"
#include "include/core/SkFont.h"
#include "include/core/SkTypeface.h"
#include "include/effects/SkGradient.h"
#include "include/effects/SkImageFilters.h"
#include "include/ports/SkTypeface_mac.h"
#include "include/gpu/ganesh/GrBackendSurface.h"
#include "include/gpu/ganesh/GrContextOptions.h"
#include "include/gpu/ganesh/GrDirectContext.h"
#include "include/gpu/ganesh/SkSurfaceGanesh.h"
#include "include/gpu/ganesh/gl/GrGLAssembleInterface.h"
#include "include/gpu/ganesh/gl/GrGLBackendSurface.h"
#include "include/gpu/ganesh/gl/GrGLDirectContext.h"
#include "include/gpu/ganesh/gl/GrGLInterface.h"
#endif

namespace {

using Clock = std::chrono::steady_clock;
uint64_t now_ns() {
    return (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(
               Clock::now().time_since_epoch()).count();
}

/* Paint 槽位（主线 P_* 序） */
enum {
    P_COLOR, P_STYLE, P_STROKE, P_FLAGS, P_CAP, P_JOIN, P_TEXTSIZE, P_ALIGN,
    P_MITER, P_SHRAD, P_SHDX, P_SHDY, P_SHCOL, P_SCALEX, P_SKEWX, P_LSPACE,
    P_XFER, P_CFCOLOR, P_CFMODE, P_ALPHA
};
[[maybe_unused]] float paint_f(const int32_t *p, int slot) {
    float f; std::memcpy(&f, &p[slot], 4); return f;
}
/* Path op（主线 OP_* 序） */
enum {
    OP_MOVE, OP_LINE, OP_QUAD, OP_CUBIC, OP_CLOSE, OP_ARC, OP_RECT, OP_OVAL,
    OP_RRECT, OP_TRANSFORM, OP_RMOVE, OP_RLINE, OP_RQUAD, OP_RCUBIC, OP_RRECT8
};

constexpr uint32_t kGLRGBA8 = 0x8058; /* GL_RGBA8 */

struct Session {
    std::mutex mu;
    std::condition_variable cv_present; /* W40: GL wait, no 120Hz poll */
    bool inited = false;
    skb_session_config cfg{};
    skb_mode mode = SKB_MODE_CPU;
    skb_latch_reason latch = SKB_LATCH_NONE;
    bool gl_ready = false;
    /* present 队列深度 1 */
    skb_picture *queued = nullptr;
    /* W33: latch 时排队的待释放 picture（锁外 drain，绝不在
     * S().mu 内析构 picture；W32 单槽 deferred_drop 在第二次
     * latch 时会在持锁状态 unref 且只在 shutdown 清理）。 */
    skb_picture *deferred_drop[4] = {};
    int n_deferred_drop = 0;
    uint64_t queued_seq = 0;
    bool has_queued = false;
    /* W33 看门狗心跳（原子，watchdog 线程无锁读；会话重置） */
    std::atomic<uint64_t> a_submitted{0}, a_taken{0}, a_replayed{0};
    std::atomic<uint64_t> a_last_submit_ns{0}, a_last_take_ns{0};
    std::atomic<uint64_t> a_last_replay_start_ns{0};
    std::atomic<uint64_t> a_last_replay_end_ns{0};
    std::atomic<bool> a_replay_in_progress{false};
    std::atomic<uint64_t> a_guard_checked{0}, a_guard_bad{0};
    std::atomic<uint64_t> a_guard_fail{0}, a_guard_timeout{0};
    std::atomic<uint64_t> a_guard_busy{0}, a_guard_raster_ns{0};
    std::atomic<uint64_t> a_guard_start_ns{0};
    std::atomic<bool> a_guard_busy_now{false};
    /* W33 二轮 B1: 在途状态（看门狗判定口径，取代累积计数比较）。
     * queued_since: 队列由空变非空时刻（latest-wins 覆盖不刷新，
     * GL 不取帧时年龄持续增长；take/latch/shutdown 清零）。
     * taken_pending: GL 已取未决帧（take 置位，replay 返回或
     * 仲裁/底图丢弃经 skb_present_resolved 清零）。累积计数
     * submitted/taken/replayed 口径不对齐（仲裁丢弃进 taken
     * 不进 replayed、覆盖/latch 丢帧残留 submitted>taken），
     * 只作日志 proof，不再作判定。 */
    std::atomic<uint64_t> a_queued_since_ns{0};
    std::atomic<uint64_t> a_taken_pending_since_ns{0};
    std::atomic<uint64_t> a_taken_pending_seq{0};
    /* W34 面包屑原子：队列深度/seq、take 调用、覆盖陈旧队列、
     * 紧急（try_lock 失败）锁存次数、锁存原因镜像。 */
    std::atomic<uint64_t> a_queue_depth{0}, a_queued_seq{0};
    std::atomic<uint64_t> a_take_calls{0}, a_submit_stale{0};
    std::atomic<uint64_t> a_emergency_latches{0};
    std::atomic<int> a_latch_reason{0};
    uint64_t last_seq = 0;      /* 已提交或已呈现的最大 seq */
    bool has_last_seq = false;
    int consecutive_taints = 0;
    skb_stats st{};
    /* W32 hot-path atomics: note_op/unsupported/mode reads no longer
     * take S().mu per canvas op (Java main-thread recording). */
    std::atomic<uint64_t> a_op_count[SKB_OP_COUNT]{};
    std::atomic<uint64_t> a_op_area[SKB_OP_COUNT]{};
    std::atomic<uint64_t> a_unsupported[16]{};
    std::atomic<uint64_t> a_sup[3]{};
    std::atomic<uint64_t> a_layer_reason[4]{};
    std::atomic<int> a_mode{0};
    std::atomic<bool> a_gl_ready{false};
    std::atomic<bool> a_inited{false};
    /* stub 测试钩子 */
    bool force_replay_fail = false;
    bool force_gl_init_fail = false;
};
/* W33: leaked process-lifetime singletons -- the detached guard
 * thread waits on G().cv_work forever, so static destructors
 * (mutex/condvar) at exit would hang process teardown. */
Session &S() { static Session *s = new Session(); return *s; }

/* W45: op diag counters batch thread-locally and merge into
 * the session atomics when a recorder is pooled (finish /
 * abandon, ~14x/frame) instead of two atomic fetch_add per
 * canvas op (~207 ops/frame on the Java main thread). Stats
 * readers see counts at most one picture late; totals are
 * identical. Recording happens on the Java thread; a thread
 * that records but never finishes keeps its counts local
 * (diag only). */
thread_local uint64_t tl_op_count[SKB_OP_COUNT] = {};
thread_local uint64_t tl_op_area[SKB_OP_COUNT] = {};
void note_op_flush() {
    for (int i = 0; i < SKB_OP_COUNT; i++) {
        if (tl_op_count[i]) {
            S().a_op_count[i].fetch_add(tl_op_count[i],
                                        std::memory_order_relaxed);
            tl_op_count[i] = 0;
        }
        if (tl_op_area[i]) {
            S().a_op_area[i].fetch_add(tl_op_area[i],
                                       std::memory_order_relaxed);
            tl_op_area[i] = 0;
        }
    }
}
void note_op(skb_op_kind kind, double area_px) {
    if (kind < 0 || kind >= SKB_OP_COUNT) return;
    tl_op_count[kind]++;
    if (area_px > 0) tl_op_area[kind] += (uint64_t)area_px;
}
/* W34: a_mode 是录制/发布口径的权威镜像。紧急锁存（S().mu
 * 被占时）只降 a_mode，s.mode 可能暂时更高；sync 绝不把
 * a_mode 抬回去（gl_destroy/abandon 等路径会调 sync），
 * 而是把 s.mode 对账到低档。init/shutdown 显式 allow_raise
 * （新会话/关会话重新定版）。调用方持 S().mu。 */
void sync_mode_locked(bool allow_raise = false) {
    int cur = S().a_mode.load(std::memory_order_relaxed);
    int eff = (int)S().mode;
    if (!allow_raise && S().inited && cur < eff) {
        eff = cur;                 /* 紧急降级已生效，不抬回 */
        S().mode = (skb_mode)eff;
        S().gl_ready = false;
    } else {
        S().a_latch_reason.store((int)S().latch,
                                 std::memory_order_relaxed);
    }
    S().a_mode.store(eff, std::memory_order_relaxed);
    S().a_gl_ready.store(S().gl_ready && eff == SKB_MODE_SKIA,
                         std::memory_order_relaxed);
    S().a_inited.store(S().inited, std::memory_order_relaxed);
}
double rect_area(float l, float t, float r, float b) {
    double w = std::fabs((double)r - l), h = std::fabs((double)b - t);
    return w * h;
}

/* W27 2.2 SkImage 缓存：键 (bitmap_id, content_version, w, h)。
 * 未命中拷贝像素（RasterFromPixmapCopy），源之后改写/释放不
 * 影响已录 picture；命中零拷贝。上限 128 项 / 64MiB，LRU
 * 逐出计数；单图超上限 bypass 不入缓存（仍拷贝绘制）。
 * stub 后端跑同一套簿记（无真图），host 测试可验计数。 */
struct BmpCacheEntry {
    uint64_t version = 0;
    int w = 0, h = 0;
    size_t bytes = 0;
#ifdef SKB_REAL_SKIA
    sk_sp<SkImage> img;
#endif
};
struct BmpCache {
    std::mutex mu;
    /* W40: true LRU (list front = least recent) + hash index.
     * W39 eviction scanned all 1024 entries per insertion on the
     * Java recording thread; hit path also paid std::map tree
     * walks. Splice-to-back on hit is O(1). */
    std::list<std::pair<int64_t, BmpCacheEntry>> lru;
    std::unordered_map<int64_t,
        std::list<std::pair<int64_t, BmpCacheEntry>>::iterator> index;
    size_t bytes = 0;
};
BmpCache &BC() { static BmpCache *c = new BmpCache(); return *c; }
/* W41: large bitmaps (>2MiB) get their own small cache instead of
 * bypassing entirely. W40 device: 15 large draws copied 61MB
 * (composeBmp node-bitmap fallbacks, ~4MB each) with zero chance
 * of a hit; a static large node redrawn without re-recording now
 * hits, and large churn still cannot evict small icons (separate
 * pool, 4 entries / 32MiB). Version keying is identical, so a
 * re-recorded (version-bumped) bitmap can never hit stale. */
BmpCache &BC_large() { static BmpCache *c = new BmpCache(); return *c; }
constexpr size_t kBmpLargeMaxBytes = 128u << 20; /* manga pages ~13MiB each: 64MiB retained ~4, scrolling thrash */
constexpr size_t kBmpLargeMaxEntries = 16;
/* W40: W39 device (120 off) hit BOTH caps: 1024 entries /
 * 57MB, bmpEvict=306 bmpMiss=1349 bmpHit=1326 copy=135MB per
 * 1200 presents. Entries 1024->2048, bytes 64->96MiB. Large
 * bitmaps (>2MiB, e.g. full-screen node bitmaps whose version
 * bumps every erase) bypass insertion entirely: W39 (120 on)
 * copied 586MB of large bitmaps and one flood evicted 371
 * small entries (cache 444->150), destroying the hit rate for
 * icons that actually repeat. Bypass still copies pixels for
 * the recorded picture (lifetime), it just does not evict. */
constexpr size_t kBmpCacheMaxBytes = 96u << 20;
constexpr size_t kBmpCacheMaxEntries = 2048;
constexpr size_t kBmpCacheMaxEntryBytes = 2u << 20;

void stats_add(uint64_t skb_stats::*field, uint64_t delta = 1) {
    std::lock_guard<std::mutex> lk(S().mu);
    S().st.*field += delta;
}

/* W39 bounded saveLayer proof (recording-side atomics).
 * W40: direct (no isolation layer) / culled (offscreen skip)
 * proof. layerBoundedAreaMPx per present is the fill-rate
 * evidence: W39 was ~42-44 MPx/frame (~11x screen) even after
 * bounding, because ~23-30 node pictures each opened an
 * isolation layer averaging ~half the screen. */
std::atomic<uint64_t> g_layer_bounded{0}, g_layer_full{0};
std::atomic<uint64_t> g_layer_bounded_area{0}, g_layer_clip_area{0};
std::atomic<uint64_t> g_layer_direct{0}, g_layer_culled{0};
std::atomic<uint64_t> g_layer_direct_area{0};
std::atomic<uint64_t> g_bmp_bypass_large{0};
std::atomic<uint64_t> g_bmp_large_hit{0}; /* W41 */
std::atomic<uint64_t> g_gl_reset_skipped{0}, g_gl_clear_skipped{0};
/* FPS round: direct picture draws recorded without the
 * save/concat/clip/restore state ops (drawPicture matrix
 * form, clip merged or proven redundant). Device proof:
 * picFast/clipSkip in the diag line; state ops were ~75%
 * of recorded ops (save/restore/clip/matrix 101/134 per
 * frame) and Ganesh flush was 4-10ms of the 8.33ms slot. */
std::atomic<uint64_t> g_pic_fast{0}, g_clip_skip{0};
std::atomic<uint64_t> g_present_waits{0}, g_present_wait_wakes{0};
std::atomic<uint64_t> g_flush_max_ns{0}; /* W47 flush worst */
/* W40: set when non-Skia GL drew on the shared surface since
 * the last replay; replay then does a full resetContext.
 * Otherwise only render-target/texture/view state (what
 * makeCurrent/swap may touch) is reset, keeping Ganesh
 * program/blend/stencil caches warm across frames. */
std::atomic<bool> g_gl_external_dirty{true};

/* 取位图 SkImage（stub 返回 true 表示簿记通过）。失败（无像素/
 * 拷贝失败）返回 false，调用方记 unsupported 整帧回退。 */
bool bitmap_image(const skb_bitmap_ref *bmp
#ifdef SKB_REAL_SKIA
                  , sk_sp<SkImage> *out
#endif
                  ) {
    if (!bmp || bmp->w <= 0 || bmp->h <= 0) return false;
    size_t bytes = (size_t)bmp->w * (size_t)bmp->h * 4;
    /* W41: pool by size (see BC_large). */
    const bool large = bytes > kBmpCacheMaxEntryBytes;
    BmpCache &cache = large ? BC_large() : BC();
    const size_t max_bytes = large ? kBmpLargeMaxBytes
                                   : kBmpCacheMaxBytes;
    const size_t max_entries = large ? kBmpLargeMaxEntries
                                     : kBmpCacheMaxEntries;
    bool hit = false, inval = false;
    BmpCacheEntry inval_entry; /* W34 锁外析构 */
    {
        std::lock_guard<std::mutex> lk(cache.mu);
        auto it = cache.index.find(bmp->bitmap_id);
        if (it != cache.index.end() &&
            it->second->second.version == bmp->content_version &&
            it->second->second.w == bmp->w &&
            it->second->second.h == bmp->h) {
            /* W40 LRU touch: splice to back, O(1). */
            cache.lru.splice(cache.lru.end(), cache.lru, it->second);
#ifdef SKB_REAL_SKIA
            *out = it->second->second.img;
#endif
            hit = true;
        } else if (it != cache.index.end()) {
            /* 身份同、版本/尺寸变：旧图失效（防画旧图的核心计数） */
            cache.bytes -= it->second->second.bytes;
            inval_entry = std::move(it->second->second);
            cache.lru.erase(it->second);
            cache.index.erase(it);
            inval = true;
        }
    }
    inval_entry = BmpCacheEntry(); /* 锁外析构旧图 */
    /* 锁序纪律：持 BC 锁时不取 S 锁（W34 stats_snapshot 已去嵌套） */
    if (hit) {
        stats_add(&skb_stats::bmp_hit);
        if (large)
            g_bmp_large_hit.fetch_add(1, std::memory_order_relaxed);
        return true;
    }
    if (inval) stats_add(&skb_stats::bmp_inval);
    if (!bmp->premul_rgba) return false;
#ifdef SKB_REAL_SKIA
    SkImageInfo info = SkImageInfo::Make(bmp->w, bmp->h,
                                         kRGBA_8888_SkColorType,
                                         kPremul_SkAlphaType);
    SkPixmap pixmap(info, bmp->premul_rgba,
                    bmp->stride_bytes > 0 ? (size_t)bmp->stride_bytes
                                          : (size_t)bmp->w * 4);
    sk_sp<SkImage> img = SkImages::RasterFromPixmapCopy(pixmap);
    if (!img) return false;
    *out = img;
#endif
    stats_add(&skb_stats::bmp_miss);
    stats_add(&skb_stats::bmp_copy_bytes, bytes);
    if (bytes > (1u << 20))
        stats_add(&skb_stats::bmp_copy_large_bytes, bytes);
    if (large) {
        /* W41: large bitmaps insert into their own pool (see
         * BC_large); bmpBypassLarge now counts large-pool
         * insertions, bmpLargeHit the hits they buy. A single
         * bitmap over the large pool cap still bypasses. */
        g_bmp_bypass_large.fetch_add(1, std::memory_order_relaxed);
        if (bytes > kBmpLargeMaxBytes) {
            stats_add(&skb_stats::bmp_bypass);
            return true;
        }
    }
    uint64_t evicted = 0; uint64_t evicted_bytes = 0;
    /* W34: 被逐出条目的 SkImage 析构移到 BC.mu 外。 */
    std::vector<BmpCacheEntry> evicted_entries;
    {
        std::lock_guard<std::mutex> lk(cache.mu);
        auto old_it = cache.index.find(bmp->bitmap_id);
        if (old_it != cache.index.end()) {
            cache.bytes -= old_it->second->second.bytes;
            evicted_entries.push_back(std::move(old_it->second->second));
            cache.lru.erase(old_it->second);
            cache.index.erase(old_it);
        }
        while (!cache.lru.empty() &&
               (cache.bytes + bytes > max_bytes ||
                cache.lru.size() >= max_entries)) {
            auto lru = cache.lru.begin(); /* front = least recent */
            cache.bytes -= lru->second.bytes;
            evicted_bytes += lru->second.bytes;
            cache.index.erase(lru->first);
            evicted_entries.push_back(std::move(lru->second));
            cache.lru.erase(lru);
            evicted++;
        }
        BmpCacheEntry e;
        e.version = bmp->content_version; e.w = bmp->w; e.h = bmp->h;
        e.bytes = bytes;
#ifdef SKB_REAL_SKIA
        e.img = *out;
#endif
        cache.lru.emplace_back(bmp->bitmap_id, std::move(e));
        auto back = cache.lru.end(); --back;
        cache.index[bmp->bitmap_id] = back;
        cache.bytes += bytes;
    }
    if (evicted) {
        stats_add(&skb_stats::bmp_evict, evicted);
        stats_add(&skb_stats::bmp_evict_bytes, evicted_bytes);
    }
    evicted_entries.clear(); /* 锁外析构 */
    return true;
}

} /* namespace */

/* picture / recorder / gl 的实体定义（对外不透明） */
struct skb_picture {
    std::atomic<int> ref{1};
    int w = 0, h = 0;
    uint64_t op_count = 0;
    /* W40 isolation analysis (recording-side, see
     * rec_note_paint): needs_isolation = some op interacts
     * with the destination below the picture (blend !=
     * SRC_OVER, drawColor SRC not converted, saveLayer blend,
     * nested picture that itself needed isolation drawn
     * direct). Such pictures keep the W29 isolation layer.
     * covers_full_opaque = first op was an opaque erase
     * converted to a full-bounds SRC_OVER rect: replay may
     * skip the FBO clear and rasterize may skip the memset. */
    bool needs_isolation = false;
    bool covers_full_opaque = false;
#ifdef SKB_REAL_SKIA
    sk_sp<SkPicture> pic;
#else
    uint64_t checksum = 0;
#endif
};

struct skb_recorder {
    int w = 0, h = 0;
    bool tainted = false;
    bool needs_isolation = false;   /* W40, see skb_picture */
    bool covers_full_opaque = false;
    bool first_op_done = false;     /* erase conversion window */
    /* FPS round: save-kind stack (0=save, 1=saveLayer) so a
     * full-coverage proof never fires inside a group layer,
     * whose alpha/blend/bounds could uncover the picture. */
    int layer_depth = 0;
    std::vector<char> save_kinds;
    bool failed = false; /* W27：未覆盖/建对象失败，整帧回退不锁存 */
    uint64_t ops = 0;
    uint64_t begin_ns = 0;
#ifdef SKB_REAL_SKIA
    SkPictureRecorder recorder;
    SkCanvas *canvas = nullptr;
#else
    int save_depth = 1; /* SkCanvas getSaveCount 语义：初始 1 */
    float matrix[6] = {1, 0, 0, 0, 1, 0};
    uint64_t checksum = 0;
    void note(uint64_t v) { checksum = checksum * 33 + v; } /* ops 由门面统一计 */
#endif
};

struct skb_gl {
    int w = 0, h = 0;
    uint32_t fbo = 0, format = 0;
#ifdef SKB_REAL_SKIA
    sk_sp<GrDirectContext> ctx;
    sk_sp<SkSurface> surface;
#endif
};

namespace {

/* 锁存降级核心（调用方持 S().mu）。单调降级，CPU 为底。 */
skb_mode latch_locked(skb_latch_reason why) {
    Session &s = S();
    sync_mode_locked(); /* W34: 先与紧急降级对账，再降一档 */
    if (s.mode == SKB_MODE_CPU) {
        if (s.latch == SKB_LATCH_NONE) s.latch = why;
        return s.mode;
    }
    s.mode = (skb_mode)((int)s.mode - 1);
    s.latch = why;
    s.st.latches++;
    s.gl_ready = false; /* 降级后 Skia GL 不再可用；gpu-comp 就绪由其自身报告 */
    if (s.has_queued) {
        /* W33: 只排队，析构在锁外 drain（skb_drain_deferred_drop，
         * 看门狗 tick / submit / take / latch API 返回前调用）。
         * 队列满（drain 长时间没跑）时宁可泄漏一帧也不持锁析构。 */
        if (s.n_deferred_drop < 4)
            s.deferred_drop[s.n_deferred_drop++] = s.queued;
        s.queued = nullptr; s.has_queued = false;
        s.a_queued_since_ns.store(0, std::memory_order_relaxed);
        s.a_queue_depth.store(0, std::memory_order_relaxed);
        s.a_queued_seq.store(0, std::memory_order_relaxed);
    }
    sync_mode_locked();
    return s.mode;
}

bool finite4(float a, float b, float c, float d) {
    return std::isfinite(a) && std::isfinite(b) && std::isfinite(c) &&
           std::isfinite(d);
}

#ifdef SKB_REAL_SKIA
SkBlendMode blend_of(int mode) {
    /* Android 编号 -> SkBlendMode（DESIGN §3 表）。13=MODULATE（kModulate），
     * 18+ Java 层已折叠、native 收不到，映射预留但不主动启用。 */
    switch (mode) {
        case 0: return SkBlendMode::kClear;
        case 1: return SkBlendMode::kSrc;
        case 2: return SkBlendMode::kDst;
        case 4: return SkBlendMode::kDstOver;
        case 5: return SkBlendMode::kSrcIn;
        case 6: return SkBlendMode::kDstIn;
        case 7: return SkBlendMode::kSrcOut;
        case 8: return SkBlendMode::kDstOut;
        case 9: return SkBlendMode::kSrcATop;
        case 10: return SkBlendMode::kDstATop;
        case 11: return SkBlendMode::kXor;
        case 12: return SkBlendMode::kPlus;
        case 13: return SkBlendMode::kModulate;
        case 14: return SkBlendMode::kScreen;
        case 15: return SkBlendMode::kOverlay;
        case 16: return SkBlendMode::kDarken;
        case 17: return SkBlendMode::kLighten;
        case 3: default: return SkBlendMode::kSrcOver;
    }
}

SkPaint paint_from_slots(const int32_t *p, sk_sp<SkShader> shader) {
    SkPaint paint;
    if (shader) paint.setShader(shader); /* W27 2.2 原生 shader */
    if (!p) return paint;
    paint.setColor((SkColor)(uint32_t)p[P_COLOR]); /* alpha 已在高字节，不叠 P_ALPHA */
    paint.setAntiAlias((p[P_FLAGS] & 1) != 0);
    switch (p[P_STYLE]) {
        case 1: paint.setStyle(SkPaint::kStroke_Style); break;
        case 2: paint.setStyle(SkPaint::kStrokeAndFill_Style); break;
        default: paint.setStyle(SkPaint::kFill_Style); break;
    }
    float sw = paint_f(p, P_STROKE);
    paint.setStrokeWidth(sw > 0 ? sw : 0.0f); /* 0=hairline 属变对，影子门已拦截 */
    paint.setStrokeCap(p[P_CAP] == 1 ? SkPaint::kRound_Cap
                       : p[P_CAP] == 2 ? SkPaint::kSquare_Cap : SkPaint::kButt_Cap);
    paint.setStrokeJoin(p[P_JOIN] == 1 ? SkPaint::kRound_Join
                        : p[P_JOIN] == 2 ? SkPaint::kBevel_Join : SkPaint::kMiter_Join);
    float miter = paint_f(p, P_MITER);
    paint.setStrokeMiter(miter > 0 ? miter : 4.0f); /* Android 默认 4，现实现同兜底 */
    paint.setBlendMode(blend_of(p[P_XFER]));
    if (p[P_CFMODE] >= 0)
        paint.setColorFilter(SkColorFilters::Blend((SkColor)(uint32_t)p[P_CFCOLOR],
                                                   blend_of(p[P_CFMODE])));
    /* Shadow layer -> DropShadow image filter (GPU).
     * Android Paint.setShadowLayer radius converts to blur
     * sigma as SkBlurMask::ConvertRadiusToSigma:
     * 0.57735*radius + 0.5. Previously gated unsupported,
     * which flushed the whole frame to CPU CG raster --
     * RN lists with elevation/shadow hit it every frame
     * (music app: directFrames stuck at 8, flush=22/30).
     * Shadow color alpha multiplies as in Android. */
    float shrad = paint_f(p, P_SHRAD);
    if (shrad > 0 && std::isfinite(shrad)) {
        float sigma = 0.57735f * shrad + 0.5f;
        paint.setImageFilter(SkImageFilters::DropShadow(
            paint_f(p, P_SHDX), paint_f(p, P_SHDY),
            sigma, sigma,
            (SkColor)(uint32_t)p[P_SHCOL], nullptr));
    }
    return paint;
}

/* W27 2.2：gshader 参数 -> SkShader 原生。渐变色标未预乘
 * ARGB，插值取未预乘 sRGB 分量（与主线 CGGradient 同口径；
 * Android/Skia 旧口径预乘插值属变对，未批准不切换，raster
 * 对照量化）。单色标复制成两色标（主线退化纯色）。pos 钳
 * [0,1] 且单调不减（CG 对乱序 pos 的口径未对照，防御处理，
 * 乱序渐变属罕见输入）。建失败返回 nullptr。 */
sk_sp<SkShader> shader_from_spec(const skb_shader_spec *spec,
                                 const int32_t *paint) {
    if (!spec || spec->kind < 0 || spec->kind > 3) return nullptr;
    if (spec->tile < 0 || spec->tile > 2) return nullptr;
    /* W30 阻断1（VERIFY-W29-independent §3.1）：渐变 clamp 主线
     * 有 ext 填满、与 kClamp 一致；bitmap clamp 主线只 DrawImage
     * 位图矩形 (0,0,iw,ih)、矩形外不画（透明），kClamp 边缘色
     * 填满形状在形状超位图矩形时变对。bitmap tile=0 改 kDecal
     * （域外透明黑，与主线单画同口径，保录制不整帧回退）。 */
    SkTileMode tile = spec->tile == 1 ? SkTileMode::kRepeat
                      : spec->tile == 2 ? SkTileMode::kMirror
                                        : SkTileMode::kClamp;
    SkTileMode bitmap_tile = spec->tile == 0 ? SkTileMode::kDecal : tile;
    SkMatrix local;
    const SkMatrix *lm = nullptr;
    if (spec->has_local) {
        for (int i = 0; i < 6; i++)
            if (!std::isfinite(spec->local[i])) return nullptr;
        local.setAll(spec->local[0], spec->local[1], spec->local[2],
                     spec->local[3], spec->local[4], spec->local[5],
                     0, 0, 1);
        lm = &local;
    }
    sk_sp<SkShader> out;
    if (spec->kind == SKB_SHADER_BITMAP) {
        sk_sp<SkImage> img;
        if (!bitmap_image(&spec->bitmap, &img)) return nullptr;
        bool filter = paint && (paint[P_FLAGS] & 2);
        out = SkShaders::Image(img, bitmap_tile, bitmap_tile,
                               SkSamplingOptions(filter
                                   ? SkFilterMode::kLinear
                                   : SkFilterMode::kNearest),
                               lm);
    } else {
        if (!spec->colors || spec->ncolors < 1 || spec->ncolors > 256)
            return nullptr;
        if (!finite4(spec->x0, spec->y0, spec->x1, spec->y1))
            return nullptr;
        int n = spec->ncolors;
        std::vector<SkColor4f> colors;
        std::vector<float> pos;
        colors.reserve((size_t)n + 1); pos.reserve((size_t)n + 1);
        float last = 0;
        for (int i = 0; i < n; i++) {
            uint32_t c = spec->colors[i];
            colors.push_back(SkColor4f{((c >> 16) & 255) / 255.0f,
                                       ((c >> 8) & 255) / 255.0f,
                                       (c & 255) / 255.0f,
                                       (c >> 24) / 255.0f});
            float pp = spec->pos ? spec->pos[i]
                                 : (n == 1 ? 0.0f : (float)i / (n - 1));
            if (!std::isfinite(pp)) return nullptr;
            pp = pp < 0 ? 0 : pp > 1 ? 1 : pp;
            if (pp < last) pp = last;
            last = pp;
            pos.push_back(pp);
        }
        if (n == 1) { colors.push_back(colors[0]); pos.push_back(1.0f); }
        SkGradient grad(
            SkGradient::Colors(SkSpan<const SkColor4f>(colors),
                               SkSpan<const float>(pos), tile),
            SkGradient::Interpolation{
                SkGradient::Interpolation::InPremul::kNo,
                SkGradient::Interpolation::ColorSpace::kSRGB,
                SkGradient::Interpolation::HueMethod::kShorter});
        if (spec->kind == SKB_SHADER_LINEAR) {
            if (spec->x0 == spec->x1 && spec->y0 == spec->y1)
                return nullptr; /* 退化渐变主线口径未对照，主线已门 */
            SkPoint pts[2] = {{spec->x0, spec->y0}, {spec->x1, spec->y1}};
            out = SkShaders::LinearGradient(pts, grad, lm);
        } else if (spec->kind == SKB_SHADER_RADIAL) {
            if (!(spec->r > 0) || !std::isfinite(spec->r)) return nullptr;
            out = SkShaders::RadialGradient({spec->x0, spec->y0},
                                            spec->r, grad, lm);
        } else { /* sweep：0 度 3 点钟顺时针，与 Android/主线同 */
            out = SkShaders::SweepGradient({spec->x0, spec->y0}, grad, lm);
        }
    }
    if (out) {
        std::lock_guard<std::mutex> lk(S().mu);
        S().st.shader_count[spec->kind]++;
    }
    return out;
}

SkMatrix matrix_of(const skb_matrix m) {
    SkMatrix out;
    out.setAll(m[0], m[1], m[2], m[3], m[4], m[5], 0, 0, 1);
    return out;
}

/* 逐 op 建 SkPath，参数个数与主线 build_path 逐项一致；相对 op 维护
 * last point、空 path 先 moveTo(0,0) 的兜底语义与现实现保留对照。 */
SkPath path_from_ops(const skb_path_ops *in) {
    SkPathBuilder b;
    /* W40: inverse fill types map to Skia native inverse
     * winding/even-odd (Android FillType 2/3). CG main path
     * treats them as winding/even-odd (a[3]==1 only), so this
     * is Android-correct where CG was not; gate removed in
     * graphics.c, flush/materialize avoided. */
    b.setFillType(in->fill_type == 1 ? SkPathFillType::kEvenOdd
                  : in->fill_type == 2
                      ? SkPathFillType::kInverseWinding
                  : in->fill_type == 3
                      ? SkPathFillType::kInverseEvenOdd
                      : SkPathFillType::kWinding);
    const float *f = in->ops;
    int n = in->n_ops;
    float lx = 0, ly = 0, sx = 0, sy = 0;
    bool empty = true;
    auto need = [&](int i, int k) { return i + k <= n; };
    for (int i = 0; i < n; ) {
        int op = (int)f[i++];
        switch (op) {
            case OP_MOVE: if (!need(i, 2)) return b.detach();
                b.moveTo(f[i], f[i + 1]); lx = sx = f[i]; ly = sy = f[i + 1]; i += 2; empty = false; break;
            case OP_RMOVE: if (!need(i, 2)) return b.detach();
                lx += f[i]; ly += f[i + 1]; sx = lx; sy = ly; b.moveTo(lx, ly); i += 2; empty = false; break;
            case OP_LINE: case OP_RLINE: { if (!need(i, 2)) return b.detach();
                float x = f[i], y = f[i + 1];
                if (op == OP_RLINE) { x += lx; y += ly; }
                if (empty) { b.moveTo(0, 0); empty = false; }
                b.lineTo(x, y); lx = x; ly = y; i += 2; break; }
            case OP_QUAD: case OP_RQUAD: { if (!need(i, 4)) return b.detach();
                float ox = op == OP_RQUAD ? lx : 0, oy = op == OP_RQUAD ? ly : 0;
                if (empty) { b.moveTo(0, 0); empty = false; }
                b.quadTo(f[i] + ox, f[i + 1] + oy, f[i + 2] + ox, f[i + 3] + oy);
                lx = f[i + 2] + ox; ly = f[i + 3] + oy; i += 4; break; }
            case OP_CUBIC: case OP_RCUBIC: { if (!need(i, 6)) return b.detach();
                float ox = op == OP_RCUBIC ? lx : 0, oy = op == OP_RCUBIC ? ly : 0;
                if (empty) { b.moveTo(0, 0); empty = false; }
                b.cubicTo(f[i] + ox, f[i + 1] + oy, f[i + 2] + ox, f[i + 3] + oy,
                          f[i + 4] + ox, f[i + 5] + oy);
                lx = f[i + 4] + ox; ly = f[i + 5] + oy; i += 6; break; }
            case OP_CLOSE: if (!empty) { b.close(); lx = sx; ly = sy; } break; /* 主线 close 后 last=子路径起点 */
            case OP_ARC: { if (!need(i, 7)) return b.detach();
                SkRect oval = SkRect::MakeLTRB(f[i], f[i + 1], f[i + 2], f[i + 3]);
                b.arcTo(oval, f[i + 4], f[i + 5], f[i + 6] != 0);
                { double a1 = (f[i + 4] + f[i + 5]) * 3.141592653589793 / 180.0;
                  lx = (float)((oval.fLeft + oval.fRight) / 2 + (oval.fRight - oval.fLeft) / 2 * std::cos(a1));
                  ly = (float)((oval.fTop + oval.fBottom) / 2 + (oval.fBottom - oval.fTop) / 2 * std::sin(a1)); }
                i += 7; empty = false; break; }
            case OP_RECT: { if (!need(i, 5)) return b.detach();
                SkRect r = SkRect::MakeLTRB(std::fmin(f[i], f[i + 2]), std::fmin(f[i + 1], f[i + 3]),
                                            std::fmax(f[i], f[i + 2]), std::fmax(f[i + 1], f[i + 3]));
                b.addRect(r, SkPathDirection::kCW); /* W40: CG ignores ccw */
                lx = f[i]; ly = f[i + 1]; i += 5; empty = false; break; }
            case OP_OVAL: { if (!need(i, 5)) return b.detach();
                b.addOval(SkRect::MakeLTRB(f[i], f[i + 1], f[i + 2], f[i + 3]),
                          f[i + 4] != 0 ? SkPathDirection::kCCW : SkPathDirection::kCW);
                i += 5; empty = false; break; }
            case OP_RRECT: { if (!need(i, 7)) return b.detach();
                SkRRect rr; rr.setRectXY(SkRect::MakeLTRB(f[i], f[i + 1], f[i + 2], f[i + 3]),
                                         f[i + 4], f[i + 5]);
                b.addRRect(rr, SkPathDirection::kCW); /* W40: CG ignores ccw */
                i += 7; empty = false; break; }
            case OP_RRECT8: { if (!need(i, 13)) return b.detach();
                SkVector radii[4] = {{f[i + 4], f[i + 5]}, {f[i + 6], f[i + 7]},
                                     {f[i + 8], f[i + 9]}, {f[i + 10], f[i + 11]}};
                SkRRect rr; rr.setRectRadii(SkRect::MakeLTRB(f[i], f[i + 1], f[i + 2], f[i + 3]), radii);
                b.addRRect(rr, SkPathDirection::kCW); /* W40: CG ignores ccw */
                i += 13; empty = false; break; }
            case OP_TRANSFORM: { if (!need(i, 6)) return b.detach();
                /* SkPathBuilder 无整体 transform：detach 后变换再回填（2.1 对照） */
                SkPath cur = b.detach();
                SkMatrix m; m.setAll(f[i], f[i + 1], f[i + 2], f[i + 3], f[i + 4], f[i + 5], 0, 0, 1);
                b.addPath(cur.makeTransform(m));
                float nx = m.getScaleX() * lx + m.getSkewX() * ly + m.getTranslateX();
                float ny = m.getSkewY() * lx + m.getScaleY() * ly + m.getTranslateY();
                lx = nx; ly = ny; i += 6; break; }
            default: return b.detach(); /* 未知 op：与主线 default:i=n 同，截断 */
        }
    }
    return b.detach();
}
#endif /* SKB_REAL_SKIA */

/* W27：本帧注定整帧回退（未覆盖/建对象失败）。逐项计数，
 * 不锁存（已知未覆盖不杀影子）；主线见 failed 停录余下 op。 */
void rec_fail(skb_recorder *rec, skb_unsupported_reason why) {
    if (!rec) return;
    rec->failed = true;
    if (why >= 0 && why < 16)
        S().a_unsupported[why].fetch_add(1, std::memory_order_relaxed);
}

/* W40 isolation analysis. A picture may be drawn WITHOUT the
 * W29 isolation saveLayer iff every op composites SRC_OVER
 * (associative over the destination below, incl. saveLayer
 * group alpha and nested direct pictures at alpha 255) and
 * the caller clips to picture bounds+96 (the same extent the
 * W39 bounded layer allowed, so drawColor fills and shadow
 * overflow behave identically). Any destination-interacting
 * blend (paint XFER != SRC_OVER/DST, saveLayer blend,
 * drawColor blend) marks the recorder; such pictures keep
 * the isolation layer. DST (2) is a no-op early-return in
 * every draw entry and does not mark. */
void rec_note_paint(skb_recorder *rec, const int32_t *paint) {
    if (!rec) return;
    rec->first_op_done = true;
    if (paint && paint[P_XFER] != 3 && paint[P_XFER] != 2)
        rec->needs_isolation = true;
}
void rec_note_state(skb_recorder *rec) {
    if (rec) rec->first_op_done = true;
}

#ifndef SKB_REAL_SKIA
/* stub shader 簿记：参数防御 + 建成计数与真后端同口径，
 * bitmap shader 走同一 SkImage 缓存簿记。 */
bool stub_shader_ok(const skb_shader_spec *spec) {
    if (!spec) return true;
    if (spec->kind < 0 || spec->kind > 3 || spec->tile < 0 ||
        spec->tile > 2)
        return false;
    if (spec->kind == SKB_SHADER_BITMAP) {
        if (!bitmap_image(&spec->bitmap)) return false;
    } else {
        if (!spec->colors || spec->ncolors < 1 || spec->ncolors > 256)
            return false;
        if (spec->kind == SKB_SHADER_LINEAR &&
            spec->x0 == spec->x1 && spec->y0 == spec->y1)
            return false;
        if (spec->kind == SKB_SHADER_RADIAL && !(spec->r > 0))
            return false;
    }
    std::lock_guard<std::mutex> lk(S().mu);
    S().st.shader_count[spec->kind]++;
    return true;
}
#endif

} /* namespace */

/* ---------------- 会话与阶梯 ---------------- */

extern "C" skb_status skb_session_init(const skb_session_config *cfg) {
    if (!cfg || cfg->surface_w <= 0 || cfg->surface_h <= 0) return SKB_ERR_BAD_ARG;
    std::lock_guard<std::mutex> lk(S().mu);
    if (S().inited) return SKB_ERR_BAD_ARG;
    S().cfg = *cfg;
    if (!S().cfg.resource_cache_bytes) S().cfg.resource_cache_bytes = 64u << 20;
    if (!S().cfg.glyph_cache_bytes) S().cfg.glyph_cache_bytes = 16u << 20;
    if (!S().cfg.record_taint_latch_threshold) S().cfg.record_taint_latch_threshold = 3;
    S().st = skb_stats{};
    for (auto &a : S().a_op_count) a.store(0);
    for (auto &a : S().a_op_area) a.store(0);
    for (auto &a : S().a_unsupported) a.store(0);
    for (auto &a : S().a_sup) a.store(0);
    for (auto &a : S().a_layer_reason) a.store(0);
    S().gl_ready = false;
    S().has_queued = false; S().queued = nullptr;
    S().has_last_seq = false; S().consecutive_taints = 0;
    /* W33: 看门狗/守卫心跳 per-session 清零（旧会话卡死计数
     * 不得误触发新会话降级；guard 线程本身跨会话复用）。 */
    S().a_submitted.store(0); S().a_taken.store(0);
    S().a_replayed.store(0);
    S().a_last_submit_ns.store(0); S().a_last_take_ns.store(0);
    S().a_last_replay_start_ns.store(0);
    S().a_last_replay_end_ns.store(0);
    S().a_replay_in_progress.store(false);
    S().a_guard_checked.store(0); S().a_guard_bad.store(0);
    S().a_guard_fail.store(0); S().a_guard_timeout.store(0);
    S().a_guard_busy.store(0); S().a_guard_raster_ns.store(0);
    S().a_guard_start_ns.store(0);
    S().a_queued_since_ns.store(0);
    S().a_taken_pending_since_ns.store(0);
    S().a_taken_pending_seq.store(0);
    S().a_queue_depth.store(0); S().a_queued_seq.store(0);
    S().a_take_calls.store(0); S().a_submit_stale.store(0);
    S().a_emergency_latches.store(0);
    /* W40 proof atomics are per-session like the rest. */
    g_layer_bounded.store(0); g_layer_full.store(0);
    g_layer_bounded_area.store(0); g_layer_clip_area.store(0);
    g_layer_direct.store(0); g_layer_culled.store(0);
    g_layer_direct_area.store(0); g_bmp_bypass_large.store(0);
    g_bmp_large_hit.store(0); /* W41 */
    g_gl_reset_skipped.store(0); g_gl_clear_skipped.store(0);
    g_present_waits.store(0); g_present_wait_wakes.store(0);
    S().st.shadow = cfg->shadow_cpu_consumer;
    if (!cfg->gpu_master_enabled) {
        S().mode = SKB_MODE_CPU; /* GPU 总开关关：全阶梯关闭 */
        S().latch = SKB_LATCH_GPU_OFF;
    } else if (!cfg->skia_enabled) {
        S().mode = SKB_MODE_GPU_COMP; /* Skia 独立开关关：W25 路径 */
        S().latch = SKB_LATCH_SKIA_OFF;
    } else {
        S().mode = SKB_MODE_SKIA; /* GL 就绪前 recording_mode 先给 GPU_COMP，
                                     W26 影子模式例外：CPU 消费不需 GL */
        S().latch = SKB_LATCH_NONE;
    }
    S().inited = true;
    sync_mode_locked(true); /* 新会话重新定版，旧紧急降级不带入 */
    return SKB_OK;
}

extern "C" void skb_drain_deferred_drop(void) {
    skb_picture *d[4] = {};
    int n = 0;
    {
        /* W34 try_lock：看门狗 tick 先 drain 再判定，S().mu
         * 若被卡死者持有，阻塞 drain 会让看门狗永不判定
         * （W33 未触发的候选形态之一）。被占就跳过本轮。 */
        std::unique_lock<std::mutex> lk(S().mu, std::try_to_lock);
        if (!lk.owns_lock()) return;
        n = S().n_deferred_drop;
        for (int i = 0; i < n; i++) {
            d[i] = S().deferred_drop[i];
            S().deferred_drop[i] = nullptr;
        }
        S().n_deferred_drop = 0;
    }
    for (int i = 0; i < n; i++) skb_picture_unref(d[i]); /* 锁外析构 */
}

namespace { void guard_abandon_pending(void); } /* W33 定义在 guard 节 */
extern "C" void skb_session_shutdown(void) {
    guard_abandon_pending(); /* 在途守卫结果作废，迟到不发布 */
    skb_picture *q = nullptr;
    {
        std::lock_guard<std::mutex> lk(S().mu);
        if (S().has_queued) q = S().queued;
        S().queued = nullptr; S().has_queued = false;
        S().a_queued_since_ns.store(0, std::memory_order_relaxed);
        S().a_queue_depth.store(0, std::memory_order_relaxed);
        S().a_queued_seq.store(0, std::memory_order_relaxed);
        S().a_taken_pending_since_ns.store(0, std::memory_order_relaxed);
        S().a_taken_pending_seq.store(0, std::memory_order_relaxed);
        S().inited = false; S().gl_ready = false; S().mode = SKB_MODE_CPU;
        sync_mode_locked(true);
    }
    S().cv_present.notify_all(); /* W40: wake GL waiter */
    skb_picture_unref(q);
    skb_drain_deferred_drop();
    {   /* W27：会话结束清 SkImage 缓存（下次会话重建，防旧图）；
         * W34 条目 move 出来锁外析构。 */
        for (BmpCache *cache : {&BC(), &BC_large()}) { /* W41 both pools */
            std::list<std::pair<int64_t, BmpCacheEntry>> old;
            {
                std::lock_guard<std::mutex> lk(cache->mu);
                old = std::move(cache->lru);
                cache->lru.clear();
                cache->index.clear();
                cache->bytes = 0;
            }
            old.clear();
        }
    }
}

extern "C" skb_mode skb_session_mode(void) {
    return S().a_inited.load(std::memory_order_relaxed)
        ? (skb_mode)S().a_mode.load(std::memory_order_relaxed) : SKB_MODE_CPU;
}

extern "C" skb_mode skb_session_recording_mode(void) {
    if (!S().a_inited.load(std::memory_order_relaxed)) return SKB_MODE_CPU;
    skb_mode mode = (skb_mode)S().a_mode.load(std::memory_order_relaxed);
    if (mode == SKB_MODE_CPU) return SKB_MODE_CPU;
    /* W28：picture 录制纯 CPU，GL 未就绪也双录（发布仍走
     * gpu-comp/CPU 留底，gl_ready 后帧边界切 Skia 发布）；
     * 静态 RenderNode picture 因此在 GL 就绪前已备好。 */
    if (mode == SKB_MODE_SKIA) return SKB_MODE_SKIA;
    return SKB_MODE_GPU_COMP;
}

extern "C" bool skb_session_gl_ready(void) {
    return S().a_inited.load(std::memory_order_relaxed) &&
           S().a_mode.load(std::memory_order_relaxed) == SKB_MODE_SKIA &&
           S().a_gl_ready.load(std::memory_order_relaxed);
}

extern "C" skb_latch_reason skb_session_latch_reason(void) {
    std::lock_guard<std::mutex> lk(S().mu);
    return S().latch;
}

extern "C" skb_mode skb_session_latch_fallback(skb_latch_reason why) {
    skb_mode m;
    {
        std::lock_guard<std::mutex> lk(S().mu);
        if (!S().inited) return SKB_MODE_CPU;
        m = latch_locked(why);
    }
    skb_drain_deferred_drop(); /* W33 锁外析构排队帧 */
    return m;
}
/* W34 非阻塞锁存：看门狗三路驱动共用，绝不被 S().mu 阻塞。
 * try_lock 成功走正常 latch（排队帧进 deferred、锁外 drain）；
 * 失败说明持锁者疑似卡死——原子降 a_mode 一档，录制
 * （recording_mode）/发布（submit 查 a_mode）/gl_ready 口径
 * 立即生效，s.mode 由 sync_mode_locked 对账取低档不抬回。 */
extern "C" int skb_session_latch_fallback_try(skb_latch_reason why,
                                             int *lock_busy) {
    if (lock_busy) *lock_busy = 0;
    {
        std::unique_lock<std::mutex> lk(S().mu, std::try_to_lock);
        if (lk.owns_lock()) {
            if (!S().inited) return SKB_MODE_CPU;
            skb_mode m = latch_locked(why);
            lk.unlock();
            skb_drain_deferred_drop();
            return (int)m;
        }
    }
    if (lock_busy) *lock_busy = 1;
    if (!S().a_inited.load(std::memory_order_relaxed))
        return SKB_MODE_CPU;
    int cur = S().a_mode.load(std::memory_order_relaxed);
    while (cur > SKB_MODE_CPU) {
        if (S().a_mode.compare_exchange_weak(
                cur, cur - 1, std::memory_order_relaxed)) {
            S().a_gl_ready.store(false, std::memory_order_relaxed);
            S().a_latch_reason.store((int)why,
                                     std::memory_order_relaxed);
            S().a_emergency_latches.fetch_add(
                1, std::memory_order_relaxed);
            return cur - 1;
        }
    }
    return SKB_MODE_CPU;
}

/* ---------------- picture 引用计数 ---------------- */

extern "C" skb_picture *skb_picture_ref(skb_picture *pic) {
    if (pic) pic->ref.fetch_add(1);
    return pic;
}
extern "C" void skb_picture_unref(skb_picture *pic) {
    if (pic && pic->ref.fetch_sub(1) == 1) delete pic;
}
extern "C" int skb_picture_width(const skb_picture *pic) { return pic ? pic->w : 0; }
extern "C" int skb_picture_height(const skb_picture *pic) { return pic ? pic->h : 0; }
extern "C" bool skb_picture_covers_full_opaque(const skb_picture *pic) {
    return pic && pic->covers_full_opaque;
}
extern "C" uint64_t skb_picture_op_count(const skb_picture *pic) {
    return pic ? pic->op_count : 0;
}

extern "C" skb_status skb_picture_rasterize_cpu(skb_picture *pic, uint8_t *dst,
                                                int w, int h, int stride) {
    if (!pic || !dst || w <= 0 || h <= 0 || stride < w * 4) return SKB_ERR_BAD_ARG;
#ifdef SKB_REAL_SKIA
    if (!pic->pic) return SKB_ERR_BAD_ARG;
    SkImageInfo info = SkImageInfo::Make(w, h, kRGBA_8888_SkColorType,
                                         kPremul_SkAlphaType);
    sk_sp<SkSurface> surf = SkSurfaces::WrapPixels(info, dst, (size_t)stride);
    if (!surf) return SKB_ERR_NOMEM;
    /* W40: opaque-erase picture covers every pixel at 1:1;
     * the clear (full-surface fill) is redundant. Scaled diag
     * raster keeps it (small, and edge pixels may show). */
    if (!(pic->covers_full_opaque && w == pic->w && h == pic->h))
        surf->getCanvas()->clear(SK_ColorTRANSPARENT);
    /* W32 B2: a dst smaller than the picture is a scaled replay
     * (the per-candidate content guard rasterizes at 1/8 scale);
     * same-size dst is the exact 2.1 comparison replay. */
    if (pic->w > 0 && pic->h > 0 && (w != pic->w || h != pic->h))
        surf->getCanvas()->scale((float)w / (float)pic->w,
                                 (float)h / (float)pic->h);
    surf->getCanvas()->drawPicture(pic->pic);
    return SKB_OK;
#else
    /* stub：只清零并把校验和写进首像素，证明调用通；不做真光栅，
     * 2.1 对照必须用真 Skia 后端（见 INTEGRATION-PLAN §4）。 */
    for (int y = 0; y < h; y++) std::memset(dst + (size_t)y * stride, 0, (size_t)w * 4);
    std::memcpy(dst, &pic->checksum, 4);
    return SKB_OK;
#endif
}

/* ---------------- 录制 ---------------- */

/* W42 recorder pool: W41 composed/recorded ~14 pictures per
 * present (composedNodes 9.0 + nodeEnds 5.2 per frame), each
 * allocating a skb_recorder + SkPictureRecorder and destroying
 * it at finish. Finished/abandoned recorders are reset and
 * pooled (bounded); SkPictureRecorder::beginRecording after
 * finishRecordingAsPicture is the documented reuse cycle. A
 * recorder returned mid-recording (abandon / tainted finish)
 * has its partial recording discarded before pooling. */
namespace {
std::mutex g_rec_pool_mu;
skb_recorder *g_rec_pool[16] = {};
int g_rec_pool_n = 0;
skb_recorder *rec_pool_take() {
    std::lock_guard<std::mutex> lk(g_rec_pool_mu);
    return g_rec_pool_n > 0 ? g_rec_pool[--g_rec_pool_n] : nullptr;
}
void rec_pool_put(skb_recorder *rec) {
    if (!rec) return;
    note_op_flush(); /* W45 */
#ifdef SKB_REAL_SKIA
    if (rec->canvas) {
        (void)rec->recorder.finishRecordingAsPicture();
        rec->canvas = nullptr;
    }
#endif
    rec->w = rec->h = 0;
    rec->tainted = rec->needs_isolation = false;
    rec->covers_full_opaque = rec->first_op_done = false;
    rec->layer_depth = 0;
    rec->save_kinds.clear();
    rec->failed = false;
    rec->ops = 0;
    rec->begin_ns = 0;
#ifndef SKB_REAL_SKIA
    rec->save_depth = 1;
    rec->matrix[0] = 1; rec->matrix[1] = 0; rec->matrix[2] = 0;
    rec->matrix[3] = 0; rec->matrix[4] = 1; rec->matrix[5] = 0;
    rec->checksum = 0;
#endif
    std::lock_guard<std::mutex> lk(g_rec_pool_mu);
    if (g_rec_pool_n < 16) { g_rec_pool[g_rec_pool_n++] = rec; return; }
    delete rec;
}
} /* namespace */

extern "C" skb_recorder *skb_rec_begin(int w, int h) {
    if (w <= 0 || h <= 0) return nullptr;
    if (skb_session_recording_mode() != SKB_MODE_SKIA) return nullptr;
    skb_recorder *rec = rec_pool_take();
    if (!rec) rec = new (std::nothrow) skb_recorder();
    if (!rec) return nullptr;
    rec->w = w; rec->h = h; rec->begin_ns = now_ns();
#ifdef SKB_REAL_SKIA
    rec->canvas = rec->recorder.beginRecording(SkRect::MakeWH((float)w, (float)h));
    if (!rec->canvas) { rec_pool_put(rec); return nullptr; }
#endif
    return rec;
}

extern "C" void skb_rec_abandon(skb_recorder *rec) { rec_pool_put(rec); } /* W42 */
extern "C" bool skb_rec_tainted(const skb_recorder *rec) {
    return !rec || rec->tainted;
}

extern "C" int skb_rec_save(skb_recorder *rec) {
    if (!rec) return 0;
    rec_note_state(rec);
    note_op(SKB_OP_SAVE, 0); rec->ops++;
    rec->save_kinds.push_back(0);
#ifdef SKB_REAL_SKIA
    return rec->canvas->save();
#else
    rec->note(1);
    return rec->save_depth++;
#endif
}

extern "C" int skb_rec_save_layer(skb_recorder *rec, const float bounds[4],
                                  int alpha, int blend_mode) {
    if (!rec) return 0;
    rec_note_state(rec);
    if (blend_mode != 3) rec->needs_isolation = true; /* W40 */
    rec->save_kinds.push_back(1);
    rec->layer_depth++;
    double area = bounds ? rect_area(bounds[0], bounds[1], bounds[2], bounds[3])
                         : (double)rec->w * rec->h;
    note_op(SKB_OP_SAVE_LAYER, area); rec->ops++;
#ifdef SKB_REAL_SKIA
    /* W26/W25 阻断1：alpha=1 也真建透明层。W24 跳层等价性已被
     * 独立校验否决（组内非 SRC_OVER 会改组外内容），骨架原跳层
     * 分支删除，组隔离与 W25 一致。 */
    SkPaint paint;
    paint.setAlphaf(alpha <= 0 ? 0.0f : alpha >= 255 ? 1.0f : alpha / 255.0f);
    paint.setBlendMode(blend_of(blend_mode));
    SkRect r;
    const SkRect *rp = nullptr;
    if (bounds) { r = SkRect::MakeLTRB(bounds[0], bounds[1], bounds[2], bounds[3]); rp = &r; }
    return rec->canvas->saveLayer(rp, &paint);
#else
    (void)blend_mode;
    rec->note((uint64_t)(alpha + 2));
    return rec->save_depth++;
#endif
}

extern "C" void skb_rec_restore(skb_recorder *rec) {
    if (!rec) return;
    rec_note_state(rec);
    note_op(SKB_OP_RESTORE, 0); rec->ops++;
    if (!rec->save_kinds.empty()) {
        if (rec->save_kinds.back() == 1 && rec->layer_depth > 0)
            rec->layer_depth--;
        rec->save_kinds.pop_back();
    }
#ifdef SKB_REAL_SKIA
    rec->canvas->restore();
#else
    rec->note(3);
    if (rec->save_depth > 1) rec->save_depth--;
#endif
}

extern "C" void skb_rec_restore_to(skb_recorder *rec, int count) {
    if (!rec) return;
    rec_note_state(rec);
    note_op(SKB_OP_RESTORE, 0); rec->ops++;
    if (count >= 1 &&
        (size_t)(count - 1) < rec->save_kinds.size()) {
        rec->save_kinds.resize((size_t)(count - 1));
        rec->layer_depth = 0;
        for (char k : rec->save_kinds)
            if (k == 1) rec->layer_depth++;
    }
#ifdef SKB_REAL_SKIA
    rec->canvas->restoreToCount(count);
#else
    rec->note(4);
    if (count >= 1 && count < rec->save_depth) rec->save_depth = count;
#endif
}

extern "C" int skb_rec_save_count(skb_recorder *rec) {
    if (!rec) return 0;
#ifdef SKB_REAL_SKIA
    return rec->canvas->getSaveCount();
#else
    return rec->save_depth;
#endif
}

extern "C" void skb_rec_concat(skb_recorder *rec, const skb_matrix m) {
    if (!rec || !m) return;
    rec_note_state(rec);
    note_op(SKB_OP_MATRIX, 0); rec->ops++;
#ifdef SKB_REAL_SKIA
    rec->canvas->concat(matrix_of(m));
#else
    rec->note((uint64_t)(m[0] * 31 + m[2]));
    float a[6]; std::memcpy(a, rec->matrix, sizeof a);
    rec->matrix[0] = a[0] * m[0] + a[1] * m[3];
    rec->matrix[1] = a[0] * m[1] + a[1] * m[4];
    rec->matrix[2] = a[0] * m[2] + a[1] * m[5] + a[2];
    rec->matrix[3] = a[3] * m[0] + a[4] * m[3];
    rec->matrix[4] = a[3] * m[1] + a[4] * m[4];
    rec->matrix[5] = a[3] * m[2] + a[4] * m[5] + a[5];
#endif
}

extern "C" void skb_rec_set_matrix(skb_recorder *rec, const skb_matrix m) {
    if (!rec || !m) return;
    rec_note_state(rec);
    note_op(SKB_OP_MATRIX, 0); rec->ops++;
#ifdef SKB_REAL_SKIA
    rec->canvas->setMatrix(matrix_of(m));
#else
    rec->note(5);
    std::memcpy(rec->matrix, m, sizeof rec->matrix);
#endif
}

extern "C" void skb_rec_get_matrix(skb_recorder *rec, skb_matrix out) {
    if (!rec || !out) return;
#ifdef SKB_REAL_SKIA
    SkMatrix m = rec->canvas->getTotalMatrix();
    out[0] = m.getScaleX(); out[1] = m.getSkewX(); out[2] = m.getTranslateX();
    out[3] = m.getSkewY(); out[4] = m.getScaleY(); out[5] = m.getTranslateY();
#else
    std::memcpy(out, rec->matrix, sizeof rec->matrix);
#endif
}

extern "C" bool skb_rec_clip_rect(skb_recorder *rec, float l, float t,
                                  float r, float b, int op) {
    if (!rec) return false;
    rec_note_state(rec);
    note_op(SKB_OP_CLIP_RECT, rect_area(l, t, r, b)); rec->ops++;
#ifdef SKB_REAL_SKIA
    rec->canvas->clipRect(SkRect::MakeLTRB(l, t, r, b),
                          op == 1 ? SkClipOp::kIntersect : SkClipOp::kDifference,
                          /*doAA=*/false /* W26: 与 CG 硬 clip 对齐，AA clip 属变对未批准 */);
    return !rec->canvas->isClipEmpty();
#else
    (void)op;
    rec->note((uint64_t)rect_area(l, t, r, b));
    return r > l && b > t;
#endif
}

extern "C" bool skb_rec_clip_path(skb_recorder *rec, const skb_path_ops *path, int op) {
    if (!rec || !path || !path->ops) return false;
    rec_note_state(rec);
    note_op(SKB_OP_CLIP_PATH, 0); rec->ops++;
#ifdef SKB_REAL_SKIA
    rec->canvas->clipPath(path_from_ops(path),
                          op == 1 ? SkClipOp::kIntersect : SkClipOp::kDifference,
                          /*doAA=*/false /* W26: 与 CG 硬 clip 对齐，AA clip 属变对未批准 */);
    return !rec->canvas->isClipEmpty();
#else
    (void)op;
    rec->note((uint64_t)path->n_ops);
    return true;
#endif
}

extern "C" bool skb_rec_clip_bounds(skb_recorder *rec, int out[4]) {
    if (!rec || !out) return false;
#ifdef SKB_REAL_SKIA
    SkRect r = rec->canvas->getLocalClipBounds();
    out[0] = (int)std::floor(r.fLeft); out[1] = (int)std::floor(r.fTop);
    out[2] = (int)std::ceil(r.fRight); out[3] = (int)std::ceil(r.fBottom);
    return !rec->canvas->isClipEmpty();
#else
    out[0] = 0; out[1] = 0; out[2] = rec->w; out[3] = rec->h;
    return true;
#endif
}

/* 绘制入口：DST(2) 按现实现提前返回不画（paint_begin 语义保留）。 */
static bool paint_is_dst(const int32_t *p) { return p && p[P_XFER] == 2; }

/* FPS round: can an op recorded right now paint every pixel
 * of the picture? Only outside any group layer, with an
 * identity canvas transform and a clip covering the whole
 * picture. Then an opaque full-coverage op makes the replay
 * FBO clear (and the rasterize memset) redundant wherever it
 * sits in the op stream: earlier ops are painted over, later
 * destination blends see this op's pixels either way. The
 * device log showed glClearSkipped=0 -- the old proof only
 * accepted a first-op opaque erase, which Compose roots do
 * not emit (transparent erase + background rect). */
static bool rec_covers_possible(skb_recorder *rec) {
    if (!rec || rec->layer_depth > 0 || rec->w <= 0 || rec->h <= 0)
        return false;
#ifdef SKB_REAL_SKIA
    if (!rec->canvas->getTotalMatrix().isIdentity()) return false;
    if (rec->canvas->isClipEmpty()) return false;
    SkRect local = rec->canvas->getLocalClipBounds();
    return local.isFinite() && local.fLeft <= 0 && local.fTop <= 0 &&
           local.fRight >= (float)rec->w &&
           local.fBottom >= (float)rec->h;
#else
    /* Stub tracks the matrix but not the clip; optimistic
     * here only (host tests prove the logic shape). */
    const float *m = rec->matrix;
    return m[0] == 1 && m[1] == 0 && m[2] == 0 && m[3] == 0 &&
           m[4] == 1 && m[5] == 0;
#endif
}

extern "C" void skb_rec_draw_color(skb_recorder *rec, uint32_t argb, int blend_mode) {
    if (!rec) return;
    note_op(SKB_OP_DRAW_COLOR, (double)rec->w * rec->h); rec->ops++;
    /* W40 erase conversion. Node/root recording starts with
     * drawColor(erase, SRC): transparent erase is exactly a
     * transparent background (skip it -- direct draw then
     * shows the parent through transparent areas, Android
     * layer semantics; raster/GL clears supply the same
     * transparent/black base). Opaque erase becomes a
     * full-bounds SRC_OVER rect (covers_full_opaque: replay
     * skips the FBO clear, rasterize skips the memset).
     * Semi-transparent erase and any later drawColor with a
     * destination blend mark needs_isolation. SRC_OVER
     * drawColor fills the clip, which the direct-draw caller
     * bounds to picture bounds+96, matching the W39 layer. */
    bool first = !rec->first_op_done;
    rec->first_op_done = true;
    uint32_t a = argb >> 24;
    if (first && blend_mode == 1 && a == 0) {
#ifdef SKB_REAL_SKIA
        return; /* transparent background: record nothing */
#else
        rec->note(0xE0u); return;
#endif
    }
    if (first && a == 255 && (blend_mode == 1 || blend_mode == 3)) {
        rec->covers_full_opaque = true;
#ifdef SKB_REAL_SKIA
        SkPaint paint;
        paint.setColor((SkColor)argb);
        paint.setBlendMode(SkBlendMode::kSrcOver);
        rec->canvas->drawRect(
            SkRect::MakeWH((float)rec->w, (float)rec->h), paint);
#else
        rec->note(argb ^ 0xE1u);
#endif
        return;
    }
    if (blend_mode != 3 && blend_mode != 2)
        rec->needs_isolation = true;
    /* FPS round: opaque SRC/SRC_OVER fill of a full clip
     * covers the picture at any op position. */
    if (a == 255 && (blend_mode == 1 || blend_mode == 3) &&
        rec_covers_possible(rec))
        rec->covers_full_opaque = true;
#ifdef SKB_REAL_SKIA
    rec->canvas->drawColor((SkColor)argb, blend_of(blend_mode));
#else
    rec->note(argb ^ (uint64_t)blend_mode);
#endif
}

extern "C" void skb_rec_draw_rect(skb_recorder *rec, float l, float t, float r, float b,
                                  const int32_t paint[SKB_PAINT_SLOTS],
                                  const skb_shader_spec *shader) {
    if (!rec || paint_is_dst(paint)) return;
    /* FPS round: full-bounds opaque fill rect (the Compose
     * background shape) proves coverage; stroke, shader,
     * colour filter or a non-SRC_OVER blend do not. */
    if (!shader && paint && paint[P_STYLE] == 0 &&
        paint[P_XFER] == 3 && paint[P_CFMODE] < 0 &&
        ((uint32_t)paint[P_COLOR] >> 24) == 255 &&
        l <= 0 && t <= 0 && r >= (float)rec->w &&
        b >= (float)rec->h && rec_covers_possible(rec))
        rec->covers_full_opaque = true;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_RECT, rect_area(l, t, r, b)); rec->ops++;
#ifdef SKB_REAL_SKIA
    sk_sp<SkShader> sh;
    if (shader && !(sh = shader_from_spec(shader, paint))) {
        rec_fail(rec, SKB_UNSUP_SHADER); return;
    }
    rec->canvas->drawRect(SkRect::MakeLTRB(l, t, r, b), paint_from_slots(paint, sh));
#else
    if (!stub_shader_ok(shader)) { rec_fail(rec, SKB_UNSUP_SHADER); return; }
    rec->note((uint64_t)rect_area(l, t, r, b) ^ (paint ? (uint32_t)paint[P_COLOR] : 0));
#endif
}

extern "C" void skb_rec_draw_rrect(skb_recorder *rec, float l, float t, float r, float b,
                                   float rx, float ry,
                                   const int32_t paint[SKB_PAINT_SLOTS],
                                   const skb_shader_spec *shader) {
    if (!rec || paint_is_dst(paint)) return;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_RRECT, rect_area(l, t, r, b)); rec->ops++;
#ifdef SKB_REAL_SKIA
    sk_sp<SkShader> sh;
    if (shader && !(sh = shader_from_spec(shader, paint))) {
        rec_fail(rec, SKB_UNSUP_SHADER); return;
    }
    rec->canvas->drawRRect(SkRRect::MakeRectXY(SkRect::MakeLTRB(l, t, r, b), rx, ry),
                           paint_from_slots(paint, sh));
#else
    if (!stub_shader_ok(shader)) { rec_fail(rec, SKB_UNSUP_SHADER); return; }
    rec->note((uint64_t)(rect_area(l, t, r, b) + rx + ry));
#endif
}

extern "C" void skb_rec_draw_oval(skb_recorder *rec, float l, float t, float r, float b,
                                  const int32_t paint[SKB_PAINT_SLOTS],
                                  const skb_shader_spec *shader) {
    if (!rec || paint_is_dst(paint)) return;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_OVAL, rect_area(l, t, r, b)); rec->ops++;
#ifdef SKB_REAL_SKIA
    sk_sp<SkShader> sh;
    if (shader && !(sh = shader_from_spec(shader, paint))) {
        rec_fail(rec, SKB_UNSUP_SHADER); return;
    }
    rec->canvas->drawOval(SkRect::MakeLTRB(l, t, r, b), paint_from_slots(paint, sh));
#else
    if (!stub_shader_ok(shader)) { rec_fail(rec, SKB_UNSUP_SHADER); return; }
    rec->note((uint64_t)rect_area(l, t, r, b) + 7);
#endif
}

extern "C" void skb_rec_draw_arc(skb_recorder *rec, float l, float t, float r, float b,
                                 float start_deg, float sweep_deg, bool use_center,
                                 const int32_t paint[SKB_PAINT_SLOTS],
                                 const skb_shader_spec *shader) {
    if (!rec || paint_is_dst(paint)) return;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_ARC, rect_area(l, t, r, b)); rec->ops++;
#ifdef SKB_REAL_SKIA
    sk_sp<SkShader> sh;
    if (shader && !(sh = shader_from_spec(shader, paint))) {
        rec_fail(rec, SKB_UNSUP_SHADER); return;
    }
    rec->canvas->drawArc(SkRect::MakeLTRB(l, t, r, b), start_deg, sweep_deg,
                         use_center, paint_from_slots(paint, sh));
#else
    if (!stub_shader_ok(shader)) { rec_fail(rec, SKB_UNSUP_SHADER); return; }
    rec->note((uint64_t)(rect_area(l, t, r, b) + start_deg + sweep_deg + (use_center ? 1 : 0)));
#endif
}

extern "C" void skb_rec_draw_path(skb_recorder *rec, const skb_path_ops *path,
                                  const int32_t paint[SKB_PAINT_SLOTS],
                                  const skb_shader_spec *shader) {
    if (!rec || !path || !path->ops || paint_is_dst(paint)) return;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_PATH, 0); rec->ops++;
#ifdef SKB_REAL_SKIA
    sk_sp<SkShader> sh;
    if (shader && !(sh = shader_from_spec(shader, paint))) {
        rec_fail(rec, SKB_UNSUP_SHADER); return;
    }
    rec->canvas->drawPath(path_from_ops(path), paint_from_slots(paint, sh));
#else
    if (!stub_shader_ok(shader)) { rec_fail(rec, SKB_UNSUP_SHADER); return; }
    rec->note((uint64_t)path->n_ops * 131u);
#endif
}

extern "C" void skb_rec_draw_points(skb_recorder *rec, const float *points, int n,
                                    int mode, const int32_t paint[SKB_PAINT_SLOTS],
                                    const skb_shader_spec *shader) {
    if (!rec || !points || n <= 0 || paint_is_dst(paint)) return;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_POINTS, 0); rec->ops++;
#ifdef SKB_REAL_SKIA
    /* W26 与主线 cvDrawLines 对齐（S-05）：points 是边长=线宽的
     * 方块（cap=round 时圆），lines 是成对线段描边；不用 Skia
     * drawPoints 原生语义（cap/hairline 口径不同）。polygon
     * 主线无此入口，按折线描边。 */
    sk_sp<SkShader> sh;
    if (shader && !(sh = shader_from_spec(shader, paint))) {
        rec_fail(rec, SKB_UNSUP_SHADER); return;
    }
    SkPaint p = paint_from_slots(paint, sh);
    if (mode == 0) {
        float sw = paint ? paint_f(paint, P_STROKE) : 1.0f;
        if (!(sw > 0)) sw = 1.0f;
        p.setStyle(SkPaint::kFill_Style);
        for (int i = 0; i < n; i++) {
            SkRect r = SkRect::MakeXYWH(points[2 * i] - sw / 2,
                                        points[2 * i + 1] - sw / 2, sw, sw);
            if (paint && paint[P_CAP] == 1) rec->canvas->drawOval(r, p);
            else rec->canvas->drawRect(r, p);
        }
    } else {
        p.setStyle(SkPaint::kStroke_Style);
        SkPathBuilder b;
        if (mode == 1) {
            for (int i = 0; i + 1 < n; i += 2) {
                b.moveTo(points[2 * i], points[2 * i + 1]);
                b.lineTo(points[2 * i + 2], points[2 * i + 3]);
            }
        } else {
            b.moveTo(points[0], points[1]);
            for (int i = 1; i < n; i++) b.lineTo(points[2 * i], points[2 * i + 1]);
        }
        rec->canvas->drawPath(b.detach(), p);
    }
#else
    if (!stub_shader_ok(shader)) { rec_fail(rec, SKB_UNSUP_SHADER); return; }
    rec->note((uint64_t)n * 17u + (uint64_t)mode);
#endif
}
extern "C" void skb_bitmap_forget(int64_t bitmap_id) {
    bool found = false;
    BmpCacheEntry gone; /* W34 锁外析构 */
    /* W41: forget from both pools (a bitmap can cross the 2MiB
     * line on resize). Sequential, never nested locks. */
    for (BmpCache *cache : {&BC(), &BC_large()}) {
        BmpCacheEntry entry;
        {
            std::lock_guard<std::mutex> lk(cache->mu);
            auto it = cache->index.find(bitmap_id);
            if (it != cache->index.end()) {
                cache->bytes -= it->second->second.bytes;
                entry = std::move(it->second->second);
                cache->lru.erase(it->second);
                cache->index.erase(it);
                found = true;
            }
        }
        entry = BmpCacheEntry(); /* 锁外析构 */
    }
    gone = BmpCacheEntry();
    if (found) stats_add(&skb_stats::bmp_forget);
}

extern "C" bool skb_rec_failed(const skb_recorder *rec) {
    return !rec || rec->failed;
}

#ifdef SKB_REAL_SKIA
namespace {
/* 位图 paint：只取 alpha/blend/FILTER（主线 paint_begin +
 * SetAlpha 同口径，颜色 RGB/style 不作用于位图）。 */
SkPaint bitmap_paint(const int32_t *paint) {
    SkPaint p = paint_from_slots(paint, nullptr);
    uint32_t alpha = paint ? ((uint32_t)paint[P_COLOR] >> 24) : 255;
    p.setColor((SkColor)((alpha << 24) | 0x00FFFFFFu));
    p.setStyle(SkPaint::kFill_Style);
    return p;
}
SkSamplingOptions bitmap_sampling(const int32_t *paint) {
    bool filter = paint && (paint[P_FLAGS] & 2);
    /* FILTER 线性（主线 kCGInterpolationDefault 近似 bilinear；
     * 缩小 mipmap 口径未对照，不擅自开 mipmap，raster 量化），
     * 无 FILTER 最近邻（主线 kCGInterpolationNone）。 */
    return SkSamplingOptions(filter ? SkFilterMode::kLinear
                                    : SkFilterMode::kNearest);
}
} /* namespace */
#endif

extern "C" void skb_rec_draw_bitmap(skb_recorder *rec, const skb_bitmap_ref *bmp,
                                    const float src[4], const float dst[4],
                                    const int32_t paint[SKB_PAINT_SLOTS]) {
    if (!rec || !bmp || !dst || paint_is_dst(paint)) return;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_BITMAP, rect_area(dst[0], dst[1], dst[2], dst[3])); rec->ops++;
    if (!finite4(dst[0], dst[1], dst[2], dst[3]) ||
        (src && !finite4(src[0], src[1], src[2], src[3]))) {
        rec_fail(rec, SKB_UNSUP_BITMAP); return;
    }
#ifdef SKB_REAL_SKIA
    sk_sp<SkImage> img;
    if (!bitmap_image(bmp, &img)) { rec_fail(rec, SKB_UNSUP_BITMAP); return; }
    SkPaint p = bitmap_paint(paint);
    SkSamplingOptions sampling = bitmap_sampling(paint);
    /* Large page downscaled to screen: mipmap sampling so
     * Ganesh does not fetch the full-res texture per frame. */
    if (paint && (paint[P_FLAGS] & 2) && dst) {
        float sw = src ? (src[2] - src[0]) : (float)bmp->w;
        float dw = dst[2] - dst[0]; if (dw < 0) dw = -dw;
        if (sw > 1024 && dw > 0 && dw < sw * 0.75f)
            sampling = SkSamplingOptions(
                SkFilterMode::kLinear, SkMipmapMode::kLinear);
    }
    /* dst 负宽高 = 镜像翻转（主线 CG 负尺寸 DrawImage 同义）：
     * 归一化矩形 + 绕中心镜像变换。 */
    float dl = dst[0], dt = dst[1], dr = dst[2], db = dst[3];
    bool flip_x = dr < dl, flip_y = db < dt;
    SkRect dst_r = SkRect::MakeLTRB(flip_x ? dr : dl, flip_y ? db : dt,
                                    flip_x ? dl : dr, flip_y ? dt : db);
    /* FPS round: no flip needs no save/restore state ops. */
    int count = (flip_x || flip_y) ? rec->canvas->save() : -1;
    if (flip_x) {
        rec->canvas->translate(dl + dr, 0);
        rec->canvas->scale(-1, 1);
    }
    if (flip_y) {
        rec->canvas->translate(0, dt + db);
        rec->canvas->scale(1, -1);
    }
    if (src) {
        rec->canvas->drawImageRect(
            img, SkRect::MakeLTRB(src[0], src[1], src[2], src[3]), dst_r,
            sampling, &p, SkCanvas::kStrict_SrcRectConstraint);
    } else {
        rec->canvas->drawImageRect(img, dst_r, sampling, &p);
    }
    if (count >= 0) rec->canvas->restoreToCount(count);
#else
    (void)src;
    if (!bitmap_image(bmp)) { rec_fail(rec, SKB_UNSUP_BITMAP); return; }
    rec->note((uint64_t)bmp->bitmap_id ^ bmp->content_version);
#endif
}

extern "C" void skb_rec_draw_bitmap_matrix(skb_recorder *rec,
                                           const skb_bitmap_ref *bmp,
                                           const skb_matrix m,
                                           const int32_t paint[SKB_PAINT_SLOTS]) {
    if (!rec || !bmp || !m || paint_is_dst(paint)) return;
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_BITMAP, (double)bmp->w * bmp->h); rec->ops++;
    for (int i = 0; i < 6; i++)
        if (!std::isfinite(m[i])) { rec_fail(rec, SKB_UNSUP_BITMAP); return; }
#ifdef SKB_REAL_SKIA
    sk_sp<SkImage> img;
    if (!bitmap_image(bmp, &img)) { rec_fail(rec, SKB_UNSUP_BITMAP); return; }
    SkPaint p = bitmap_paint(paint);
    int count = rec->canvas->save();
    rec->canvas->concat(matrix_of(m));
    rec->canvas->drawImageRect(
        img, SkRect::MakeWH((float)bmp->w, (float)bmp->h),
        bitmap_sampling(paint), &p);
    rec->canvas->restoreToCount(count);
#else
    if (!bitmap_image(bmp)) { rec_fail(rec, SKB_UNSUP_BITMAP); return; }
    rec->note((uint64_t)bmp->bitmap_id ^ bmp->content_version ^ 0x4d415452u);
#endif
}

extern "C" void skb_rec_draw_text(skb_recorder *rec, const skb_glyph_run *runs,
                                  int n_runs, float x, float y, float width,
                                  const int32_t paint[SKB_PAINT_SLOTS],
                                  const skb_shader_spec *shader) {
    if (!rec || paint_is_dst(paint)) return;
    if (n_runs < 0 || (n_runs > 0 && !runs) ||
        !std::isfinite(x) || !std::isfinite(y) || !std::isfinite(width)) {
        rec_fail(rec, SKB_UNSUP_TEXT);
        stats_add(&skb_stats::text_fallback);
        return;
    }
    uint64_t total_glyphs = 0;
    for (int i = 0; i < n_runs; i++) {
        const skb_glyph_run &r = runs[i];
        if (r.n_glyphs < 0 || !r.ct_font || !(r.font_size > 0) ||
            !std::isfinite(r.font_size) ||
            (r.n_glyphs > 0 && (!r.glyph_ids || !r.positions_xy))) {
            /* fallback run 取不到字体：整行回退，不错字 */
            rec_fail(rec, SKB_UNSUP_TEXT);
            stats_add(&skb_stats::text_fallback);
            stats_add(&skb_stats::typeface_fail);
            return;
        }
        total_glyphs += (uint64_t)r.n_glyphs;
    }
    rec_note_paint(rec, paint);
    note_op(SKB_OP_DRAW_GLYPHS, (double)width *
            (paint ? paint_f(paint, P_TEXTSIZE) : 12.0f));
    rec->ops++;
#ifdef SKB_REAL_SKIA
    sk_sp<SkShader> sh;
    if (shader && !(sh = shader_from_spec(shader, paint))) {
        rec_fail(rec, SKB_UNSUP_SHADER); return;
    }
    /* 先全建 blob 再画：任一 run 失败整行不画（无半行残影
     * 进影子帧；上屏帧本就不受影子影响）。 */
    std::vector<sk_sp<SkTextBlob>> blobs;
    blobs.reserve((size_t)n_runs);
    for (int i = 0; i < n_runs; i++) {
        const skb_glyph_run &r = runs[i];
        if (r.n_glyphs == 0) continue;
        /* W40 typeface cache: SkMakeTypefaceFromCTFont per run
         * minted a new typeface identity every frame, defeating
         * the Ganesh glyph atlas (textRuns=2138, glyphs=26169
         * per W39 session). Key retains the CTFont so the
         * pointer cannot be recycled under us; bounded 64,
         * cleared wholesale (releases retains) when full. */
        sk_sp<SkTypeface> face;
        {
            static std::mutex tf_mu;
            static std::map<const void *, sk_sp<SkTypeface>> tf_cache;
            std::lock_guard<std::mutex> lk(tf_mu);
            auto it = tf_cache.find(r.ct_font);
            if (it != tf_cache.end()) {
                face = it->second;
            } else {
                face = SkMakeTypefaceFromCTFont((CTFontRef)r.ct_font);
                if (face) {
                    if (tf_cache.size() >= 64) {
                        for (auto &kv : tf_cache)
                            CFRelease((CFTypeRef)kv.first);
                        tf_cache.clear();
                    }
                    CFRetain((CFTypeRef)r.ct_font);
                    tf_cache[r.ct_font] = face;
                }
            }
        }
        if (!face) {
            rec_fail(rec, SKB_UNSUP_TEXT);
            stats_add(&skb_stats::text_fallback);
            stats_add(&skb_stats::typeface_fail);
            return;
        }
        SkFont font(face, r.font_size);
        float sx = r.scale_x > 0 ? r.scale_x : 1.0f;
        font.setScaleX(sx);
        font.setSkewX(r.skew_x); /* 符号与主线 text matrix 对齐推导见报告 */
        font.setHinting(SkFontHinting::kNone); /* CoreText 无 hinting 口径 */
        font.setSubpixel(true);
        font.setEdging(paint && (paint[P_FLAGS] & 1)
                           ? SkFont::Edging::kAntiAlias
                           : SkFont::Edging::kAlias);
        SkTextBlobBuilder builder;
        const SkTextBlobBuilder::RunBuffer &buf =
            builder.allocRunPos(font, r.n_glyphs);
        for (int g = 0; g < r.n_glyphs; g++) {
            buf.glyphs[g] = r.glyph_ids[g];
            float px = r.positions_xy[2 * g];
            float py = r.positions_xy[2 * g + 1]; /* CoreText y 向上 */
            buf.points()[g] = SkPoint::Make(x + px * sx - r.skew_x * py,
                                            y - py);
        }
        sk_sp<SkTextBlob> blob = builder.make();
        if (!blob) {
            rec_fail(rec, SKB_UNSUP_TEXT);
            stats_add(&skb_stats::text_fallback);
            return;
        }
        blobs.push_back(blob);
    }
    SkPaint p = paint_from_slots(paint, sh);
    if (paint) {
        int style = paint[P_STYLE];
        bool bold = (paint[P_FLAGS] & 4) != 0; /* PF_FAKEBOLD */
        if (bold && style == 0) {
            /* fakeBold 保持主线描边法：fill+stroke，宽 textSize/24 */
            p.setStyle(SkPaint::kStrokeAndFill_Style);
            p.setStrokeWidth(paint_f(paint, P_TEXTSIZE) / 24.0f);
        }
    }
    for (auto &blob : blobs) rec->canvas->drawTextBlob(blob, 0, 0, p);
    if (paint && (paint[P_FLAGS] & (8 | 16))) { /* underline/strike */
        float ts = paint_f(paint, P_TEXTSIZE);
        float th = ts / 18.0f > 1 ? ts / 18.0f : 1.0f;
        SkPaint lp = paint_from_slots(paint, nullptr);
        lp.setStyle(SkPaint::kFill_Style); /* 主线实色 FillRect，无 shader */
        if (paint[P_FLAGS] & 8)
            rec->canvas->drawRect(SkRect::MakeXYWH(x, y + ts / 9.0f,
                                                   width, th), lp);
        if (paint[P_FLAGS] & 16)
            rec->canvas->drawRect(SkRect::MakeXYWH(x, y - ts * 0.3f,
                                                   width, th), lp);
    }
#else
    if (!stub_shader_ok(shader)) { rec_fail(rec, SKB_UNSUP_SHADER); return; }
    rec->note(total_glyphs * 29u + (uint64_t)(x + y));
#endif
    stats_add(&skb_stats::text_runs, (uint64_t)n_runs);
    stats_add(&skb_stats::text_glyphs, total_glyphs);
}

extern "C" void skb_rec_draw_picture(skb_recorder *rec, skb_picture *node,
                                     const skb_matrix m, int alpha,
                                     const float clip[4]) {
    if (!rec || !node) return;
    note_op(SKB_OP_DRAW_PICTURE, (double)node->w * node->h); rec->ops++;
    rec->first_op_done = true;
    if (alpha <= 0) { /* W40: invisible node, record nothing */
        g_layer_culled.fetch_add(1, std::memory_order_relaxed);
        return;
    }
    /* FPS round: a full-size opaque child at identity covers
     * the picture at any op position (was first-op only). */
    bool m_identity = !m || (m[0] == 1 && m[1] == 0 && m[2] == 0 &&
                             m[3] == 0 && m[4] == 1 && m[5] == 0);
    if (alpha >= 255 && node->covers_full_opaque &&
        node->w == rec->w && node->h == rec->h && m_identity &&
        (!clip || (clip[0] <= 0 && clip[1] <= 0 &&
                   clip[2] >= rec->w && clip[3] >= rec->h)) &&
        rec_covers_possible(rec))
        rec->covers_full_opaque = true;
#ifdef SKB_REAL_SKIA
    if (!node->pic) { rec->tainted = true; return; }
    /* W40 direct draw / cull / isolation. W39 device: bounded
     * isolation layers still totalled ~42-44 MPx per present
     * (~11x the 3.78 MPx screen) at ~23-30 layers/frame, and
     * replayMs+flushMs stayed ~14.3ms -- the layer fill, not
     * the ops, is the GL cost. A picture proven pure SRC_OVER
     * (needs_isolation=false, recording-side analysis incl.
     * erase conversion) at alpha 255 composites identically
     * drawn direct, clipped to bounds+96 (the W39 layer
     * extent). Alpha<255 (group alpha) and destination-blend
     * pictures keep the bounded isolation layer. Fully
     * offscreen pictures (bounds+96 misses clip and canvas
     * clip) are skipped entirely -- W39 drew them into a
     * FULL unbounded layer when the intersect came up empty.
     * FPS round: the direct path no longer records
     * save+concat+clip+clip+draw+restore per edge. For an
     * axis-aligned child matrix the effective clip
     * (extent n clip, transformed to parent space) is one
     * clipRect, or none when it already covers the canvas
     * clip; drawPicture(matrix) replaces concat. State ops
     * were ~75% of recorded ops and flush 4-10ms/frame. */
    SkRect bounds = node->pic->cullRect();
    bool bounded = bounds.isFinite() && !bounds.isEmpty();
    SkRect extent = bounds;
    if (bounded) extent.outset(96.0f, 96.0f);
    bool axis_aligned = !m || (m[1] == 0 && m[3] == 0 &&
                               m[0] > 0 && m[4] > 0);
    if (bounded && alpha >= 255 && !node->needs_isolation &&
        axis_aligned) {
        SkRect eff = extent;
        if (clip && !eff.intersect(SkRect::MakeLTRB(
                clip[0], clip[1], clip[2], clip[3]))) {
            g_layer_culled.fetch_add(1,
                                     std::memory_order_relaxed);
            return;
        }
        float sx = m ? m[0] : 1.0f, sy = m ? m[4] : 1.0f;
        float tx = m ? m[2] : 0.0f, ty = m ? m[5] : 0.0f;
        SkRect eff_parent = SkRect::MakeLTRB(
            eff.fLeft * sx + tx, eff.fTop * sy + ty,
            eff.fRight * sx + tx, eff.fBottom * sy + ty);
        if (rec->canvas->isClipEmpty()) {
            g_layer_culled.fetch_add(1,
                                     std::memory_order_relaxed);
            return;
        }
        SkRect local = rec->canvas->getLocalClipBounds();
        if (local.isFinite() && !local.isEmpty()) {
            SkRect vis = eff_parent;
            if (!vis.intersect(local) || vis.isEmpty()) {
                g_layer_culled.fetch_add(
                    1, std::memory_order_relaxed);
                return;
            }
        }
        bool clip_redundant =
            local.isFinite() && !local.isEmpty() &&
            eff_parent.fLeft <= local.fLeft &&
            eff_parent.fTop <= local.fTop &&
            eff_parent.fRight >= local.fRight &&
            eff_parent.fBottom >= local.fBottom;
        SkMatrix mat;
        const SkMatrix *matp = nullptr;
        if (m && !m_identity) {
            mat = matrix_of(m);
            matp = &mat;
        }
        if (clip_redundant) {
            g_clip_skip.fetch_add(1, std::memory_order_relaxed);
            rec->canvas->drawPicture(node->pic.get(), matp,
                                     nullptr);
        } else {
            int count = rec->canvas->save();
            rec->canvas->clipRect(eff_parent);
            rec->canvas->drawPicture(node->pic.get(), matp,
                                     nullptr);
            rec->canvas->restoreToCount(count);
        }
        g_pic_fast.fetch_add(1, std::memory_order_relaxed);
        g_layer_direct.fetch_add(1, std::memory_order_relaxed);
        g_layer_direct_area.fetch_add(
            (uint64_t)(bounds.width() * bounds.height()),
            std::memory_order_relaxed);
        return;
    }
    int count = rec->canvas->save();
    if (m) rec->canvas->concat(matrix_of(m));
    if (clip) rec->canvas->clipRect(SkRect::MakeLTRB(clip[0], clip[1], clip[2], clip[3]));
    if (bounded) {
        SkRect vis = extent;
        bool vis_ok = true;
        if (clip) {
            SkRect cl = SkRect::MakeLTRB(clip[0], clip[1],
                                         clip[2], clip[3]);
            vis_ok = vis.intersect(cl);
        }
        if (vis_ok) {
            SkRect local = rec->canvas->getLocalClipBounds();
            if (local.isFinite() && !local.isEmpty())
                vis_ok = vis.intersect(local);
            else if (rec->canvas->isClipEmpty())
                vis_ok = false;
        }
        if (!vis_ok || vis.isEmpty()) {
            g_layer_culled.fetch_add(1, std::memory_order_relaxed);
            rec->canvas->restoreToCount(count);
            return;
        }
    }
    if (bounded && alpha >= 255 && !node->needs_isolation) {
        /* Direct (rotated/skewed matrix): clip to extent. */
        rec->canvas->clipRect(extent);
        rec->canvas->drawPicture(node->pic);
        g_layer_direct.fetch_add(1, std::memory_order_relaxed);
        g_layer_direct_area.fetch_add(
            (uint64_t)(bounds.width() * bounds.height()),
            std::memory_order_relaxed);
        rec->canvas->restoreToCount(count);
        return;
    }
    {
        SkPaint paint;
        paint.setAlphaf(alpha >= 255 ? 1.0f : alpha / 255.0f);
        SkRect layer = extent;
        bool layer_bounded = bounded;
        if (layer_bounded && clip) {
            SkRect cl = SkRect::MakeLTRB(clip[0], clip[1],
                                         clip[2], clip[3]);
            if (!layer.intersect(cl)) layer_bounded = false;
        }
        if (layer_bounded && !layer.isEmpty()) {
            g_layer_bounded.fetch_add(1, std::memory_order_relaxed);
            g_layer_bounded_area.fetch_add(
                (uint64_t)(layer.width() * layer.height()),
                std::memory_order_relaxed);
            if (clip)
                g_layer_clip_area.fetch_add((uint64_t)(
                    (clip[2] - clip[0]) * (clip[3] - clip[1])),
                    std::memory_order_relaxed);
            rec->canvas->saveLayer(&layer, &paint);
        } else {
            g_layer_full.fetch_add(1, std::memory_order_relaxed);
            rec->canvas->saveLayer(nullptr, &paint);
        }
        rec->canvas->drawPicture(node->pic);
        rec->canvas->restore();
    }
    rec->canvas->restoreToCount(count);
#else
    (void)clip;
    if (alpha >= 255 && !node->needs_isolation) {
        g_layer_direct.fetch_add(1, std::memory_order_relaxed);
        g_pic_fast.fetch_add(1, std::memory_order_relaxed);
    }
    rec->note(node->checksum ^ (uint64_t)alpha);
#endif
}

extern "C" skb_picture *skb_rec_finish(skb_recorder *rec) {
    if (!rec) return nullptr;
    uint64_t elapsed = now_ns() - rec->begin_ns;
    bool tainted = rec->tainted;
    bool failed = rec->failed; /* W27 未覆盖整帧回退，不锁存 */
    skb_picture *pic = nullptr;
    if (!tainted && !failed) {
        pic = new (std::nothrow) skb_picture();
        if (pic) {
            pic->w = rec->w; pic->h = rec->h; pic->op_count = rec->ops;
            pic->needs_isolation = rec->needs_isolation;
            pic->covers_full_opaque = rec->covers_full_opaque;
#ifdef SKB_REAL_SKIA
            pic->pic = rec->recorder.finishRecordingAsPicture();
            rec->canvas = nullptr; /* W42: pool must not re-finish */
            if (!pic->pic) { delete pic; pic = nullptr; tainted = true; }
#else
            pic->checksum = rec->checksum;
#endif
        } else {
            tainted = true;
        }
    }
    rec_pool_put(rec); /* W42 */
    {
        std::lock_guard<std::mutex> lk(S().mu);
        S().st.record_ns_total += elapsed;
        if (pic) {
            S().st.frames_recorded++;
            S().consecutive_taints = 0;
        } else if (failed && !tainted) {
            /* 已知未覆盖：不计 taint、不锁存（主线 abandon 同口径） */
        } else {
            S().st.record_taints++;
            if (++S().consecutive_taints >= S().cfg.record_taint_latch_threshold)
                latch_locked(SKB_LATCH_RECORD_TAINT);
        }
    }
    return pic;
}

/* ---------------- Present 队列 ---------------- */

extern "C" bool skb_seq_newer(uint64_t a, uint64_t b) {
    return (int64_t)(a - b) > 0;
}

/* W34 submit 内核：只做队列簿记，绝不 unref/drain——guard
 * 线程在 G().mu 临界区内调用它（B4 竞态关闭），临界区内
 * 析构 picture 会让 Java 调用方超时后重acquire G().mu 时
 * 被析构时长阻塞（40ms 有界等待被击穿）。被覆盖旧帧经
 * *dropped_out 交调用方在所有锁外 unref。 */
namespace {
skb_status present_submit_internal(skb_picture *pic, uint64_t seq,
                                   skb_picture **dropped_out) {
    *dropped_out = nullptr;
    skb_status rc = SKB_OK;
    {
        std::lock_guard<std::mutex> lk(S().mu);
        sync_mode_locked(); /* 与紧急降级对账 */
        if (!S().inited || S().mode != SKB_MODE_SKIA ||
            S().a_mode.load(std::memory_order_relaxed) != SKB_MODE_SKIA ||
            (!S().cfg.shadow_cpu_consumer && !S().gl_ready)) {
            /* W28 上屏形态：GL 未就绪不接受发布，调用方发留底帧 */
            rc = SKB_ERR_WRONG_MODE;
        } else if (pic->w != S().cfg.surface_w || pic->h != S().cfg.surface_h) {
            S().st.rejected_size++;
            rc = SKB_ERR_SIZE;
        } else if (S().has_last_seq && !skb_seq_newer(seq, S().last_seq)) {
            S().st.rejected_stale++;
            rc = SKB_ERR_STALE_SEQ;
        } else {
            uint64_t tnow = now_ns();
            if (S().has_queued) { /* latest-wins：覆盖旧帧，Java 永不阻塞 */
                *dropped_out = S().queued;
                S().st.dropped_latest++;
                /* 覆盖不刷新 queued_since：GL 持续不取帧时
                 * 队列年龄从首次入队起算，看门狗才能判定。
                 * W34: 覆盖时队列已陈旧 >500ms 计数，Java 侧
                 * 独立证据（GL 未取帧），进 w34 里程碑/status。 */
                uint64_t qs = S().a_queued_since_ns.load(
                    std::memory_order_relaxed);
                if (qs && tnow > qs && tnow - qs > 500000000ull)
                    S().a_submit_stale.fetch_add(
                        1, std::memory_order_relaxed);
                if (!qs) /* 防御：深度>0 而 since=0 时补置位 */
                    S().a_queued_since_ns.store(
                        tnow, std::memory_order_relaxed);
            } else {
                S().a_queued_since_ns.store(tnow,
                                            std::memory_order_relaxed);
            }
            S().queued = pic; S().queued_seq = seq; S().has_queued = true;
            S().a_queue_depth.store(1, std::memory_order_relaxed);
            S().a_queued_seq.store(seq, std::memory_order_relaxed);
            S().last_seq = seq; S().has_last_seq = true;
            S().st.submitted++;
            S().a_submitted.fetch_add(1, std::memory_order_relaxed);
            S().a_last_submit_ns.store(tnow,
                                       std::memory_order_relaxed);
        }
    }
    if (rc == SKB_OK) S().cv_present.notify_all(); /* W40 */
    return rc;
}
} /* namespace */
extern "C" skb_status skb_present_submit(skb_picture *pic, uint64_t seq) {
    if (!pic) return SKB_ERR_BAD_ARG;
    skb_picture *dropped = nullptr;
    skb_status rc = present_submit_internal(pic, seq, &dropped);
    skb_picture_unref(dropped); /* 锁外释放，避免析构重入 */
    /* W34 不再 submit 内 drain deferred：析构不在发布路径，
     * 看门狗 tick（250ms）统一 drain。 */
    return rc;
}

extern "C" bool skb_present_take(skb_frame *out) {
    if (!out) return false;
    S().a_take_calls.fetch_add(1, std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> lk(S().mu);
        if (!S().has_queued) return false;
        out->pic = S().queued; out->seq = S().queued_seq;
        out->w = S().queued->w; out->h = S().queued->h;
        S().queued = nullptr; S().has_queued = false;
        S().a_queued_since_ns.store(0, std::memory_order_relaxed);
        S().a_queue_depth.store(0, std::memory_order_relaxed);
        S().a_queued_seq.store(0, std::memory_order_relaxed);
        S().st.taken++;
        S().a_taken.fetch_add(1, std::memory_order_relaxed);
        uint64_t tnow = now_ns();
        S().a_last_take_ns.store(tnow, std::memory_order_relaxed);
        /* 在途未决：replay 返回或丢弃 resolve 前年龄持续增长 */
        S().a_taken_pending_seq.store(out->seq,
                                      std::memory_order_relaxed);
        S().a_taken_pending_since_ns.store(tnow,
                                           std::memory_order_relaxed);
    }
    /* W34 不再 take 内 drain：GL 线程不做 picture 析构，
     * 看门狗 tick 统一 drain。 */
    return true;
}

/* W40 event-driven GL pacing: block until a frame is queued
 * or timeout. W39 GL loop woke every 8.33ms to poll
 * (takeCalls=6480 for 1033 hits) and a frame submitted just
 * after a check waited up to a full interval before replay.
 * Submit notifies; timeout keeps watchdog heartbeat and
 * cpu/gpu/app frame polling alive. Returns queued-ness. */
extern "C" bool skb_present_wait(int timeout_ms) {
    if (timeout_ms <= 0) return S().a_queue_depth.load(
        std::memory_order_relaxed) > 0;
    g_present_waits.fetch_add(1, std::memory_order_relaxed);
    std::unique_lock<std::mutex> lk(S().mu);
    bool queued = S().cv_present.wait_for(
        lk, std::chrono::milliseconds(timeout_ms),
        [] { return S().has_queued || !S().inited; });
    if (queued && S().has_queued)
        g_present_wait_wakes.fetch_add(1, std::memory_order_relaxed);
    return S().has_queued;
}
extern "C" void skb_gl_note_external(void) {
    g_gl_external_dirty.store(true, std::memory_order_relaxed);
}

/* W33 二轮 B1: GL 线程已处置 taken 帧（仲裁丢弃/底图丢弃/
 * replay 失败收尾）时清在途未决，静态画面不再残留
 * taken>replayed 误触发。seq 不匹配（skia_last 重绘等已
 * resolve 的旧帧）无操作。replay 正常/失败返回在桥接内
 * 自行 resolve，调用方丢弃路径须调本函数。 */
extern "C" void skb_present_resolved(uint64_t seq) {
    if (S().a_taken_pending_seq.load(std::memory_order_relaxed) == seq &&
        seq != 0) {
        S().a_taken_pending_since_ns.store(0, std::memory_order_relaxed);
        S().a_taken_pending_seq.store(0, std::memory_order_relaxed);
    }
}

/* ---------------- W33 内容守卫专用线程 ----------------
 * 状态机（G().mu 保护）：idle -> running -> done -> idle；
 * 调用方超时置 abandoned，guard 完成时丢弃结果回 idle。
 * guard 线程 detached、进程级单例、跨会话复用：raster 真卡死
 * 时它永久忙，后续候选恒 BUSY 走留底 + 看门狗锁存降级，
 * Java 主线程与 GL 线程都不被它拖住（只共享 picture 只读
 * 回放与原子计数，不拿 S().mu 做 raster）。 */
namespace {
struct Guard {
    std::mutex mu;
    std::condition_variable cv_work, cv_done;
    bool started = false;
    int state = 0; /* 0 idle, 1 running, 2 done */
    bool abandoned = false;
    bool diag_only = false; /* W36: async content diag, never submits */
    skb_picture *pic = nullptr;
    uint64_t seq = 0;
    skb_guard_verdict result = SKB_GUARD_FAIL;
    skb_guard_stats_t last_stats{}; /* W35 采样证据，G().mu 保护 */
    bool has_stats = false;
    uint8_t *buf = nullptr;
    size_t cap = 0;
};
Guard &G() { static Guard *g = new Guard(); return *g; }

/* 主区近均匀判定（与 W32 同口径）：1/8 缩放 CPU 回放，
 * 采样 12%–88% 高，量化色 ≤2 或近全透明判 blank。
 * 只在 guard 线程调用，buf 为其私有 scratch。 */
skb_guard_verdict guard_raster_verdict(skb_picture *pic, uint64_t seq,
                                       skb_guard_stats_t *stats) {
    std::memset(stats, 0, sizeof(*stats));
    stats->seq = seq;
    stats->pic_w = pic->w; stats->pic_h = pic->h;
    stats->op_count = pic->op_count;
    int pw = pic->w, ph = pic->h;
    if (pw <= 0 || ph <= 0) {
        stats->verdict = SKB_GUARD_FAIL;
        return SKB_GUARD_FAIL;
    }
    int rw = pw / 8; if (rw < 16) rw = 16;
    int rh = ph / 8; if (rh < 16) rh = 16;
    size_t bytes = (size_t)rw * (size_t)rh * 4;
    if (bytes > G().cap) {
        uint8_t *nb = (uint8_t *)std::realloc(G().buf, bytes);
        if (!nb) return SKB_GUARD_FAIL;
        G().buf = nb; G().cap = bytes;
    }
    uint64_t t0 = now_ns();
    skb_status st = skb_picture_rasterize_cpu(pic, G().buf, rw, rh,
                                              rw * 4);
    S().a_guard_raster_ns.fetch_add(now_ns() - t0,
                                    std::memory_order_relaxed);
    if (st != SKB_OK) {
        stats->verdict = SKB_GUARD_FAIL;
        return SKB_GUARD_FAIL;
    }
    S().a_guard_checked.fetch_add(1, std::memory_order_relaxed);
    stats->raster_w = rw; stats->raster_h = rh;
    stats->sample_y0 = rh * 12 / 100;
    stats->sample_y1 = rh * 88 / 100;
#ifndef SKB_REAL_SKIA
    stats->verdict = SKB_GUARD_PUBLISHED;
    return SKB_GUARD_PUBLISHED; /* stub 无真光栅，不判 blank */
#else
    /* W35 全扫描采样带算证据统计；判定口径与 W32-W34 完全
     * 相同（alpha>=8 像素的量化色 <=2 判 blank，近全透明
     * distinct=0 同判），只多算 distinct/占比/方差/哈希，
     * 不改阈值、不放行 W31 空白形态。45k 像素全扫描远
     * 小于 raster 回放本身（真机 avg 639us）。 */
    int y0 = stats->sample_y0, y1 = stats->sample_y1;
    static thread_local uint32_t counts[4096];
    std::memset(counts, 0, sizeof(counts));
    uint64_t total = 0, opaque = 0;
    double sum = 0, sumsq = 0;
    uint64_t hash = 1469598103934665603ull;
    for (int y = y0; y < y1; y++) {
        const uint8_t *row = G().buf + (size_t)y * (size_t)rw * 4;
        for (int x = 0; x < rw; x++) {
            const uint8_t *px = row + (size_t)x * 4;
            total++;
            if ((x & 3) == 0 && (y & 3) == 0) {
                hash ^= (uint64_t)(px[0] >> 4) |
                        ((uint64_t)(px[1] >> 4) << 4) |
                        ((uint64_t)(px[2] >> 4) << 8) |
                        ((uint64_t)(px[3] >> 4) << 12);
                hash *= 1099511628211ull;
            }
            if (px[3] < 8) continue;
            opaque++;
            uint32_t q = ((uint32_t)(px[0] >> 4) << 8) |
                         ((uint32_t)(px[1] >> 4) << 4) | (px[2] >> 4);
            counts[q]++;
            double lum = 0.299 * px[0] + 0.587 * px[1] + 0.114 * px[2];
            sum += lum; sumsq += lum * lum;
        }
    }
    int distinct = 0; uint32_t dom_q = 0, dom_n = 0;
    for (int i = 0; i < 4096; i++) {
        if (!counts[i]) continue;
        distinct++;
        if (counts[i] > dom_n) { dom_n = counts[i]; dom_q = (uint32_t)i; }
    }
    stats->distinct_q = distinct;
    stats->opaque_ratio = total ? (double)opaque / (double)total : 0;
    stats->non_dominant_ratio =
        opaque ? 1.0 - (double)dom_n / (double)opaque : 0;
    if (opaque) {
        double mean = sum / (double)opaque;
        double var = sumsq / (double)opaque - mean * mean;
        stats->variance = var > 0 ? var : 0;
    }
    stats->dominant_argb = 0xff000000u |
        (((dom_q >> 8) & 15) * 17u << 16) |
        (((dom_q >> 4) & 15) * 17u << 8) | ((dom_q & 15) * 17u);
    stats->hash = hash;
    skb_guard_verdict v = distinct > 2 ? SKB_GUARD_PUBLISHED
                                       : SKB_GUARD_BLANK;
    stats->verdict = v;
    return v;
#endif
}

void guard_thread_main() {
    /* W40: diag raster must not compete with Java/GL threads
     * for P-cores during scroll. */
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    pthread_setname_np("SkiaGuard");
    for (;;) {
        skb_picture *pic;
        uint64_t seq;
        bool diag_only;
        {
            std::unique_lock<std::mutex> lk(G().mu);
            G().cv_work.wait(lk, [] { return G().state == 1; });
            pic = G().pic; seq = G().seq; diag_only = G().diag_only;
        }
        S().a_guard_busy_now.store(true, std::memory_order_relaxed);
        S().a_guard_start_ns.store(now_ns(), std::memory_order_relaxed);
        skb_guard_stats_t stats;
        skb_guard_verdict v = guard_raster_verdict(pic, seq, &stats);
        if (v == SKB_GUARD_BLANK)
            S().a_guard_bad.fetch_add(1, std::memory_order_relaxed);
        else if (v == SKB_GUARD_FAIL)
            S().a_guard_fail.fetch_add(1, std::memory_order_relaxed);
        /* W33 二轮 B4: abandoned 判定、submit、结果置位在
         * 同一 G().mu 临界区内完成，关闭迟到发布竞态：
         * 调用方超时置 abandoned 必须先拿到 G().mu——要么
         * 它先拿到（abandoned=true，本帧不提交、迟到丢弃），
         * 要么 guard 先拿到并在区内提交+置 state=2（调用方
         * wait_for 醒来见 state=2 返回 PUBLISHED，不走留底，
         * 无双发布）。不存在「读 abandoned 后、submit 前
         * 超时」窗口。锁序 G().mu -> S().mu（submit 内），
         * 全仓无反向嵌套（abandon/shutdown 只拿 G().mu，
         * latch 只拿 S().mu）。submit 成功队列拥有 pic，
         * 其余 verdict 锁外 unref。 */
        bool need_unref = true;
        skb_picture *dropped = nullptr; /* W34 锁外 unref */
        {
            std::lock_guard<std::mutex> lk(G().mu);
            G().last_stats = stats; /* W35 证据与提交同临界区 */
            G().has_stats = true;
            if (diag_only) {
                /* W36 diag: stats only, frame already published
                 * directly; never submit a second copy. */
            } else if (v == SKB_GUARD_PUBLISHED && !G().abandoned) {
                /* W34 submit 内核无析构/drain，G().mu 临界区
                 * 只剩簿记，Java 超时重acquire 不被析构阻塞。 */
                if (present_submit_internal(pic, seq, &dropped) == SKB_OK)
                    need_unref = false;
                else
                    v = SKB_GUARD_REJECTED;
            } else if (v == SKB_GUARD_PUBLISHED) {
                v = SKB_GUARD_TIMEOUT; /* 已超时走留底，迟到不发布 */
            }
            G().pic = nullptr;
            if (diag_only) {
                G().diag_only = false;
                G().abandoned = false;
                G().state = 0;
            } else if (G().abandoned) {
                G().abandoned = false;
                G().state = 0;
            } else {
                G().result = v;
                G().state = 2;
            }
        }
        S().a_guard_busy_now.store(false, std::memory_order_relaxed);
        if (need_unref) skb_picture_unref(pic);
        skb_picture_unref(dropped); /* 被覆盖旧帧，锁外析构 */
        G().cv_done.notify_all();
    }
}

void guard_ensure_thread_locked() {
    if (G().started) return;
    G().started = true;
    std::thread(guard_thread_main).detach();
}

void guard_abandon_pending(void) {
    std::lock_guard<std::mutex> lk(G().mu);
    if (G().state == 1) G().abandoned = true;
    else if (G().state == 2) { G().state = 0; G().abandoned = false; }
}
} /* namespace */

extern "C" skb_guard_verdict skb_guard_check_bounded(skb_picture *pic,
                                                     uint64_t seq,
                                                     int timeout_ms) {
    if (!pic) return SKB_GUARD_FAIL;
    if (timeout_ms <= 0) timeout_ms = 40;
    std::unique_lock<std::mutex> lk(G().mu);
    guard_ensure_thread_locked();
    if (G().state != 0) {
        /* 上一候选 raster 未完（慢或卡死）：本帧立即走留底，
         * Java 主线程零等待。 */
        lk.unlock();
        skb_picture_unref(pic);
        S().a_guard_busy.fetch_add(1, std::memory_order_relaxed);
        return SKB_GUARD_BUSY;
    }
    G().pic = pic; G().seq = seq; G().abandoned = false;
    G().diag_only = false;
    G().state = 1;
    G().cv_work.notify_all();
    bool done = G().cv_done.wait_for(
        lk, std::chrono::milliseconds(timeout_ms),
        [] { return G().state == 2; });
    if (!done) {
        G().abandoned = true; /* 迟到结果丢弃，pic 归 guard 线程 */
        S().a_guard_timeout.fetch_add(1, std::memory_order_relaxed);
        return SKB_GUARD_TIMEOUT;
    }
    skb_guard_verdict v = G().result;
    G().state = 0;
    return v;
}

/* W36: non-blocking content diagnostic. The direct-GPU path
 * publishes without the guard; every Nth published picture is
 * rasterized here at 1/8 scale purely as proof (distinct/hash in
 * last_stats). Returns false when busy (caller keeps pic), true
 * when accepted (bridge owns pic). Never blocks the caller. */
extern "C" bool skb_guard_diag_async(skb_picture *pic, uint64_t seq) {
    if (!pic) return false;
    std::lock_guard<std::mutex> lk(G().mu);
    guard_ensure_thread_locked();
    if (G().state != 0) return false;
    G().pic = pic; G().seq = seq; G().abandoned = false;
    G().diag_only = true;
    G().state = 1;
    G().cv_work.notify_all();
    return true;
}
extern "C" bool skb_guard_last_stats(skb_guard_stats_t *out) {
    if (!out) return false;
    std::lock_guard<std::mutex> lk(G().mu);
    if (!G().has_stats) return false;
    *out = G().last_stats;
    return true;
}

extern "C" void skb_watchdog_snapshot(skb_watchdog_snapshot_t *out) {
    if (!out) return;
    std::memset(out, 0, sizeof(*out));
    out->mode = (int)skb_session_mode();
    out->gl_ready = skb_session_gl_ready();
    out->replay_in_progress =
        S().a_replay_in_progress.load(std::memory_order_relaxed);
    out->guard_busy =
        S().a_guard_busy_now.load(std::memory_order_relaxed);
    out->submitted = S().a_submitted.load(std::memory_order_relaxed);
    out->taken = S().a_taken.load(std::memory_order_relaxed);
    out->replayed = S().a_replayed.load(std::memory_order_relaxed);
    out->guard_checked =
        S().a_guard_checked.load(std::memory_order_relaxed);
    out->guard_bad = S().a_guard_bad.load(std::memory_order_relaxed);
    out->guard_fail = S().a_guard_fail.load(std::memory_order_relaxed);
    out->guard_timeout =
        S().a_guard_timeout.load(std::memory_order_relaxed);
    out->guard_busy_count =
        S().a_guard_busy.load(std::memory_order_relaxed);
    out->guard_raster_ns_total =
        S().a_guard_raster_ns.load(std::memory_order_relaxed);
    out->last_submit_ns =
        S().a_last_submit_ns.load(std::memory_order_relaxed);
    out->last_take_ns =
        S().a_last_take_ns.load(std::memory_order_relaxed);
    out->last_replay_start_ns =
        S().a_last_replay_start_ns.load(std::memory_order_relaxed);
    out->last_replay_end_ns =
        S().a_last_replay_end_ns.load(std::memory_order_relaxed);
    out->guard_start_ns =
        S().a_guard_start_ns.load(std::memory_order_relaxed);
    out->queued_since_ns =
        S().a_queued_since_ns.load(std::memory_order_relaxed);
    out->taken_pending_since_ns =
        S().a_taken_pending_since_ns.load(std::memory_order_relaxed);
    out->now_ns = now_ns();
    out->queue_depth =
        S().a_queue_depth.load(std::memory_order_relaxed);
    out->queued_seq =
        S().a_queued_seq.load(std::memory_order_relaxed);
    out->take_calls =
        S().a_take_calls.load(std::memory_order_relaxed);
    out->submit_stale =
        S().a_submit_stale.load(std::memory_order_relaxed);
    out->emergency_latches =
        S().a_emergency_latches.load(std::memory_order_relaxed);
    /* 防御：队列非空而 queued_since 丢失时以 last_submit
     * 为入队时刻下限证据，判定不因面包屑丢失而失效。 */
    if (out->queue_depth > 0 && out->queued_since_ns == 0)
        out->queued_since_ns = out->last_submit_ns;
}

/* ---------------- GL 回放 ---------------- */

#ifdef SKB_REAL_SKIA
static sk_sp<SkSurface> wrap_fbo(GrDirectContext *ctx, int w, int h,
                                 uint32_t fbo, uint32_t format) {
    GrGLFramebufferInfo info;
    info.fFBOID = fbo;
    info.fFormat = format;
    GrBackendRenderTarget rt = GrBackendRenderTargets::MakeGL(w, h, /*sampleCnt=*/0,
                                                              /*stencilBits=*/8, info);
    if (!rt.isValid()) return nullptr;
    /* bottom-left、预乘 RGBA8888、sRGB 声明不转换（nullptr 色彩空间 =
     * legacy，与现 CG sRGB 管线金标对照；禁 SRGB8 内部格式）。 */
    return SkSurfaces::WrapBackendRenderTarget(ctx, rt, kBottomLeft_GrSurfaceOrigin,
                                               kRGBA_8888_SkColorType, nullptr, nullptr);
}
#endif

extern "C" skb_gl *skb_gl_init(skb_get_proc_fn get_proc, void *get_proc_ctx,
                               int w, int h, uint32_t fbo, uint32_t format,
                               skb_status *out_status) {
    auto fail = [&](skb_status st) -> skb_gl * {
        if (out_status) *out_status = st;
        stats_add(&skb_stats::gl_init_fail);
        /* 初始化失败锁存降级 GPU_COMP（同会话顶上，overlay 已加载） */
        std::lock_guard<std::mutex> lk(S().mu);
        if (S().inited && S().mode == SKB_MODE_SKIA)
            latch_locked(SKB_LATCH_GL_INIT_FAIL);
        return nullptr;
    };
    if (!get_proc || w <= 0 || h <= 0) return fail(SKB_ERR_BAD_ARG);
    if (skb_session_mode() != SKB_MODE_SKIA) {
        if (out_status) *out_status = SKB_ERR_WRONG_MODE;
        return nullptr;
    }
    if (format != kGLRGBA8) return fail(SKB_ERR_GL_INIT); /* fFormat 探针 */
    {
        bool force_fail;
        {
            std::lock_guard<std::mutex> lk(S().mu);
            force_fail = S().force_gl_init_fail;
        }
        if (force_fail) return fail(SKB_ERR_GL_INIT);
        /* W28：窗口 FBO 是显示像素、picture 是渲染像素，尺寸
         * 可不同（回放等比缩放），不再要求与会话尺寸相等。 */
    }
    skb_gl *gl = new (std::nothrow) skb_gl();
    if (!gl) return fail(SKB_ERR_NOMEM);
    gl->w = w; gl->h = h; gl->fbo = fbo; gl->format = format;
#ifdef SKB_REAL_SKIA
    /* 装配式 GLES 接口（ANGLE dlopen RTLD_LOCAL）；禁用无参 MakeGL/MakeIOS */
    sk_sp<const GrGLInterface> iface = GrGLMakeAssembledGLESInterface(get_proc_ctx,
            reinterpret_cast<GrGLGetProc>(get_proc));
    if (!iface || !iface->validate()) { delete gl; return fail(SKB_ERR_GL_INIT); }
    GrContextOptions opts;
    {
        std::lock_guard<std::mutex> lk(S().mu);
        opts.fGlyphCacheTextureMaximumBytes = S().cfg.glyph_cache_bytes;
        /* resource cache 上限在 MakeGL 后 setResourceCacheLimit 压（见下） */
    }
    /* W45 flush CPU trims (flushMs was 2.41ms W42 / 3.32ms
     * W43, the largest native slice): skip Ganesh GL error
     * checks after resource allocation / submission (ANGLE
     * glGetError round-trips; replay failure still surfaces
     * via abandoned()/fSuccess), keep more compiled programs
     * resident (256 default; a miss recompiles inside flush),
     * and pack bitmap uploads into larger staging buffers. */
    opts.fSkipGLErrorChecks = GrContextOptions::Enable::kYes;
    /* W47: W46 set fReduceOpsTaskSplitting=kYes here; that is
     * a no-op (default is already reduce=true, and the caps
     * avoidReordering branch wins over kYes), yet W46 flushMs
     * jumped 3.13->~15 and swaps fell to ~60 while Java
     * submitted ~88/s. Restore the exact W45 options so the
     * only Ganesh delta is gone; flushMaxMs below proves
     * whether flush still quantizes at ~16ms. */
    opts.fRuntimeProgramCacheSize = 512;
    opts.fMinimumStagingBufferSize = 256 * 1024;
    gl->ctx = GrDirectContexts::MakeGL(iface, opts);
    if (!gl->ctx) { delete gl; return fail(SKB_ERR_GL_INIT); }
    {
        /* W34: Skia 调用移出 S().mu（持锁调外部库拉长临界区，
         * 看门狗 try_lock 失败面扩大）。 */
        size_t cache_bytes;
        {
            std::lock_guard<std::mutex> lk(S().mu);
            cache_bytes = S().cfg.resource_cache_bytes;
        }
        gl->ctx->setResourceCacheLimit(cache_bytes); /* 默认约256MB禁用 */
    }
    gl->surface = wrap_fbo(gl->ctx.get(), w, h, fbo, format);
    if (!gl->surface) { delete gl; return fail(SKB_ERR_GL_INIT); }
#else
    /* stub：抽查 Ganesh 必需入口，模拟 validate 失败面 */
    const char *need[] = {"glGenTextures", "glBindFramebuffer", "glDrawArrays",
                          "glCreateShader", "glTexImage2D"};
    for (const char *n : need)
        if (!get_proc(get_proc_ctx, n)) { delete gl; return fail(SKB_ERR_GL_INIT); }
#endif
    {
        std::lock_guard<std::mutex> lk(S().mu);
        S().gl_ready = true;
        S().st.gl_init_ok++;
        sync_mode_locked();
    }
    if (out_status) *out_status = SKB_OK;
    return gl;
}

extern "C" skb_status skb_gl_replay(skb_gl *gl, const skb_frame *frame,
                                    uint32_t clear_argb) {
    if (!gl || !frame || !frame->pic) return SKB_ERR_BAD_ARG;
    if (frame->w <= 0 || frame->h <= 0) return SKB_ERR_SIZE;
    uint64_t t0 = now_ns();
    /* W33 看门狗面包屑：replay 进行中 + 起始时刻，卡在
     * drawPicture/flushAndSubmit 时看门狗据此判定并锁存。 */
    S().a_last_replay_start_ns.store(t0, std::memory_order_relaxed);
    S().a_replay_in_progress.store(true, std::memory_order_relaxed);
    uint64_t flush_ns = 0;
    bool ok = true;
#ifdef SKB_REAL_SKIA
    if (!gl->ctx || !gl->surface || !frame->pic->pic) ok = false;
    if (ok) {
        /* W40: full reset only after external GL drew on the
         * surface (ui/app contexts, noted by the GL loop);
         * steady-state Skia frames reset only the state
         * makeCurrent/swap may touch. */
        if (g_gl_external_dirty.exchange(false,
                                         std::memory_order_relaxed)) {
            gl->ctx->resetContext(kAll_GrBackendState);
        } else {
            gl->ctx->resetContext(kRenderTarget_GrGLBackendState |
                                  kTextureBinding_GrGLBackendState |
                                  kView_GrGLBackendState);
            g_gl_reset_skipped.fetch_add(1,
                                         std::memory_order_relaxed);
        }
        SkCanvas *canvas = gl->surface->getCanvas();
        /* 底色与 CPU 路径同口径；W40 opaque-erase picture 全
         * 覆盖时跳过整屏 clear（每帧少一次全屏填充）。 */
        if (frame->pic->covers_full_opaque) {
            g_gl_clear_skipped.fetch_add(1,
                                         std::memory_order_relaxed);
        } else {
            canvas->clear((SkColor)clear_argb);
        }
        int count = canvas->save();
        /* 渲染像素 -> 显示像素等比缩放（与全屏 quad 放大同口径；
         * 比例为 1 时恒等）。y 向下两边一致，无翻转。 */
        if (gl->w != frame->w || gl->h != frame->h)
            canvas->scale((float)gl->w / (float)frame->w,
                          (float)gl->h / (float)frame->h);
        canvas->drawPicture(frame->pic->pic);
        canvas->restoreToCount(count);
        uint64_t f0 = now_ns();
        auto res = gl->ctx->flushAndSubmit(gl->surface.get()); /* 不 glFinish */
        flush_ns = now_ns() - f0;
        ok = res.fSuccess && !gl->ctx->abandoned();
    }
#else
    {
        std::lock_guard<std::mutex> lk(S().mu);
        ok = !S().force_replay_fail;
    }
    (void)frame; (void)clear_argb;
#endif
    {
        std::lock_guard<std::mutex> lk(S().mu);
        uint64_t total = now_ns() - t0;
        S().st.replay_ns_total += total > flush_ns ? total - flush_ns : 0;
        if (ok) {
            S().st.replayed++;
            S().st.flush_count++;
            S().st.flush_ns_total += flush_ns;
            if (flush_ns > g_flush_max_ns.load(
                    std::memory_order_relaxed))
                g_flush_max_ns.store(flush_ns,
                                     std::memory_order_relaxed);
        } else {
            S().st.replay_fail++;
            if (S().mode == SKB_MODE_SKIA) latch_locked(SKB_LATCH_GL_REPLAY_FAIL);
        }
    }
    S().a_replay_in_progress.store(false, std::memory_order_relaxed);
    S().a_last_replay_end_ns.store(now_ns(), std::memory_order_relaxed);
    S().a_replayed.fetch_add(1, std::memory_order_relaxed);
    skb_present_resolved(frame->seq); /* 在途未决清零（B1） */
    /* W34 GL 线程不 drain deferred（picture 析构），
     * 看门狗 tick 统一排空。 */
    return ok ? SKB_OK : SKB_ERR_GL_REPLAY;
}

extern "C" skb_status skb_gl_resize(skb_gl *gl, int w, int h,
                                    uint32_t fbo, uint32_t format) {
    if (!gl || w <= 0 || h <= 0) return SKB_ERR_BAD_ARG;
    if (format != kGLRGBA8) return SKB_ERR_GL_INIT;
#ifdef SKB_REAL_SKIA
    sk_sp<SkSurface> surf = wrap_fbo(gl->ctx.get(), w, h, fbo, format);
    if (!surf) return SKB_ERR_GL_INIT;
    gl->surface = surf;
#endif
    gl->w = w; gl->h = h; gl->fbo = fbo; gl->format = format;
    return SKB_OK;
}

extern "C" void skb_gl_abandon(skb_gl *gl) {
    if (!gl) return;
#ifdef SKB_REAL_SKIA
    if (gl->ctx) gl->ctx->abandonContext();
    gl->surface.reset();
    gl->ctx.reset();
#endif
    std::lock_guard<std::mutex> lk(S().mu);
    if (S().inited && S().mode == SKB_MODE_SKIA)
        latch_locked(SKB_LATCH_GL_ABANDONED);
    S().gl_ready = false;
    sync_mode_locked();
}

extern "C" void skb_gl_destroy(skb_gl *gl) {
    if (!gl) return;
    {
        std::lock_guard<std::mutex> lk(S().mu);
        S().gl_ready = false;
        sync_mode_locked();
    }
    delete gl;
}

/* ---------------- 计数与日志 ---------------- */

extern "C" void skb_stats_snapshot(skb_stats *out) {
    if (!out) return;
    {
        /* W34 只在 S().mu 内拷 st，BC 计数在锁外取，
         * 去掉 S->BC 嵌套（bitmap 路径 BC 后取 S 的锁链）。 */
        std::lock_guard<std::mutex> lk(S().mu);
        *out = S().st;
    }
    for (int i = 0; i < SKB_OP_COUNT; i++) {
        out->op_count[i] = S().a_op_count[i].load(std::memory_order_relaxed);
        out->op_area_px[i] = (double)S().a_op_area[i].load(std::memory_order_relaxed);
    }
    for (int i = 0; i < 16; i++)
        out->unsupported[i] = S().a_unsupported[i].load(std::memory_order_relaxed);
    out->sup_blend13 = S().a_sup[0].load(std::memory_order_relaxed);
    out->sup_cf = S().a_sup[1].load(std::memory_order_relaxed);
    out->sup_layer_bitmap = S().a_sup[2].load(std::memory_order_relaxed);
    for (int i = 0; i < 4; i++)
        out->layer_reason[i] = S().a_layer_reason[i].load(std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> clk(BC().mu);
        out->bmp_cache_entries = BC().lru.size();
        out->bmp_cache_bytes = BC().bytes;
    }
    /* mode/latch/gl_ready 用原子镜像（紧急降级后 s.* 可能
     * 尚未对账，原子口径才是录制/发布实际口径）。 */
    out->mode = (skb_mode)S().a_mode.load(std::memory_order_relaxed);
    out->latch = (skb_latch_reason)S().a_latch_reason.load(
        std::memory_order_relaxed);
    out->gl_ready = skb_session_gl_ready();
}

static const char *mode_name(skb_mode m) {
    return m == SKB_MODE_SKIA ? "skia" : m == SKB_MODE_GPU_COMP ? "gpu-comp" : "cpu";
}
static const char *latch_name(skb_latch_reason r) {
    switch (r) {
        case SKB_LATCH_NONE: return "none";
        case SKB_LATCH_GPU_OFF: return "gpu-off";
        case SKB_LATCH_GL_INIT_FAIL: return "gl-init-fail";
        case SKB_LATCH_GL_REPLAY_FAIL: return "gl-replay-fail";
        case SKB_LATCH_GL_ABANDONED: return "gl-abandoned";
        case SKB_LATCH_RECORD_TAINT: return "record-taint";
        case SKB_LATCH_GPU_COMP_FAIL: return "gpu-comp-fail";
        case SKB_LATCH_SKIA_OFF: return "skia-off";
        case SKB_LATCH_UNDERLAY: return "underlay";
        case SKB_LATCH_NATIVE_MISSING: return "native-missing";
        case SKB_LATCH_WATCHDOG: return "watchdog";
    }
    return "?";
}

extern "C" int skb_format_diag(char *buf, size_t buf_len) {
    skb_stats st;
    skb_stats_snapshot(&st);
    uint64_t ops = 0;
    for (int i = 0; i < SKB_OP_COUNT; i++) ops += st.op_count[i];
    double rec_ms = st.frames_recorded
        ? (double)st.record_ns_total / 1e6 / (double)st.frames_recorded : 0;
    double replay_ms = st.replayed
        ? (double)st.replay_ns_total / 1e6 / (double)st.replayed : 0;
    double flush_ms = st.flush_count
        ? (double)st.flush_ns_total / 1e6 / (double)st.flush_count : 0;
    uint64_t unsup = 0;
    for (int i = 0; i < 16; i++) unsup += st.unsupported[i];
    /* FPS round window proof: cumulative flushMs hid the
     * steady state behind a 416ms startup flush (device log
     * flushMs 4.26 cum vs 9.92 in the last 240-present
     * window, drop 115->180 there). Window = since the
     * previous diag line; a counter reset (new session)
     * makes the window the whole current total. */
    static uint64_t prev_flush_ns, prev_flush_n, prev_replay_ns,
        prev_replayed, prev_drop, prev_sub;
    auto win = [](uint64_t cur, uint64_t prev) {
        return cur >= prev ? cur - prev : cur;
    };
    uint64_t w_flush_n = win(st.flush_count, prev_flush_n);
    double flush_win_ms = w_flush_n
        ? (double)win(st.flush_ns_total, prev_flush_ns) / 1e6 /
              (double)w_flush_n : 0;
    uint64_t w_replayed = win(st.replayed, prev_replayed);
    double replay_win_ms = w_replayed
        ? (double)win(st.replay_ns_total, prev_replay_ns) / 1e6 /
              (double)w_replayed : 0;
    uint64_t drop_win = win(st.dropped_latest, prev_drop);
    uint64_t sub_win = win(st.submitted, prev_sub);
    prev_flush_ns = st.flush_ns_total;
    prev_flush_n = st.flush_count;
    prev_replay_ns = st.replay_ns_total;
    prev_replayed = st.replayed;
    prev_drop = st.dropped_latest;
    prev_sub = st.submitted;
    int n = std::snprintf(
        buf, buf_len,
        "gpu-skia: mode=%s latch=%s gl=%d shadow=%d scope=cum sub=%llu "
        "published=%llu drop=%llu "
        "stale=%llu size=%llu replay=%llu fail=%llu taint=%llu ops=%llu "
        "recMs=%.2f replayMs=%.2f flush=%llu flushMs=%.2f flushMaxMs=%.2f glInit=%llu/%llu "
        "nodePic=%llu nodeBmp=%llu hits=%llu frames=%llu fbFrames=%llu unsup=%llu "
        "unsupBmp=%llu unsupText=%llu unsupShader=%llu unsupShadow=%llu "
        "unsupCF=%llu unsupHair=%llu unsupBlend13=%llu unsupInv=%llu "
        "unsupDir=%llu unsupLayer=%llu unsupMulti=%llu unsupDirect=%llu "
        "raster=%llu rasterMaxDiff=%d rasterBadPx=%llu/%llu "
        "opSave=%llu opLayer=%llu opRestore=%llu opClipR=%llu opClipP=%llu "
        "opColor=%llu opRect=%llu opRRect=%llu opOval=%llu opArc=%llu "
        "opPath=%llu opPoints=%llu opBmp=%llu opGlyph=%llu opPic=%llu opMtx=%llu "
        "bmpHit=%llu bmpMiss=%llu bmpInval=%llu bmpEvict=%llu bmpForget=%llu "
        "bmpBypass=%llu bmpCopyKB=%llu bmpCache=%llu/%lluKB "
        "shLin=%llu shRad=%llu shSweep=%llu shBmp=%llu "
        "textRuns=%llu textGlyphs=%llu textFallback=%llu typefaceFail=%llu "
        "supBlend13=%llu supCF=%llu supLayerBmp=%llu layerReason{lp=%llu eff=%llu outline=%llu persp=%llu} bmpCopyLargeKB=%llu bmpEvictKB=%llu layerBounded=%llu layerFull=%llu layerBoundedAreaMPx=%llu layerClipAreaMPx=%llu layerDirect=%llu layerCulled=%llu layerDirectAreaMPx=%llu bmpBypassLarge=%llu bmpLargeHit=%llu glResetSkipped=%llu glClearSkipped=%llu presentWaits=%llu presentWaitWakes=%llu picFast=%llu clipSkip=%llu flushWinMs=%.2f replayWinMs=%.2f dropWin=%llu subWin=%llu",
        mode_name(st.mode), latch_name(st.latch), st.gl_ready ? 1 : 0,
        st.shadow ? 1 : 0,
        (unsigned long long)st.submitted,
        (unsigned long long)st.submitted, /* published=sub 已发布上屏队列 */
        (unsigned long long)st.dropped_latest,
        (unsigned long long)st.rejected_stale, (unsigned long long)st.rejected_size,
        (unsigned long long)st.replayed, (unsigned long long)st.replay_fail,
        (unsigned long long)st.record_taints, (unsigned long long)ops,
        rec_ms, replay_ms,
        (unsigned long long)st.flush_count, flush_ms,
        (double)g_flush_max_ns.load(std::memory_order_relaxed) / 1e6,
        (unsigned long long)st.gl_init_ok,
        (unsigned long long)st.gl_init_fail,
        (unsigned long long)st.node_picture_draws,
        (unsigned long long)st.node_bitmap_draws,
        (unsigned long long)st.bmp_hit,
        (unsigned long long)st.frames_recorded,
        (unsigned long long)st.fallback_frames,
        (unsigned long long)unsup,
        (unsigned long long)st.unsupported[SKB_UNSUP_BITMAP],
        (unsigned long long)st.unsupported[SKB_UNSUP_TEXT],
        (unsigned long long)st.unsupported[SKB_UNSUP_SHADER],
        (unsigned long long)st.unsupported[SKB_UNSUP_SHADOW],
        (unsigned long long)st.unsupported[SKB_UNSUP_COLORFILTER],
        (unsigned long long)st.unsupported[SKB_UNSUP_HAIRLINE],
        (unsigned long long)st.unsupported[SKB_UNSUP_BLEND13],
        (unsigned long long)st.unsupported[SKB_UNSUP_INVERSE_FILL],
        (unsigned long long)st.unsupported[SKB_UNSUP_DIRECTION],
        (unsigned long long)st.unsupported[SKB_UNSUP_GPU_LAYER],
        (unsigned long long)st.unsupported[SKB_UNSUP_MULTI_CANVAS],
        (unsigned long long)st.unsupported[SKB_UNSUP_DIRECT_WRITE],
        (unsigned long long)st.raster_checked, st.raster_max_diff,
        (unsigned long long)st.raster_bad_px,
        (unsigned long long)st.raster_total_px,
        (unsigned long long)st.op_count[SKB_OP_SAVE],
        (unsigned long long)st.op_count[SKB_OP_SAVE_LAYER],
        (unsigned long long)st.op_count[SKB_OP_RESTORE],
        (unsigned long long)st.op_count[SKB_OP_CLIP_RECT],
        (unsigned long long)st.op_count[SKB_OP_CLIP_PATH],
        (unsigned long long)st.op_count[SKB_OP_DRAW_COLOR],
        (unsigned long long)st.op_count[SKB_OP_DRAW_RECT],
        (unsigned long long)st.op_count[SKB_OP_DRAW_RRECT],
        (unsigned long long)st.op_count[SKB_OP_DRAW_OVAL],
        (unsigned long long)st.op_count[SKB_OP_DRAW_ARC],
        (unsigned long long)st.op_count[SKB_OP_DRAW_PATH],
        (unsigned long long)st.op_count[SKB_OP_DRAW_POINTS],
        (unsigned long long)st.op_count[SKB_OP_DRAW_BITMAP],
        (unsigned long long)st.op_count[SKB_OP_DRAW_GLYPHS],
        (unsigned long long)st.op_count[SKB_OP_DRAW_PICTURE],
        (unsigned long long)st.op_count[SKB_OP_MATRIX],
        (unsigned long long)st.bmp_hit,
        (unsigned long long)st.bmp_miss,
        (unsigned long long)st.bmp_inval,
        (unsigned long long)st.bmp_evict,
        (unsigned long long)st.bmp_forget,
        (unsigned long long)st.bmp_bypass,
        (unsigned long long)(st.bmp_copy_bytes / 1024),
        (unsigned long long)st.bmp_cache_entries,
        (unsigned long long)(st.bmp_cache_bytes / 1024),
        (unsigned long long)st.shader_count[0],
        (unsigned long long)st.shader_count[1],
        (unsigned long long)st.shader_count[2],
        (unsigned long long)st.shader_count[3],
        (unsigned long long)st.text_runs,
        (unsigned long long)st.text_glyphs,
        (unsigned long long)st.text_fallback,
        (unsigned long long)st.typeface_fail,
        (unsigned long long)st.sup_blend13,
        (unsigned long long)st.sup_cf,
        (unsigned long long)st.sup_layer_bitmap,
        (unsigned long long)st.layer_reason[0],
        (unsigned long long)st.layer_reason[1],
        (unsigned long long)st.layer_reason[2],
        (unsigned long long)st.layer_reason[3],
        (unsigned long long)(st.bmp_copy_large_bytes / 1024),
        (unsigned long long)(st.bmp_evict_bytes / 1024),
        (unsigned long long)g_layer_bounded.load(
            std::memory_order_relaxed),
        (unsigned long long)g_layer_full.load(
            std::memory_order_relaxed),
        (unsigned long long)(g_layer_bounded_area.load(
            std::memory_order_relaxed) / 1000000),
        (unsigned long long)(g_layer_clip_area.load(
            std::memory_order_relaxed) / 1000000),
        (unsigned long long)g_layer_direct.load(
            std::memory_order_relaxed),
        (unsigned long long)g_layer_culled.load(
            std::memory_order_relaxed),
        (unsigned long long)(g_layer_direct_area.load(
            std::memory_order_relaxed) / 1000000),
        (unsigned long long)g_bmp_bypass_large.load(
            std::memory_order_relaxed),
        (unsigned long long)g_bmp_large_hit.load(
            std::memory_order_relaxed),
        (unsigned long long)g_gl_reset_skipped.load(
            std::memory_order_relaxed),
        (unsigned long long)g_gl_clear_skipped.load(
            std::memory_order_relaxed),
        (unsigned long long)g_present_waits.load(
            std::memory_order_relaxed),
        (unsigned long long)g_present_wait_wakes.load(
            std::memory_order_relaxed),
        (unsigned long long)g_pic_fast.load(
            std::memory_order_relaxed),
        (unsigned long long)g_clip_skip.load(
            std::memory_order_relaxed),
        flush_win_ms, replay_win_ms,
        (unsigned long long)drop_win,
        (unsigned long long)sub_win);
    return n;
}

extern "C" void skb_note_unsupported(skb_unsupported_reason why) {
    if (why >= 0 && why < 16)
        S().a_unsupported[why].fetch_add(1, std::memory_order_relaxed);
}
extern "C" void skb_note_supported(int kind) {
    if (kind >= 0 && kind < 3)
        S().a_sup[kind].fetch_add(1, std::memory_order_relaxed);
}
extern "C" void skb_note_layer_reason(int bits) {
    for (int i = 0; i < 4; i++)
        if (bits & (1 << i))
            S().a_layer_reason[i].fetch_add(1, std::memory_order_relaxed);
}
extern "C" void skb_note_text_fallback(void) {
    std::lock_guard<std::mutex> lk(S().mu);
    S().st.text_fallback++;
}
extern "C" void skb_note_fallback_frame(void) {
    std::lock_guard<std::mutex> lk(S().mu);
    S().st.fallback_frames++;
}
extern "C" void skb_note_node_draw(bool picture) {
    std::lock_guard<std::mutex> lk(S().mu);
    if (picture) S().st.node_picture_draws++;
    else S().st.node_bitmap_draws++;
}
extern "C" void skb_note_raster(int max_diff, uint64_t bad_px, uint64_t total_px) {
    std::lock_guard<std::mutex> lk(S().mu);
    S().st.raster_checked++;
    S().st.raster_bad_px += bad_px;
    S().st.raster_total_px += total_px;
    if (max_diff > S().st.raster_max_diff) S().st.raster_max_diff = max_diff;
}

/* stub 测试钩子（真 Skia 后端下无操作；host 自检用） */
extern "C" void skb_test_force_replay_fail(bool on) {
    std::lock_guard<std::mutex> lk(S().mu);
    S().force_replay_fail = on;
}
extern "C" void skb_test_force_gl_init_fail(bool on) {
    std::lock_guard<std::mutex> lk(S().mu);
    S().force_gl_init_fail = on;
}
