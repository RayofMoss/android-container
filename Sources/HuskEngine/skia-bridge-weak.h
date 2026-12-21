/* skia-bridge-weak.h — W28：HuskEngine 对 Skia 桥接的弱引用声明。
 * 规范契约在 Sources/SkiaBridge/include/skia-bridge.h；本头只声明
 * HuskEngine 用到的子集，全部 weak_import：插件进程内符号缺失
 * （地址为 NULL，影子录制自动关闭，W25 路径不变），模板进程内
 * 由 SkiaBridge target + libskia.a 提供（只进模板不进插件）。
 * 枚举/结构体布局须与规范头逐字一致，verify-4.0.0-w28.py 核对。 */
#ifndef APKCONTAINER_SKIA_BRIDGE_WEAK_H
#define APKCONTAINER_SKIA_BRIDGE_WEAK_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef enum { SKB_MODE_CPU = 0, SKB_MODE_GPU_COMP = 1, SKB_MODE_SKIA = 2 } skb_mode;
typedef enum { SKB_OK = 0 } skb_status;
typedef enum {
    SKB_LATCH_NONE = 0, SKB_LATCH_GPU_OFF, SKB_LATCH_GL_INIT_FAIL,
    SKB_LATCH_GL_REPLAY_FAIL, SKB_LATCH_GL_ABANDONED, SKB_LATCH_RECORD_TAINT,
    SKB_LATCH_GPU_COMP_FAIL, SKB_LATCH_SKIA_OFF, SKB_LATCH_UNDERLAY,
    SKB_LATCH_NATIVE_MISSING, SKB_LATCH_WATCHDOG
} skb_latch_reason;
typedef struct {
    bool gpu_master_enabled;
    bool skia_enabled;
    bool shadow_cpu_consumer;
    int surface_w, surface_h;
    size_t resource_cache_bytes;
    size_t glyph_cache_bytes;
    int record_taint_latch_threshold;
} skb_session_config;
typedef struct {
    const float *ops;
    int n_ops;
    int fill_type;
} skb_path_ops;
typedef float skb_matrix[6];
typedef struct {
    int64_t bitmap_id;
    uint64_t content_version;
    int w, h;
    const uint8_t *premul_rgba;
    int stride_bytes;
} skb_bitmap_ref;
typedef enum {
    SKB_SHADER_LINEAR = 0, SKB_SHADER_RADIAL, SKB_SHADER_SWEEP,
    SKB_SHADER_BITMAP
} skb_shader_kind;
typedef struct {
    int kind;
    float x0, y0, x1, y1, r;
    const uint32_t *colors;
    const float *pos;
    int ncolors;
    int tile;
    skb_bitmap_ref bitmap;
    bool has_local;
    skb_matrix local;
} skb_shader_spec;
typedef struct {
    const uint16_t *glyph_ids;
    const float *positions_xy;
    int n_glyphs;
    const void *ct_font;
    float font_size;
    float scale_x;
    float skew_x;
} skb_glyph_run;
typedef struct skb_recorder skb_recorder;
typedef struct skb_picture skb_picture;
typedef struct skb_gl skb_gl;
typedef void *(*skb_get_proc_fn)(void *ctx, const char *name);
typedef struct { skb_picture *pic; uint64_t seq; int w, h; } skb_frame;
typedef enum {
    SKB_UNSUP_BITMAP = 0, SKB_UNSUP_TEXT, SKB_UNSUP_SHADER, SKB_UNSUP_SHADOW,
    SKB_UNSUP_COLORFILTER, SKB_UNSUP_HAIRLINE, SKB_UNSUP_BLEND13,
    SKB_UNSUP_INVERSE_FILL, SKB_UNSUP_DIRECTION, SKB_UNSUP_GPU_LAYER,
    SKB_UNSUP_MULTI_CANVAS, SKB_UNSUP_DIRECT_WRITE,
    SKB_UNSUP_DRAW_COLOR_COMPLEX, SKB_UNSUP_NEGATIVE_RECT, SKB_UNSUP_DEPTH,
    SKB_UNSUP_OTHER
} skb_unsupported_reason;
#define SKB_WEAK __attribute__((weak_import))
SKB_WEAK skb_status skb_session_init(const skb_session_config *cfg);
SKB_WEAK void skb_session_shutdown(void);
SKB_WEAK skb_mode skb_session_mode(void);
SKB_WEAK skb_mode skb_session_recording_mode(void);
SKB_WEAK skb_latch_reason skb_session_latch_reason(void);
SKB_WEAK bool skb_session_gl_ready(void);
SKB_WEAK skb_mode skb_session_latch_fallback(skb_latch_reason why);
SKB_WEAK skb_recorder *skb_rec_begin(int w, int h);
SKB_WEAK void skb_rec_abandon(skb_recorder *rec);
SKB_WEAK int skb_rec_save(skb_recorder *rec);
SKB_WEAK int skb_rec_save_layer(skb_recorder *rec, const float bounds[4],
                                int alpha_0_255, int blend_mode);
