/* gpu-comp-impl.inc — W22 路线 A 帧构建器 + W23 根画布截获修复 +
 * W24 成本拆分优化 + W25 独立校验四阻断修复（只被
 * husk-tl-dvm-graphics.c 包含一次，需要 gbitmap/gcanvas/P_* 与
 * gpu_count_now_ns 已定义）。
 *
 * W25 阻断修复：(1) saveLayer alpha=1 跳透明层已去掉（组隔离，
 * 见 cv_save_mode）；(2) 旋转/斜切下施加的 clipRect/saveLayer
 * bounds 置 clip_complex（见 cv_transform_axis_aligned），
 * try_layer scissor/直绘/全覆盖都查 clip_complex；(3) 直绘
 * blit 坐标安全范围门 + 本文件 scissor/脏带坐标 double 钳制
 * 后强转；(4) 均匀基础段 proven-transparent 标记 + 直写像素
 * 降级 complex（见 base_proven_transparent/base_exposed）。
 *
 * W24：staging 注册表保留+引用计数，命中免整屏 memcpy；变化
 * 图层与纹理现内容逐行比较只传脏带，滚动全脏自适应停比；
 * 基础段均匀色快照免整屏 memcmp/拷贝；段清带改懒 erase。
 * frameCPU 按上传/命中帧拆分（上传帧非纯滚动帧：小改上传也
 * 算上传帧、滚动命中帧算命中帧），comp 拆 staging/snapshot
 * （分子含未发布帧尝试、分母已发布帧，可高估）。
 *
 * W23 根因（真机日志 + Komi dex 字节码）：根屏幕画布
 * isHardwareAccelerated() 原为 false，Compose GraphicsLayer 因此
 * 不对根画布调用 drawRenderNode，而是把图层内容内联直绘（同时
 * 仍录制 display list，嵌套图层 blit 进永不到屏的图层位图），
 * gpuDraw 从未被调用、fallback 全零。修复在 overlay Canvas：
 * 仅屏幕位图画布且 GL 合成器就绪时报硬件加速；本文件按位图
 * 指针身份分根/嵌套/离屏，并以 present 里程碑输出 gpu-diag
 * 累计计数，短测必然可判定。
 *
 * 帧模型：ViewRoot 每帧 erase 共享位图 → 各窗口按序直绘 → present。
 * 非 RenderNode 绘制留在共享位图里成为“基础段”；合格 RenderNode
 * 图层跳过 CPU blit，记录为有序条目，边界处把基础段快照进段缓冲
 * 并清掉共享位图的脏带，后续基础绘制在透明段上累积。预乘
 * SRC_OVER 合成满足结合律，分段合成与直接画家算法等价（原型
 * gpu-prototype/w22_proto.py 验证）。非 SRC_OVER / 颜色过滤等
 * 破坏结合律的绘制若出现在图层之后，先把已记录条目 CPU 重构回
 * 共享位图再让它画，本帧其余图层走 CPU，顺序与结果不变。
 *
 * 每层都留 staging 像素副本：GL 上传只在代次变化时发生（命中
 * 免上传），staging 保证任何时刻可 CPU 重构（坏混合、GL 错误），
 * 也保证图层 Bitmap 在 present 前被回收/重录不影响本帧。W24
 * 起 staging 由注册表保留（引用计数，条目与注册表各持一份）：
 * 命中帧直接借保留副本，免每帧整屏 memcpy；变化帧 memcpy 后
 * 与保留副本（=纹理现内容时）逐行比较得脏带，只传脏带。
 */

enum {
    GPU_FB_NOT_ROOT, GPU_FB_TRANSFORM, GPU_FB_CLIP, GPU_FB_ALPHA_GROUP,
    GPU_FB_JAVA, GPU_FB_SMALL, GPU_FB_BIG, GPU_FB_CAP, GPU_FB_CACHE,
    GPU_FB_ALLOC, GPU_FB_PENDING, GPU_FB_DUP_GEN, GPU_FB_DISABLED,
    GPU_FB_BAD_BLEND, GPU_FB_PRESENT_RECON,
    GPU_FB_COUNT
};
static const char *const gpu_fb_names[GPU_FB_COUNT] = {
    "not-root", "transform", "clip", "alpha-group", "java-ineligible",
    "small", "big", "cap", "cache", "alloc", "pending", "dup-gen",
    "disabled", "bad-blend", "present-recon"
};

typedef struct {
    int64_t node_id;
    int uploaded_gen;       /* -1 = 纹理里还没有 */
    int w, h;
    size_t bytes;
    uint64_t last_used;     /* frame_serial */
    /* W24 保留 staging（引用计数）：命中借用免 memcpy，变化时
     * 作脏带比较基准（仅当 staging_gen == uploaded_gen，即保留
     * 副本正是纹理现内容时比较才有效）。 */
    void *staging_ref;
    uint8_t *staging_px;
    int staging_gen;
    int staging_w, staging_h;
} gpu_reg_entry;

/* W24 staging 引用计数头（像素紧随其后，16 字节对齐） */
typedef struct {
    atomic_int refs;
    int pad;
    size_t bytes;
} gpu_staging_head;
#define GPU_RETAINED_CAP_BYTES (48u << 20)

static struct {
    pthread_mutex_t lock;
    atomic_bool enabled;
    atomic_bool gl_ready;
    atomic_bool gl_failed;
    gbitmap *screen_bm;
    int screen_w, screen_h;
    /* current frame (Java main thread) */
    bool frame_active;
    bool frame_disabled;
    int64_t frame_start_ns;
    uint64_t frame_serial;
    bool base_dirty;
    int dirty_y0, dirty_y1;
    /* W24 基础段形态：均匀色（erase/drawColor 背景）快照免
     * memcmp；任一其它基础绘制降级 complex 走原快照。
     * W25 阻断4：base_proven_transparent 只在证明共享位图逻辑
     * 像素全透明时为真（erase 0/CLEAR 盖满/快照后清带）；
     * base_kind=0 且未证明时半透明 drawColor 不得按透明底算
     * 均匀色，降级 complex。帧始未证明时种子为 complex 整幅
     * 脏（旧像素是基础段的一部分，快照整幅捕获）。 */
    int base_kind;          /* 0 none, 1 uniform, 2 complex */
    uint32_t base_premult;  /* 均匀色预乘 RGBA 字节序字 */
    bool base_proven_transparent;
    bool base_exposed;      /* 屏幕位图指针外泄过（lock/address）：
                             * 每次快照强制 complex 整幅捕获 */
    int seg_idx;
    gpu_comp_item items[GPU_COMP_MAX_ITEMS];
    int n_items, n_layers, n_hits, n_uploads;
    uint64_t upload_bytes;
    int64_t comp_ns;        /* 本帧构建器耗时 */
    /* pending frame for the GL thread */
    bool pending;
    bool seg_in_use;        /* GL 已取走、正在上传段缓冲 */
    gpu_comp_frame pending_frame;
    /* 淘汰通知动态队列：一次可淘汰任意多个（64MB/64KB=1024 个
     * 最小图层），固定上限丢通知 = GL 纹理永不删除的泄漏。 */
    int64_t *evict_pending;
    int n_evict_pending, cap_evict_pending;
    uint64_t recon_log_total; /* 重构日志限流计数（累计，不清零） */
    /* segment pool (single set; pending/in-use 时本帧回退 CPU) */
    struct {
        uint8_t *px;
        int w, h;
        int buf_y0, buf_y1; /* 缓冲里有内容的行带，带外恒透明 */
        uint64_t version;
        bool uniform_valid; /* 缓冲是整幅均匀色（W24） */
        uint32_t uniform_word;
    } segs[GPU_COMP_MAX_SEGMENTS];
    uint8_t *recon_px;      /* CPU 重构临时缓冲（整屏） */
    int recon_w, recon_h;
    /* layer registry */
    gpu_reg_entry *entries;
    int n_entries, cap_entries;
    uint64_t cache_bytes;
    uint64_t retained_bytes;    /* W24 保留 staging 总量（上限 48MB，
                                 * 只限注册表保留份；条目副本/GL 在读
                                 * 旧副本/段缓冲/重构缓冲不在内） */
    uint64_t retained_peak;     /* W25 保留份峰值（诊断口径） */
    int compare_cooldown;       /* W24 脏带比较自适应停比帧数 */
    /* stats */
    uint64_t stat_frames, stat_layers, stat_hits, stat_uploads;
    uint64_t stat_upload_bytes, stat_segments, stat_staging_bytes;
    int64_t stat_frame_ns, stat_comp_ns;
    /* W24 拆分：上传帧 vs 命中帧 frameCPU（均值被空闲命中稀释，
     * 滚动帧多为上传帧）；comp 拆 staging/snapshot。 */
    uint64_t stat_up_frames, stat_hit_frames;
    int64_t stat_frame_up_ns, stat_frame_hit_ns;
    int64_t stat_staging_ns, stat_snapshot_ns;
    int fb_counts[GPU_FB_COUNT];
    uint64_t frames_since_gpu;
    bool logged_first;
    /* W23 累计诊断（不清零）：present 里程碑 gpu-diag 输出，
     * 短测（几帧）即可区分没截获/全回退/已发布。 */
    uint64_t diag_presents, diag_cpu_presents, diag_gpu_presents;
    uint64_t diag_attempts, diag_root, diag_nested, diag_offscreen;
    uint64_t diag_java_eligible, diag_java_ineligible[6];
    uint64_t diag_accepted, diag_published, diag_hits, diag_uploads;
    uint64_t diag_skia_published; /* W28 Skia 发布帧（gpu-comp 让位） */
    uint64_t diag_fb_total[GPU_FB_COUNT];
    uint64_t diag_erase_discards, diag_snapshot_fails;
    uint64_t diag_pending_discards;
    uint64_t diag_uniform_seg, diag_compare, diag_compare_skip;
    uint64_t diag_hit_nocopy;
    atomic_uint_fast64_t diag_hw_true, diag_hw_false;
    atomic_uintptr_t screen_bm_atomic; /* isScreenCanvas 无锁读 */
} GP = { .lock = PTHREAD_MUTEX_INITIALIZER, .enabled = true };

