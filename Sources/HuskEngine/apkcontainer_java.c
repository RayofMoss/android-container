/* apkcontainer_java.c — 4.0.0 新写：Java 应用启动驱动。
 *
 * 顺序与上游 husk-tl-unity-app.c 的 ENGINE_JAVA 分支一致（该文件的
 * java_boot 与 launch_thread），只有一点不同：挂 AOT 目录必须在
 * java_boot 之前（W8 根因修，见 DIAGNOSIS-4.0.0-W8 §2）——
 * java_boot 里的 tl_dvm_load_natives 直接加载 libjavacore.so 等
 * libcore 原生库，aot_import 在 AOT 目录未设置时直接返回 false，
 * 加载器只能走可执行内存（TXM 上没有），库就加载失败，
 * System.<clinit> 找不到任何已注册 native 而抛错。
 * 顺序：挂 AOT 目录 → 大栈线程起 Dalvik → 装音频 →
 * 填 tl_javaapp_config → tl_javaapp_start。只调上游公开的
 * DVM/Java API，不复制上游文件本身。
 *
 * 日志：引擎的 tl_log_line（上游 husk-tl-load.c）写 stderr，同时写进
 * tl_log_sink_fd；本驱动把 sink 指到客的 container_boot.log，宿主排障
 * 只看那一个文件。证书材料绝不经过这里。
 */
#include "apkcontainer_java.h"
#include "skia-bridge-weak.h" /* W26 会话阶梯 */

#include "apkcontainer_clipboard.h"
#include "apkcontainer_full.h"
#include "apkcontainer_haptic.h"
#include "apkcontainer_perm.h"
#include "gpu-comp.h"
#include "husk-tl-aosp.h"
#include "husk-tl-audio.h"
#include "husk-tl-dvm.h"
#include "husk-tl-dvm-javaapp.h"
#include "husk-tl-jni.h"
#include "husk-tl-ld.h"
#include "husk-tl-permissions.h"

#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void tl_log_line(const char *fmt, ...); /* 上游 husk-tl-load.c */
extern int tl_log_sink_fd;              /* 上游 husk-tl-load.c */
void tl_hle_set_ca_bundle(const char *path); /* 上游 husk-tl-jni-tls.c */
void tl_set_cacerts_dir(const char *dir); /* 上游 husk-tl-bionic-io.c：W11 接 Java 信任库 */
void tl_set_vsync120(int on); /* W39 husk-tl-jni-loop.c */

/* W43: split queueing for the template (engine tl_ld_queue_split
 * existed upstream but nothing in the plugin ever called it, so
 * split APKs could not run at all). */
void apkcontainer_java_queue_split(const char *path)
{
    if (path && path[0]) tl_ld_queue_split(path);
}

typedef struct {
    char apk[1024];
    char data[1024];
    char angle[1024];
    char ca[1024];
    char cacerts[1024]; /* W11：Java 信任库目录（Template.app/cacerts/） */
    char root[1024];
    char aot[1024];
    char fwres[1024];
    char log[1024];
    void *layer;
    int width, height;
    int display_width, display_height; /* W9：显示像素（drawable 全尺寸） */
    float density;
    int night;
    int insets[4];
    int permissions; /* W10：生效权限掩码（TL_PERM_*，见 husk-tl-permissions.h） */
    bool gpu_enabled; /* W22：GPU 总开关（计数+合成），默认开 */
    bool skia_enabled; /* W26：Skia 影子录制独立开关，默认关 */
    bool vsync120_enabled; /* W39：120 备选实验，默认关 */
} java_args;

static java_args g_args;
static atomic_int g_state = APK_JAVA_IDLE;

/* ---- Dalvik 启动（上游 java_boot 的顺序） ---- */

