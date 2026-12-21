/* skia-bridge.h — Skia 阶段 2 整合（W28 第三批 2.4 GPU 上屏+RenderNode picture 化，基线 W27）：C ABI 桥接契约（只进模板）
 *
 * 定版录制形态：SkPicture（理由与自研命令表对比见 ../INTEGRATION-PLAN.md §1）。
 * 本头文件是 Java 线程录制侧（husk-tl-dvm-graphics.c 的 cv* 分发，整合时）
 * 与 GL 线程回放侧（husk-tl-dvm-android.c present，整合时）之间唯一的契约：
 * 主线 C 代码只依赖本头文件，不 include 任何 Skia C++ 头；Skia 只出现在
 * 桥接实现（C++）内部，链接走 C ABI target + 直链 libskia.a（阶段1 结论）。
 *
 * 线程模型（硬规则，违反即未定义行为）：
 *   - recorder：Java 主线程亲和，一个 recorder 只在一个线程上录制/销毁。
 *   - picture：finish 后不可变，引用计数原子，可跨线程交接（零拷贝）。
 *   - gl 上下文：GL 线程亲和，init/replay/abandon 只在 ANGLE context
 *     已 makeCurrent 的 GL 线程调用；绝不跨线程直发 Ganesh。
 *   - present 队列：深度 1 latest-wins，submit 永不阻塞 Java 线程
 *     （短临界区换指针），旧帧被覆盖即丢弃并计数。
 *
 * 回退阶梯（会话内单调降级、失败锁存、永不自动升级）：
 *   SKIA -> GPU_COMP（W24 图层合成） -> CPU（共享位图）
 *   GPU 总开关关 = 会话开始即 CPU，不加载 overlay、不尝试 Skia/GPU_COMP。
 *   降级只在帧边界生效（下一帧换后端录制）；已提交未回放的 Skia 帧丢弃，
 *   屏幕保留上一帧，不读屏回构（framebufferOnly 决定不能读屏）。
 *   升级/重试只允许下一次会话（重启 guest / 模板重开），与 W24 GPU 开关
 *   "启动时定、帧间不切换" 的既有纪律一致。
 *
 * 坐标/像素契约（与 DESIGN-skia-canvas-mapping.md §2/§11 一致）：
 *   Android y 向下 = Skia y 向下，录制 identity 起步，无 CG base 翻转；
 *   预乘 RGBA8888，sRGB 声明不转换（禁 SRGB8 内部格式）；
 *   回放包装 ANGLE 默认帧缓冲 FBO 0，origin=bottom-left。
 */
#ifndef APKCONTAINER_SKIA_BRIDGE_H
#define APKCONTAINER_SKIA_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------- 模式与状态 ---------------- */

/* 数值即阶梯高度：降级 = 数值变小。 */
typedef enum {
    SKB_MODE_CPU = 0,      /* 共享位图 CPU 光栅（保底，GPU 开关关时唯一模式） */
    SKB_MODE_GPU_COMP = 1, /* W24 图层缓存 + GPU 合成 */
    SKB_MODE_SKIA = 2      /* SkPicture 录制 + Ganesh GL 回放 */
} skb_mode;

typedef enum {
    SKB_OK = 0,
    SKB_ERR_BAD_ARG = -1,
    SKB_ERR_WRONG_MODE = -2,    /* 当前模式不允许此操作（如 CPU 模式录制） */
    SKB_ERR_WRONG_THREAD = -3,  /* recorder/gl 跨线程使用（骨架期断言，见实现） */
    SKB_ERR_TAINTED = -4,       /* 录制中出现不可恢复错误，整帧作废 */
    SKB_ERR_UNSUPPORTED = -5,   /* 预检不支持（须在录制开始前判定，见下） */
    SKB_ERR_GL_INIT = -6,       /* Ganesh/ANGLE 接口装配或 FBO 探针失败 */
    SKB_ERR_GL_REPLAY = -7,     /* 回放/flush 失败（已锁存降级） */
    SKB_ERR_SIZE = -8,          /* 帧尺寸与会话表面不符，帧丢弃（不锁存） */
    SKB_ERR_STALE_SEQ = -9,     /* present 序号不新于已提交/已呈现帧，丢弃 */
    SKB_ERR_NOMEM = -10
} skb_status;