void tl_gpu_comp_set_enabled(bool enabled) { atomic_store(&GP.enabled, enabled); }
bool tl_gpu_comp_enabled(void) { return atomic_load(&GP.enabled); }
void tl_gpu_comp_set_gl_ready(bool ready)
{
    atomic_store(&GP.gl_ready, ready && !atomic_load(&GP.gl_failed));
    if (ready && atomic_load(&GP.gl_ready))
        tl_log_line("gpu-comp: GL 合成器就绪（图层缓存+GPU 合成，开关开时生效）");
}
void tl_gpu_comp_gl_failed(const char *why)
{
    /* W28 解耦：gpu-comp GL 失败只塌 gpu-comp 这一级。Skia
     * 模式保持（完整帧继续上屏、不完整帧改走 CPU 留底）；
     * Skia 之后失败时 present 见 gpu-comp 已 failed 会二次
     * 锁存直达 CPU。模式已在 GPU_COMP（Skia 关/已降）时
     * 锁存一级到 CPU。弱符号缺失时跳过。 */
    if (&skb_session_latch_fallback && &skb_session_mode) {
        if (skb_session_mode() != SKB_MODE_SKIA)
            skb_session_latch_fallback(SKB_LATCH_GPU_COMP_FAIL);
    }
    bool first = !atomic_exchange(&GP.gl_failed, true);
    atomic_store(&GP.gl_ready, false);
    if (first)
        tl_log_line("gpu-comp: GL 合成失败（%s），本会话 gpu-comp 停用（Skia 可用则继续上屏，否则 CPU）", why ? why : "?");
}

static bool gpu_comp_active_locked(void)
{
    return atomic_load(&GP.enabled) && atomic_load(&GP.gl_ready) &&
           !atomic_load(&GP.gl_failed) && GP.screen_bm;
}
/* 热路径快速门：开关关/GL 未就绪时绘制钩子零锁返回（W21 路径） */
static bool gpu_comp_hot_gate(void)
{
    return atomic_load(&GP.enabled) && atomic_load(&GP.gl_ready) &&
           !atomic_load(&GP.gl_failed);
}

static void gpu_fb(int reason)
{
    if (reason >= 0 && reason < GPU_FB_COUNT) {
        GP.fb_counts[reason]++;
        GP.diag_fb_total[reason]++;
    }
}

/* W23：overlay Canvas.isHardwareAccelerated() 的 native 判定。
 * 仅当画布位图就是已学习的共享屏幕位图、开关开且 GL 合成器
 * 就绪未失败时为 true；离屏画布恒 false（原软件路径），GL
 * 失败后自动回到 false（Compose 内联直绘，W21 行为）。 */
static bool gpu_comp_is_screen_canvas(gcanvas *v)
{
    /* W28：gpu-comp GL 或 Skia GL 任一就绪即报硬件加速，
     * 否则 gpu-comp 失败后 Compose 不再调 drawRenderNode，
     * Skia picture 化无从发生。 */
    bool hw = (atomic_load(&GP.gl_ready) && !atomic_load(&GP.gl_failed)) ||
              (&skb_session_gl_ready && skb_session_gl_ready());
    bool r = atomic_load(&GP.enabled) && hw && v &&
             (uintptr_t)v->bm == atomic_load(&GP.screen_bm_atomic) &&
             v->bm != NULL;
    if (r) atomic_fetch_add(&GP.diag_hw_true, 1);
    else atomic_fetch_add(&GP.diag_hw_false, 1);
    return r;
}

/* W24 staging 引用计数：注册表保留一份、帧条目借一份，GL 线程
 * 用完 release 条目那份；Java 替换保留副本不会释放 GL 还在读的
 * 旧副本（引用归零才 free）。 */
static uint8_t *gpu_staging_alloc(size_t bytes, void **ref_out)
{
    gpu_staging_head *hd = malloc(sizeof(*hd) + bytes);
    if (!hd) { *ref_out = NULL; return NULL; }
    atomic_init(&hd->refs, 1);
    hd->bytes = bytes;
    *ref_out = hd;
    return (uint8_t *)(hd + 1);
}
static void gpu_staging_retain(void *ref)
{
    if (ref) atomic_fetch_add(&((gpu_staging_head *)ref)->refs, 1);
}
static void gpu_staging_release_ref(void *ref)
{
    if (!ref) return;
    gpu_staging_head *hd = ref;
    if (atomic_fetch_sub(&hd->refs, 1) == 1) free(hd);
}
void tl_gpu_comp_staging_release(gpu_comp_item *it)
{
    if (!it) return;
    gpu_staging_release_ref(it->staging_ref);
    it->staging = NULL;
    it->staging_ref = NULL;
}

static void gpu_items_clear_locked(void)
{
    for (int i = 0; i < GP.n_items; i++)
        tl_gpu_comp_staging_release(&GP.items[i]);
    GP.n_items = 0;
    GP.n_layers = 0;
    GP.n_hits = 0;
    GP.n_uploads = 0;
    GP.upload_bytes = 0;
    GP.seg_idx = 0;
}

static void gpu_frame_begin_locked(void)
{
    gpu_items_clear_locked();
    GP.frame_active = true;
    GP.frame_disabled = false;
    /* W25 阻断4 种子：帧始未经 erase/CLEAR 证明时，共享位图
     * 旧像素未知且是基础段的一部分——complex 整幅脏，快照
     * 整幅捕获。正常流随后 erase/drawColor 全覆盖/CLEAR 会
     * 覆盖此种子（proven/uniform/无段），不付整幅捕获成本。 */
    GP.base_kind = 2;
    GP.base_proven_transparent = false;
    GP.base_dirty = GP.screen_h > 0;
    GP.dirty_y0 = 0;
    GP.dirty_y1 = GP.screen_h;
    GP.comp_ns = 0;
    GP.frame_start_ns = gpu_count_now_ns();
    GP.frame_serial++;
}

/* ---- CPU 重构：把条目按序预乘合成进 dst（整屏，透明底） ---- */
static void gpu_composite_items(const gpu_comp_item *items, int n,
                                uint8_t *dst, int w, int h)
{
    memset(dst, 0, (size_t)w * (size_t)h * 4);
    for (int i = 0; i < n; i++) {
        const gpu_comp_item *it = &items[i];
        if (it->type == GPU_ITEM_SEGMENT) {
            if (!it->seg_px) continue;
            int y0 = it->seg_dirty_y0 < 0 ? 0 : it->seg_dirty_y0;
            int y1 = it->seg_dirty_y1 > h ? h : it->seg_dirty_y1;
            for (int y = y0; y < y1; y++) {
                const uint8_t *s = it->seg_px + (size_t)y * (size_t)w * 4;
                uint8_t *d = dst + (size_t)y * (size_t)w * 4;
                for (int x = 0; x < w; x++, s += 4, d += 4) {
                    unsigned ia = 255 - s[3];
                    if (!ia) { memcpy(d, s, 4); continue; }
                    if (s[3] == 0) continue;
                    d[0] = (uint8_t)(s[0] + d[0] * ia / 255);
                    d[1] = (uint8_t)(s[1] + d[1] * ia / 255);
                    d[2] = (uint8_t)(s[2] + d[2] * ia / 255);
                    d[3] = (uint8_t)(s[3] + d[3] * ia / 255);
                }
            }
        } else if (it->type == GPU_ITEM_LAYER && it->staging) {
            /* W25：alpha/坐标先钳制再强转（try_layer 已门控，
             * 这里防御性兜底，大值不 UB） */
            float af = it->alpha;
            if (!isfinite(af)) af = 0;
            if (af < 0) af = 0;
            if (af > 1) af = 1;
            int alpha = (int)lrintf(af * 255.0f);
            int cx0 = it->clip_x, cy0 = it->clip_y;
            int cx1 = it->clip_x + it->clip_w, cy1 = it->clip_y + it->clip_h;
            if (!isfinite(it->x) || !isfinite(it->y) ||
                it->x < -it->w - 1 || it->x > w + 1 ||
                it->y < -it->h - 1 || it->y > h + 1) continue;
            int ox = (int)lrintf(it->x), oy = (int)lrintf(it->y);
            for (int y = 0; y < it->h; y++) {
                int dy = oy + y;
                if (dy < 0 || dy >= h || dy < cy0 || dy >= cy1) continue;
                const uint8_t *s = it->staging + (size_t)y * (size_t)it->w * 4;
                uint8_t *drow = dst + (size_t)dy * (size_t)w * 4;
                for (int x = 0; x < it->w; x++, s += 4) {
                    int dx = ox + x;
                    if (dx < 0 || dx >= w || dx < cx0 || dx >= cx1) continue;
                    uint8_t *d = drow + (size_t)dx * 4;
                    unsigned sa = (unsigned)s[3] * (unsigned)alpha / 255;
                    if (!sa) continue;
                    unsigned ia = 255 - sa;
                    d[0] = (uint8_t)((unsigned)s[0] * (unsigned)alpha / 255 + d[0] * ia / 255);
                    d[1] = (uint8_t)((unsigned)s[1] * (unsigned)alpha / 255 + d[1] * ia / 255);
                    d[2] = (uint8_t)((unsigned)s[2] * (unsigned)alpha / 255 + d[2] * ia / 255);
                    d[3] = (uint8_t)(sa + d[3] * ia / 255);
                }
            }
        }
    }
}