static void *java_boot(void *arg)
{
    bool *ok = arg;
    if (tl_dvm_running()) { *ok = true; return NULL; }
    const char *r = g_args.root;
    static char paths[20][1200];
    const char *boot[20];
    int nb = husk_aosp_boot_jars(r, paths, 20, boot);
    if (husk_aosp_using()) husk_aosp_start_system();
    char v[1200];
    snprintf(v, sizeof(v), "%s/com.android.art", r);
    setenv("ANDROID_ART_ROOT", v, 1);
    snprintf(v, sizeof(v), "%s/com.android.i18n", r);
    setenv("ANDROID_I18N_ROOT", v, 1);
    snprintf(v, sizeof(v), "%s/com.android.tzdata", r);
    setenv("ANDROID_TZDATA_ROOT", v, 1);
    snprintf(v, sizeof(v), "%s", g_args.data);
    setenv("ANDROID_ROOT", v, 1);
    snprintf(v, sizeof(v), "%s", g_args.data);
    setenv("ANDROID_DATA", v, 1);
    tl_jni_init();
    if (!tl_dvm_start(boot, nb)) {
        tl_log_line("java: the runtime did not start");
        *ok = false;
        return NULL;
    }
    snprintf(v, sizeof(v), "%s/com.android.i18n/lib64", r);
    tl_ld_add_search_dir(v);
    snprintf(v, sizeof(v), "%s/com.android.conscrypt/lib64", r);
    tl_ld_add_search_dir(v);
    snprintf(v, sizeof(v), "%s/com.android.art/lib64", r);
    if (!tl_dvm_load_natives(v))
        tl_log_line("java: libcore's natives did not all load");
    if (husk_aosp_using()) {
        snprintf(v, sizeof(v), "%s/aosp/lib64", r);
        tl_ld_add_search_dir(v);
        snprintf(v, sizeof(v), "%s/lib64", r);
        tl_ld_add_search_dir(v);
    }
    *ok = true;
    return NULL;
}

/* ---- 启动线程：Dalvik → Java 应用 ---- */

/* W47: guest keyboard request -> template UIKeyInput view. */
static void apkcontainer_show_keyboard(int show, int input_type,
                                       int ime_options)
{
    tl_log_line("ime: %s request inputType=%d imeOptions=%d bridge=%d",
                show ? "show" : "hide", input_type, ime_options,
                &apkcontainer_ime_request ? 1 : 0);
    if (&apkcontainer_ime_request)
        apkcontainer_ime_request(show, input_type, ime_options);
}

