import Foundation

// PluginSettings — 4.0.0 W7 新写：全局设置（持久化）。
//
// 插件跑在宿主进程内，UserDefaults.standard 就是宿主的（与 ApkInstaller
// 读 LCCertificateData 同一个）；键名前缀 androidcontainer.，不与宿主键冲突。
// 两项默认都开：JIT 开、 多任务开。开关切换后下次启动生效，正在运行的
// 会话不受影响。
//
// 生效规则：
//   JIT：安装时按“该应用的生效值”写 LCAppInfo（isJITEnabled/isJITNeeded）；
//     宿主多任务场景控制器按磁盘 LCAppInfo 下发 LCIgnoreJITOnLaunch
//     （见 RESEARCH-multitask-jit），所以改 LCAppInfo 就是改启动 JIT 判定。
//     4.0.0 多任务路径没有单独的 handoff 文件写——经典单开才写 handoff，
//     见 ClassicLauncher（needInternalJIT=生效 JIT，ignoreJIT=反之）。
//   多任务：只决定插件点图标走哪条启动链（多任务桥 / 经典直连），
//     不写任何文件，下次点图标即生效。
//
// W10 权限：全局开关 + 按应用覆盖（InstalledApp.networkOverride 等，
// 与 JIT/多任务覆盖同款可选字段）。生效值在每次点图标启动前写进客
// Documents 的 androidcontainer-permissions.json（见 PermissionFile），
// 模板启动时读它传进引擎；正在运行的会话不受影响，下次启动生效。
// 接通的三项（联网/存储/剪贴板）开关真起作用；未接线的四项
// （位置/摄像头/麦克风/通知）引擎里根本没有实现，设置里只标
// “未接入”，不进掩码（见 REPORT-W10 的核查表）。
enum PluginSettings {
    private static let jitKey = "androidcontainer.jitEnabled"
    private static let multitaskKey = "androidcontainer.multitaskEnabled"
    private static let gpuRenderingKey = "androidcontainer.gpuRenderingEnabled"
    private static let skiaRecordingKey = "androidcontainer.skiaRecordingEnabled"
    private static let vsync120Key = "androidcontainer.vsync120Enabled"
    private static let fpsOverlayKey = "androidcontainer.fpsOverlayEnabled"
    #if ANDROID_GEEK
    private static let shizukuKey = "androidcontainer.shizukuEnabled"
    private static let rootKey = "androidcontainer.rootEnabled"
    private static let modifierKey = "androidcontainer.modifierEnabled"
    private static let magiskKey = "androidcontainer.magiskEnabled"
    private static let geekToolsCollapsedKey =
        "androidcontainer.geekToolsCollapsed"
    #endif
    private static let adblockKey = "androidcontainer.adblockEnabled"
    private static let captureKey = "androidcontainer.captureEnabled"
    private static let tripleExitKey =
        "androidcontainer.tripleExitEnabled"