/* GL 错误时用：条目重构进调用方缓冲。 */
bool tl_gpu_comp_reconstruct(const gpu_comp_frame *f, uint8_t *dst, int w, int h)
{
    if (!f || !dst || w != f->frame_w || h != f->frame_h) return false;
    gpu_composite_items(f->items, f->n_items, dst, w, h);
    return true;
}

/* 已记录图层之后出现破坏结合律的绘制：先把条目+当前基础段重构回
 * 共享位图，本帧其余走 CPU。调用方随后照常画那一笔。
 * fb_reason 计入 fallback 计数（bad-blend / present-recon），日志
 * 限流：首行 + 每 120 次一行带累计数，每帧触发也不刷屏。 */
static void gpu_reconstruct_into_screen_locked(const char *why, int fb_reason)
{
    if (!GP.frame_active || GP.n_layers == 0 || !GP.screen_bm) return;
    gpu_fb(fb_reason);
    GP.recon_log_total++;
    bool log_it = GP.recon_log_total == 1 || GP.recon_log_total % 120 == 0;
    int w = GP.screen_w, h = GP.screen_h;
    if (!GP.recon_px || GP.recon_w != w || GP.recon_h != h) {
        free(GP.recon_px);
        GP.recon_px = malloc((size_t)w * (size_t)h * 4);
        GP.recon_w = w; GP.recon_h = h;
        if (!GP.recon_px) { /* 分配失败也只能继续：条目保留，present 仍合成 */
            if (log_it)
                tl_log_line("gpu-comp: 重构缓冲分配失败（%s），本帧继续 GPU 合成（累计%llu次）",
                            why, (unsigned long long)GP.recon_log_total);
            return;
        }
    }
    gpu_composite_items(GP.items, GP.n_items, GP.recon_px, w, h);
    /* 当前基础段（共享位图现状）画在条目之上 */
    bm_materialize(GP.screen_bm); /* W24: 读共享位图先真写懒 erase */
    uint8_t *scr = GP.screen_bm->px;
    size_t stride = GP.screen_bm->stride;
    for (int y = 0; y < h; y++) {
        const uint8_t *s = scr + (size_t)y * stride;
        uint8_t *d = GP.recon_px + (size_t)y * (size_t)w * 4;
        for (int x = 0; x < w; x++, s += 4, d += 4) {
            unsigned ia = 255 - s[3];
            if (!ia) { memcpy(d, s, 4); continue; }
            if (s[3] == 0) continue;
            d[0] = (uint8_t)(s[0] + d[0] * ia / 255);
            d[1] = (uint8_t)(s[1] + d[1] * ia / 255);
            d[2] = (uint8_t)(s[2] + d[2] * ia / 255);
            d[3] = (uint8_t)(s[3] + d[3] * ia / 255);
        }
    }
    for (int y = 0; y < h; y++)
        memcpy(scr + (size_t)y * stride, GP.recon_px + (size_t)y * (size_t)w * 4,
               (size_t)w * 4);
    bm_touch(GP.screen_bm); /* W27 重构直写屏幕位图，版本失效 */
    gpu_items_clear_locked();
    GP.frame_disabled = true;
    GP.base_dirty = true;
    GP.base_kind = 2; /* W25: 重构后共享位图是整幅复杂内容 */
    GP.base_proven_transparent = false;
    GP.dirty_y0 = 0;
    GP.dirty_y1 = h;
    if (log_it)
        tl_log_line("gpu-comp: 本帧回退 CPU 重构（%s，累计%llu次，之后每120次一行）",
                    why, (unsigned long long)GP.recon_log_total);
}

/* ---- 基础绘制跟踪 ---- */
static void gpu_note_dirty_locked(int y0, int y1)
{
    if (y1 <= y0) return;
    if (y0 < 0) y0 = 0;
    if (y1 > GP.screen_h) y1 = GP.screen_h;
    if (y1 <= y0) return;
    if (!GP.base_dirty) {
        GP.base_dirty = true;
        GP.dirty_y0 = y0;
        GP.dirty_y1 = y1;
    } else {
        if (y0 < GP.dirty_y0) GP.dirty_y0 = y0;
        if (y1 > GP.dirty_y1) GP.dirty_y1 = y1;
    }
}

static void gpu_comp_note_base_draw(gcanvas *v, CGRect local, float pad)
{
    if (!gpu_comp_hot_gate() || !v || !GP.screen_bm || v->bm != GP.screen_bm) return;
    pthread_mutex_lock(&GP.lock);
    if (!gpu_comp_active_locked()) { pthread_mutex_unlock(&GP.lock); return; }
    if (!GP.frame_active) gpu_frame_begin_locked();
    /* 本地矩形四角经相对 CTM 变到屏幕坐标，取行带（过近似安全） */
    CGAffineTransform rel = CGAffineTransformConcat(
        CGContextGetCTM(v->c), CGAffineTransformInvert(v->base));
    CGRect r = CGRectInset(local, -pad, -pad);
    CGPoint pts[4] = {
        CGPointApplyAffineTransform(CGPointMake(r.origin.x, r.origin.y), rel),
        CGPointApplyAffineTransform(CGPointMake(r.origin.x + r.size.width, r.origin.y), rel),
        CGPointApplyAffineTransform(CGPointMake(r.origin.x, r.origin.y + r.size.height), rel),
        CGPointApplyAffineTransform(CGPointMake(r.origin.x + r.size.width, r.origin.y + r.size.height), rel),
    };
    double mn = pts[0].y, mx = pts[0].y;
    for (int i = 1; i < 4; i++) {
        if (pts[i].y < mn) mn = pts[i].y;
        if (pts[i].y > mx) mx = pts[i].y;
    }
    /* W25：行带先在 double 域钳制再强转（大坐标/NaN 不 UB；
     * 非有限按整幅脏） */
    if (!isfinite(mn) || !isfinite(mx)) {
        gpu_note_dirty_locked(0, GP.screen_h);
    } else {
        double dy0 = floor(mn) - 1, dy1 = ceil(mx) + 1;
        gpu_note_dirty_locked(
            (int)fmax(0.0, fmin((double)GP.screen_h, dy0)),
            (int)fmax(0.0, fmin((double)GP.screen_h, dy1)));
    }
    GP.base_kind = 2; /* W24: 非均匀基础绘制，段走原快照 */
    GP.base_proven_transparent = false;
    pthread_mutex_unlock(&GP.lock);
}

static void gpu_comp_note_base_full(gcanvas *v)
{
    if (!gpu_comp_hot_gate() || !v || !GP.screen_bm || v->bm != GP.screen_bm) return;
    pthread_mutex_lock(&GP.lock);
    if (gpu_comp_active_locked()) {
        if (!GP.frame_active) gpu_frame_begin_locked();
        gpu_note_dirty_locked(0, GP.screen_h);
        GP.base_kind = 2; /* W24: 透明层合成等非均匀基础内容 */
        GP.base_proven_transparent = false;
    }
    pthread_mutex_unlock(&GP.lock);
}

/* ARGB -> 预乘 RGBA 字节序字（与位图像素内存布局一致） */
static uint32_t gpu_argb_premult_word(uint32_t c)
{
    uint32_t a = c >> 24, r = (c >> 16) & 255, g = (c >> 8) & 255,
             b = c & 255;
    if (a != 255) {
        r = (r * a + 127) / 255; g = (g * a + 127) / 255;
        b = (b * a + 127) / 255;
    }
    uint8_t px[4] = { (uint8_t)r, (uint8_t)g, (uint8_t)b, (uint8_t)a };
    uint32_t word; memcpy(&word, px, 4);
    return word;
}

/* W24/W25: drawColor 基础段跟踪。clip 盖满（clip_complex 为假
 * 保证矩形 clip，旋转 clip 已置 complex）且 SRC_OVER/CLEAR 时
 * 基础段保持均匀色：不透明直接换色、半透明只与已证明的均匀
 * 底或已证明透明底预乘混合、CLEAR 变证明透明无段，快照免
 * memcmp；base_kind=0 未证明透明时半透明降级 complex（旧
 * 像素未知，W25 阻断4）；其余降级 complex 原快照。 */