SKB_WEAK void skb_rec_restore(skb_recorder *rec);
SKB_WEAK void skb_rec_restore_to(skb_recorder *rec, int count);
SKB_WEAK void skb_rec_concat(skb_recorder *rec, const skb_matrix m);
SKB_WEAK void skb_rec_set_matrix(skb_recorder *rec, const skb_matrix m);
SKB_WEAK bool skb_rec_clip_rect(skb_recorder *rec, float l, float t, float r,
                                float b, int op);
SKB_WEAK bool skb_rec_clip_path(skb_recorder *rec, const skb_path_ops *path,
                                int op);
SKB_WEAK void skb_rec_draw_color(skb_recorder *rec, uint32_t argb, int blend_mode);
SKB_WEAK void skb_rec_draw_rect(skb_recorder *rec, float l, float t, float r,
                                float b, const int32_t paint[20],
                                const skb_shader_spec *shader);
SKB_WEAK void skb_rec_draw_rrect(skb_recorder *rec, float l, float t, float r,
                                 float b, float rx, float ry,
                                 const int32_t paint[20], const skb_shader_spec *shader);
SKB_WEAK void skb_rec_draw_oval(skb_recorder *rec, float l, float t, float r,
                                float b, const int32_t paint[20],
                                const skb_shader_spec *shader);
SKB_WEAK void skb_rec_draw_arc(skb_recorder *rec, float l, float t, float r,
                               float b, float start_deg, float sweep_deg,
                               bool use_center, const int32_t paint[20],
                               const skb_shader_spec *shader);
SKB_WEAK void skb_rec_draw_path(skb_recorder *rec, const skb_path_ops *path,
                                const int32_t paint[20], const skb_shader_spec *shader);
SKB_WEAK void skb_rec_draw_points(skb_recorder *rec, const float *points,
                                  int n_points, int mode,
                                  const int32_t paint[20], const skb_shader_spec *shader);
SKB_WEAK void skb_rec_draw_bitmap(skb_recorder *rec,
                                  const skb_bitmap_ref *bmp,
                                  const float src_ltrb[4],
                                  const float dst_ltrb[4],
                                  const int32_t paint[20]);
SKB_WEAK void skb_rec_draw_bitmap_matrix(skb_recorder *rec,
                                         const skb_bitmap_ref *bmp,
                                         const skb_matrix m,
                                         const int32_t paint[20]);
SKB_WEAK void skb_bitmap_forget(int64_t bitmap_id);
SKB_WEAK void skb_rec_draw_text(skb_recorder *rec,
                                const skb_glyph_run *runs, int n_runs,
                                float x, float y, float width,
                                const int32_t paint[20],
                                const skb_shader_spec *shader);
SKB_WEAK void skb_rec_draw_picture(skb_recorder *rec, skb_picture *node,
                                   const skb_matrix m, int alpha_0_255,
                                   const float clip_ltrb[4]);
SKB_WEAK bool skb_rec_failed(const skb_recorder *rec);
SKB_WEAK skb_picture *skb_rec_finish(skb_recorder *rec);
SKB_WEAK skb_picture *skb_picture_ref(skb_picture *pic);
SKB_WEAK void skb_picture_unref(skb_picture *pic);
SKB_WEAK skb_status skb_picture_rasterize_cpu(skb_picture *pic,
                                              uint8_t *dst_premul_rgba,
                                              int w, int h, int stride_bytes);
SKB_WEAK skb_status skb_present_submit(skb_picture *pic, uint64_t seq);
SKB_WEAK bool skb_present_take(skb_frame *out);
SKB_WEAK void skb_present_resolved(uint64_t seq);
SKB_WEAK bool skb_present_wait(int timeout_ms); /* W40 */
SKB_WEAK void skb_gl_note_external(void); /* W40 */
SKB_WEAK bool skb_picture_covers_full_opaque(const skb_picture *pic); /* W40 */
/* W33 内容守卫（专用线程+有界等待）与看门狗快照，布局同规范头。 */
typedef enum {
    SKB_GUARD_PUBLISHED = 0, SKB_GUARD_BLANK = 1, SKB_GUARD_FAIL = 2,
    SKB_GUARD_TIMEOUT = 3, SKB_GUARD_BUSY = 4, SKB_GUARD_REJECTED = 5
} skb_guard_verdict;
SKB_WEAK skb_guard_verdict skb_guard_check_bounded(skb_picture *pic,
                                                   uint64_t seq,
                                                   int timeout_ms);