    /* w71: 开关持久化双写。UserDefaults 在宿主里，插件删了重装
     * 可能丢；插件数据区 Documents/AndroidContainer/settings.json
     * 模板更新/插件重装都不碰。读：文件优先，文件没有读
     * UserDefaults 并迁移写文件（旧开关值保留）。写：两边都写。 */
    private static var settingsFileURL: URL {
        PluginHome.directory.appendingPathComponent("settings.json")
    }
    private static func fileBool(_ key: String) -> Bool? {
        guard let data = try? Data(contentsOf: settingsFileURL),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        if let b = json[key] as? Bool { return b }
        if let n = json[key] as? NSNumber { return n.boolValue }
        return nil
    }
    private static func writeFileBool(_ key: String, _ value: Bool) {
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsFileURL),
           let old = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any] { json = old }
        json[key] = value
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            try? data.write(to: settingsFileURL, options: .atomic)
        }
    }
    private static func boolSetting(_ key: String,
                                    default def: Bool) -> Bool {
        if let v = fileBool(key) { return v }
        if let v = UserDefaults.standard.object(forKey: key) as? Bool {
            writeFileBool(key, v) /* 迁移旧值 */
            return v
        }
        return def
    }
    private static func setBoolSetting(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
        writeFileBool(key, value)
    }

    /* 字符串设置同口径双写 settings.json，保留其它键，
     * 迁移不丢开关。nil=从未设置，空串=用户明确清空。 */
    private static func fileString(_ key: String) -> String? {
        guard let data = try? Data(contentsOf: settingsFileURL),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        return json[key] as? String
    }
    private static func writeFileString(_ key: String,
                                        _ value: String) {
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsFileURL),
           let old = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any] { json = old }
        json[key] = value
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            try? data.write(to: settingsFileURL, options: .atomic)
        }
    }

    /// 检查更新的源：默认 GitHub Release，设置里可改；
    /// 清空保存=未配置，检查时明说先填源。
    static var updateSource: String {
        get {
            if let v = fileString("androidcontainer.updateSource") {
                return v
            }
            if let v = UserDefaults.standard.string(
                forKey: "androidcontainer.updateSource") {
                writeFileString(
                    "androidcontainer.updateSource", v)
                return v
            }
            return UpdateSource.defaultAPI
        }
        set {
            let trimmed = newValue.trimmingCharacters(
                in: .whitespacesAndNewlines)
            UserDefaults.standard.set(
                trimmed,
                forKey: "androidcontainer.updateSource")
            writeFileString("androidcontainer.updateSource",
                            trimmed)
        }
    }

    /// 全局 JIT 开关，默认开（键不存在即开）。
    static var jitEnabled: Bool {
        get {
            boolSetting(jitKey, default: true)
        }
        set {
            setBoolSetting(jitKey, newValue)
        }
    }

    /// 全局多任务开关，默认开（键不存在即开）。
    static var multitaskEnabled: Bool {
        get {
            boolSetting(multitaskKey, default: true)
        }
        set {
            setBoolSetting(multitaskKey, newValue)
        }
    }

    /// W22：GPU 渲染总开关，默认开。开时下次启动加载 GPU overlay，
    /// 走图层缓存+GPU 合成（并写 gpu-count/gpu-comp 日志）；关时
    /// 走 W21 现有 CPU 路径。持久化在 UserDefaults，启动前经
    /// GpuSettingsFile 交接给模板，改完下次启动生效。
    static var gpuRenderingEnabled: Bool {
        get {
            boolSetting(gpuRenderingKey, default: true)
        }
        set {
            setBoolSetting(gpuRenderingKey, newValue)
        }
    }

    /// W29：Skia 实验上屏独立开关，默认关。关时走现有 GPU 合成/CPU 路径
    /// （GPU 合成/CPU 不变）；开时完整帧 Skia GPU 上屏
    /// （双录留底，失败自动回退）。GPU 总开关关时不生效。
    /// 经 GpuSettingsFile 交接，改完下次启动生效。
    static var skiaRecordingEnabled: Bool {
        get {
            boolSetting(skiaRecordingKey, default: false)
        }
        set {
            setBoolSetting(skiaRecordingKey, newValue)
        }
    }

    /// 120 帧默认开（Moss：最低 90、目标 120）；内容
    /// 更新第一，不承诺稳 120，可在设置关。
    static var vsync120Enabled: Bool {
        get {
            boolSetting(vsync120Key, default: true)
        }
        set {
            setBoolSetting(vsync120Key, newValue)
        }
    }

    /// W44：帧率显示，默认关。开时下次启动悬浮显示实时帧率。
    static var fpsOverlayEnabled: Bool {
        get {
            boolSetting(fpsOverlayKey, default: false)
        }
        set {
            setBoolSetting(fpsOverlayKey, newValue)
        }
    }

    /// w71：内置 Shizuku 仿真（容器内服务端），默认关。
    /// 普通应用无副作用，要用再开；经交接文件传模板，
    /// 下次启动生效。双写 settings.json，更新/重装不丢。
    static var shizukuEnabled: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting(shizukuKey, default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting(shizukuKey, newValue)
            #endif
        }
    }

    /// w71：内置 Root 仿真（容器沙盒内 su），默认关。
    /// 只在容器内有效，改不了 iOS；下次启动生效。
    static var rootEnabled: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting(rootKey, default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting(rootKey, newValue)
            #endif
        }
    }

    /// w71：修改器（客内悬浮面板），默认关。要用再开；
    /// 只作用客应用进程，经交接文件传模板，下次启动生效。
    static var modifierEnabled: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting(modifierKey, default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting(modifierKey, newValue)
            #endif
        }
    }

    /// 主页极客工具区收起状态，默认展开；双写持久化，
    /// 退出重进插件/重启 Gnoix 都记住。
    static var geekToolsCollapsed: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting(geekToolsCollapsedKey,
                               default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting(geekToolsCollapsedKey, newValue)
            #endif
        }
    }

    /// w71：去广告，默认开可关。误杀时关开关即恢复
    /// （下次启动生效）；域名黑名单 + WebView 元素隐藏。
    /// w71 极客版：面具沙箱模块，默认关。纯净版恒关。
    static var magiskEnabled: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting(magiskKey, default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting(magiskKey, newValue)
            #endif
        }
    }

    // w71 极客：自定义时间/虚拟定位，默认关，纯净版恒关。
    static var timeEnabled: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting("androidcontainer.timeEnabled",
                               default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting("androidcontainer.timeEnabled",
                           newValue)
            #endif
        }
    }
    static var timeMode: Int {
        get {
            let v = UserDefaults.standard.integer(
                forKey: "androidcontainer.timeMode")
            return (v == 2 || v == 3) ? v : 1
        }
        set { UserDefaults.standard.set(
            newValue, forKey: "androidcontainer.timeMode") }
    }
    static var timeFixedMs: Int64 {
        get {
            let v = UserDefaults.standard.double(
                forKey: "androidcontainer.timeFixedMs")
            return v > 0 ? Int64(v)
                : Int64(Date().timeIntervalSince1970 * 1000)
        }
        set { UserDefaults.standard.set(
            Double(newValue),
            forKey: "androidcontainer.timeFixedMs") }
    }
    static var timeSpeed: Double {
        get {
            let v = UserDefaults.standard.double(
                forKey: "androidcontainer.timeSpeed")
            return v > 0 ? v : 2
        }
        set { UserDefaults.standard.set(
            newValue, forKey: "androidcontainer.timeSpeed") }
    }
    static var locEnabled: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting("androidcontainer.locEnabled",
                               default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting("androidcontainer.locEnabled",
                           newValue)
            #endif
        }
    }
    static var locLat: Double {
        get { UserDefaults.standard.double(
            forKey: "androidcontainer.locLat") }
        set { UserDefaults.standard.set(
            newValue, forKey: "androidcontainer.locLat") }
    }
    static var locLng: Double {
        get { UserDefaults.standard.double(
            forKey: "androidcontainer.locLng") }
        set { UserDefaults.standard.set(
            newValue, forKey: "androidcontainer.locLng") }
    }

    // w71 极客：自定义 IP（客读到的本机 IP），默认关=真 IP。
    static var ipEnabled: Bool {
        get {
            #if ANDROID_GEEK
            return boolSetting("androidcontainer.ipEnabled",
                               default: false)
            #else
            return false
            #endif
        }
        set {
            #if ANDROID_GEEK
            setBoolSetting("androidcontainer.ipEnabled",
                           newValue)
            #endif
        }
    }
    static var ipValue: String {
        get {
            #if ANDROID_GEEK
            return UserDefaults.standard.string(
                forKey: "androidcontainer.ipValue")
                ?? "192.168.1.100"
            #else
            return ""
            #endif
        }
        set {
            #if ANDROID_GEEK
            UserDefaults.standard.set(
                newValue, forKey: "androidcontainer.ipValue")
            #endif
        }
    }

    /// Geek capture, default off.
    static var captureEnabled: Bool {
        get { boolSetting(captureKey, default: false) }
        set { setBoolSetting(captureKey, newValue) }
    }

    static var adblockEnabled: Bool {
        get { boolSetting(adblockKey, default: true) }
        set { setBoolSetting(adblockKey, newValue) }
    }

    /// w71 三次划退开关，默认开；关=主页划动只停住震动。
    /// 双包都有，settings.json 双写（boolSetting）。
    static var tripleExitEnabled: Bool {
        get { boolSetting(tripleExitKey, default: true) }
        set { setBoolSetting(tripleExitKey, newValue) }
    }

    static var showHidden: Bool {
        get { UserDefaults.standard.bool(forKey: "androidcontainer.showHidden") }
        set { UserDefaults.standard.set(newValue, forKey: "androidcontainer.showHidden") }
    }
    /// 排序：recent / name。
    /// 界面语言：默认中文（zh），可切 English（en）。存
    /// settings.json（插件数据区），更新/重装不丢。
    static var language: String {
        get {
            if let data = try? Data(contentsOf: settingsFileURL),
               let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
               let v = json["androidcontainer.language"] as? String,
               v == "zh" || v == "en" {
                return v
            }
            return "zh"
        }
        set {
            var json: [String: Any] = [:]
            if let data = try? Data(contentsOf: settingsFileURL),
               let old = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] { json = old }
            json["androidcontainer.language"] = newValue
            if let data = try? JSONSerialization.data(
                withJSONObject: json) {
                try? data.write(to: settingsFileURL, options: .atomic)
            }
        }
    }

    static var sortMode: String {
        get { UserDefaults.standard.string(forKey: "androidcontainer.sortMode") ?? "recent" }
        set { UserDefaults.standard.set(newValue, forKey: "androidcontainer.sortMode") }
    }
    /// 手柄/键盘/鼠标映射开关，默认开（连上才生效）。
    static var gamepadEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "androidcontainer.gamepad") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "androidcontainer.gamepad") }
    }
    /// 映射预设：default / arrows / wasd。
    static var inputPreset: String {
        get { UserDefaults.standard.string(forKey: "androidcontainer.inputPreset") ?? "default" }
        set { UserDefaults.standard.set(newValue, forKey: "androidcontainer.inputPreset") }
    }
    // 应用锁密码记录见 AppLock.swift（旧 lockHash 键兼容读取）。

    /// 该应用的生效 JIT：按应用覆盖（非 nil）优先，否则全局。
    static func effectiveJIT(for app: InstalledApp) -> Bool {
        app.jitOverride ?? jitEnabled
    }

    /// 该应用的生效多任务：按应用覆盖（非 nil）优先，否则全局。
    static func effectiveMultitask(for app: InstalledApp) -> Bool {
        app.multitaskOverride ?? multitaskEnabled
    }

    // MARK: - W10 权限

    /// 全局权限开关的键（默认开：键不存在即开，已有应用不受影响）。
    private static func permitKey(_ permission: AppPermission) -> String {
        "androidcontainer.permit.\(permission.rawValue)"
    }

    /// 全局权限开关。
    static func globalEnabled(_ permission: AppPermission) -> Bool {
        UserDefaults.standard.object(forKey: permitKey(permission)) as? Bool
            ?? permission.defaultEnabled
    }

    static func setGlobalEnabled(_ enabled: Bool, for permission: AppPermission) {
        UserDefaults.standard.set(enabled, forKey: permitKey(permission))
    }

    /// 该应用对某权限的覆盖值（nil = 跟随全局）。
    static func override(_ permission: AppPermission, for app: InstalledApp) -> Bool? {
        switch permission {
        case .network: return app.networkOverride
        case .storage: return app.storageOverride
        case .clipboard: return app.clipboardOverride
        case .location: return app.locationOverride
        case .camera: return app.cameraOverride
        case .microphone: return app.microphoneOverride
        case .notifications: return app.notificationsOverride
        case .photos: return app.photosOverride
        case .bluetooth: return app.bluetoothOverride
        case .contacts: return app.contactsOverride
        case .calendar: return app.calendarOverride
        }
    }

    /// 该应用的生效权限（按应用覆盖优先，否则全局；未接线的无生效值，返回 false）。
    static func effectiveEnabled(_ permission: AppPermission, for app: InstalledApp) -> Bool {
        guard permission.isWired else { return false }
        return override(permission, for: app) ?? globalEnabled(permission)
    }

    /// 该应用的生效权限掩码（只含接通的三项位，与引擎 TL_PERM_* 一致）。
    static func effectiveMask(for app: InstalledApp) -> Int32 {
        var mask: Int32 = 0
        for permission in AppPermission.allCases where permission.isWired {
            if effectiveEnabled(permission, for: app) {
                mask |= permission.maskBit
            }
        }
        return mask
    }
}