static void gpu_comp_note_draw_color(gcanvas *v, int32_t color, int mode,
                                     bool clip_full)
{
    if (!gpu_comp_hot_gate() || !v || !GP.screen_bm || v->bm != GP.screen_bm) return;
    pthread_mutex_lock(&GP.lock);
    if (gpu_comp_active_locked()) {
        if (!GP.frame_active) gpu_frame_begin_locked();
        if (!clip_full || GP.frame_disabled ||
            (mode != 0 && mode != 3)) {
            gpu_note_dirty_locked(0, GP.screen_h);
            GP.base_kind = 2;
            GP.base_proven_transparent = false;
        } else if (mode == 0) {
            GP.base_kind = 0;
            GP.base_proven_transparent = true; /* CLEAR 盖满证明透明 */
            GP.base_dirty = false;
            GP.dirty_y0 = GP.dirty_y1 = 0;
        } else if (((uint32_t)color >> 24) == 255) {
            GP.base_kind = 1;
            GP.base_proven_transparent = false;
            GP.base_premult = gpu_argb_premult_word((uint32_t)color);
            gpu_note_dirty_locked(0, GP.screen_h);
        } else if (GP.base_kind == 1 ||
                   (GP.base_kind == 0 && GP.base_proven_transparent)) {
            uint32_t src = gpu_argb_premult_word((uint32_t)color);
            uint32_t dst = GP.base_kind == 1 ? GP.base_premult : 0;
            const uint8_t *sp = (const uint8_t *)&src;
            const uint8_t *dp = (const uint8_t *)&dst;
            unsigned ia = 255 - sp[3];
            uint8_t out[4];
            for (int i = 0; i < 4; i++)
                out[i] = (uint8_t)(sp[i] + dp[i] * ia / 255);
            memcpy(&GP.base_premult, out, 4);
            GP.base_kind = 1;
            GP.base_proven_transparent = false;
            gpu_note_dirty_locked(0, GP.screen_h);
        } else {
            /* W25 阻断4：半透明盖未证明底/complex 底，均匀色
             * 算不出，降级 complex 整幅快照读真实像素 */
            gpu_note_dirty_locked(0, GP.screen_h);
            GP.base_kind = 2;
            GP.base_proven_transparent = false;
        }
    }
    pthread_mutex_unlock(&GP.lock);
}

static void gpu_comp_note_bad_blend(gcanvas *v)
{
    if (!gpu_comp_hot_gate() || !v || !GP.screen_bm || v->bm != GP.screen_bm) return;
    pthread_mutex_lock(&GP.lock);
    if (gpu_comp_active_locked() && GP.frame_active && GP.n_layers > 0)
        gpu_reconstruct_into_screen_locked("non-src-over draw after layers",
                                           GPU_FB_BAD_BLEND);
    pthread_mutex_unlock(&GP.lock);
}

static void gpu_comp_note_erase(gbitmap *b, int color)
{
    if (!gpu_comp_hot_gate() || !b || b != GP.screen_bm) return;
    pthread_mutex_lock(&GP.lock);
    if (gpu_comp_active_locked()) {
        /* erase 是每帧起点（present 后）；帧中 erase 抹掉一切，
         * 已记录条目一并丢弃，本帧其余走 CPU。 */
        bool mid_frame = GP.frame_active && GP.n_layers > 0;
        if (mid_frame) GP.diag_erase_discards++;
        gpu_frame_begin_locked();
        if (mid_frame) GP.frame_disabled = true;
        if (color != 0) {
            gpu_note_dirty_locked(0, GP.screen_h);
            GP.base_kind = 1; /* W24: erase 色即均匀基础段 */
            GP.base_proven_transparent = false;
            GP.base_premult = gpu_argb_premult_word((uint32_t)color);
        } else {
            /* W25: erase 透明证明底透明，覆盖帧始 complex 种子 */
            GP.base_kind = 0;
            GP.base_proven_transparent = true;
            GP.base_dirty = false;
            GP.dirty_y0 = GP.dirty_y1 = 0;
        }
    }
    pthread_mutex_unlock(&GP.lock);
}

/* W25 阻断4：直写像素（setPixel/setPixels/raw-set/lockPixels/
 * bmAddress）作用于屏幕位图时降级 complex 整幅脏，快照读真实
 * 像素，不再用跟踪均匀色丢弃直写内容。exposed（指针外泄）
 * 额外置 base_exposed：外泄指针可在任意时刻写，之后每次
 * 快照都强制 complex 整幅捕获（见 gpu_snapshot_locked）。
 * 非屏幕位图不影响基础段跟踪。 */
static void gpu_comp_note_direct_write(gbitmap *b, bool exposed)
{
    if (!gpu_comp_hot_gate() || !b || b != GP.screen_bm) return;
    pthread_mutex_lock(&GP.lock);
    if (gpu_comp_active_locked()) {
        if (exposed) GP.base_exposed = true;
        if (!GP.frame_active) gpu_frame_begin_locked();
        GP.base_kind = 2;
        GP.base_proven_transparent = false;
        gpu_note_dirty_locked(0, GP.screen_h);
    }
    pthread_mutex_unlock(&GP.lock);
}

/* paint 是否破坏分段结合律（非 SRC_OVER 或颜色过滤） */
static bool gpu_paint_bad_blend(const int32_t *p)
{
    return p && (p[P_XFER] != 3 || p[P_CFMODE] >= 0);
}
static float gpu_paint_pad(const int32_t *p)
{
    float pad = 2.0f;
    if (p) {
        float sw = pf(p, P_STROKE);
        if (sw > 0) pad += sw;
        float sh = pf(p, P_SHRAD);
        if (sh > 0) pad += sh + fabsf(pf(p, P_SHDY));
    }
    return pad;
}

/* ---- 段快照 ---- */
/* 段缓冲懒分配（典型 2 段，不预占 3 段内存）；分配失败时快照
 * 返回 false，调用方回退 CPU/重构，顺序不变。重构缓冲在首层
 * 记录时预分配，保证坏混合重构恒可执行。 */
static bool gpu_ensure_segment_locked(int idx, int w, int h)
{
    if (GP.segs[idx].px && GP.segs[idx].w == w && GP.segs[idx].h == h)
        return true;
    free(GP.segs[idx].px);
    GP.segs[idx].px = calloc((size_t)h, (size_t)w * 4);
    GP.segs[idx].w = w;
    GP.segs[idx].h = h;
    GP.segs[idx].buf_y0 = GP.segs[idx].buf_y1 = 0;
    GP.segs[idx].uniform_valid = false;
    GP.segs[idx].version++;
    return GP.segs[idx].px != NULL;
}
static bool gpu_ensure_recon_locked(int w, int h)
{
    if (GP.recon_px && GP.recon_w == w && GP.recon_h == h) return true;
    free(GP.recon_px);
    GP.recon_px = malloc((size_t)w * (size_t)h * 4);
    GP.recon_w = w;
    GP.recon_h = h;
    return GP.recon_px != NULL;
}

/* 把当前基础段快照进段缓冲并记条目；final 时不清共享位图。
 * 无基础绘制时不产生条目。失败返回 false（调用方回退 CPU）。 */
static bool gpu_snapshot_locked(bool final)
{
    /* W25 阻断4：屏幕位图指针外泄过，直写可能未走任何入口，
     * 快照前强制 complex 整幅捕获真实像素（均匀免 memcmp/
     * GL 免上传在此情形不成立）。 */
    if (GP.base_exposed) {
        GP.base_kind = 2;
        GP.base_proven_transparent = false;
        gpu_note_dirty_locked(0, GP.screen_h);
    }
    if (!GP.base_dirty) return true;
    if (GP.seg_idx >= GPU_COMP_MAX_SEGMENTS) return false;
    if (GP.n_items >= GPU_COMP_MAX_ITEMS) return false;
    int64_t snap_t0 = gpu_count_now_ns();
    int w = GP.screen_w, h = GP.screen_h;
    int idx = GP.seg_idx;
    if (!gpu_ensure_segment_locked(idx, w, h)) return false;
    int y0 = GP.dirty_y0, y1 = GP.dirty_y1;
    uint8_t *buf = GP.segs[idx].px;
    size_t stride = GP.screen_bm->stride;
    if (GP.base_kind == 1) {
        /* W24 均匀基础段（背景色）：段缓冲同色则版本不变、GL
         * 免上传，且全程不读共享位图——免整屏 memcmp+拷贝。
         * 异色只填段缓冲一次。逻辑像素由跟踪保证：erase/
         * drawColor/全覆盖 rect 之外任何基础绘制已降级 complex。 */
        GP.diag_uniform_seg++;
        y0 = 0; y1 = h;
        if (!GP.segs[idx].uniform_valid ||
            GP.segs[idx].uniform_word != GP.base_premult ||
            GP.segs[idx].buf_y0 != 0 || GP.segs[idx].buf_y1 != h) {
            uint32_t *d = (uint32_t *)buf;
            size_t n = (size_t)w * (size_t)h;
            if (!GP.base_premult) memset(d, 0, n * 4);
            else for (size_t i = 0; i < n; i++) d[i] = GP.base_premult;
            GP.segs[idx].buf_y0 = 0;
            GP.segs[idx].buf_y1 = h;
            GP.segs[idx].uniform_valid = true;
            GP.segs[idx].uniform_word = GP.base_premult;
            GP.segs[idx].version++;
        }
    } else {
        bm_materialize(GP.screen_bm); /* 读共享位图先真写懒 erase */
        uint8_t *scr = GP.screen_bm->px;
        bool unchanged = GP.segs[idx].buf_y0 == y0 &&
                         GP.segs[idx].buf_y1 == y1;
        if (unchanged) {
            for (int y = y0; y < y1 && unchanged; y++)
                if (memcmp(buf + (size_t)y * (size_t)w * 4,
                           scr + (size_t)y * stride, (size_t)w * 4))
                    unchanged = false;
        }
        if (!unchanged) {
            int cy0 = GP.segs[idx].buf_y0 < y0 ? GP.segs[idx].buf_y0 : y0;
            int cy1 = GP.segs[idx].buf_y1 > y1 ? GP.segs[idx].buf_y1 : y1;
            if (GP.segs[idx].buf_y1 > GP.segs[idx].buf_y0)
                memset(buf + (size_t)cy0 * (size_t)w * 4, 0,
                       (size_t)(cy1 - cy0) * (size_t)w * 4);
            for (int y = y0; y < y1; y++)
                memcpy(buf + (size_t)y * (size_t)w * 4,
                       scr + (size_t)y * stride, (size_t)w * 4);
            GP.segs[idx].buf_y0 = y0;
            GP.segs[idx].buf_y1 = y1;
            GP.segs[idx].version++;
        }
        GP.segs[idx].uniform_valid = false;
    }
    gpu_comp_item *it = &GP.items[GP.n_items++];
    memset(it, 0, sizeof(*it));
    it->type = GPU_ITEM_SEGMENT;
    it->seg_index = idx;
    it->seg_px = buf;
    it->seg_dirty_y0 = y0;
    it->seg_dirty_y1 = y1;
    it->seg_version = GP.segs[idx].version;
    GP.seg_idx++;
    GP.base_dirty = false;
    GP.base_kind = 0;
    GP.dirty_y0 = GP.dirty_y1 = 0;
    if (!final) {
        /* 快照后清带：整幅懒 erase 透明，或部分带清零且带外
         * 此前已证明透明（脏带部分只可能来自证明透明底；
         * 未证明种子/直写/exposed 都是整幅脏走整幅清）——
         * 尾段底证明透明，半透明尾段可走均匀合成。 */
        GP.base_proven_transparent = true;
        if (y0 == 0 && y1 == h) {
            /* W24: 整屏清带改懒 erase（尾段绘制前按需真写） */
            GP.screen_bm->pending_erase = true;
            GP.screen_bm->pending_color = 0;
        } else {
            uint8_t *scr = GP.screen_bm->px;
            for (int y = y0; y < y1; y++)
                memset(scr + (size_t)y * stride, 0, (size_t)w * 4);
        }
        bm_touch(GP.screen_bm); /* W27 快照清带改写共享位图 */
    } else {
        GP.base_proven_transparent = false; /* final 不清共享位图 */
    }
    GP.stat_snapshot_ns += gpu_count_now_ns() - snap_t0;
    return true;
}