/* 锁存降级原因（进日志 gpu-skia: latch=...，判读口径与 gpu-comp 一致）。 */
typedef enum {
    SKB_LATCH_NONE = 0,
    SKB_LATCH_GPU_OFF,       /* 总开关关：会话定 CPU（非故障） */
    SKB_LATCH_GL_INIT_FAIL,  /* 接口装配/caps/FBO format 探针不符 */
    SKB_LATCH_GL_REPLAY_FAIL,
    SKB_LATCH_GL_ABANDONED,  /* context 失效（guest 重启/EGL 销毁） */
    SKB_LATCH_RECORD_TAINT,  /* 录制连续作废达阈值 */
    SKB_LATCH_GPU_COMP_FAIL, /* gpu-comp 侧报告 GL 失败，再降 CPU */
    SKB_LATCH_SKIA_OFF,      /* W26 Skia 独立开关关：定 GPU_COMP（W25 路径，非故障） */
    SKB_LATCH_UNDERLAY,      /* W28 app GL/Web 底图出现：直绘 FBO0 会盖底图，降 GPU_COMP */
    SKB_LATCH_NATIVE_MISSING, /* W31 Java 侧 Skia native 缺失/异常（UnsatisfiedLinkError 安全包装报告） */
    SKB_LATCH_WATCHDOG       /* W33 看门狗：Skia 路径帧长时间不推进，锁存降级 */
} skb_latch_reason;

/* ---------------- 会话（模板启动、Java 启动前定版） ---------------- */

typedef struct {
    bool gpu_master_enabled; /* 设置页 GPU 总开关：总开关，关则全阶梯关闭 */
    bool skia_enabled;       /* W26 Skia 独立开关：关则定 GPU_COMP（W25 路径） */
    bool shadow_cpu_consumer;/* W26/W27 影子录制（不上屏）；W28 上屏形态传 false。
                                录制本身不依赖 GL 就绪（picture 纯 CPU），
                                发布上屏由 gl_ready 门控（见 present 契约） */
    int surface_w, surface_h; /* 引擎表面尺寸（启动定死，resize 不改契约） */
    size_t resource_cache_bytes; /* 0 = 默认 64MB（Skia 默认约 256MB 禁用） */
    size_t glyph_cache_bytes;    /* 0 = 默认 16MB */
    int record_taint_latch_threshold; /* 0 = 默认 3 次连续作废锁存降级 */
} skb_session_config;

/* 必须在 Java 启动前调用一次。返回会话起始模式：
 * 开关关 -> CPU；开关开 -> SKIA（GL 未就绪前 Java 侧先按 GPU_COMP 录制，
 * 见 skb_session_recording_mode；GL init 成功后帧边界切 SKIA）。
 * 重复调用返回 SKB_ERR_BAD_ARG 且不改状态。 */
skb_status skb_session_init(const skb_session_config *cfg);
/* 会话结束（guest 退出）：释放队列中帧与全部计数，允许下次 init。 */
void skb_session_shutdown(void);

/* 当前阶梯模式（锁存后的上限）。 */
skb_mode skb_session_mode(void);
/* Java 线程本帧应使用的录制后端：模式=SKIA 即录制 picture
 * （GL 未就绪时双录留底、帧走 gpu-comp/CPU 发布，GL 就绪后
 * 帧边界起完整帧改走 Skia 发布）；否则 GPU_COMP/CPU。 */
skb_mode skb_session_recording_mode(void);
skb_latch_reason skb_session_latch_reason(void);
/* GL 回放是否就绪（skb_gl_init 成功且未降级/销毁）。发布门控用。 */
bool skb_session_gl_ready(void);

/* 锁存降级一档（SKIA->GPU_COMP 或 GPU_COMP->CPU；CPU 再降无操作）。
 * 任意线程可调（GL 线程报告失败 / Java 线程报告录制故障）；幂等，
 * 同一原因重复调用不重复计数。返回降级后模式。 */
skb_mode skb_session_latch_fallback(skb_latch_reason why);

/* ---------------- Paint / Path 协议（原样保留 Java 侧协议） ---------------- */

/* Paint int[20] 槽位与主线 P_* 枚举一致（graphics.c:285-289），
 * float 槽位以 int 位模式存。桥接侧负责翻译 SkPaint，Java 协议零改动。
 * 注意 P_ALPHA 槽 native 从不读（alpha 已折进 P_COLOR 高字节），
 * 翻译时不得再叠加（DESIGN §3）。 */
#define SKB_PAINT_SLOTS 20

/* Path float ops 流与主线 OP_* 一致（graphics.c:854）：
 * MOVE/LINE/QUAD/CUBIC/CLOSE/ARC/RECT/OVAL/RRECT/TRANSFORM/
 * RMOVE/RLINE/RQUAD/RCUBIC/RRECT8。桥接侧逐 op 建 SkPath。 */
typedef struct {
    const float *ops;
    int n_ops;     /* float 个数（不是 op 个数） */
    int fill_type; /* 1 = even-odd，其余 winding（INVERSE 2/3 暂按 winding，
                      与 W24 现行为一致；补齐属行为变化，2.1 对照后另定） */
} skb_path_ops;