static void *launch_thread(void *arg)
{
    (void)arg;
    pthread_setname_np("apkcontainer-java-start");

    /* 引擎日志落进 container_boot.log（O_APPEND，模板 Swift 也写同一文件）。 */
    if (g_args.log[0]) {
        int fd = open(g_args.log, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) tl_log_sink_fd = fd;
    }
    /* Crash guard before any guest code runs (codewrite's
     * fault handler chains here later): a guest-library
     * fault is logged with its boot stage and parks that
     * thread instead of flashing the whole process out. */
    tl_boot_stage_set("java-boot");
    tl_crash_guard_install();
    tl_hle_set_ca_bundle(g_args.ca[0] ? g_args.ca : NULL);

    /* W11：Java 信任库目录必须在 java_boot 之前接好（与 W8 的 AOT 目录
     * 同一顺序要求：java_boot 里 Dalvik 一启动，Java 的 TrustManager
     * 就可能读 /system/etc/security/cacerts；bionic 重定向
     * （husk-tl-bionic-io.c 的 tl_path_resolve）只在 g_cacerts 已设置
     * 时才把那条路径映射到打包的 cacerts/ 目录。目录未设置时
     * g_cacerts 为空，Java 信任库就是空的，所有 Java HTTPS 都报
     * CertPathValidatorException（见 DIAGNOSIS-4.0.0-W11）。
     * ca_bundle 只喂原生 TLS（tl_hle_set_ca_bundle），与这里无关。 */
    tl_set_cacerts_dir(g_args.cacerts[0] ? g_args.cacerts : NULL);
    tl_log_line("java: 信任库 %s",
                g_args.cacerts[0] ? g_args.cacerts : "未设置（Java HTTPS 将失败）");

    /* W10：权限掩码在 Dalvik 启动前生效（启动过程里的 DNS/联网也被拦）。
     * 缺省全开（掩码 0 只在旧调用路径出现，launch 恒传模板读到的值）。 */
    tl_permissions_set((unsigned)g_args.permissions);
    tl_log_line("java: 权限 联网%s 存储%s 剪贴板%s 位置%s 摄像头%s 麦克风%s 通知%s 相册%s 蓝牙%s 通讯录%s mask=%u",
                tl_perm_network() ? "开" : "关",
                tl_perm_storage() ? "开" : "关",
                tl_perm_clipboard() ? "开" : "关",
                tl_perm_location() ? "开" : "关",
                tl_perm_camera() ? "开" : "关",
                tl_perm_mic() ? "开" : "关",
                tl_perm_notif() ? "开" : "关",
                tl_perm_photos() ? "开" : "关",
                tl_perm_bluetooth() ? "开" : "关",
                tl_perm_contacts() ? "开" : "关",
                tl_permissions_get());
    if (&apkcontainer_perm_log_proof) apkcontainer_perm_log_proof();

    /* W22：GPU 总开关必须在 java_boot 组 boot path 之前生效，
     * 且同步给原生合成器（关时 overlay 不加载、合成不介入）。 */
    husk_aosp_set_gpu_enabled(g_args.gpu_enabled);
    tl_gpu_comp_set_enabled(g_args.gpu_enabled);
    tl_log_line("gpu: GPU 渲染开关%s（图层缓存+GPU 合成+计数；关走 CPU 路径）",
                g_args.gpu_enabled ? "开" : "关");
    /* W26：Skia 会话阶梯在 Java 启动前定版（Skia→gpu-comp→CPU，
     * GPU 总开关为总闸，Skia 独立开关关回 W25 路径）。 */
    tl_skia_session_start(g_args.gpu_enabled, g_args.skia_enabled,
                          g_args.width, g_args.height);
    /* W39 120 备选实验（默认关）：Choreographer/Display/
     * AChoreographer 间隔减半，须在 Java 启动前定版。 */
    tl_set_vsync120(g_args.vsync120_enabled ? 1 : 0);
    tl_log_line("vsync120: 实验开关%s（%s）",
                g_args.vsync120_enabled ? "开" : "关",
                g_args.vsync120_enabled
                    ? "帧回调 120Hz 备选，不承诺达成，看 fps/proof"
                    : "帧回调 60Hz 现有路径");

    /* W8：AOT 目录必须在 java_boot 之前挂好（DIAGNOSIS-4.0.0-W8 §2）。
     * java_boot 里 tl_dvm_load_natives 直接加载 libjavacore.so、
     * libopenjdk.so、libicu_jni.so；aot_import 只在目录已设置时才
     * 找预制 dylib（husk-tl-ld.c：!g_aot_dir 即返回 false），目录
     * 未挂时加载器只能走 tl_xmem_alloc，TXM 上无可执行内存就失败，
     * libcore 的 native 一个都注册不上，System.<clinit> 抛
     * NullPointerException，应用首帧前结束。3.1.x 的
     * apkcontainer_configure 就是在启动前挂目录的；4.0.0 原先把
     * 这一行放在 java_boot 之后，只够 APK 库用，不够运行包库用。 */
    tl_ld_set_aot_dir(g_args.aot[0] ? g_args.aot : NULL);

    bool ok = false;
    if (g_args.root[0]) {
        pthread_attr_t at;
        pthread_attr_init(&at);
        pthread_attr_setstacksize(&at, 64u << 20);
        pthread_t t;
        if (pthread_create(&t, &at, java_boot, &ok) == 0)
            pthread_join(t, NULL);
        else
            tl_log_line("java: cannot start the runtime thread");
        pthread_attr_destroy(&at);
    } else {
        tl_log_line("java: no runtime folder given");
    }

    if (ok) {
        tl_audio_install();
        tl_javaapp_config cfg = {
            .apk_path = g_args.apk,
            .data_dir = g_args.data,
            .package_name = NULL, /* 取 manifest 的 */
            .width = g_args.width,
            .height = g_args.height,
            .display_width = g_args.display_width,
            .display_height = g_args.display_height,
            .density = g_args.density,
            .metal_layer = g_args.layer,
            .angle_egl = g_args.angle[0] ? g_args.angle : NULL,
            .angle_gles = NULL,
            .frame_dir = NULL,
            .frame_every = 0,
            /* W21：触感回调接通（左划返回确认/根页面轻震/应用 Vibrator）。 */
            .vibrate = apkcontainer_haptic_vibrate,
            .open_url = &apkcontainer_host_open_url ? apkcontainer_host_open_url : NULL,
            .framework_res = g_args.fwres[0] ? g_args.fwres : NULL,
            .show_keyboard = apkcontainer_show_keyboard,
            /* W10：剪贴板权限开才接 UIPasteboard 回调，关保持 NULL（空操作，W10 之前的状态）。 */
            .set_clipboard = tl_perm_clipboard() ? apkcontainer_clipboard_set : NULL,
            .get_clipboard = tl_perm_clipboard() ? apkcontainer_clipboard_get : NULL,
            .share = &apkcontainer_host_share ? apkcontainer_host_share : NULL,
            .set_orientation = NULL,
            .pick_documents = &apkcontainer_host_pick_documents ? apkcontainer_host_pick_documents : NULL,
            .insets = { g_args.insets[0], g_args.insets[1],
                        g_args.insets[2], g_args.insets[3] },
            .night_mode = g_args.night != 0,
        };
        tl_boot_stage_set("app-start");
        tl_log_line("boot: stage=app-start src=0a894934");
        tl_log_line("java: starting %s, render %dx%d display %dx%d density %.3f (runtime %s)",
                    g_args.apk, g_args.width, g_args.height,
                    g_args.display_width, g_args.display_height,
                    (double)g_args.density, g_args.root);
        ok = tl_javaapp_start(&cfg);
        if (!ok) tl_log_line("java: the Java app did not start");
    }

    atomic_store(&g_state, ok ? APK_JAVA_RUNNING : APK_JAVA_FAILED);
    return NULL;
}