/* ---- 图层注册表 ---- */
static gpu_reg_entry *gpu_reg_find_locked(int64_t node)
{
    for (int i = 0; i < GP.n_entries; i++)
        if (GP.entries[i].node_id == node) return &GP.entries[i];
    return NULL;
}

static bool gpu_node_in_frame_locked(int64_t node)
{
    for (int i = 0; i < GP.n_items; i++)
        if (GP.items[i].type == GPU_ITEM_LAYER && GP.items[i].node_id == node)
            return true;
    return false;
}

/* 淘汰通知入队（动态扩容，永不丢弃）。扩容失败返回 false，调用方
 * 放弃这次淘汰、本图层回退 CPU：注册表与 GL 纹理账目不分叉，
 * 预算在两侧都成立，绝不先删注册表再丢删除通知。 */
static bool gpu_evict_push_locked(int64_t node)
{
    if (GP.n_evict_pending >= GP.cap_evict_pending) {
        int ncap = GP.cap_evict_pending ? GP.cap_evict_pending * 2 : 64;
        int64_t *ne = realloc(GP.evict_pending, sizeof(*ne) * (size_t)ncap);
        if (!ne) return false;
        GP.evict_pending = ne;
        GP.cap_evict_pending = ncap;
    }
    GP.evict_pending[GP.n_evict_pending++] = node;
    return true;
}

/* W24: 注册表保留 staging 的释放/替换（引用计数，条目借用中
 * 的旧副本不会被真释放）。保留总量超上限时不保留新副本，
 * 命中帧退回 memcpy（正确性不变）。 */
static void gpu_reg_release_retained_locked(gpu_reg_entry *e)
{
    if (!e->staging_ref) return;
    GP.retained_bytes -= (uint64_t)e->staging_w * (uint64_t)e->staging_h * 4;
    gpu_staging_release_ref(e->staging_ref);
    e->staging_ref = NULL;
    e->staging_px = NULL;
}
static void gpu_reg_set_retained_locked(gpu_reg_entry *e, void *ref,
                                        uint8_t *px, int gen, int w, int h)
{
    uint64_t need = (uint64_t)w * (uint64_t)h * 4;
    uint64_t old = e->staging_ref
                       ? (uint64_t)e->staging_w * (uint64_t)e->staging_h * 4
                       : 0;
    if (GP.retained_bytes - old + need > GPU_RETAINED_CAP_BYTES) {
        gpu_reg_release_retained_locked(e);
        return; /* 超上限不保留：命中退回 memcpy */
    }
    gpu_reg_release_retained_locked(e);
    gpu_staging_retain(ref);
    e->staging_ref = ref;
    e->staging_px = px;
    e->staging_gen = gen;
    e->staging_w = w;
    e->staging_h = h;
    GP.retained_bytes += need;
    if (GP.retained_bytes > GP.retained_peak)
        GP.retained_peak = GP.retained_bytes; /* W25 峰值口径 */
}

/* 返回 1=命中（免上传） 0=需上传 -1=缓存满回退 CPU */
static int gpu_reg_lookup_locked(int64_t node, int gen, int w, int h)
{
    gpu_reg_entry *e = gpu_reg_find_locked(node);
    if (e && e->uploaded_gen == gen && e->w == w && e->h == h) {
        e->last_used = GP.frame_serial;
        return 1;
    }
    size_t need = (size_t)w * (size_t)h * 4;
    size_t old = e ? e->bytes : 0;
    while (GP.cache_bytes - old + need > GPU_COMP_CACHE_BUDGET_BYTES) {
        int victim = -1;
        uint64_t oldest = UINT64_MAX;
        for (int i = 0; i < GP.n_entries; i++) {
            if (GP.entries[i].node_id == node) continue;
            if (gpu_node_in_frame_locked(GP.entries[i].node_id)) continue;
            if (GP.entries[i].last_used < oldest) {
                oldest = GP.entries[i].last_used;
                victim = i;
            }
        }
        if (victim < 0) return -1;
        int64_t vnode = GP.entries[victim].node_id;
        /* 先入队再删注册表：入队失败（OOM）就不淘汰、本层回退 CPU，
         * 此前已淘汰的通知都在队列里，GL 排空后纹理照删不泄漏。 */
        if (!gpu_evict_push_locked(vnode)) return -1;
        GP.cache_bytes -= GP.entries[victim].bytes;
        gpu_reg_release_retained_locked(&GP.entries[victim]);
        GP.entries[victim] = GP.entries[--GP.n_entries];
        e = gpu_reg_find_locked(node);
        old = e ? e->bytes : 0;
    }
    if (!e) {
        if (GP.n_entries >= GP.cap_entries) {
            int ncap = GP.cap_entries ? GP.cap_entries * 2 : 64;
            gpu_reg_entry *ne = realloc(GP.entries, sizeof(*ne) * (size_t)ncap);
            if (!ne) return -1;
            GP.entries = ne;
            GP.cap_entries = ncap;
        }
        e = &GP.entries[GP.n_entries++];
        memset(e, 0, sizeof(*e));
        e->node_id = node;
        e->uploaded_gen = -1;
        e->staging_gen = -1;
    }
    GP.cache_bytes = GP.cache_bytes - old + need;
    e->w = w;
    e->h = h;
    e->bytes = need;
    e->last_used = GP.frame_serial;
    return 0;
}

void tl_gpu_comp_mark_uploaded(int64_t node_id, int generation, int w, int h)
{
    pthread_mutex_lock(&GP.lock);
    gpu_reg_entry *e = gpu_reg_find_locked(node_id);
    if (e && e->w == w && e->h == h) e->uploaded_gen = generation;
    pthread_mutex_unlock(&GP.lock);
}