/* 仿射 float[6]：sx kx tx ky sy ty（与 SkMatrix 前六元同序，直填）。 */
typedef float skb_matrix[6];

/* 位图引用（W27 2.2）：身份 + 内容版本。桥接按 (bitmap_id,
 * content_version) 缓存 SkImage：命中不读像素，版本/尺寸不符
 * 记失效并拷贝像素重建（拷贝归 SkImage 所有，源位图之后改写/
 * 释放不影响已录 picture）。premul_rgba 只在未命中时读，调用方
 * 须保证本次调用期间有效且已 materialize 懒 erase。 */
typedef struct {
    int64_t bitmap_id;
    uint64_t content_version;
    int w, h;
    const uint8_t *premul_rgba;
    int stride_bytes;
} skb_bitmap_ref;

/* Shader 描述（W27 2.2）：gshader 参数原样借用传递，桥接在
 * 绘制调用内即建 SkShader（颜色/位置被拷贝），调用后不保留
 * 指针。kind 与主线 SH_* 同序。变对门（radial tile 非 clamp、
 * bitmap mirror 等）在主线判定，桥接只做参数防御校验，
 * 建失败记 unsupported 并使本帧 failed（整帧回退，不锁存）。 */
typedef enum {
    SKB_SHADER_LINEAR = 0, SKB_SHADER_RADIAL, SKB_SHADER_SWEEP,
    SKB_SHADER_BITMAP
} skb_shader_kind;
typedef struct {
    int kind;
    float x0, y0, x1, y1, r;      /* linear 两端 / radial|sweep 圆心+半径 */
    const uint32_t *colors;       /* 未预乘 ARGB（渐变三类） */
    const float *pos;             /* 可 NULL = 均分 */
    int ncolors;
    int tile;                     /* 0 clamp 1 repeat 2 mirror（x/y 同） */
    skb_bitmap_ref bitmap;        /* SKB_SHADER_BITMAP 的快照位图 */
    bool has_local;
    skb_matrix local;             /* shMatrix 本地变换（Android 坐标） */
} skb_shader_spec;

/* ---------------- 录制（Java 主线程） ---------------- */

typedef struct skb_recorder skb_recorder;
typedef struct skb_picture skb_picture;

/* 开始录制一帧（root）或一个 RenderNode（node，w/h 为节点尺寸）。
 * cull 尺寸即录制 bounds。模式非 SKIA（见 recording_mode）返回 NULL，
 * 调用方走 gpu-comp/CPU 原路径——录制后端在帧开始前定死，帧内不切换，
 * 因为 picture 无法回放成 CG（无逐命令回退，见 INTEGRATION-PLAN §1）。 */
skb_recorder *skb_rec_begin(int w, int h);
void skb_rec_abandon(skb_recorder *rec); /* 丢弃未 finish 的录制 */

/* 状态栈。save 返回保存前深度计数（与 cvSave 的 ++depth 口径对齐后
 * 由调用方适配；骨架返回 SkCanvas getSaveCount 语义：初始 1）。 */
int skb_rec_save(skb_recorder *rec);
int skb_rec_save_layer(skb_recorder *rec, const float bounds[4] /*可NULL*/,
                       int alpha_0_255, int blend_mode /*Android 编号*/);
void skb_rec_restore(skb_recorder *rec);
void skb_rec_restore_to(skb_recorder *rec, int count);
int skb_rec_save_count(skb_recorder *rec);

/* 变换。concat 叠加，set 替换（无 base 翻转，set 语义直）。 */
void skb_rec_concat(skb_recorder *rec, const skb_matrix m);
void skb_rec_set_matrix(skb_recorder *rec, const skb_matrix m);
void skb_rec_get_matrix(skb_recorder *rec, skb_matrix out);

/* Clip。op: 1=交集 0=差集（与 cvClipRect 一致）。返回 clip 是否非空。 */
bool skb_rec_clip_rect(skb_recorder *rec, float l, float t, float r, float b, int op);
bool skb_rec_clip_path(skb_recorder *rec, const skb_path_ops *path, int op);
/* 当前 clip bounding box 取整（floor/ceil）写 int[4]，返回是否非空。
 * 口径（local vs device）2.1 对照 quickReject 用法后定版，骨架用 local。 */
bool skb_rec_clip_bounds(skb_recorder *rec, int out_ltrb[4]);

/* 绘制。paint 为 int[20]（可 NULL = 默认 paint，仅 draw_color 用不到）。
 * blend 编号即 Android PorterDuff/BlendMode 共用编号（13=MODULATE，
 * 18+ Java 枚举层已折叠为 3、native 收不到，映射表预留不启用）。 */