/// W10：权限清单。接通的三项开关真起作用（见引擎执行点）；未接线的四项
/// 引擎里没有方法实现（位置只有服务名注册、摄像头/麦克风/通知连方法
/// 都没有），设置里标“未接入”，不进掩码。
enum AppPermission: String, CaseIterable {
    case network
    case storage
    case clipboard
    case location
    case camera
    case microphone
    case notifications
    case photos
    case bluetooth
    case contacts
    case calendar

    var title: String {
        switch self {
        case .network: return T("联网")
        case .storage: return T("存储")
        case .clipboard: return T("剪贴板")
        case .location: return T("位置")
        case .camera: return T("摄像头")
        case .microphone: return T("麦克风")
        case .notifications: return T("通知")
        case .photos: return T("相册")
        case .bluetooth: return T("蓝牙")
        case .contacts: return T("通讯录")
        case .calendar: return T("日历")
        }
    }

    /// 是否接通（开关真起作用）。
    var isWired: Bool { true }

    /// 全局默认：通讯录默认关（Moss 2026-12-17），手动开才授权/读；
    /// 其余默认开。按应用覆盖 nil 跟随全局，同样默认关。
    var defaultEnabled: Bool { self != .contacts }

    /// 掩码位（只对接通项有意义，与引擎 TL_PERM_* 一致：联网 1、存储 2、剪贴板 4）。
    var maskBit: Int32 {
        switch self {
        case .network: return 1
        case .storage: return 2
        case .clipboard: return 4
        case .location: return 8
        case .camera: return 16
        case .microphone: return 32
        case .notifications: return 64
        case .photos: return 128
        case .bluetooth: return 256
        case .contacts: return 512
        case .calendar: return 1024
        }
    }