/* ---- huskDraw 截获：合格图层记录条目并跳过 CPU blit ---- */
static bool gpu_comp_try_layer(gcanvas *v, gbitmap *bm, int64_t node,
                               int gen, float fx, float fy, float alpha,
                               int w, int h, int java_reason, int hw_canvas)
{
    int64_t t0 = gpu_count_now_ns();
    bool handled = false;
    pthread_mutex_lock(&GP.lock);
    do {
        /* W23：先按位图指针身份分根/嵌套/离屏并计数，再判其余
         * 门。嵌套（RecordingCanvas/DisplayListCanvas，报硬件
         * 加速）与离屏（普通 Bitmap Canvas）不是回退，不进
         * fallback 计数，单独计入 diag，日志可直接证明图层是
         * 否到达根画布。hw_canvas 只作诊断分流，根判定不用它
         * （根画布 W23 起也报硬件加速）。 */
        GP.diag_attempts++;
        if (!v || !GP.screen_bm || v->bm != GP.screen_bm) {
            if (hw_canvas) GP.diag_nested++;
            else GP.diag_offscreen++;
            break;
        }
        GP.diag_root++;
        if (!gpu_comp_active_locked()) { gpu_fb(GPU_FB_DISABLED); break; }
        if (java_reason != 0) {
            if (java_reason > 0 && java_reason < 6)
                GP.diag_java_ineligible[java_reason]++;
            gpu_fb(GPU_FB_JAVA);
            break;
        }
        GP.diag_java_eligible++;
        if (!GP.frame_active) gpu_frame_begin_locked();
        if (GP.frame_disabled) { gpu_fb(GPU_FB_DISABLED); break; }
        if (GP.pending || GP.seg_in_use) {
            /* 上一帧还没被 GL 取走/上传完，段缓冲不能复用：本帧 CPU */
            GP.frame_disabled = true;
            gpu_fb(GPU_FB_PENDING);
            break;
        }
        if (!bm || bm->w != w || bm->h != h || w <= 0 || h <= 0) {
            gpu_fb(GPU_FB_JAVA);
            break;
        }
        if ((int64_t)w * h < GPU_COMP_MIN_LAYER_AREA) { gpu_fb(GPU_FB_SMALL); break; }
        if ((size_t)w * (size_t)h * 4 > GPU_COMP_MAX_LAYER_BYTES) { gpu_fb(GPU_FB_BIG); break; }
        if (GP.n_layers >= GPU_COMP_MAX_LAYERS || GP.n_items >= GPU_COMP_MAX_ITEMS - 1) {
            gpu_fb(GPU_FB_CAP);
            break;
        }
        /* 同帧同节点代次变化：纹理会被后一笔覆盖前一笔，回退 CPU */
        bool dup_gen = false;
        for (int i = 0; i < GP.n_items; i++)
            if (GP.items[i].type == GPU_ITEM_LAYER &&
                GP.items[i].node_id == node && GP.items[i].generation != gen)
                dup_gen = true;
        if (dup_gen) { gpu_fb(GPU_FB_DUP_GEN); break; }
        /* 画布变换必须是整数平移；alpha 组（透明层）内回退 */
        CGAffineTransform rel = CGAffineTransformConcat(
            CGContextGetCTM(v->c), CGAffineTransformInvert(v->base));
        if (fabs(rel.a - 1) > 0.001 || fabs(rel.d - 1) > 0.001 ||
            fabs(rel.b) > 0.001 || fabs(rel.c) > 0.001) {
            gpu_fb(GPU_FB_TRANSFORM);
            break;
        }
        /* 平移可分数（滚动动画）：quad 位置分数、GL 线性采样，
         * 与 CPU blit 在分数位置重采样等价量级。
         * W25 阻断3 同类审计：fx/fy/alpha/平移非有限或图层完全
         * 在屏幕外量级时回退 CPU，不让大坐标进 scissor 强转/
         * 重构 lrintf/GL quad。alpha 钳到 [0,1]（与 CG 一致）。 */
        if (!isfinite(fx) || !isfinite(fy) || !isfinite(alpha) ||
            !isfinite(rel.tx) || !isfinite(rel.ty)) {
            gpu_fb(GPU_FB_TRANSFORM);
            break;
        }
        if (alpha < 0) alpha = 0;
        if (alpha > 1) alpha = 1;
        double exd = rel.tx + (double)fx, eyd = rel.ty + (double)fy;
        if (exd <= -w || exd >= GP.screen_w ||
            eyd <= -h || eyd >= GP.screen_h) {
            gpu_fb(GPU_FB_CLIP); /* 完全屏外：CPU 自然画不出 */
            break;
        }
        float ex = (float)exd, ey = (float)eyd;
        bool in_alpha_group = false;
        for (int d = 0; d < v->depth && d < 256; d++)
            if (v->layer_bits[d >> 6] & (1ull << (d & 63))) in_alpha_group = true;
        if (in_alpha_group) { gpu_fb(GPU_FB_ALPHA_GROUP); break; }
        if (v->clip_complex) { gpu_fb(GPU_FB_CLIP); break; }
        /* 矩形 clip：clip 包围盒（用户空间）+ 平移 = 设备 scissor。
         * 空/null clip = clip 交集为空（折叠动画高度归零、被父 clip
         * 完全裁掉）：CPU blit 一像素都不画，绝不能当全屏 scissor
         * 把本应不可见的图层整层画出来——回退 CPU 让它自然画不出。
         * 未裁剪时包围盒是整个 context 矩形，不是空；无穷矩形同理
         * 是无裁剪，按全屏处理（也避免 floor(inf) 强转未定义）。
         * 分数 clip 边缘 floor/ceil 扩到整数 scissor：至多多画
         * <1px（非阻断视觉差，见报告），不收紧到 round 是怕滚动
         * 分数平移时把 clip 边缘整行切掉露出背景线。 */
        CGRect clip = CGContextGetClipBoundingBox(v->c);
        if (CGRectIsNull(clip) || CGRectIsEmpty(clip)) {
            gpu_fb(GPU_FB_CLIP);
            break;
        }
        int cx0, cy0, cx1, cy1;
        if (CGRectIsInfinite(clip)) {
            cx0 = cy0 = 0;
            cx1 = GP.screen_w;
            cy1 = GP.screen_h;
        } else if (!isfinite(clip.origin.x) || !isfinite(clip.origin.y) ||
                   !isfinite(clip.size.width) || !isfinite(clip.size.height) ||
                   !isfinite(rel.tx) || !isfinite(rel.ty)) {
            gpu_fb(GPU_FB_CLIP);
            break;
        } else {
            /* W25：scissor 边先 double 钳到屏幕范围再强转，
             * 1e30 量级 clip 坐标不 UB（钳后与原 clamp 等价） */
            double kx0 = floor(clip.origin.x + rel.tx);
            double ky0 = floor(clip.origin.y + rel.ty);
            double kx1 = ceil(clip.origin.x + clip.size.width + rel.tx);
            double ky1 = ceil(clip.origin.y + clip.size.height + rel.ty);
            cx0 = (int)fmax(0.0, fmin((double)GP.screen_w, kx0));
            cy0 = (int)fmax(0.0, fmin((double)GP.screen_h, ky0));
            cx1 = (int)fmax(0.0, fmin((double)GP.screen_w, kx1));
            cy1 = (int)fmax(0.0, fmin((double)GP.screen_h, ky1));
        }
        if (cx0 < 0) cx0 = 0;
        if (cy0 < 0) cy0 = 0;
        if (cx1 > GP.screen_w) cx1 = GP.screen_w;
        if (cy1 > GP.screen_h) cy1 = GP.screen_h;
        /* 图层与 scissor 无交集：CPU blit 也画不出东西，但交给 CPU 判定 */
        if (cx1 <= cx0 || cy1 <= cy0 ||
            ex + w <= cx0 || ex >= cx1 || ey + h <= cy0 || ey >= cy1) {
            gpu_fb(GPU_FB_CLIP);
            break;
        }
        /* 基础段边界：需要快照时必须留出最后一段给 present 的尾段 */
        if (GP.base_dirty && GP.seg_idx >= GPU_COMP_MAX_SEGMENTS - 1) {
            gpu_fb(GPU_FB_CAP);
            break;
        }
        if (!gpu_ensure_recon_locked(GP.screen_w, GP.screen_h)) {
            GP.frame_disabled = true;
            gpu_fb(GPU_FB_ALLOC);
            break;
        }
        int look = gpu_reg_lookup_locked(node, gen, w, h);
        if (look < 0) { gpu_fb(GPU_FB_CACHE); break; }
        gpu_reg_entry *reg = gpu_reg_find_locked(node);
        /* W24 staging：命中且注册表保留副本正是本代次时直接借用
         * （免整屏 memcpy，重构仍有像素）；否则 memcpy 新副本并
         * 保留进注册表。变化图层与保留副本（须正是纹理现内容，
         * staging_gen == uploaded_gen）逐行比较得脏带，只传脏
         * 带；滚动时全行皆脏，比较纯浪费——脏带 >=90% 后停比
         * 30 个上传帧、>=50% 停比 5 帧，期间整图上传。 */
        size_t bytes = (size_t)w * (size_t)h * 4;
        uint8_t *staging = NULL;
        void *staging_ref = NULL;
        int upload_base_gen = -1, upload_y0 = 0, upload_y1 = h;
        int64_t staging_t0 = gpu_count_now_ns();
        if (look == 1 && reg && reg->staging_ref &&
            reg->staging_gen == gen && reg->staging_w == w &&
            reg->staging_h == h) {
            staging = reg->staging_px;
            staging_ref = reg->staging_ref;
            gpu_staging_retain(staging_ref);
            upload_base_gen = gen;
            upload_y0 = upload_y1 = 0;
            GP.diag_hit_nocopy++;
        } else {
            staging = gpu_staging_alloc(bytes, &staging_ref);
            if (!staging) { gpu_fb(GPU_FB_ALLOC); break; }
            bm_materialize(bm); /* 读图层位图先真写懒 erase */
            if (bm->stride == (size_t)w * 4) {
                memcpy(staging, bm->px, bytes);
            } else {
                for (int y = 0; y < h; y++)
                    memcpy(staging + (size_t)y * (size_t)w * 4,
                           bm->px + (size_t)y * bm->stride, (size_t)w * 4);
            }
            if (look == 1) {
                upload_base_gen = gen;
                upload_y0 = upload_y1 = 0;
            } else if (reg && reg->staging_ref &&
                       reg->staging_gen == reg->uploaded_gen &&
                       reg->staging_w == w && reg->staging_h == h &&
                       GP.compare_cooldown == 0) {
                int dy0 = h, dy1 = 0;
                size_t row = (size_t)w * 4;
                for (int y = 0; y < h; y++) {
                    if (memcmp(staging + (size_t)y * row,
                               reg->staging_px + (size_t)y * row, row)) {
                        if (y < dy0) dy0 = y;
                        dy1 = y + 1;
                    }
                }
                upload_base_gen = reg->uploaded_gen;
                upload_y0 = dy1 > dy0 ? dy0 : 0;
                upload_y1 = dy1 > dy0 ? dy1 : 0;
                GP.diag_compare++;
                int band = upload_y1 - upload_y0;
                if (band * 10 >= h * 9) GP.compare_cooldown = 30;
                else if (band * 2 >= h) GP.compare_cooldown = 5;
            } else if (look != 1 && GP.compare_cooldown > 0) {
                GP.compare_cooldown--;
                GP.diag_compare_skip++;
            }
            if (reg)
                gpu_reg_set_retained_locked(reg, staging_ref, staging,
                                            gen, w, h);
        }
        GP.stat_staging_ns += gpu_count_now_ns() - staging_t0;
        if (!gpu_snapshot_locked(false)) {
            gpu_staging_release_ref(staging_ref);
            gpu_fb(GPU_FB_CAP);
            break;
        }
        gpu_comp_item *it = &GP.items[GP.n_items++];
        memset(it, 0, sizeof(*it));
        it->type = GPU_ITEM_LAYER;
        it->node_id = node;
        it->generation = gen;
        it->x = ex;
        it->y = ey;
        it->w = w;
        it->h = h;
        it->clip_x = cx0;
        it->clip_y = cy0;
        it->clip_w = cx1 - cx0;
        it->clip_h = cy1 - cy0;
        it->alpha = alpha;
        it->staging = staging;
        it->staging_ref = staging_ref;
        it->staging_bytes = bytes;
        it->cache_hit = look == 1;
        it->upload_base_gen = upload_base_gen;
        it->upload_y0 = upload_y0;
        it->upload_y1 = upload_y1;
        GP.n_layers++;
        if (look == 1) GP.n_hits++;
        else {
            GP.n_uploads++;
            GP.upload_bytes += (uint64_t)(upload_y1 - upload_y0) *
                               (uint64_t)w * 4;
        }
        GP.diag_accepted++;
        handled = true;
    } while (0);
    GP.comp_ns += gpu_count_now_ns() - t0;
    pthread_mutex_unlock(&GP.lock);
    return handled;
}