void skb_rec_draw_color(skb_recorder *rec, uint32_t argb, int blend_mode);
void skb_rec_draw_rect(skb_recorder *rec, float l, float t, float r, float b,
                       const int32_t paint[SKB_PAINT_SLOTS], const skb_shader_spec *shader);
void skb_rec_draw_rrect(skb_recorder *rec, float l, float t, float r, float b,
                        float rx, float ry,
                        const int32_t paint[SKB_PAINT_SLOTS], const skb_shader_spec *shader);
void skb_rec_draw_oval(skb_recorder *rec, float l, float t, float r, float b,
                       const int32_t paint[SKB_PAINT_SLOTS], const skb_shader_spec *shader);
void skb_rec_draw_arc(skb_recorder *rec, float l, float t, float r, float b,
                      float start_deg, float sweep_deg, bool use_center,
                      const int32_t paint[SKB_PAINT_SLOTS], const skb_shader_spec *shader);
void skb_rec_draw_path(skb_recorder *rec, const skb_path_ops *path,
                       const int32_t paint[SKB_PAINT_SLOTS], const skb_shader_spec *shader);
/* points: float[2*n]；mode: 0=points 1=lines 2=polygon（drawPoints 语义） */
void skb_rec_draw_points(skb_recorder *rec, const float *points, int n_points, int mode,
                         const int32_t paint[SKB_PAINT_SLOTS], const skb_shader_spec *shader);
/* src 可 NULL = 整图；dst 负宽高（翻转）由桥接归一化（镜像
 * 绘制，与主线 CG 负尺寸翻转同义）。paint 只取 alpha/blend/
 * FILTER，颜色 RGB 与 style 不作用于位图（与主线同）。 */
void skb_rec_draw_bitmap(skb_recorder *rec, const skb_bitmap_ref *bmp,
                         const float src_ltrb[4], const float dst_ltrb[4],
                         const int32_t paint[SKB_PAINT_SLOTS]);
/* drawBitmap(matrix)：concat(matrix) 后整图画在原点。 */
void skb_rec_draw_bitmap_matrix(skb_recorder *rec, const skb_bitmap_ref *bmp,
                                const skb_matrix m,
                                const int32_t paint[SKB_PAINT_SLOTS]);
/* 位图释放通知：桥接逐出该身份的 SkImage 缓存（计数）。 */
void skb_bitmap_forget(int64_t bitmap_id);
/* 文字（W27 2.3）：CoreText 排版不变（tx* 测量零改动），
 * CTRun 的 glyph id + 位置组 SkTextBlob（kGlyphID）绘制；
 * typeface 由 SkMakeTypefaceFromCTFont(run 的 CTFont) 建
 * （Skia 内部按 CTFontRef 缓存）。任一 run 建 typeface 失败
 * 整行不画、记 text_fallback 并使本帧 failed（整帧回退
 * W25 上屏帧，不错字）。positions 为 CoreText 坐标（x 沿
 * 基线、y 向上为正），桥接换算到 Android 坐标并乘 scale_x。 */
typedef struct {
    const uint16_t *glyph_ids;
    const float *positions_xy; /* 2*n，CoreText 相对基线原点 */
    int n_glyphs;
    const void *ct_font;       /* CTRun 的 CTFontRef（借用） */
    float font_size;           /* CTFontGetSize（已量化，与排版同） */
    float scale_x;             /* Paint textScaleX（<=0 按 1） */
    float skew_x;              /* Paint textSkewX（SkFont 同号） */
} skb_glyph_run;
/* x/y 为对齐偏移后的基线原点，width 为行宽（下划线/删除线用，
 * 数值与主线 draw_text 同：y+ts/9、y-ts*0.3、厚 max(1,ts/18)）。
 * fakeBold 保持主线描边法（线宽 textSize/24），不换 embolden。 */
void skb_rec_draw_text(skb_recorder *rec, const skb_glyph_run *runs,
                       int n_runs, float x, float y, float width,
                       const int32_t paint[SKB_PAINT_SLOTS],
                       const skb_shader_spec *shader);

/* huskDraw 等价物：把 RenderNode 的 picture 以变换/alpha/clip 画进
 * 当前录制（picture-in-picture，顺序由命令流天然保证，eligibility 门
 * 全部撤销）。node picture 引用被当前录制持有至 finish 后随帧释放。 */
void skb_rec_draw_picture(skb_recorder *rec, skb_picture *node,
                          const skb_matrix m /*可NULL=identity*/,
                          int alpha_0_255, const float clip_ltrb[4] /*可NULL*/);