    /// 一句话说明开关关了会怎样（接通项）或为什么未接入。
    var note: String {
        switch self {
        case .network: return T("关了上不了网")
        case .storage: return T("关了看不到共享存储")
        case .clipboard: return T("关了剪贴板无反应")
        case .location: return T("拿不到位置")
        case .camera: return T("打不开相机")
        case .microphone: return T("录不到音")
        case .notifications: return T("发不出通知")
        case .photos: return T("选不了图片")
        case .bluetooth: return T("连不了蓝牙设备")
        case .contacts: return T("读不到通讯录")
        case .calendar: return T("读不到日历")
        }
    }
}

/// W10：启动前把生效权限写进客 Documents 的交接文件。
///
/// 插件与模板是两个进程（宿主进程 / 客子进程），UserDefaults 不互通，
// 唯一可靠的通道就是文件：每次点图标启动前写
// Documents/Data/Application/<uuid>/Documents/androidcontainer-permissions.json，
// 模板启动时读它传进引擎（缺文件默认全开）。
// 这是启动交接文件，不是插件数据：客 Documents 是宿主定的客沙盒，
// 插件专属文件夹（Documents/AndroidContainer/）客进程读不到，所以
// 交接文件只能放客 Documents（见 REPORT-W10）。
enum PermissionFile {
    static let fileName = "androidcontainer-permissions.json"