bool apkcontainer_java_launch(const char *apk, const char *data_dir,
                              void *metal_layer, int width, int height,
                              int display_width, int display_height,
                              const char *angle_dylib, const char *ca_bundle,
                              const char *java_root, float density,
                              const char *aot_dir, const char *framework_res,
                              const char *log_path, int night_mode,
                              int insets[4], int permissions,
                              const char *cacerts_dir,
                              bool gpu_enabled, bool skia_enabled,
                              bool vsync120_enabled)
{
    int expect = APK_JAVA_IDLE;
    if (!atomic_compare_exchange_strong(&g_state, &expect, APK_JAVA_STARTING))
        return false; /* 已在启动或运行中 */
    if (!apk || !data_dir || !metal_layer || width <= 0 || height <= 0 ||
        !java_root || density <= 0) {
        atomic_store(&g_state, APK_JAVA_FAILED);
        return false;
    }
    memset(&g_args, 0, sizeof(g_args));
    snprintf(g_args.apk, sizeof(g_args.apk), "%s", apk);
    snprintf(g_args.data, sizeof(g_args.data), "%s", data_dir);
    if (angle_dylib) snprintf(g_args.angle, sizeof(g_args.angle), "%s", angle_dylib);
    if (ca_bundle) snprintf(g_args.ca, sizeof(g_args.ca), "%s", ca_bundle);
    if (cacerts_dir) snprintf(g_args.cacerts, sizeof(g_args.cacerts), "%s", cacerts_dir);
    snprintf(g_args.root, sizeof(g_args.root), "%s", java_root);
    if (aot_dir) snprintf(g_args.aot, sizeof(g_args.aot), "%s", aot_dir);
    if (framework_res) snprintf(g_args.fwres, sizeof(g_args.fwres), "%s", framework_res);
    if (log_path) snprintf(g_args.log, sizeof(g_args.log), "%s", log_path);
    g_args.layer = metal_layer;
    g_args.width = width;
    g_args.height = height;
    g_args.display_width = display_width;
    g_args.display_height = display_height;
    g_args.density = density;
    g_args.night = night_mode;
    g_args.permissions = permissions;
    g_args.gpu_enabled = gpu_enabled;
    g_args.skia_enabled = skia_enabled;
    g_args.vsync120_enabled = vsync120_enabled;
    if (insets) for (int i = 0; i < 4; i++) g_args.insets[i] = insets[i];

    pthread_t t;
    if (pthread_create(&t, NULL, launch_thread, NULL) != 0) {
        atomic_store(&g_state, APK_JAVA_FAILED);
        return false;
    }
    pthread_detach(t);
    return true;
}

int apkcontainer_java_state(void)
{
    int s = atomic_load(&g_state);
    if (s == APK_JAVA_RUNNING && tl_javaapp_ended()) {
        atomic_store(&g_state, APK_JAVA_ENDED);
        return APK_JAVA_ENDED;
    }
    return s;
}

unsigned long apkcontainer_java_frames(void)
{
    return tl_javaapp_frames();
}

void apkcontainer_java_watchdog_tick(void)
{
    tl_skia_watchdog_external_tick("swift-poll");
}

bool apkcontainer_java_ended(void)
{
    return tl_javaapp_ended();
}

void apkcontainer_java_stop(void)
{
    if (atomic_load(&g_state) == APK_JAVA_ENDED) tl_javaapp_stop();
    atomic_store(&g_state, APK_JAVA_IDLE);
}

void apkcontainer_java_set_paused(bool paused)
{
    tl_javaapp_set_paused(paused);
}

void apkcontainer_java_set_display_size(int w, int h)
{
    tl_javaapp_set_display_size(w, h);
}