/* ---- present / GL 取帧 ---- */
static void gpu_log_stats_locked(bool force)
{
    if (!force && GP.stat_frames < 60) return;
    char fb[256];
    int off = 0;
    fb[0] = 0;
    for (int i = 0; i < GPU_FB_COUNT && off < 200; i++)
        if (GP.fb_counts[i])
            off += snprintf(fb + off, sizeof(fb) - (size_t)off, "%s%s=%d",
                            off ? " " : "", gpu_fb_names[i], GP.fb_counts[i]);
    uint64_t f = GP.stat_frames ? GP.stat_frames : 1;
    tl_log_line("gpu-comp: enabled=1 frames=%llu layers/frame=%.1f hits/frame=%.1f uploads/frame=%.1f uploadKB/frame=%.0f segments/frame=%.1f frameCPUms=%.2f frameCPUupMs=%.2f(n=%llu) frameCPUhitMs=%.2f(n=%llu) compCPUms=%.2f stagingMs=%.2f snapshotMs=%.2f fallback{%s}",
                (unsigned long long)GP.stat_frames,
                (double)GP.stat_layers / (double)f,
                (double)GP.stat_hits / (double)f,
                (double)GP.stat_uploads / (double)f,
                (double)GP.stat_upload_bytes / (double)f / 1024.0,
                (double)GP.stat_segments / (double)f,
                (double)GP.stat_frame_ns / (double)f / 1e6,
                GP.stat_up_frames
                    ? (double)GP.stat_frame_up_ns /
                          (double)GP.stat_up_frames / 1e6 : 0,
                (unsigned long long)GP.stat_up_frames,
                GP.stat_hit_frames
                    ? (double)GP.stat_frame_hit_ns /
                          (double)GP.stat_hit_frames / 1e6 : 0,
                (unsigned long long)GP.stat_hit_frames,
                (double)GP.stat_comp_ns / (double)f / 1e6,
                (double)GP.stat_staging_ns / (double)f / 1e6,
                (double)GP.stat_snapshot_ns / (double)f / 1e6,
                fb[0] ? fb : "none");
    GP.stat_frames = GP.stat_layers = GP.stat_hits = GP.stat_uploads = 0;
    GP.stat_upload_bytes = GP.stat_segments = GP.stat_staging_bytes = 0;
    GP.stat_frame_ns = GP.stat_comp_ns = 0;
    GP.stat_up_frames = GP.stat_hit_frames = 0;
    GP.stat_frame_up_ns = GP.stat_frame_hit_ns = 0;
    GP.stat_staging_ns = GP.stat_snapshot_ns = 0;
    memset(GP.fb_counts, 0, sizeof(GP.fb_counts));
}

/* W23 早期诊断：present 里程碑（1/5/10/30/60/120，之后每 120）
 * 输出累计计数，与滚动无关、0 GPU 帧也输出。判读：root=0 且
 * nested 大 = 图层没到根画布；root 大 accepted=0 看
 * javaIneligible/fallback 细分；published>0 = 合成已接管，
 * hits/uploads 定收益。日志受控：全会话至多每 120 present 一行。 */
static void gpu_log_diag_locked(void)
{
    char fb[256];
    int off = 0;
    fb[0] = 0;
    for (int i = 0; i < GPU_FB_COUNT && off < 200; i++)
        if (GP.diag_fb_total[i])
            off += snprintf(fb + off, sizeof(fb) - (size_t)off, "%s%s=%llu",
                            off ? " " : "", gpu_fb_names[i],
                            (unsigned long long)GP.diag_fb_total[i]);
    tl_log_line("gpu-diag: present=%llu cpu=%llu gpu=%llu attempts=%llu root=%llu nested=%llu offscreen=%llu javaEligible=%llu javaIneligible{layerPaint=%llu effect=%llu clipRect=%llu clipOutline=%llu transform=%llu} accepted=%llu published=%llu skiaPublished=%llu hits=%llu uploads=%llu screenLearned=%d glReady=%d hwTrue=%llu hwFalse=%llu pending=%d segInUse=%d eraseDiscard=%llu snapshotFail=%llu pendingDiscard=%llu fallback{%s}",
                (unsigned long long)GP.diag_presents,
                (unsigned long long)GP.diag_cpu_presents,
                (unsigned long long)GP.diag_gpu_presents,
                (unsigned long long)GP.diag_attempts,
                (unsigned long long)GP.diag_root,
                (unsigned long long)GP.diag_nested,
                (unsigned long long)GP.diag_offscreen,
                (unsigned long long)GP.diag_java_eligible,
                (unsigned long long)GP.diag_java_ineligible[1],
                (unsigned long long)GP.diag_java_ineligible[2],
                (unsigned long long)GP.diag_java_ineligible[3],
                (unsigned long long)GP.diag_java_ineligible[4],
                (unsigned long long)GP.diag_java_ineligible[5],
                (unsigned long long)GP.diag_accepted,
                (unsigned long long)GP.diag_published,
                (unsigned long long)GP.diag_skia_published,
                (unsigned long long)GP.diag_hits,
                (unsigned long long)GP.diag_uploads,
                GP.screen_bm ? 1 : 0,
                atomic_load(&GP.gl_ready) ? 1 : 0,
                (unsigned long long)atomic_load(&GP.diag_hw_true),
                (unsigned long long)atomic_load(&GP.diag_hw_false),
                GP.pending ? 1 : 0, GP.seg_in_use ? 1 : 0,
                (unsigned long long)GP.diag_erase_discards,
                (unsigned long long)GP.diag_snapshot_fails,
                (unsigned long long)GP.diag_pending_discards,
                fb[0] ? fb : "none");
    tl_log_line("gpu: scope=cum uniformSeg=%llu compare=%llu compareSkip=%llu hitNoCopy=%llu retainedKB=%llu retainedPeakKB=%llu",
                (unsigned long long)GP.diag_uniform_seg,
                (unsigned long long)GP.diag_compare,
                (unsigned long long)GP.diag_compare_skip,
                (unsigned long long)GP.diag_hit_nocopy,
                (unsigned long long)(GP.retained_bytes / 1024),
                (unsigned long long)(GP.retained_peak / 1024));
}
static bool gpu_diag_milestone(uint64_t presents)
{
    return presents == 1 || presents == 5 || presents == 10 ||
           presents == 30 || presents == 60 || presents == 120 ||
           (presents > 120 && presents % 120 == 0);
}

/* present 时若本帧有 GPU 图层：快照尾段、发布待合成帧，返回 true
 * （调用方跳过整帧拷贝/上传）。band_rows 供 gpu-count 滚动判定。 */