    /// 客 Documents 目录（插件与模板的交接文件都放这里；宿主定的客沙盒，
    /// 插件专属文件夹客进程读不到）。新位置优先、旧位置后备；都不在返回 nil。
    static func documentsDirectory(for app: InstalledApp) -> URL? {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let candidates = [
            docs.appendingPathComponent("Data/Application", isDirectory: true)
                .appendingPathComponent(app.dataUUID, isDirectory: true)
                .appendingPathComponent("Documents", isDirectory: true),
            docs.appendingPathComponent("Data", isDirectory: true)
                .appendingPathComponent(app.dataUUID, isDirectory: true)
                .appendingPathComponent("Documents", isDirectory: true),
        ]
        return candidates.first(where: { fm.fileExists(atPath: $0.path) })
    }

    /// 写该应用的生效权限（联网/存储/剪贴板三项）。写失败返回 false，
    /// 不抛错：模板缺文件默认全开，启动不受影响。
    @discardableResult
    static func write(for app: InstalledApp) -> Bool {
        guard let dir = documentsDirectory(for: app) else {
            return false
        }
        var json: [String: Bool] = [:]
        for permission in AppPermission.allCases {
            json[permission.rawValue] =
                PluginSettings.effectiveEnabled(permission, for: app)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else {
            return false
        }
        return (try? data.write(to: dir.appendingPathComponent(fileName), options: .atomic)) != nil
    }
}

/// W22：GPU 开关交接文件。插件与模板不同进程，开关值每次启动前
/// 写进客 Documents 的 androidcontainer-gpu.json，模板启动时读它
/// 决定是否加载 GPU overlay（合成+计数，缺失默认开）。设置页改开关时
/// 也写进全部已装应用，这样从宿主容器页直接启动也吃到新值；
/// 正在运行的会话不受影响，下次启动生效。
enum GpuSettingsFile {
    static let fileName = "androidcontainer-gpu.json"

