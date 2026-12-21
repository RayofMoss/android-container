// swift-tools-version:5.9
// APK 容器插件 4.0.0（W1 打包/安装）。全新工程，不基于 3.1.x。
import Foundation
import PackageDescription

// w67 双包同装隔离：纯净版（ANDROID_CLEAN=1）Swift module 改名
// AndroidContainerCleanPlugin + framework install_name 独立，
// 使两版同进程共存时 ObjC 类名/Swift 类型元数据/dyld 镜像互不串台。
// 极客版不设该变量，一切原名不变。assemble-*.sh 按版别设变量，
// 并用独立 scratch 目录避免 manifest 缓存串版。
let isCleanVariant =
    ProcessInfo.processInfo.environment["ANDROID_CLEAN"] == "1"
let pluginFrameworkName = isCleanVariant
    ? "AndroidContainerCleanPlugin" : "AndroidContainerPlugin"

let package = Package(
    name: "AndroidContainerPlugin",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "AndroidContainerPlugin", type: .dynamic, targets: ["AndroidContainerPlugin"]),
        // 容器模板的可执行文件（客，子进程内跑）；.app 包由 assemble-template.sh 组装。
        .executable(name: "ContainerTemplate", targets: ["ContainerTemplate"])
    ],
    dependencies: [
        // 宿主合约的本地构建用包；只链接，不打包进插件。
        .package(path: "./GnoixPluginKit")
    ],
    targets: [
        // Husk 引擎（C）：上游 src/translation-layer/ 与
        // src/translation-layer-next/ 只读复制 + 新写接缝 apkcontainer_seam.c。
        // 含 APK 扫描（husk_tl_scan）、ZIP 取文件（husk_tl_read_entry）、
        // AOT（husk_aot_prepare / tl_aot_make_dylib）、签名（husk_codesign_dylib）。
        // 不含 arm32 翻译器（W2 接 DVM 时再加 husk-tl-arm32.c）。
        .target(
            name: "HuskEngine",
            path: "Sources/HuskEngine",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                // W32 B1 gate: a goto/branch that skips an initializer
                // and later reads the variable (the layer-path UB)
                // must fail the build, in any HuskEngine C file.
                .unsafeFlags(["-Werror=sometimes-uninitialized",
                              "-Werror=uninitialized"])
            ],
            linkerSettings: [
                // codesign.c 用 Security.framework；zip/aot 用 zlib；
                // DNS（jni-http.c 的 res_ninit）用 libresolv。
                .linkedFramework("Security"),
                .linkedLibrary("z"),
                .linkedLibrary("resolv"),
                // W2 DVM/Java：图形（dvm-graphics）、音频（audio/dvm-audio）、
                // 媒体（dvm-media）、传感器/WebView（.m 文件）。
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMotion"),
                .linkedFramework("WebKit")
            ]
        ),
        .target(
            name: "AndroidContainerPlugin",
            dependencies: ["GnoixPluginKit", "HuskEngine"],
            swiftSettings: isCleanVariant ? [
                // 纯净版 module 改名（见文件头 w67 隔离说明）。
                .unsafeFlags(["-module-name",
                              "AndroidContainerCleanPlugin"])
            ] : [],
            linkerSettings: [
                // framework 形态安装名：宿主加载器按 framework 定位二进制，
                // id 必须是 @rpath/<Framework>.framework/<Framework>，
                // 不能是 SwiftPM 默认的 @rpath/libAndroidContainerPlugin.dylib。
                // 纯净版 framework 名独立（w67 同装隔离），极客版原名。
                .unsafeFlags([
                    "-Xlinker", "-install_name",
                    "-Xlinker",
                    "@rpath/\(pluginFrameworkName).framework/\(pluginFrameworkName)",
                ]),
                // 插件三条 rpath：
                // @executable_path/Frameworks 找宿主自带的 GnoixPluginKit；
                // @loader_path/Frameworks 与 @loader_path/../Frameworks 找插件自带依赖。
                // W28：skb_* weak_import 在插件内缺失（只进模板）；
                // lld 不放行 weak undefined，逐符号 -U 白名单，
                // 其余 undefined 仍报错。运行时地址 NULL 自动关闭。
                .unsafeFlags([
                    "-Xlinker", "-U", "-Xlinker", "_skb_format_diag",
                    "-Xlinker", "-U", "-Xlinker", "_skb_note_fallback_frame",
                    "-Xlinker", "-U", "-Xlinker", "_skb_note_raster",
                    "-Xlinker", "-U", "-Xlinker", "_skb_note_unsupported",
                    "-Xlinker", "-U", "-Xlinker", "_skb_picture_rasterize_cpu",
                    "-Xlinker", "-U", "-Xlinker", "_skb_picture_unref",
                    "-Xlinker", "-U", "-Xlinker", "_skb_present_submit",
                    "-Xlinker", "-U", "-Xlinker", "_skb_present_take",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_abandon",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_begin",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_clip_path",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_clip_rect",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_concat",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_arc",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_color",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_oval",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_path",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_points",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_rect",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_rrect",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_finish",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_restore",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_restore_to",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_save",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_save_layer",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_set_matrix",
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_init",
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_shutdown",
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_latch_fallback",
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_latch_reason",
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_mode",
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_recording_mode",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_bitmap",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_bitmap_matrix",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_text",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_failed",
                    "-Xlinker", "-U", "-Xlinker", "_skb_bitmap_forget",
                    "-Xlinker", "-U", "-Xlinker", "_skb_note_text_fallback",
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_gl_ready",
                    "-Xlinker", "-U", "-Xlinker", "_skb_rec_draw_picture",
                    "-Xlinker", "-U", "-Xlinker", "_skb_picture_ref",
                    "-Xlinker", "-U", "-Xlinker", "_skb_gl_init",
                    "-Xlinker", "-U", "-Xlinker", "_skb_gl_replay",
                    "-Xlinker", "-U", "-Xlinker", "_skb_gl_abandon",
                    "-Xlinker", "-U", "-Xlinker", "_skb_gl_destroy",
                    "-Xlinker", "-U", "-Xlinker", "_skb_note_node_draw",
                    "-Xlinker", "-U", "-Xlinker", "_skb_note_supported",
                    "-Xlinker", "-U", "-Xlinker", "_skb_note_layer_reason",
                    // W33 守卫专用线程 + 看门狗快照（同 weak 纪律）
                    "-Xlinker", "-U", "-Xlinker", "_skb_guard_check_bounded",
                    "-Xlinker", "-U", "-Xlinker", "_skb_watchdog_snapshot",
                    "-Xlinker", "-U", "-Xlinker", "_skb_drain_deferred_drop",
                    "-Xlinker", "-U", "-Xlinker", "_skb_present_resolved",
                    // W34 非阻塞锁存（try_lock + 紧急原子降级）
                    "-Xlinker", "-U", "-Xlinker", "_skb_session_latch_fallback_try",
                    // W35 守卫采样证据快照（同 weak 纪律）
                    "-Xlinker", "-U", "-Xlinker", "_skb_guard_last_stats",
                    // W36 异步内容诊断（同 weak 纪律）
                    "-Xlinker", "-U", "-Xlinker", "_skb_guard_diag_async",
                    // W40 present wait / GL reset / covers (weak)
                    "-Xlinker", "-U", "-Xlinker", "_skb_present_wait",
                    "-Xlinker", "-U", "-Xlinker", "_skb_gl_note_external",
                    "-Xlinker", "-U", "-Xlinker", "_skb_picture_covers_full_opaque",
                    // W47 IME bridge (template-only, weak)
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_ime_request",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_status",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_request",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_location",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_notify",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_cancel",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_mic_start",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_mic_read",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_mic_stop",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_mic_samples",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_capture",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_perm_log_proof",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_state",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_ensure",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_start_scan",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_stop_scan",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_poll",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_connect",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_disconnect",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_discover",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_read_char",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_write_char",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_set_notify",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_read_desc",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_write_desc",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_read_rssi",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_mtu",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_connected",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_bonded",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_adapter_name",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_advertise",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_bt_stop_advertise",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_contacts_fetch",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_contacts_groups",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_contacts_save",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_contacts_delete",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_full_call",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_host_open_url",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_host_share",
                    "-Xlinker", "-U", "-Xlinker", "_apkcontainer_host_pick_documents",
                ]),
                .unsafeFlags([
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "@loader_path/Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "@loader_path/../Frameworks",
                ])
            ]
        ),
        // W28 Skia 桥接（C++20，C ABI）：只链进容器模板，不进插件。
        // HuskEngine 以 weak_import 引用 skb_*（插件内符号缺失、影子
        // 录制自动关闭；模板内由本 target + libskia.a 提供）。
        // 头文件钉 skia-stage1/skia-src（HEAD 2aadadaf，与 libskia.a
        // 同源，见 skia-stage2/BUILD-REPORT.md）；defines 与整库
        // 构建命令对齐。libskia/libskcms 直链（dead-strip 后模板
        // 增量实测见 REPORT-W26/W27）。
        .target(
            name: "SkiaBridge",
            path: "Sources/SkiaBridge",
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("../../skia-stage1/skia-src"),
                .define("SKB_REAL_SKIA"),
                .define("SK_GANESH"),
                .define("SK_GL"),
                .define("SK_ASSUME_GL_ES", to: "1"),
                .define("SK_TYPEFACE_FACTORY_CORETEXT"),
                .define("SK_FONTMGR_CORETEXT_AVAILABLE"),
                .define("SK_ENABLE_API_AVAILABLE"),
                .define("NDEBUG"),
                .unsafeFlags(["-fno-exceptions", "-fno-rtti",
                              "-fno-aligned-allocation"])
            ],
            linkerSettings: [
                .unsafeFlags([
                    "skia-stage2/libskia.a",
                    "skia-stage2/libskcms.a",
                    "-lc++",
                    "-Xlinker", "-dead_strip",
                ]),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"),
                .linkedFramework("UIKit")
            ]
        ),
        // 容器模板（W2：接完整 Husk Java 引擎——Dalvik 启动、Java 应用启动、
        // CAMetalLayer + ANGLE 显示、FPS 状态、设备档、触摸转发）。
        // 源码在 Template/Sources/ContainerTemplate/，与插件同工程、自成一体。
        .executableTarget(
            name: "ContainerTemplate",
            dependencies: ["HuskEngine", "SkiaBridge"],
            path: "Template/Sources/ContainerTemplate",
            linkerSettings: [
                // CAMetalLayer（QuartzCore）+ Metal 类型。
                .linkedFramework("QuartzCore"),
                .linkedFramework("Metal"),
                // W51 权限/数据通路（模板独有，插件不链）。
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("Photos"),
                .linkedFramework("PhotosUI"),
                .linkedFramework("Contacts"),
                .linkedFramework("EventKit"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("Speech"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("MediaPlayer"),
                .linkedFramework("AppTrackingTransparency"),
                .linkedFramework("GameController"),
                .linkedFramework("Network"),
                .linkedFramework("UniformTypeIdentifiers"),
                // W28：HuskEngine 对 skb_* 是 weak_import，weak 引用
                // 不拉静态归档成员；-u 强引用入口把桥接对象拉进
                // 模板（只模板，不进插件）。
                .unsafeFlags([
                    "-Xlinker", "-u", "-Xlinker", "_skb_session_init",
                ])
            ]
        )
    ],
    cxxLanguageStandard: .cxx20
)