static bool gpu_comp_present(gbitmap *b, int *band_rows, uint64_t seq)
{
    pthread_mutex_lock(&GP.lock);
    /* 学习屏幕位图（首帧只能 CPU，次帧起可截获） */
    if (b && (GP.screen_bm != b || GP.screen_w != b->w || GP.screen_h != b->h)) {
        bool resized = GP.screen_bm && (GP.screen_w != b->w || GP.screen_h != b->h);
        bool swapped = GP.screen_bm && GP.screen_bm != b;
        GP.screen_bm = b;
        atomic_store(&GP.screen_bm_atomic, (uintptr_t)b);
        GP.screen_w = b->w;
        GP.screen_h = b->h;
        if (swapped) GP.base_exposed = false; /* W25: 新位图未外泄 */
        if (resized || swapped) {
            if (GP.pending) {
                for (int i = 0; i < GP.pending_frame.n_items; i++)
                    tl_gpu_comp_staging_release(&GP.pending_frame.items[i]);
                GP.pending = false;
            }
            gpu_items_clear_locked();
            GP.frame_active = false;
        }
    }
    bool use = false;
    if (b && b == GP.screen_bm && gpu_comp_active_locked() &&
        GP.frame_active && GP.n_layers > 0 && !GP.pending && !GP.seg_in_use) {
        int64_t t0 = gpu_count_now_ns();
        if (gpu_snapshot_locked(true)) {
            gpu_comp_frame *pf = &GP.pending_frame;
            memset(pf, 0, sizeof(*pf));
            pf->frame_w = GP.screen_w;
            pf->frame_h = GP.screen_h;
            pf->seq = seq;
            pf->n_items = GP.n_items;
            memcpy(pf->items, GP.items, sizeof(gpu_comp_item) * (size_t)GP.n_items);
            pf->n_layers = GP.n_layers;
            pf->n_hits = GP.n_hits;
            pf->n_uploads = GP.n_uploads;
            pf->upload_bytes = GP.upload_bytes;
            /* 淘汰通知留在动态队列里由 GL 线程排空，不随帧带走：
             * 帧被丢弃/回退时通知也不丢，纹理照删。 */
            GP.pending = true;
            /* 条目所有权移交 pending，构建器清零但不 free staging */
            int n_seg = 0, y0 = GP.screen_h, y1 = 0;
            for (int i = 0; i < pf->n_items; i++) {
                if (pf->items[i].type == GPU_ITEM_SEGMENT) {
                    n_seg++;
                    if (pf->items[i].seg_dirty_y0 < y0) y0 = pf->items[i].seg_dirty_y0;
                    if (pf->items[i].seg_dirty_y1 > y1) y1 = pf->items[i].seg_dirty_y1;
                } else {
                    /* W25：y 已门控在屏内量级，仍钳制后强转 */
                    double ly0d = floor((double)pf->items[i].y);
                    double ly1d = ceil((double)pf->items[i].y + pf->items[i].h);
                    int ly0 = (int)fmax(0.0, fmin((double)GP.screen_h, ly0d));
                    int ly1 = (int)fmax(0.0, fmin((double)GP.screen_h, ly1d));
                    if (ly0 < y0) y0 = ly0;
                    if (ly1 > y1) y1 = ly1;
                }
            }
            if (band_rows) *band_rows = y1 > y0 ? y1 - y0 : 0;
            GP.stat_frames++;
            GP.stat_layers += (uint64_t)pf->n_layers;
            GP.stat_hits += (uint64_t)pf->n_hits;
            GP.stat_uploads += (uint64_t)pf->n_uploads;
            GP.stat_upload_bytes += pf->upload_bytes;
            GP.stat_segments += (uint64_t)n_seg;
            int64_t frame_ns = gpu_count_now_ns() - GP.frame_start_ns;
            GP.stat_frame_ns += frame_ns;
            if (pf->n_uploads > 0) {
                GP.stat_up_frames++;
                GP.stat_frame_up_ns += frame_ns;
            } else {
                GP.stat_hit_frames++;
                GP.stat_frame_hit_ns += frame_ns;
            }
            GP.comp_ns += gpu_count_now_ns() - t0;
            GP.stat_comp_ns += GP.comp_ns;
            GP.frames_since_gpu = 0;
            if (!GP.logged_first) {
                GP.logged_first = true;
                tl_log_line("gpu-comp: 首帧 GPU 合成 layers=%d segments=%d hits=%d uploads=%d",
                            pf->n_layers, n_seg, pf->n_hits, pf->n_uploads);
            }
            gpu_log_stats_locked(false);
            GP.diag_published++;
            GP.diag_hits += (uint64_t)pf->n_hits;
            GP.diag_uploads += (uint64_t)pf->n_uploads;
            GP.n_items = 0;
            GP.n_layers = 0;
            GP.n_hits = 0;
            GP.n_uploads = 0;
            GP.upload_bytes = 0;
            GP.seg_idx = 0;
            GP.base_dirty = false;
            use = true;
        } else {
            GP.diag_snapshot_fails++;
        }
    }
    if (!use) {
        /* CPU 帧：丢弃未取走的 GPU 帧（最新帧胜出，与 S.px 覆盖同理） */
        if (GP.pending) {
            GP.diag_pending_discards++;
            for (int i = 0; i < GP.pending_frame.n_items; i++)
                tl_gpu_comp_staging_release(&GP.pending_frame.items[i]);
            GP.pending = false;
        }
        if (GP.frame_active && GP.n_layers > 0) {
            /* 有图层却没发布（pending/in-use 等）：重构回共享位图再走 CPU。
             * 注意 present 的 CPU 拷贝读的是共享位图，必须先重构。 */
            gpu_reconstruct_into_screen_locked("present fallback",
                                               GPU_FB_PRESENT_RECON);
        }
        gpu_items_clear_locked();
        if (gpu_comp_active_locked() && b && b == GP.screen_bm) {
            GP.frames_since_gpu++;
            if (GP.frames_since_gpu >= 120) {
                GP.frames_since_gpu = 0;
                gpu_log_stats_locked(true);
            }
        }
    }
    GP.frame_active = false;
    /* W23 里程碑诊断：开关开时必然输出（与滚动/GPU 帧无关） */
    if (b && atomic_load(&GP.enabled)) {
        GP.diag_presents++;
        if (use) GP.diag_gpu_presents++;
        else GP.diag_cpu_presents++;
        if (gpu_diag_milestone(GP.diag_presents))
            gpu_log_diag_locked();
    }
    pthread_mutex_unlock(&GP.lock);
    return use;
}

static void gpu_comp_discard_pending(void)
{
    pthread_mutex_lock(&GP.lock);
    if (GP.pending) {
        for (int i = 0; i < GP.pending_frame.n_items; i++)
            tl_gpu_comp_staging_release(&GP.pending_frame.items[i]);
        GP.pending = false;
    }
    gpu_items_clear_locked();
    GP.frame_active = false;
    pthread_mutex_unlock(&GP.lock);
}

/* W28：Skia 完整帧已发布上屏，本帧 gpu-comp 构建条目整体丢弃
 * （不重构进共享位图：屏幕由 Skia 帧负责；共享位图/ov 纹理
 * 保持上一 CPU 帧同步，后续 CPU 帧 diff 仍正确）。旧 pending
 * GPU 帧一并丢弃（seq 更旧，防 GL 画回旧帧）。同时学习屏幕
 * 位图（isScreenCanvas 依赖），present 里程碑诊断照常。 */
static void gpu_comp_discard_frame_for_skia(gbitmap *b)
{
    pthread_mutex_lock(&GP.lock);
    if (b && (GP.screen_bm != b || GP.screen_w != b->w || GP.screen_h != b->h)) {
        GP.screen_bm = b;
        atomic_store(&GP.screen_bm_atomic, (uintptr_t)b);
        GP.screen_w = b->w;
        GP.screen_h = b->h;
    }
    if (GP.pending) {
        GP.diag_pending_discards++;
        for (int i = 0; i < GP.pending_frame.n_items; i++)
            tl_gpu_comp_staging_release(&GP.pending_frame.items[i]);
        GP.pending = false;
    }
    gpu_items_clear_locked();
    GP.frame_active = false;
    GP.base_dirty = false;
    GP.diag_skia_published++;
    if (b && atomic_load(&GP.enabled)) {
        GP.diag_presents++;
        if (gpu_diag_milestone(GP.diag_presents))
            gpu_log_diag_locked();
    }
    pthread_mutex_unlock(&GP.lock);
}

bool tl_gpu_comp_frame_take(gpu_comp_frame *out)
{
    if (!out) return false;
    pthread_mutex_lock(&GP.lock);
    if (!GP.pending) {
        pthread_mutex_unlock(&GP.lock);
        return false;
    }
    *out = GP.pending_frame;
    GP.pending = false;
    GP.seg_in_use = true;   /* GL 上传完调 upload_done 后段缓冲才可复用 */
    pthread_mutex_unlock(&GP.lock);
    return true;
}

void tl_gpu_comp_upload_done(void)
{
    pthread_mutex_lock(&GP.lock);
    GP.seg_in_use = false;
    pthread_mutex_unlock(&GP.lock);
}

/* GL 线程轮询淘汰队列（无 GPU 帧时也要删纹理，防泄漏累积）。
 * 动态队列通知永不丢弃；GL 每轮排空（上传/CPU 帧/绘制/空闲），
 * 64MB 预算在 GL 侧真实成立。 */
int tl_gpu_comp_take_evictions(int64_t *out, int max)
{
    if (max <= 0) return 0;
    pthread_mutex_lock(&GP.lock);
    int n = GP.n_evict_pending < max ? GP.n_evict_pending : max;
    if (out && n > 0)
        memcpy(out, GP.evict_pending, sizeof(int64_t) * (size_t)n);
    if (n < GP.n_evict_pending)
        memmove(GP.evict_pending, GP.evict_pending + n,
                sizeof(int64_t) * (size_t)(GP.n_evict_pending - n));
    GP.n_evict_pending -= n;
    pthread_mutex_unlock(&GP.lock);
    return n;
}

bool tl_gpu_comp_node_registered(int64_t node_id)
{
    pthread_mutex_lock(&GP.lock);
    bool r = gpu_reg_find_locked(node_id) != NULL;
    pthread_mutex_unlock(&GP.lock);
    return r;
}

void tl_gpu_comp_requeue_evictions(const int64_t *nodes, int n)
{
    if (!nodes || n <= 0) return;
    pthread_mutex_lock(&GP.lock);
    for (int i = 0; i < n; i++) {
        /* 容量刚容纳过这些通知（刚被 take 走），push 不会扩容；
         * 万一扩容失败也只能丢弃——此时节点仍在上一帧里，纹理
         * 保留到下一次淘汰通知，不会 use-after-delete。 */
        (void)gpu_evict_push_locked(nodes[i]);
    }
    pthread_mutex_unlock(&GP.lock);
}

int tl_gpu_comp_evict_pending_count(void)
{
    pthread_mutex_lock(&GP.lock);
    int n = GP.n_evict_pending;
    pthread_mutex_unlock(&GP.lock);
    return n;
}