    @discardableResult
    static func write(for app: InstalledApp) -> Bool {
        guard let dir = PermissionFile.documentsDirectory(for: app) else {
            return false
        }
        var json: [String: Any] = [
            "gpuRendering": PluginSettings.gpuRenderingEnabled,
            "gpuCount": PluginSettings.gpuRenderingEnabled,
            "skiaRecording": PluginSettings.skiaRecordingEnabled,
            "vsync120": PluginSettings.vsync120Enabled
                || (app.fpsCap ?? 0) >= 120,
            "fpsOverlay": PluginSettings.fpsOverlayEnabled,
            "adblock": PluginSettings.adblockEnabled,
            "tripleExit": PluginSettings.tripleExitEnabled,
            "language": PluginSettings.language,
            "renderScale": app.renderScale ?? 1.0,
            "fpsCap": app.fpsCap ?? 0,
            "gamepad": PluginSettings.gamepadEnabled,
            "inputPreset": PluginSettings.inputPreset,
        ]
        #if ANDROID_GEEK
        // Single body: geek guest switches only take
        // effect in the geek edition.
        let geek = EditionStore.isGeekSelected
        json["shizuku"] = geek && PluginSettings.shizukuEnabled
        json["root"] = geek && PluginSettings.rootEnabled
        json["modifier"] = geek && PluginSettings.modifierEnabled
        json["timeMode"] = geek && PluginSettings.timeEnabled
            ? PluginSettings.timeMode : 0
        json["timeFixedMs"] = PluginSettings.timeFixedMs
        json["timeSpeed"] = PluginSettings.timeSpeed
        json["locEnabled"] = geek && PluginSettings.locEnabled
        json["locLat"] = PluginSettings.locLat
        json["locLng"] = PluginSettings.locLng
        json["ipEnabled"] = geek && PluginSettings.ipEnabled
        json["ipValue"] = PluginSettings.ipValue
        json["capture"] = geek && PluginSettings.captureEnabled
        #endif
        guard let data = try? JSONSerialization.data(withJSONObject: json)
        else { return false }
        seedAdblockRules(in: dir)
        #if ANDROID_GEEK
        // 面具沙箱：覆盖层 + 阶段脚本（启动前，极客版）。
        if EditionStore.isGeekSelected {
        MagiskStore.applyOverlay(guestDocs: dir)
        MagiskStore.runScripts(stage: "post-fs-data",
                               guestDocs: dir)
        MagiskStore.runScripts(stage: "service",
                               guestDocs: dir)
        }
        #endif
        return (try? data.write(
            to: dir.appendingPathComponent(fileName),
            options: .atomic)) != nil
    }

    /// w71: extra adblock rules file in guest Documents
    /// (one domain per line). Seeded once with a comment,
    /// never overwritten; editable via adb push/pull.
    static func seedAdblockRules(in dir: URL) {
        let url = dir.appendingPathComponent("adblock-rules.txt")
        guard !FileManager.default.fileExists(atPath: url.path)
        else { return }
        let text = "# 一行一个广告域名，# 开头是注释\n"
            + "# example-ads.com\n"
        try? Data(text.utf8).write(to: url, options: .atomic)
    }