/* 录制是否已作废（分配失败等不可恢复错误）。作废帧 finish 返回 NULL，
 * 调用方丢弃本帧（屏幕保留上一帧）、下一帧按 recording_mode 重录；
 * 连续作废达阈值自动锁存降级。已知不支持特性（RenderEffect blur 等）
 * 必须在 rec_begin 前预检并整帧走低阶路径，不得录到一半才发现——
 * 现状 no-op 项（PathEffect/MaskFilter/ColorMatrix 等）保持 no-op
 * 奇偶，不触发作废（DESIGN §13，2.1 清单逐项标注）。 */
bool skb_rec_tainted(const skb_recorder *rec);
/* 本帧是否已因未覆盖/建对象失败而注定整帧回退（桥接已记
 * unsupported 逐项计数）。主线见 failed 即停录余下 op、
 * present 时 abandon + fbFrames，不触发 record-taint 锁存
 * （已知未覆盖不杀影子，与 W26 abandon 口径一致）。 */
bool skb_rec_failed(const skb_recorder *rec);

/* 冻结为不可变 picture（引用计数 1，调用方持有）。rec 随之失效。
 * 作废/参数错误返回 NULL。 */
skb_picture *skb_rec_finish(skb_recorder *rec);

skb_picture *skb_picture_ref(skb_picture *pic);
void skb_picture_unref(skb_picture *pic); /* NULL 安全 */
int skb_picture_width(const skb_picture *pic);
int skb_picture_height(const skb_picture *pic);
uint64_t skb_picture_op_count(const skb_picture *pic); /* 录制命令数（计数口径） */

/* picture 回放到 CPU raster（预乘 RGBA8888）。dst 与 picture 同尺寸
 * 为 2.1 逐像素对照回放；dst 更小为等比缩放回放（W32 内容守卫每
 * 候选帧 1/8 缩放查主区均匀性）。 */
skb_status skb_picture_rasterize_cpu(skb_picture *pic, uint8_t *dst_premul_rgba,
                                     int w, int h, int stride_bytes);

/* ---------------- Present 队列（深度 1 latest-wins） ---------------- */

/* 提交一帧上屏。仅 GL 就绪时接受（未就绪返回 SKB_ERR_WRONG_MODE，
 * 调用方走 gpu-comp/CPU 留底帧发布）。seq 与 CPU/gpu-comp 共用
 * 同一 present 计数器（三路仲裁）。
 * 永不阻塞：队列已有未取帧时覆盖丢弃旧帧（计数 dropped_latest）。
 * 成功后 picture 引用归队列所有（调用方不得再 unref 该份引用）；
 * 拒绝（尺寸/序号/模式）时引用仍归调用方。 */
skb_status skb_present_submit(skb_picture *pic, uint64_t seq);

typedef struct {
    skb_picture *pic; /* 取走后引用归 GL 线程，回放完 unref */
    uint64_t seq;
    int w, h;
} skb_frame;

/* GL 线程取最新帧；无帧返回 false。取走后队列为空，Java 可提交下一帧。 */
bool skb_present_take(skb_frame *out);

/* GL 线程处置 taken 帧后清在途未决（仲裁/底图丢弃、replay
 * 失败收尾）；replay 返回桥接内自行清。seq 不匹配无操作。
 * 看门狗据在途状态判定，丢弃不清会残留误触发（W33 二轮 B1）。 */
void skb_present_resolved(uint64_t seq);
/* W40: block GL thread until a frame is queued or timeout
 * (event-driven pacing, replaces 120Hz poll). */
bool skb_present_wait(int timeout_ms);
/* W40: non-Skia GL drew on the shared surface; next replay
 * does a full resetContext instead of the partial reset. */
void skb_gl_note_external(void);
/* W40: picture's first op was an opaque erase covering the
 * full bounds (clear/memset before replay is redundant). */
bool skb_picture_covers_full_opaque(const skb_picture *pic);

/* ---------------- W33 内容守卫（专用线程 + 有界等待） ----------------
 * W32 守卫在 Java 主线程 present 内同步 CPU 回放整帧 picture：
 * 回放一旦卡住（或耗时失控），Java 主线程/Choreographer/输入
 * 分发全停且无任何超时降级（W32 真机 present=10 后帧停、输入
 * 不再 dispatch）。W33 把 raster 移到桥接专用 guard 线程：
 * 调用方（Java 主线程）最多等 timeout_ms，超时/忙即整帧走双录
 * 留底（picture 所有权归 guard 线程，迟到结果丢弃不发布），
 * 绝不无限阻塞。守卫语义不变：1/8 缩放回放、主区 12%–88%
 * 近均匀（量化色 ≤2 或近全透明）不发布、raster 跑不了不发布；
 * 通过才由 guard 线程提交 present 队列。 */
