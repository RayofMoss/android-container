/* gpu-comp.h — W22 路线 A：图层缓存 + GPU 合成的共享契约。
 * W24：图层 staging 改注册表保留+引用计数（命中免整屏 memcpy，
 * 重构仍有像素）；变化图层只上传脏行带（与纹理现内容逐行比较，
 * 滚动全脏时自适应停比）；基础段均匀色时快照免 memcmp。
 *
 * Java 主线程（husk-tl-dvm-graphics.c）把一帧拆成有序条目：
 * 基础段（非 RenderNode 绘制，仍 CPU 光栅进共享位图，边界处快照）
 * 与图层（RenderNode 离屏 Bitmap，跳过 CPU blit，纹理缓存后 GPU
 * 平移合成）。顺序严格按绘制顺序，基础段与图层交错时分段，
 * 绝不把图层乱序画到最上层。GL 线程（husk-tl-dvm-android.c）
 * 上传变化的段/图层并按条目顺序画 quad。
 *
 * 安全规则：任何不支持的情况（变换/clip/alpha 组/效果/超限/
 * 分配失败/GL 未就绪/上一帧未被 GL 取走）都在跳过该图层 blit
 * 之前判定并回退 CPU blit 进当前基础段，顺序不变；已记录的帧
 * 因此恒可合成，不需要事后重构。GPU 开关关时 overlay 不加载，
 * 本路径完全不介入（W21 现有路径）。
 */
#ifndef APKCONTAINER_GPU_COMP_H
#define APKCONTAINER_GPU_COMP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define GPU_COMP_MAX_SEGMENTS 3
#define GPU_COMP_MAX_ITEMS 128
#define GPU_COMP_MAX_LAYERS 64
#define GPU_COMP_CACHE_BUDGET_BYTES (64u << 20)
#define GPU_COMP_MAX_LAYER_BYTES (32u << 20)
#define GPU_COMP_MIN_LAYER_AREA 16384

enum { GPU_ITEM_SEGMENT = 1, GPU_ITEM_LAYER = 2 };

typedef struct {
    int type;               /* GPU_ITEM_* */
    /* segment */
    int seg_index;
    const uint8_t *seg_px;  /* 段像素（帧宽高，预乘 RGBA，行优先） */
    int seg_dirty_y0, seg_dirty_y1; /* 段内有内容的行带 */
    uint64_t seg_version;   /* 内容版本，GL 据此跳过未变段上传 */
    /* layer */
    int64_t node_id;
    int generation;
    float x, y;             /* 屏幕坐标（平移可分数，GL 线性采样） */
    int w, h;
    int clip_x, clip_y, clip_w, clip_h; /* scissor（矩形 clip 交屏幕） */
    float alpha;            /* 0..1，预乘颜色整体缩放 */
    uint8_t *staging;       /* 图层像素副本（引用计数，见 staging_ref）；
                             * W24 命中也指向注册表保留副本，供重构读 */
    void *staging_ref;      /* staging 的引用计数头，释放走
                             * tl_gpu_comp_staging_release，勿直接 free */
    size_t staging_bytes;
    bool cache_hit;
    /* W24 部分上传：纹理现内容代次与脏行带 [upload_y0, upload_y1)。
     * GL 仅当纹理代次 == upload_base_gen 且尺寸一致时才传脏带，
     * 否则整图上传；脏带为空 = 像素未变，只更新代次。 */
    int upload_base_gen;
    int upload_y0, upload_y1;
} gpu_comp_item;

typedef struct {
    int frame_w, frame_h;
    /* present 序号（与 CPU 帧同一计数器）：GL 同时取到新 GPU 帧与
     * 旧 CPU 帧时按序号画新帧，避免一帧倒退。 */
    uint64_t seq;
    int n_items;
    gpu_comp_item items[GPU_COMP_MAX_ITEMS];
    int n_layers;
    int n_hits;
    int n_uploads;
    uint64_t upload_bytes;
    /* 淘汰通知不在帧里带（固定上限会丢通知泄漏纹理）：走动态队列，
     * GL 线程每轮 tl_gpu_comp_take_evictions 排空，见下。 */
} gpu_comp_frame;

/* 设置页 GPU 总开关（模板启动时传进引擎）。关 = overlay 不加载 +
 * 本路径不介入。必须在 Java 启动前设置。 */
void tl_gpu_comp_set_enabled(bool enabled);
bool tl_gpu_comp_enabled(void);

/* GL 线程初始化合成程序后报告就绪/失败；未就绪时 Java 侧恒回退
 * CPU，绝不跳过 blit 后无处合成。失败后本会话不再尝试。 */
void tl_gpu_comp_set_gl_ready(bool ready);
void tl_gpu_comp_gl_failed(const char *why);

/* GL 线程取走待合成帧（最新一帧；无新帧返回 false）。取走后段
 * 缓冲可被下一帧复用；staging 是引用计数副本，GL 用完逐条目
 * tl_gpu_comp_staging_release（注册表可能还留着同一份供命中/
 * 重构，引用归零才真释放）。 */
void tl_gpu_comp_staging_release(gpu_comp_item *it);
bool tl_gpu_comp_frame_take(gpu_comp_frame *out);
/* GL 上传完成：标记图层纹理已缓存（后续帧同代次命中免上传）。 */
void tl_gpu_comp_mark_uploaded(int64_t node_id, int generation, int w, int h);
/* GL 段/图层上传完成后调用，段缓冲才可被下一帧复用。 */
void tl_gpu_comp_upload_done(void);
/* GL 轮询淘汰队列并删除对应纹理。队列动态扩容、通知永不丢弃：
 * 一次淘汰任意多个图层都逐个通知；队列扩容失败时淘汰本身放弃
 * （图层回退 CPU），预算与纹理账目始终一致。GL 线程每轮排空
 * （含无 GPU 帧/回退 CPU 后），64MB 预算在 GL 侧真实成立。
 * 返回取走个数（至多 max，余下留队列下轮再取）。 */
int tl_gpu_comp_take_evictions(int64_t *out, int max);
/* 淘汰通知对应的节点是否已重新注册（纹理仍被需要）：GL 排空时
 * 若已注册则丢弃该通知（删除义务转给下一次淘汰），绝不删掉
 * 命中帧还要用的纹理。 */
bool tl_gpu_comp_node_registered(int64_t node_id);
/* GL 暂不能删的通知（节点还在上一 GPU 帧里、重绘要用）放回队列。
 * 队列容量刚容纳过这些通知，放回不会扩容失败。 */
void tl_gpu_comp_requeue_evictions(const int64_t *nodes, int n);
/* 队列里待删通知数（GL 空闲轮次据此决定是否唤醒排空）。 */
int tl_gpu_comp_evict_pending_count(void);
/* GL 错误时把帧条目 CPU 重构进 dst（frame_w x frame_h 预乘 RGBA）。 */
bool tl_gpu_comp_reconstruct(const gpu_comp_frame *f, uint8_t *dst, int w, int h);

#endif