    /// 安装/更新时数据目录已知但注册表记录未必在手，按目录直写。
    @discardableResult
    static func write(to documentsDirectory: URL) -> Bool {
        let enabled = PluginSettings.gpuRenderingEnabled
        var json: [String: Any] = [
            "gpuRendering": enabled,
            "gpuCount": enabled,
            "skiaRecording": PluginSettings.skiaRecordingEnabled,
            "vsync120": PluginSettings.vsync120Enabled,
            "fpsOverlay": PluginSettings.fpsOverlayEnabled,
            "adblock": PluginSettings.adblockEnabled,
            "tripleExit": PluginSettings.tripleExitEnabled,
            "language": PluginSettings.language,
        ]
        #if ANDROID_GEEK
        // Single body: geek guest switches only take
        // effect in the geek edition.
        let geek = EditionStore.isGeekSelected
        json["shizuku"] = geek && PluginSettings.shizukuEnabled
        json["root"] = geek && PluginSettings.rootEnabled
        json["modifier"] = geek && PluginSettings.modifierEnabled
        json["timeMode"] = geek && PluginSettings.timeEnabled
            ? PluginSettings.timeMode : 0
        json["timeFixedMs"] = PluginSettings.timeFixedMs
        json["timeSpeed"] = PluginSettings.timeSpeed
        json["locEnabled"] = geek && PluginSettings.locEnabled
        json["locLat"] = PluginSettings.locLat
        json["locLng"] = PluginSettings.locLng
        json["ipEnabled"] = geek && PluginSettings.ipEnabled
        json["ipValue"] = PluginSettings.ipValue
        json["capture"] = geek && PluginSettings.captureEnabled
        #endif
        guard let data = try? JSONSerialization.data(withJSONObject: json) else {
            return false
        }
        return (try? data.write(
            to: documentsDirectory.appendingPathComponent(fileName),
            options: .atomic)) != nil
    }

    /// 设置页改开关后同步到全部已装应用（下次启动生效）。
    static func writeAll(to apps: [InstalledApp]) {
        for app in apps {
            write(for: app)
        }
    }
}

/// W16/W17：上次直挂 JIT 的记录（单独设置里“上次直挂”那一行的数据）。
/// 存在 UserDefaults 里，JSON 字符串；state 取 "attached"（桥返回
/// true，已挂上）/ "failed"（没挂上，error 是桥原话）；context 取
/// "manual"（W16 手动挂已启动的客，本次仍是 AOT）/ "launch"（W17
/// 点图标后自动挂，模板等它完成才 prewarm）。attached 仍不等于
/// “拿到 JIT 区”，最终看 container_boot.log 的 verdict 结论。
extension PluginSettings {
    struct LastDirectJIT: Codable {
        var time: Double
        var state: String
        var pid: Int32
        var source: String
        var error: String
        var packageName: String
        /// W17 新增；旧记录没有这个字段，解码为 nil（按 manual 读）。
        var context: String?
    }

    private static let lastDirectJITKey = "androidcontainer.lastDirectJIT"

    /// 记一次直挂结果（桥回来后调；成功失败都记，供结果行显示）。
    static func recordDirectJIT(state: String, pid: pid_t, source: String,
                                error: String, packageName: String,
                                context: String = "manual") {
        let record = LastDirectJIT(time: Date().timeIntervalSince1970,
                                   state: state, pid: pid, source: source,
                                   error: error, packageName: packageName,
                                   context: context)
        guard let data = try? JSONEncoder().encode(record),
              let text = String(data: data, encoding: .utf8) else { return }
        UserDefaults.standard.set(text, forKey: lastDirectJITKey)
    }

    /// 该应用的上次直挂记录（别的 app 的记录不算这个 app 的）。
    static func lastDirectJITRecord(for packageName: String) -> LastDirectJIT? {
        guard let text = UserDefaults.standard.string(forKey: lastDirectJITKey),
              let data = text.data(using: .utf8),
              let record = try? JSONDecoder().decode(LastDirectJIT.self, from: data),
              record.packageName == packageName else { return nil }
        return record
    }
}

/// W14：启动决策交接文件。插件每次点图标启动前把本次启动的全部决策值
/// 写进客 Documents 的 androidcontainer-launch.json（与 PermissionFile
/// 同目录、同容错：写失败不阻塞启动），模板启动时读它打一行进
/// container_boot.log——下次日志直接证明插件走了哪条链、开关到底算出
/// 什么值，不用再靠“开关截图 + 推测”断案。JSON 字段用英文键，override
/// 取 null/true/false（null = 跟随全局），chain 取 "multitask"/"classic"。
enum LaunchDecisionFile {
    static let fileName = "androidcontainer-launch.json"

