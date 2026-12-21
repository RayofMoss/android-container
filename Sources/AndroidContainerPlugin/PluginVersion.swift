// 插件版本号：唯一来源。manifest.json、Info.plist、界面都以它为准，
// verify-4.0.0-w0.py 会逐处核对一致。
enum PluginVersion {
    static let current = "1.0.0"
    // 内容哈希构建标识（build-id.py），只进日志与更新
    // 比对，不进界面。检查更新拿它和远端清单 build 比。
    static let buildID = "0e04bc77"
    // 注册 id 必须与 manifest id 一致，编译期按版别取：
    // 极客 androidcontainer / 纯净 androidcontainer.clean。
    // w71 另做双包同装隔离（入口类/framework/module 改名），
    // 见 AndroidContainerPluginEntry.swift。
    #if ANDROID_GEEK
    // Single body: geek-compiled, edition chosen at first
    // open (EditionStore). Id stays the old geek id so
    // existing data continues; clean legacy data merges in.
    static let id = "androidcontainer"
    static let displayName = "安卓容器"
    #else
    static let id = "androidcontainer.clean"
    static let displayName = "安卓容器·纯净版"
    #endif
}

// 对外版本 1.0.0（Moss 2026-12-17）；模板戳 1.0.0-0e04bc77 为内部标识。