typedef struct {
    uint64_t seq;
    int verdict;
    int pic_w, pic_h;
    uint64_t op_count;
    int raster_w, raster_h, sample_y0, sample_y1;
    int distinct_q;
    double opaque_ratio;
    double non_dominant_ratio;
    double variance;
    uint32_t dominant_argb;
    uint64_t hash;
} skb_guard_stats_t;
SKB_WEAK bool skb_guard_last_stats(skb_guard_stats_t *out);
SKB_WEAK bool skb_guard_diag_async(skb_picture *pic, uint64_t seq);

typedef struct {
    int mode;
    bool gl_ready;
    bool replay_in_progress;
    bool guard_busy;
    uint64_t submitted, taken, replayed;
    uint64_t guard_checked, guard_bad, guard_fail;
    uint64_t guard_timeout, guard_busy_count;
    uint64_t guard_raster_ns_total;
    uint64_t last_submit_ns, last_take_ns;
    uint64_t last_replay_start_ns, last_replay_end_ns;
    uint64_t guard_start_ns;
    uint64_t queued_since_ns;
    uint64_t taken_pending_since_ns;
    uint64_t now_ns;
    uint64_t queue_depth;
    uint64_t queued_seq;
    uint64_t take_calls;
    uint64_t submit_stale;
    uint64_t emergency_latches;
} skb_watchdog_snapshot_t;
SKB_WEAK void skb_watchdog_snapshot(skb_watchdog_snapshot_t *out);
SKB_WEAK void skb_drain_deferred_drop(void);
SKB_WEAK int skb_session_latch_fallback_try(skb_latch_reason why,
                                            int *lock_busy);
SKB_WEAK skb_gl *skb_gl_init(skb_get_proc_fn get_proc, void *get_proc_ctx,
                             int surface_w, int surface_h, uint32_t fbo_id,
                             uint32_t fbo_format_gl_enum, skb_status *out_status);
SKB_WEAK skb_status skb_gl_replay(skb_gl *gl, const skb_frame *frame,
                                  uint32_t clear_argb);
SKB_WEAK void skb_gl_abandon(skb_gl *gl);
SKB_WEAK void skb_gl_destroy(skb_gl *gl);
SKB_WEAK int skb_format_diag(char *buf, size_t buf_len);
SKB_WEAK void skb_note_unsupported(skb_unsupported_reason why);
SKB_WEAK void skb_note_text_fallback(void);
SKB_WEAK void skb_note_fallback_frame(void);
SKB_WEAK void skb_note_raster(int max_diff, uint64_t bad_px, uint64_t total_px);
SKB_WEAK void skb_note_node_draw(bool picture);
SKB_WEAK void skb_note_supported(int kind);
SKB_WEAK void skb_note_layer_reason(int bits);
/* HuskEngine 内部（graphics.c 实现，非弱引用）：Java 启动前定版
 * 会话阶梯。gpu=GPU 总开关，skia=Skia 独立开关。 */
void tl_skia_session_start(bool gpu_enabled, bool skia_enabled, int w, int h);
/* HuskEngine 内部（graphics.c 实现）：看门狗外部驱动 tick。
 * Swift poll（iOS 主线程，0.5s）与 present 路径调用，与看门狗
 * 专用线程共用同一判定；专用线程未起/卡死时外部 tick 仍能
 * 锁存降级。source 为日志面包屑（"swift-poll"/"present"）。 */
void tl_skia_watchdog_external_tick(const char *source);
/* HuskEngine 内部（dvm-android.c 实现）：app GL/Web 底图是否在屏下，
 * Skia 直绘 FBO0 前判定（present 帧边界锁存降级）。 */
bool tl_skia_underlay_active(void);
/* HuskEngine 内部（dvm-android.c 实现）：GL 线程诊断快照，
 * 看门狗判定 + w34 里程碑/status 面包屑。stage: 0 idle,
 * 1 upload, 2 replay, 3 swap, 4 draw, 5 app onDrawFrame,
 * 6 between（循环顶/仲裁/取帧前）。loop 心跳每轮更新
 * （含 paused 分支），静态画面心跳恒新、永不误触发。 */
typedef struct {
    int stage;
    unsigned long stage_age_ms;
    unsigned long swaps;
    unsigned long loop_count;
    unsigned long loop_age_ms;   /* 距上轮循环顶；alive=0 时无意义 */
    unsigned long take_attempts; /* skia_gl 非空时调 take 次数 */
    unsigned long take_hits;
    int alive;                   /* GL 循环运行中 */
    int paused;
    int ended;
    unsigned long input_poll;
    unsigned long input_poll_age_ms; /* 0=从未 poll */
    unsigned long input_enq;
} tl_gl_diag;
void tl_gl_diag_snapshot(tl_gl_diag *out);
void tl_gl_stage_snapshot(int *stage, unsigned long *age_ms,
                          unsigned long *swaps);
#ifdef __cplusplus
}
#endif
#endif