typedef enum {
    SKB_GUARD_PUBLISHED = 0, /* 守卫通过且已提交 present 队列 */
    SKB_GUARD_BLANK = 1,     /* 主区近均匀，不发布（走留底） */
    SKB_GUARD_FAIL = 2,      /* raster 跑不了，不发布（走留底） */
    SKB_GUARD_TIMEOUT = 3,   /* 有界等待超时，不发布（走留底） */
    SKB_GUARD_BUSY = 4,      /* 上一候选 raster 未完，不发布（走留底） */
    SKB_GUARD_REJECTED = 5   /* 通过但提交被拒（模式/尺寸/序号） */
} skb_guard_verdict;
/* 所有权：任何返回值下 pic 引用都归桥接（发布/丢弃/unref），
 * 调用方不得再 unref。timeout_ms<=0 时用默认 40ms。 */
skb_guard_verdict skb_guard_check_bounded(skb_picture *pic, uint64_t seq,
                                          int timeout_ms);
/* W35 守卫采样证据：最近一次 guard raster 的主区统计，区分
 * 守卫误判与候选帧真空白。判定口径不变（量化色 <=2 判 blank，
 * 量化 >>4 共 4096 色）；统计全扫描采样带：distinct_q 精确
 * 不同量化色数、opaque_ratio 非透明像素占比、non_dominant
 * 非主导色占比、variance 亮度方差、dominant_argb 主导量化色
 * 还原值、hash 主区网格哈希（新鲜度：滚动时应变化）、采样
 * 矩形（raster 坐标）与 picture 尺寸/op 数。健康主区
 * distinct_q 应远大于 2、non_dominant 明显 >0；真空白
 * distinct_q<=2 且 non_dominant 约 0。 */