    /// W17 新增字段：requestID/time 防旧文件误触发等待；jitWait 表示
    /// 模板要等插件自动直挂完成才 prewarm；wasRunning 表示点图标时
    /// 会话已在跑（不算新鲜启动）；jitKeysState/disk* 是补写前盘上
    /// LCAppInfo 两键的真实状态（W14 的 Bool 分不清已对/失败）。
    @discardableResult
    static func write(multitask: Bool, jit: Bool, chain: String,
                      globalMultitask: Bool, multitaskOverride: Bool?,
                      globalJIT: Bool, jitOverride: Bool?,
                      bridgeAvailable: Bool, jitKeysRewritten: Bool,
                      requestID: String, time: Double, jitWait: Bool,
                      wasRunning: Bool, jitKeysState: String,
                      diskJITEnabled: Bool?, diskJITNeeded: Bool?,
                      loopback: Bool? = nil,
                      for app: InstalledApp) -> Bool {
        guard let dir = PermissionFile.documentsDirectory(for: app) else {
            return false
        }
        let json: [String: Any] = [
            "multitask": multitask,
            "jit": jit,
            "chain": chain,
            "globalMultitask": globalMultitask,
            "multitaskOverride": multitaskOverride ?? NSNull(),
            "globalJIT": globalJIT,
            "jitOverride": jitOverride ?? NSNull(),
            "bridgeAvailable": bridgeAvailable,
            "jitKeysRewritten": jitKeysRewritten,
            "requestID": requestID,
            "time": time,
            "jitWait": jitWait,
            "wasRunning": wasRunning,
            "jitKeysState": jitKeysState,
            "diskJITEnabled": diskJITEnabled ?? NSNull(),
            "diskJITNeeded": diskJITNeeded ?? NSNull(),
            "loopback": loopback ?? NSNull(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else {
            return false
        }
        return (try? data.write(to: dir.appendingPathComponent(fileName), options: .atomic)) != nil
    }
}

/// W17：自动直挂的双向交接文件（都在客 Documents）。
/// - attached：插件写给模板——本次 requestID 的直挂结果
///   （attached/failed + pid/source/error），模板等它或 CS_DEBUGGED
///   置位才跑 prewarm。
/// - status：模板写给插件——它已进入等待、CS_DEBUGGED 是否已置位；
///   插件据此判断宿主是否已自己挂上，避免重复 attach 把宿主会话顶掉。
/// 两份都带 requestID，旧文件对不上号就忽略；每次点图标启动前先清。
enum JITAttachFile {
    static let attachedFileName = "androidcontainer-jit-attached.json"
    static let statusFileName = "androidcontainer-jit-status.json"
    /// W15 外部流程的旧诊断文件，W17 起不再产生，启动前顺手清掉。
    static let legacyGetJITFileName = "androidcontainer-getjit.json"

    static func clear(for app: InstalledApp) {
        guard let dir = PermissionFile.documentsDirectory(for: app) else { return }
        for name in [attachedFileName, statusFileName, legacyGetJITFileName] {
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent(name))
        }
    }

    @discardableResult
    static func writeResult(state: String, requestID: String, pid: pid_t,
                            source: String, error: String,
                            for app: InstalledApp) -> Bool {
        guard let dir = PermissionFile.documentsDirectory(for: app) else {
            return false
        }
        let json: [String: Any] = [
            "state": state,
            "requestID": requestID,
            "pid": Int(pid),
            "source": source,
            "error": error,
            "time": Date().timeIntervalSince1970,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else {
            return false
        }
        return (try? data.write(
            to: dir.appendingPathComponent(attachedFileName),
            options: .atomic)) != nil
    }

    /// 模板状态文件里 CS_DEBUGGED 是否已置位（requestID 对上才算）。
    static func statusDebugged(requestID: String,
                               for app: InstalledApp) -> Bool {
        guard let dir = PermissionFile.documentsDirectory(for: app),
              let data = try? Data(contentsOf:
                dir.appendingPathComponent(statusFileName)),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              json["requestID"] as? String == requestID,
              let debugged = json["debugged"] as? Bool
        else { return false }
        return debugged
    }
}
