import Foundation

// MultitaskLauncher — 4.0.0 W2 新写：多任务启动（ObjC runtime）。
//
// 桥是宿主有意暴露给插件的稳定接口（见 Gnoix 上游
// Gnoix/Container/Multitask/GnoixMultitaskPluginBridge.swift：
// @objc(GnoixMultitaskBridge)，launchOrToggleApp / runningSessionUUIDs /
// terminateSession / toggleFocusedFullscreen / focusedSessionUUID /
// isFocusedMaximized）。不在官方插件合约内，走 NSClassFromString；
// 桥不存在时不静默回落经典单开，给一句“多任务不可用”的提示。
//
// launchOrToggleApp 是“轻点图标”语义：已在前台焦点时调它会最小化窗口，
// 所以先查 focusedSessionUUID，已在前台就不调。
// 全屏没有 @objc 入口：启动后轮询补 toggleFocusedFullscreen，
// 0.5 秒轮询、最多 8 秒、最多 3 次切换（每次切换后至少隔 1 秒再判，
// 防连切把刚全屏的窗口又切回来）。
//
// W14：launch 先判桥是否响应 launch 选择子（3.1.13 同款），不响应
// 返回 .unavailable——以前是直接 perform：选择子不在时调用静默
// 失败、调用方却当作已启动报 .launched；传参显式转 NSString
// （3.1.13 同款），不让 Swift String 直进 ObjC 派发。
//
// 桥在宿主是 @MainActor：全部调用都在主线程上做。

@MainActor
enum MultitaskLauncher {
    enum LaunchOutcome {
        case launched
        case alreadyFocused
        case unavailable
    }

    static var isAvailable: Bool {
        NSClassFromString("GnoixMultitaskBridge") != nil
    }

    /// 桥是否真能派发启动（类在 + shared 在 + 响应 launch 选择子）。
    /// launch() 用它判 .unavailable；ContainerHomeView.launch 把它写进
    /// 启动交接文件，供模板打进 container_boot.log。
    static var isLaunchable: Bool {
        guard let bridge else { return false }
        return bridge.responds(to: launchSelector)
    }

    private static let launchSelector =
        NSSelectorFromString("launchOrToggleAppWithFolderName:dataUUID:")
    private static let terminateSelector =
        NSSelectorFromString("terminateSessionWithDataUUID:")

    /// 当前焦点会话的 dataUUID（无焦点会话为 nil）。
    static func focusedDataUUID() -> String? {
        guard let bridge else { return nil }
        return bridge.value(forKey: "focusedSessionUUID") as? String
    }

    /// 所有运行中会话的 dataUUID。
    static func runningDataUUIDs() -> Set<String> {
        guard let bridge,
              let list = bridge.value(forKey: "runningSessionUUIDs") as? [String]
        else { return [] }
        return Set(list)
    }

    static func isRunning(dataUUID: String) -> Bool {
        runningDataUUIDs().contains(dataUUID)
    }

    /// 点图标启动：未运行 → 多任务启动；运行中未聚焦 → 置顶；已在前台 → 不动。
    /// 桥不存在或不响应 launch 选择子返回 .unavailable（调用方给“多任务不可用”的提示）。
    static func launch(folderName: String, dataUUID: String) -> LaunchOutcome {
        guard let bridge, bridge.responds(to: launchSelector) else { return .unavailable }
        if focusedDataUUID() == dataUUID { return .alreadyFocused }
        bridge.perform(launchSelector,
                       with: folderName as NSString, with: dataUUID as NSString)
        pollFullscreen(dataUUID: dataUUID)
        return .launched
    }

    /// 终止一个多任务会话（删运行中的应用前先调；会话不存在时无操作）。
    /// W14：不响应 terminate 选择子时直接返回（3.1.13 同款守卫）。
    static func terminate(dataUUID: String) {
        guard let bridge, bridge.responds(to: terminateSelector) else { return }
        bridge.perform(terminateSelector, with: dataUUID as NSString)
    }

    // MARK: - 私有

    private static var bridge: NSObject? {
        guard let cls = NSClassFromString("GnoixMultitaskBridge") as? NSObject.Type,
              cls.responds(to: NSSelectorFromString("shared")),
              let shared = cls.perform(NSSelectorFromString("shared"))?
                .takeUnretainedValue() as? NSObject
        else { return nil }
        return shared
    }

    private static func isFocusedMaximized() -> Bool {
        guard let bridge,
              let value = bridge.value(forKey: "isFocusedMaximized") as? Bool
        else { return false }
        return value
    }

    private static func toggleFocusedFullscreen() {
        bridge?.perform(NSSelectorFromString("toggleFocusedFullscreen"))
    }

    /// 启动后轮询补全屏：0.5 秒一 tick，最多 8 秒（16 tick）。
    private static func pollFullscreen(dataUUID: String) {
        var ticks = 0
        var toggles = 0
        var lastToggle = Date.distantPast
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            ticks += 1
            guard ticks <= 16 else {
                timer.invalidate()
                return
            }
            guard focusedDataUUID() == dataUUID else { return }
            if isFocusedMaximized() {
                timer.invalidate()
                return
            }
            if toggles < 3, Date().timeIntervalSince(lastToggle) >= 1.0 {
                toggles += 1
                lastToggle = Date()
                toggleFocusedFullscreen()
            }
        }
    }
}
