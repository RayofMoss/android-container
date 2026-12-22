/* apkcontainer_java.h — 4.0.0 新写：Java 应用启动驱动的公开接口。
 *
 * 只接 Java 应用（Dalvik + Java 框架），不带 Unity/cocos/SDL 等各游戏
 * 引擎的驱动：那些驱动在上游 husk-tl-unity-app.c 里，与本驱动无关。
 * 本驱动的启动顺序与上游 husk-tl-unity-app.c 的 ENGINE_JAVA 分支一致
 * （java_boot 大栈线程起 Dalvik → 挂 AOT 目录 → 装音频 → 填
 * tl_javaapp_config → tl_javaapp_start），只调上游公开的 DVM/Java API，
 * 不复制上游文件本身。
 */
#ifndef APKCONTAINER_JAVA_H
#define APKCONTAINER_JAVA_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    APK_JAVA_IDLE = 0,
    APK_JAVA_STARTING = 1,
    APK_JAVA_RUNNING = 2,
    APK_JAVA_FAILED = 3,
    APK_JAVA_ENDED = 4
};

/*
 * 启动一个 Java 应用。apk 是容器 .app 里的 app.apk；data_dir 是客的
 * Documents 目录；metal_layer 是 CAMetalLayer（传裸指针）；width/height
 * 是渲染像素（1.0x 全分辨率，W10；W2–W9 为 0.75x）；display_width/display_height 是显示像素
 * （CAMetalLayer drawable 的全尺寸，GL 视口按它开；W9 恢复 3.1.10 契约，
 * ≤0 时等于渲染尺寸）；angle_dylib 是容器里的 libANGLE；ca_bundle
 * 是 cacert.pem；java_root 是容器里的 java-runtime；density 是渲染像素
 * 每 dp（= 屏幕 scale × 1.0，W10 全分辨率；见 REPORT-W2 的推导）；aot_dir 是容器里
 * AOT dylib 的目录（Frameworks）；framework_res 是
 * java-runtime/framework-res.apk；log_path 是 container_boot.log
 * （引擎日志由此经 tl_log_sink_fd 写进去）；insets 是安全区像素
 * （左上右下）；night_mode 是深色模式；permissions 是生效权限掩码
 * （W10：TL_PERM_* 位，见 husk-tl-permissions.h；联网/存储/剪贴板，
 * 未接线的能力不进掩码；模板从权限文件读，缺失默认全开）。
 * gpu_enabled 是设置页 GPU 渲染总开关（W22：控制 GPU overlay
 * 是否加载，即计数+图层缓存 GPU 合成；模板从交接文件读，缺失
 * 默认开；关时走 W21 现有 CPU 路径）。根页面返回守卫 overlay
 * 恒加载，不受此开关影响。
 * skia_enabled 是 W26 Skia 影子录制独立开关（默认关；关走 W25
 * 路径，开时影子录制根画布写 gpu-skia 日志、不上屏；GPU 总
 * 开关关时不生效，阶梯 Skia→gpu-comp→CPU）。
 * cacerts_dir 是容器里的 cacerts/ 目录（W11：Java 信任库的根目录，
 * 每文件一个 PEM 根证书，按主题哈希命名；传进引擎后在 Dalvik 启动前
 * 经 tl_set_cacerts_dir 接进 bionic 路径重定向，Java 的 TrustManager
 * 读 /system/etc/security/cacerts 时就读到它；空串或 NULL 时保持旧行为，
 * 即信任库为空、Java HTTPS 失败，见 DIAGNOSIS-4.0.0-W11）。
 * 异步：立即返回 true 表示已开始启动（状态机见 apkcontainer_java_state），
 * 已在启动或运行中时返回 false。
 */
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
                              bool vsync120_enabled);

/* W43 split APKs: queue one split (config/asset/feature pack)
 * before launch; the engine adds splits right after the base
 * (libraries, assets, dex, resources). Call once per split in
 * container splits/ before apkcontainer_java_launch. */
void apkcontainer_java_queue_split(const char *path);

int apkcontainer_java_state(void);
/* 渲染线程已交换的帧数（tl_javaapp_frames）。首帧 = 首次 > 0。 */
unsigned long apkcontainer_java_frames(void);
/* W34 看门狗外部驱动：模板 Swift poll（iOS 主线程 0.5s）每
 * tick 调用，与看门狗专用线程/present 路共用同一判定；
 * 专用线程未起或卡死时本路仍能锁存降级。非阻塞。 */
void apkcontainer_java_watchdog_tick(void);
bool apkcontainer_java_ended(void);
/* Guest immersive fullscreen (overlay ViewRoot proof
 * line); template polls to hide the iOS status bar. */
int apkcontainer_immersive_hidden(void);
/* Guest requested orientation (Android constant, -1
 * unspecified); template polls and applies geometry. */
int apkcontainer_orientation_requested(void);
/* 应用结束后收尾（join 线程、复位会话）；只在 ENDED 后调一次。 */
void apkcontainer_java_stop(void);
/* 前后台切换时暂停/恢复应用（走 tl_javaapp_set_paused）。 */
void apkcontainer_java_set_paused(bool paused);
/* w72: 窗口尺寸变化后同步显示尺寸（drawable/GL 视口），渲染尺寸不变。 */
void apkcontainer_java_set_display_size(int w, int h);
/* W47 IME bridge: guest InputMethodManager.showSoftInput ->
 * husk.InputMethods -> Native.showKeyboard -> cfg.show_keyboard
 * (was NULL: tapping a text field could never raise the iOS
 * keyboard). The template implements this (hidden UIKeyInput
 * first responder); weak so the plugin binary, which has no
 * guest view, links without it and logs bridge=0. */
__attribute__((weak_import))
void apkcontainer_ime_request(int show, int input_type,
                              int ime_options);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_JAVA_H */