typedef struct {
    uint64_t seq;
    int verdict; /* skb_guard_verdict */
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
/* 拷贝最近一次统计；从未检查过返回 false。任意线程可调，
 * 内部短锁（guard 线程只在提交临界区内写入统计）。 */
bool skb_guard_last_stats(skb_guard_stats_t *out);
/* W36 async content diagnostic (proof only, never gates publish):
 * false = busy, caller keeps pic; true = bridge owns pic. */
bool skb_guard_diag_async(skb_picture *pic, uint64_t seq);


/* ---------------- W33 看门狗快照（无锁原子读） ----------------
 * 供 HuskEngine 看门狗线程判定 Skia 路径是否卡住。判定口径
 * 是在途状态年龄（queued_since / taken_pending_since /
 * replay 进行中 / guard 忙龄 + 窗口多数），不是累积计数
 * 比较：仲裁/覆盖/latch 丢帧使 submitted/taken/replayed
 * 口径不对齐，累积比较会静态误触发、残留误降（W33 二轮
 * B1/B2）。计数只作日志 proof。无在途工作（静态画面）
 * 各 since 均为 0，看门狗永不触发。 */
typedef struct {
    int mode;              /* skb_mode */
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
    uint64_t queued_since_ns;        /* 0=队列空 */
    uint64_t taken_pending_since_ns; /* 0=无未决 taken 帧 */
    uint64_t now_ns;       /* 与上述时间戳同一 steady clock */
    /* W34 面包屑（只读原子，判定冗余证据）：队列深度/队首 seq、
     * take 调用次数（GL 是否在调 take）、覆盖陈旧队列次数
     * （submit 时队列已陈旧 >500ms，GL 未取帧的 Java 侧证据）、
     * 紧急锁存次数（S().mu 被占时原子降级，见下）。 */
    uint64_t queue_depth;
    uint64_t queued_seq;
    uint64_t take_calls;
    uint64_t submit_stale;
    uint64_t emergency_latches;
} skb_watchdog_snapshot_t;
void skb_watchdog_snapshot(skb_watchdog_snapshot_t *out);
/* 锁存时排队的待释放 picture 在锁外释放（任意线程可调，
 * 看门狗每 tick 调用；无待释放时无操作）。W34：取锁用
 * try_lock，S().mu 被占时跳过本轮（下一 tick 再排），
 * 看门狗判定绝不被 drain 阻塞。 */
void skb_drain_deferred_drop(void);
/* W34 非阻塞锁存降级：try_lock S().mu 成功走正常 latch；
 * 失败（持锁者卡死嫌疑）则原子降 a_mode 一档 + 关 gl_ready
 * 并记 emergency_latches，*lock_busy=1，录制/发布口径
 * （a_mode）立即生效，后续持锁路径与 a_mode 对账取低档。
 * 返回降级后 mode。看门狗/Swift poll/present 三路共用，
 * 任一路都不会被 S().mu 无限阻塞。 */
int skb_session_latch_fallback_try(skb_latch_reason why, int *lock_busy);

/* 三路 present 仲裁：GL 同时握有 Skia/gpu-comp/CPU 候选帧时画 seq 最大者，
 * 其余丢弃。返回 true 表示 a 应优先于 b（a 更新）。seq 回绕按 int64 差判。 */
bool skb_seq_newer(uint64_t a, uint64_t b);

/* ---------------- GL 回放（GL 线程） ---------------- */

typedef struct skb_gl skb_gl;
/* eglGetProcAddress 形态的入口装配回调（ANGLE dlopen RTLD_LOCAL，
 * 必须装配式接口，禁用无参 MakeGL / MakeIOS，阶段1 结论）。 */
typedef void *(*skb_get_proc_fn)(void *ctx, const char *name);

/* 在专用 ANGLE ES3 context 已 makeCurrent 的 GL 线程调用。
 * get_proc 必须是原始 eglGetProcAddress（装配式 GLES 接口，
 * 禁 MakeIOS/无参 MakeGL 与客侧适配器）。探针：接口 validate、
 * FBO 0 的 format 须为 GL_RGBA8（不符返回 SKB_ERR_GL_INIT 并
 * 锁存降级 GPU_COMP）、surface 包装成功。surface_w/h 是窗口
 * FBO 实际尺寸（显示像素），可与会话 picture 尺寸（渲染像素）
 * 不同，回放时等比缩放。成功后完整帧才允许 Skia 发布。 */
skb_gl *skb_gl_init(skb_get_proc_fn get_proc, void *get_proc_ctx,
                    int surface_w, int surface_h, uint32_t fbo_id,
                    uint32_t fbo_format_gl_enum, skb_status *out_status);

/* 回放一帧到包装的 FBO 0：resetContext(kAll) -> clear(clear_argb)
 * -> 等比缩放 drawPicture -> flushAndSubmit（不 glFinish，同步交
 * eglSwapBuffers）。clear_argb 与 CPU 路径底色同口径（不透明黑/
 * Web 透传透明）。失败锁存降级并返回 SKB_ERR_GL_REPLAY；调用方
 * 不得 swap 部分绘制，须 clear 后重画上一完整帧再 swap。 */
skb_status skb_gl_replay(skb_gl *gl, const skb_frame *frame, uint32_t clear_argb);

/* 表面尺寸变化：重建 FBO 包装。现状引擎表面启动定死，此入口仅为
 * 完整性保留；尺寸不符的在途帧由 submit/take 侧丢弃。 */
skb_status skb_gl_resize(skb_gl *gl, int surface_w, int surface_h,
                         uint32_t fbo_id, uint32_t fbo_format_gl_enum);

/* context 失效：abandonContext + 锁存降级，全部纹理/图片缓存失效。 */
void skb_gl_abandon(skb_gl *gl);
void skb_gl_destroy(skb_gl *gl); /* GL 线程调用，NULL 安全 */

/* ---------------- 计数与日志 ---------------- */

/* per-op 计数下标（2.0 缺口：W24 只有类别时间、无逐 op 频次/面积）。
 * 面积为命令 bounds 面积累加（像素），与 W24 drawArea% 同口径可比。 */
typedef enum {
    SKB_OP_SAVE = 0, SKB_OP_SAVE_LAYER, SKB_OP_RESTORE, SKB_OP_CLIP_RECT,
    SKB_OP_CLIP_PATH, SKB_OP_DRAW_COLOR, SKB_OP_DRAW_RECT, SKB_OP_DRAW_RRECT,
    SKB_OP_DRAW_OVAL, SKB_OP_DRAW_ARC, SKB_OP_DRAW_PATH, SKB_OP_DRAW_POINTS,
    SKB_OP_DRAW_BITMAP, SKB_OP_DRAW_GLYPHS, SKB_OP_DRAW_PICTURE,
    SKB_OP_MATRIX, SKB_OP_COUNT
} skb_op_kind;

typedef struct {
    skb_mode mode;
    skb_latch_reason latch;
    bool gl_ready;
    uint64_t submitted, dropped_latest, rejected_stale, rejected_size;
    uint64_t taken, replayed, replay_fail, record_taints, latches;
    uint64_t op_count[SKB_OP_COUNT];
    double op_area_px[SKB_OP_COUNT];
    uint64_t record_ns_total, replay_ns_total; /* 墙钟累加（replay 不含 flush） */
    uint64_t flush_ns_total, flush_count;      /* W28 flushAndSubmit 分段 */
    uint64_t gl_init_ok, gl_init_fail;         /* W28 Ganesh 初始化判据 */
    uint64_t node_picture_draws;               /* W28 huskDraw=drawPicture 次数 */
    uint64_t node_bitmap_draws;                /* W28 节点无 picture 时位图入画次数 */
    uint64_t frames_recorded;
    bool shadow;                 /* W26 影子录制（不上屏） */
    uint64_t unsupported[16];    /* skb_unsupported_reason 计数（per-op） */
    uint64_t fallback_frames;    /* 含 unsupported 而整帧回退 W25 的帧数 */
    uint64_t raster_checked;     /* CPU raster 抽查帧数 */
    uint64_t raster_bad_px;      /* 抽查中任一通道差 >1 的像素累计 */
    uint64_t raster_total_px;
    int raster_max_diff;         /* 抽查最大通道差（0..255） */
    /* W27 2.2 SkImage 缓存（身份+版本） */
    uint64_t bmp_hit, bmp_miss, bmp_inval, bmp_evict, bmp_forget;
    uint64_t bmp_bypass;         /* 超缓存上限不入缓存（仍拷贝绘制） */
    uint64_t bmp_copy_bytes;     /* 未命中拷贝像素累计字节 */
    uint64_t bmp_cache_entries, bmp_cache_bytes; /* 当前占用 */
    uint64_t shader_count[4];    /* linear/radial/sweep/bitmap 建成数 */
    /* W27 2.3 文字桥接 */
    uint64_t text_runs, text_glyphs;
    /* W32: supported former-unsupported + layer reason breakdown */
    uint64_t sup_blend13, sup_cf, sup_layer_bitmap;
    uint64_t layer_reason[4]; /* layerPaint/effect/clipOutline/perspective */
    uint64_t bmp_copy_large_bytes, bmp_evict_bytes;
    uint64_t text_fallback;      /* 整行回退（fallback/typeface 失败） */
    uint64_t typeface_fail;
} skb_stats;

/* W26 语义未覆盖/变对项：影子录制遇之不录该 op、整帧回退 W25，
 * 逐项计数进 gpu-skia 日志，不默默改画面（INTEGRATION-PLAN §5）。 */
typedef enum {
    SKB_UNSUP_BITMAP = 0,   /* 位图门（src 出界/建图失败） */
    SKB_UNSUP_TEXT,         /* 文字整行回退（fallback 失败） */
    SKB_UNSUP_SHADER,       /* shader 变对门/建失败 */
    SKB_UNSUP_SHADOW,       /* PT-05 shadow 变对未批准 */
    SKB_UNSUP_COLORFILTER,  /* PT-04 colorFilter 变对未批准 */
    SKB_UNSUP_HAIRLINE,     /* S-06 hairline 变对未批准 */
    SKB_UNSUP_BLEND13,      /* B-03 MODULATE 变对未批准 */
    SKB_UNSUP_INVERSE_FILL, /* P-07 inverse fill 变对未批准 */
    SKB_UNSUP_DIRECTION,    /* P-04 ccw 方向变对未批准 */
    SKB_UNSUP_GPU_LAYER,    /* gpu-comp 图层内容不在根录制内 */
    SKB_UNSUP_MULTI_CANVAS, /* 同帧多屏幕画布/画布切换 */
    SKB_UNSUP_DIRECT_WRITE, /* 直写像素/指针外泄 */
    SKB_UNSUP_DRAW_COLOR_COMPLEX, /* S-07 复杂 clip 下 drawColor 变对 */
    SKB_UNSUP_NEGATIVE_RECT,
    SKB_UNSUP_DEPTH,        /* L-06 save 深度 >256 变对 */
    SKB_UNSUP_OTHER
} skb_unsupported_reason;
void skb_note_unsupported(skb_unsupported_reason why);
void skb_note_text_fallback(void); /* 主线侧判定的整行回退计数 */
void skb_note_fallback_frame(void);
void skb_note_raster(int max_diff, uint64_t bad_px, uint64_t total_px);
/* W28 RenderNode 入画计数：picture=true 为 drawPicture，false 为
 * 节点无完整 picture 时的位图入画（仍在 Skia 帧内，不走 staging）。 */
void skb_note_node_draw(bool picture);
/* W32 kind: 0 blend13 1 colorFilter 2 layer-bitmap-parity */
void skb_note_supported(int kind);
void skb_note_layer_reason(int bits);

void skb_stats_snapshot(skb_stats *out);
/* 格式化一行诊断日志（不含换行），口径对齐 gpu-comp/gpu-other 行：
 * gpu-skia: mode=skia latch=none gl=1 sub=.. drop=.. stale=.. size=..
 *           replay=.. fail=.. taint=.. ops=.. recMs=.. replayMs=..
 * 返回写入字节数（不含 NUL），缓冲不足返回所需长度。 */
int skb_format_diag(char *buf, size_t buf_len);

#ifdef __cplusplus
}
#endif
#endif /* APKCONTAINER_SKIA_BRIDGE_H */
