import Foundation
import UIKit

// DirectJITService — 4.0.0 W16 新写：把 StikJIT 的核心调用机制
// （PID 探测 + 宿主桥直挂 + 回环探针/拨号）移植进 安卓容器插件，
// W17 起点图标启动自动直挂，手动直挂保留验链。
//
// 移植来源（只读，不改 stikjit-plugin）：
//   ~/workspace/gnoix-plugins/stikjit-plugin/Sources/StikJITPlugin/StikJITPlugin.swift
//   1.0.5 的 PID 探测（三路：sceneVC 走查主路 + 容器启动日志兜底 +
//   libproc 最后兜底）、1.0.7 的 enableOnceDetailed（宿主桥
//   GnoixMultitaskJITBridge.enableJITForPID:completion:）、1.0.2 的
//   回环探针与 1.0.4 的回环拨号（W17 起回环两件套就在本文件）。
//
// 桥就是 debugserver 客户端：宿主桥在 iOS 26+、非本机 PID 时走
//   SideRemoteInstallerService.startTXMDebuggerSession——经配对信任 +
//   lockdown/debug_proxy 连 debugserver，vAttach 挂上子进程，再跑
//   brk #0xf00d / #0x69 常驻守护循环服务 brk、给 JIT 区。
//   插件不重写这套客户端，只调桥（StikJIT 同款路子）；
//   完整的 JITEnableContext（libidevice FFI + DDI + 配对文件处理，
//   57 MB 静态库 + 56 个文件）不移植——RESEARCH-W15 A2 已否：
//   对已启动的子进程它同样赶不上 prewarm，还与“简化插件、体积越小
//   越好”正面冲突。
//
// W17：同一套直挂机制接到点图标启动上——多任务 spawn 后插件自动
//   轮询 sceneVC 拿 PID，先给宿主自己挂载留 1.5 秒（模板状态文件
//   显示 CS_DEBUGGED 已置位就不再重复 attach），没挂上就调桥
//   enableJITForPID；模板把 prewarm 推迟到直挂结果或 CS_DEBUGGED
//   置位之后（无回环不等；有回环最多等 12 秒，超时降级 AOT）。这样时序从竞速变成
//   确定时序，不用外部 StikDebug 应用。手动直挂（W16）保留给
//   已启动会话验链，但那次启动的 prewarm 已跑过，仍是 AOT。
//   前置不变：配对文件已导入 + 回环已连接，缺一桥会原话报错，
//   模板等到失败文件就降级 AOT，不卡死。不承诺 120 帧。
//
// 不做的三条路（宿主源码 + 真机已证实，见 REPORT-W16）：
//   ① 本地 ptrace：子进程不是插件的子进程，无 task_for_pid-allow，
//      沙盒拒绝，三棵树里无此代码路径（RESEARCH-W15 A0）。
//   ② 先挂宿主、再经典启动：桥对本机 PID 只走
//      SideRemoteInstallerService.enableJIT(getpid())，做法是
//      vAttach + D（detach），只置 CS_DEBUGGED、不服务 brk、不给区——
//      经典客 prewarm 仍失败（3.1.11 已证实）。再实现一遍是重复
//      已证实的失败，不做。
//   ③ 回环隧道进插件：Gnoix 无 networkextension entitlement，
//      隧道建立只能在 LocalDevVPN 应用里；插件只能“用回环”（探针）
//      与“请 LocalDevVPN 开回环”（拨号），不能自己建。
//
// 目标 PID 的 csops 探不到（沙盒里对别人的进程 csops 不通，StikJIT
//   1.0.6 同款结论；宿主也只查 getpid()），所以“挂上了没有”只认桥
//   completion 回来的 true/false 与宿主原话，不编 csops 读数。
//   PID 解析失败不拿假 PID 充数（StikJIT 同款规矩）。

@MainActor
enum DirectJITService {
    /// 直挂的终局（供界面弹框与结果行）。
    enum Outcome {
        case attached(pid: pid_t, source: String) // 桥返回 true：已挂上（但本次仍是 AOT）
        case noPID                               // 三路都没解析出 PID
        case loopbackDown                        // 回环不通，等用户选“开启回环 / 仍要继续 / 取消”
        case failed(String)                      // 桥原话（配对文件/隧道/attach 失败等）
    }

    /// 流程阶段（供界面显示按钮文案）。
    enum Phase {
        case resolving  // 正在找进程号…
        case attaching  // 正在直挂调试器…
    }

    private static var busy = false

    // MARK: - 主流程

    /// 给已启动的客直挂 JIT：先解析 PID（三路），再测回环，最后调桥。
    /// 只对多任务会话里的客有效——经典单开的客与宿主同一进程，没有
    /// 单独的客进程号可挂（见文件头“不做的三条路”②）；调用方（界面）
    /// 只在 isRunning（多任务会话在跑）时才放行本函数。
    /// 重复点按直接返回失败（调用方按钮已禁用，这里是第二道防线）。
    static func attachToRunningGuest(app: InstalledApp,
                                     onPhase: @escaping @MainActor (Phase) -> Void) async -> Outcome {
        guard !busy else { return .failed(T("正在直挂，请稍等")) }
        busy = true
        defer { busy = false }

        // ① 解析 PID（主线程 sceneVC 走查；没拿到再后台跑日志 + libproc）。
        onPhase(.resolving)
        guard let (pid, source) = await resolvePID(for: app) else {
            NSLog("androidcontainer: directjit 未找到 %@ 的进程号", app.folderName)
            return .noPID
        }
        NSLog("androidcontainer: directjit PID=%d 来源=%@ app=%@", pid, source, app.folderName)

        // ② 回环探针（桥的 debug_proxy 走 10.7.0.1，不通先让用户选，
        //    不在这里卡死——W15 F4 同款处理）。
        if await probeLoopback() == nil {
            return .loopbackDown
        }

        // ③ 调桥直挂（StikJIT enableOnceDetailed 同款）。
        onPhase(.attaching)
        let (ok, error) = await attach(pid: pid)
        if ok {
            NSLog("androidcontainer: directjit 已挂上 PID=%d app=%@", pid, app.folderName)
            PluginSettings.recordDirectJIT(state: "attached", pid: pid,
                                           source: source, error: "",
                                           packageName: app.packageName)
            return .attached(pid: pid, source: source)
        }
        let reason = error ?? T("未知错误")
        NSLog("androidcontainer: directjit 挂失败 PID=%d 原因=%@", pid, reason)
        PluginSettings.recordDirectJIT(state: "failed", pid: pid,
                                       source: source, error: reason,
                                       packageName: app.packageName)
        return .failed(reason)
    }

    /// 回环不通、用户选了“仍要继续”后：跳过回环预检，直接调桥
    ///（回环不通也可能走 Wi-Fi IP 通，宿主自己的连接逻辑就是多 IP
    /// 候选；成败以桥的原话为准，不谎报）。
    /// 调用前必须已解析出 PID（attachToRunningGuest 在回环预检前
    /// 已记过 PID；这里复用同一解析，不再重复记“未找到”）。
    static func attachSkippingLoopbackCheck(app: InstalledApp,
                                            onPhase: @escaping @MainActor (Phase) -> Void) async -> Outcome {
        guard !busy else { return .failed(T("正在直挂，请稍等")) }
        busy = true
        defer { busy = false }
        onPhase(.resolving)
        guard let (pid, source) = await resolvePID(for: app) else {
            NSLog("androidcontainer: directjit 未找到 %@ 的进程号", app.folderName)
            return .noPID
        }
        NSLog("androidcontainer: directjit PID=%d 来源=%@ app=%@（跳过回环预检）",
              pid, source, app.folderName)
        onPhase(.attaching)
        let (ok, error) = await attach(pid: pid)
        if ok {
            NSLog("androidcontainer: directjit 已挂上 PID=%d app=%@", pid, app.folderName)
            PluginSettings.recordDirectJIT(state: "attached", pid: pid,
                                           source: source, error: "",
                                           packageName: app.packageName)
            return .attached(pid: pid, source: source)
        }
        let reason = error ?? T("未知错误")
        NSLog("androidcontainer: directjit 挂失败 PID=%d 原因=%@", pid, reason)
        PluginSettings.recordDirectJIT(state: "failed", pid: pid,
                                       source: source, error: reason,
                                       packageName: app.packageName)
        return .failed(reason)
    }

    // MARK: - W17：点图标启动后自动直挂（prewarm 之前挂好）

    /// 多任务 spawn 后自动直挂：轮询 sceneVC PID（50ms 一拍，最多
    /// 10 秒）→ 给宿主自己挂载留 1.5 秒（模板状态文件显示
    /// CS_DEBUGGED 已置位就不重复 attach，免得顶掉宿主会话）→
    /// 调桥 enableJITForPID（失败且非配对文件问题时隔 1.5 秒重试
    /// 一次）→ 结果写进客 Documents 的 attached 文件，模板据此
    /// 结束等待跑 prewarm。跳过回环预检省延迟，成败以桥原话为准。
    /// busy 时直接返回且不写结果文件——模板等正在跑的那次 attach
    /// 或等满超时降级，不被一份假失败提前放行。
    /// 返回 nil = 已挂上（含宿主自己挂上）；非 nil = 失败原话，
    /// 调用方弹给用户看（客没起来时这是唯一可见信号）。
    @discardableResult
    static func autoAttachAfterLaunch(app: InstalledApp, requestID: String) async -> String? {
        guard !busy else {
            NSLog("androidcontainer: autojit 已有直挂在跑，跳过本次 reqID=%@",
                  String(requestID.prefix(8)))
            return nil
        }
        busy = true
        defer { busy = false }
        let started = Date()
        func elapsedMs() -> Int {
            Int(Date().timeIntervalSince(started) * 1000)
        }

        // ① 等 PID 出现（只用 sceneVC 路，日志/libproc 太慢不适合抢时序）。
        var pid: pid_t = 0
        while Date().timeIntervalSince(started) < 5.0 {
            if let found = sceneVCPIDs()[app.dataUUID],
               found > 0, found != getpid() {
                pid = found
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard pid > 0 else {
            let reason = T("5 秒内没等到多任务子进程 PID（宿主可能没新建会话）")
            NSLog("androidcontainer: autojit %@ app=%@ reqID=%@",
                  reason, app.folderName, String(requestID.prefix(8)))
            JITAttachFile.writeResult(state: "failed", requestID: requestID,
                                      pid: 0, source: "none", error: reason,
                                      for: app)
            PluginSettings.recordDirectJIT(state: "failed", pid: 0,
                                           source: T("自动直挂"), error: reason,
                                           packageName: app.packageName,
                                           context: "launch")
            return reason
        }
        NSLog("androidcontainer: autojit PID=%d app=%@ reqID=%@ 等PID=%dms",
              pid, app.folderName, String(requestID.prefix(8)), elapsedMs())

        // ② 给宿主自己挂载留 1.5 秒：模板状态文件显示 CS_DEBUGGED
        // 已置位，说明宿主已挂上，不再重复 attach。
        let graceDeadline = Date().addingTimeInterval(1.5)
        while Date() < graceDeadline {
            if JITAttachFile.statusDebugged(requestID: requestID, for: app) {
                NSLog("androidcontainer: autojit 宿主已挂上 PID=%d app=%@ 用时=%dms",
                      pid, app.folderName, elapsedMs())
                JITAttachFile.writeResult(state: "attached",
                                          requestID: requestID, pid: pid,
                                          source: "host-auto", error: "",
                                          for: app)
                PluginSettings.recordDirectJIT(state: "attached", pid: pid,
                                               source: T("宿主自动挂载"),
                                               error: "",
                                               packageName: app.packageName,
                                               context: "launch")
                return nil
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // 调桥前最后确认一次，防模板刚置位、我们又顶掉宿主会话。
        if JITAttachFile.statusDebugged(requestID: requestID, for: app) {
            NSLog("androidcontainer: autojit 宿主已挂上（末检）PID=%d app=%@ 用时=%dms",
                  pid, app.folderName, elapsedMs())
            JITAttachFile.writeResult(state: "attached", requestID: requestID,
                                      pid: pid, source: "host-auto",
                                      error: "", for: app)
            PluginSettings.recordDirectJIT(state: "attached", pid: pid,
                                           source: T("宿主自动挂载"), error: "",
                                           packageName: app.packageName,
                                           context: "launch")
            return nil
        }

        // ③ 调桥直挂。瞬时失败（Connection reset / TXM 未
        // 确认）最多重试 1 次，退避 0.7 秒，且只在启动后
        // 4 秒内开始新一次（模板最多等 12 秒，桥单次 8 秒
        // 超时；误判有回环也不让用户久等。W37 两次都 Connection
        // reset 后走 AOT，帧率上限被解释器压住）。配对文件/
        // DDI/开发者模式/桥缺失这类秒级重试不会好的错误立即
        // 停，不让用户白等。每次调桥前复核 PID 仍是该应用的
        // sceneVC 进程，防客退出后 PID 被复用、挂到别的进程上。
        var lastError = T("未知错误")
        let backoffNs: [UInt64] = [700_000_000]
        for attempt in 1...2 {
            guard sceneVCPIDs()[app.dataUUID] == pid else {
                lastError = T("子进程已退出或 PID 已变更，未直挂")
                NSLog("androidcontainer: autojit %@ PID=%d app=%@",
                      lastError, pid, app.folderName)
                break
            }
            let (ok, error) = await attach(pid: pid)
            if ok {
                NSLog("androidcontainer: autojit 已挂上 PID=%d app=%@ 第%d次 用时=%dms",
                      pid, app.folderName, attempt, elapsedMs())
                JITAttachFile.writeResult(state: "attached",
                                          requestID: requestID, pid: pid,
                                          source: T("自动直挂"), error: "",
                                          for: app)
                PluginSettings.recordDirectJIT(state: "attached", pid: pid,
                                               source: T("自动直挂"),
                                               error: "",
                                               packageName: app.packageName,
                                               context: "launch")
                return nil
            }
            lastError = error ?? T("未知错误")
            NSLog("androidcontainer: autojit 第%d次挂失败 PID=%d 原因=%@ 用时=%dms",
                  attempt, pid, lastError, elapsedMs())
            let nonRetryable = [T("配对文件"), "PairingFile",
                                "ServiceNotFound", T("开发者模式"),
                                "DDI", T("未提供"), T("缺少方法")]
                .contains { lastError.contains($0) }
            if attempt < 2, !nonRetryable,
               Date().timeIntervalSince(started) < 4.0 {
                try? await Task.sleep(
                    nanoseconds: backoffNs[attempt - 1])
                // 重试前再看一眼：宿主可能这时挂上了。
                if JITAttachFile.statusDebugged(requestID: requestID, for: app) {
                    JITAttachFile.writeResult(state: "attached",
                                              requestID: requestID, pid: pid,
                                              source: "host-auto", error: "",
                                              for: app)
                    PluginSettings.recordDirectJIT(
                        state: "attached", pid: pid, source: T("宿主自动挂载"),
                        error: "", packageName: app.packageName,
                        context: "launch")
                    return nil
                }
                continue
            }
            break
        }
        JITAttachFile.writeResult(state: "failed", requestID: requestID,
                                  pid: pid, source: T("自动直挂"),
                                  error: lastError, for: app)
        PluginSettings.recordDirectJIT(state: "failed", pid: pid,
                                       source: T("自动直挂"),
                                       error: lastError,
                                       packageName: app.packageName,
                                       context: "launch")
        return lastError
    }

    // MARK: - 回环探针/拨号（W15 抄入，W17 随外部流程删除搬到这里）

    /// 测一次回环（后台线程跑，不挡界面）：10.7.0.1 / 10.7.1.1 ×
    /// 端口 62078 / 49152 四路并行，单路 0.3 秒超时，整探
    /// 最多约 0.3 秒。返回通了的地址，都不通 nil。启动路径
    /// 靠它决定等不等 JIT，无回环立刻走 AOT 不等待。
    static func probeLoopback() async -> String? {
        await Task.detached(priority: .userInitiated) {
            let group = DispatchGroup()
            let lock = NSLock()
            var found: String?
            for host in ["10.7.0.1", "10.7.1.1"] {
                for port in [62078, 49152] {
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        if isHostPortReachable(
                            host: host, ports: [port],
                            timeoutSeconds: 0.3) {
                            lock.lock()
                            if found == nil { found = host }
                            lock.unlock()
                        }
                        group.leave()
                    }
                }
            }
            group.wait()
            return found
        }.value
    }

    nonisolated static func isHostPortReachable(host: String, ports: [Int] = [62078, 49152], timeoutSeconds: Double = 0.25) -> Bool {
        for port in ports {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            var servinfo: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, String(port), &hints, &servinfo)
            guard status == 0, let info = servinfo else { continue }
            defer { freeaddrinfo(servinfo) }
            let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard sock >= 0 else { continue }
            defer { Darwin.close(sock) }
            let flags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            let res = connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if res == 0 { return true }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                let timeoutMs = Int32(timeoutSeconds * 1000)
                let pollRes = poll(&pfd, 1, timeoutMs)
                if pollRes > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                    var err: Int32 = 0
                    var errLen = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 {
                        if err == 0 { return true }
                    }
                }
            }
        }
        return false
    }

    /// 一键开关回环：localdevvpn://enable?scheme=gnoix 调起
    /// LocalDevVPN 开隧道，约 1 秒后自动跳回 Gnoix；打不开（没装）
    /// 跳 App Store。成功与否以重测为准，不谎报。
    static func setLoopback(enabled: Bool) {
        let action = enabled ? "enable" : "disable"
        let appStoreURL = URL(string: "https://apps.apple.com/app/localdevvpn/id6740113175")
        guard let url = URL(string: "localdevvpn://\(action)?scheme=gnoix") else {
            if let appStoreURL { UIApplication.shared.open(appStoreURL) }
            return
        }
        UIApplication.shared.open(url) { success in
            if !success, let appStoreURL {
                UIApplication.shared.open(appStoreURL)
            }
        }
    }

    // MARK: - PID 探测（三路，StikJIT 1.0.5 同款）

    /// 三路解析该应用正在跑的客 PID，返回 (pid, 来源)。
    /// 顺序：① sceneVC 走查（按 dataUUID，最准）；② 容器启动日志
    /// container_boot.log 最新的“场景就绪”行（按 folderName，带进程
    /// 存活校验）；③ libproc（1.0.4 的老路：全进程可执行路径按容器
    /// 目录前缀匹配，沙盒里通常不通，留着当最后的兜底）。
    /// 三路都拿不到返回 nil——绝不拿错的 PID 充数。
    /// 调用方保证该应用正在跑（多任务会话在）；没在跑时 sceneVC 与
    /// 日志都拿不到，直接返回 nil（不另判“没在跑”，界面按钮已按
    /// isRunning 禁用，这里是第二道防线）。
    static func resolvePID(for app: InstalledApp) async -> (pid_t, String)? {
        // ① 主线程 sceneVC 走查（UIKit，必须主线程）。
        let scenePIDs = sceneVCPIDs()
        if let pid = scenePIDs[app.dataUUID], pid > 0, pid != getpid() {
            return (pid, "sceneVC")
        }
        // ②③ 后台线程跑兜底（读日志文件 + libproc 进程表）。
        return await withCheckedContinuation { (cont: CheckedContinuation<(pid_t, String)?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let bootPIDs = pidMapFromBootLog()
                if let pid = bootPIDs[app.folderName], pid > 0, pid != getpid() {
                    cont.resume(returning: (pid, T("启动日志")))
                    return
                }
                let folder = AppRegistry.applicationsDirectory
                    .appendingPathComponent(app.folderName).path
                let prefix = folder.hasSuffix("/") ? folder : folder + "/"
                let pidByPath = pidMapByExecutablePath()
                if let (_, pid) = pidByPath.first(where: { $0.key.hasPrefix(prefix) }),
                   pid > 0, pid != getpid() {
                    cont.resume(returning: (pid, "libproc"))
                    return
                }
                cont.resume(returning: nil)
            }
        }
    }

    /// 路 ①：从窗口的视图控制器树里直接读 sceneVC 的 pid。
    /// LCMultitaskSceneViewController 是 ObjC 类，只读属性 pid /
    /// dataUUID / bundleId / isAppRunning 全是 ObjC 属性，KVC 能读；
    /// 宿主自己的界面就是这么读的（session.sceneVC.pid）。先走控制器树
    /// （root → children + presented），一个都找不到再走视图树（每个
    /// view 的 nextResponder 链）。只留 pid > 0 且不是宿主自己的，且
    /// isAppRunning 明确为假的跳过。返回 dataUUID → pid。
    /// 必须在主线程调（UIKit）。类名找不到（宿主版本过旧）时返回空表，
    /// 不报错——兜底路会接手。
    nonisolated static func sceneVCPIDs() -> [String: pid_t] {
        guard let sceneClass = NSClassFromString("LCMultitaskSceneViewController") else { return [:] }
        var found: [UIViewController] = []
        var visited = Set<ObjectIdentifier>()
        for window in Self.allWindows() {
            guard let root = window.rootViewController else { continue }
            collectSceneVCs(from: root, sceneClass: sceneClass, into: &found, visited: &visited)
        }
        if found.isEmpty {
            // 视图树兜底：控制器树里一个 sceneVC 都没有时才走（比如场景
            // 控制器没挂进常规的控制器层级）。
            var map: [String: pid_t] = [:]
            var seen = Set<ObjectIdentifier>()
            for window in Self.allWindows() {
                collectSceneVCsFromViews(window, sceneClass: sceneClass, map: &map, seen: &seen)
            }
            return map
        }
        var map: [String: pid_t] = [:]
        for vc in found {
            if let info = sceneVCPIDInfo(from: vc) { map[info.dataUUID] = info.pid }
        }
        return map
    }

    /// 所有连接场景的全部窗口（主窗口 + 多任务浮窗等）。不用已废弃的
    /// UIApplication.shared.windows。
    private nonisolated static func allWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
    }

    /// 递归走查控制器树：children + presentedViewController。visited
    /// 防环（presented 链理论上不会成环，防一手）。
    private nonisolated static func collectSceneVCs(from vc: UIViewController, sceneClass: AnyClass, into found: inout [UIViewController], visited: inout Set<ObjectIdentifier>) {
        guard visited.insert(ObjectIdentifier(vc)).inserted else { return }
        if vc.isKind(of: sceneClass) { found.append(vc) }
        for child in vc.children {
            collectSceneVCs(from: child, sceneClass: sceneClass, into: &found, visited: &visited)
        }
        if let presented = vc.presentedViewController {
            collectSceneVCs(from: presented, sceneClass: sceneClass, into: &found, visited: &visited)
        }
    }

    /// 视图树兜底：递归走每个 view 的 subviews，对每个 view 沿
    /// nextResponder 链往上找最近的 LCMultitaskSceneViewController。
    /// 同一个控制器只读一次（seen），链上找到就停，不继续往上找。
    private nonisolated static func collectSceneVCsFromViews(_ view: UIView, sceneClass: AnyClass, map: inout [String: pid_t], seen: inout Set<ObjectIdentifier>) {
        var responder: UIResponder? = view
        while let r = responder {
            if let vc = r as? UIViewController, vc.isKind(of: sceneClass) {
                if seen.insert(ObjectIdentifier(vc)).inserted,
                   let info = sceneVCPIDInfo(from: vc) {
                    map[info.dataUUID] = info.pid
                }
                break
            }
            responder = r.next
        }
        for sub in view.subviews {
            collectSceneVCsFromViews(sub, sceneClass: sceneClass, map: &map, seen: &seen)
        }
    }

    /// 从一个 sceneVC 上读 (dataUUID, pid)。pid 经 KVC 回来是 NSNumber
    /// （ObjC int 属性），也兼容 Int。pid <= 0（进程还没起来）、宿主自己
    /// 的 pid、isAppRunning 明确为假的，都不要。
    private nonisolated static func sceneVCPIDInfo(from vc: UIViewController) -> (dataUUID: String, pid: pid_t)? {
        guard let uuid = vc.value(forKey: "dataUUID") as? String, !uuid.isEmpty else { return nil }
        if let running = vc.value(forKey: "isAppRunning") as? NSNumber, !running.boolValue { return nil }
        let raw = vc.value(forKey: "pid")
        let pid: pid_t
        if let n = raw as? NSNumber { pid = pid_t(n.intValue) }
        else if let i = raw as? Int { pid = pid_t(i) }
        else { return nil }
        guard pid > 0, pid != getpid() else { return nil }
        return (uuid, pid)
    }

    /// 路 ②：读宿主的容器启动日志拿 PID。
    /// GnoixWriteContainerBootLog 把“✅ 多任务浮窗场景就绪:
    /// app=<folderName>, pid=<n>”写进宿主 Documents/container_boot.log——
    /// 是普通文件，不是 os_log/syslog，插件同进程内能直接读。文件位置：
    /// 同进程的环境变量 GNOIX_REAL_DOCUMENTS 优先，拿不到就走
    /// FileManager 的 Documents。日志是追加写、无轮转，只读最后 1MB。
    /// 按出现顺序维护每 app 的最新“就绪”PID 和最新“已退出”PID：
    /// 就绪后又退出的不算；再用 kill(pid, 0) 验存活（ESRCH = 死了），
    /// 防僵尸 PID。返回 folderName → pid。
    nonisolated static func pidMapFromBootLog() -> [String: pid_t] {
        let docsPath: String?
        if let real = ProcessInfo.processInfo.environment["GNOIX_REAL_DOCUMENTS"], !real.isEmpty {
            docsPath = real
        } else {
            docsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path
        }
        guard let docsPath else { return [:] }
        let logPath = (docsPath as NSString).appendingPathComponent("container_boot.log")
        guard let handle = FileHandle(forReadingAtPath: logPath) else { return [:] }
        defer { try? handle.close() }
        let tailSize: UInt64 = 1 << 20
        if let size = try? handle.seekToEnd(), size > tailSize {
            try? handle.seek(toOffset: size - tailSize)
        } else {
            try? handle.seek(toOffset: 0)
        }
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return [:] }
        var ready: [String: pid_t] = [:]
        var exited: [String: pid_t] = [:]
        for line in text.components(separatedBy: "\n") {
            if let (app, pid) = parseBootLogLine(line, marker: T("多任务浮窗场景就绪: app=")) {
                ready[app] = pid
            } else if let (app, pid) = parseBootLogLine(line, marker: T("多任务子进程已退出: app=")) {
                exited[app] = pid
            }
        }
        let hostPID = getpid()
        var map: [String: pid_t] = [:]
        for (app, pid) in ready where pid > 0 && pid != hostPID {
            if exited[app] == pid { continue } // 之后已退出
            guard isPIDAlive(pid) else { continue } // 进程已不存在，防僵尸 PID
            map[app] = pid
        }
        return map
    }

    /// 从一行启动日志里解析“app=<folderName>, pid=<n>”。行格式：
    /// “[时间] ✅ 多任务浮窗场景就绪: app=<名>, pid=<n>, sceneID=…”
    /// 或“[时间] ℹ️ 多任务子进程已退出: app=<名>, pid=<n>, 存活时间=…s”。
    private nonisolated static func parseBootLogLine(_ line: String, marker: String) -> (String, pid_t)? {
        guard let range = line.range(of: marker) else { return nil }
        let rest = line[range.upperBound...]
        guard let pidRange = rest.range(of: ", pid=") else { return nil }
        let app = String(rest[..<pidRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        let pidStr = rest[pidRange.upperBound...].prefix(while: { $0.isNumber })
        guard !app.isEmpty, let pid = pid_t(String(pidStr)), pid > 0 else { return nil }
        return (app, pid)
    }

    /// kill(pid, 0) 不发信号，只验进程在不在：返回 0 = 在；EPERM = 在
    /// 但没权限发信号；ESRCH = 不存在。沙盒里对别人的进程一般是 EPERM，
    /// 照样算活着。
    private nonisolated static func isPIDAlive(_ pid: pid_t) -> Bool {
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// 路 ③ libproc：全进程的可执行路径 → PID。proc_listallpids(nil, 0)
    /// 先拿个数，再填表；proc_pidpath 逐个取路径。
    /// StikJIT 1.0.4 的主路，Moss 真机证实沙盒里不通（一个 PID 也没
    /// 解析出来），现在只留作最后的兜底——能解析出来就用，解析不出来
    /// 也不再算失败。
    nonisolated static func pidMapByExecutablePath() -> [String: pid_t] {
        let count = directjit_proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(count))
        let got = pids.withUnsafeMutableBytes { buf in
            directjit_proc_listallpids(buf.baseAddress, Int32(buf.count))
        }
        guard got > 0 else { return [:] }
        var map: [String: pid_t] = [:]
        var pathBuf = [CChar](repeating: 0, count: 4096)
        for pid in pids.prefix(Int(got)) where pid > 0 {
            let len = pathBuf.withUnsafeMutableBytes { buf in
                directjit_proc_pidpath(pid, buf.baseAddress!, UInt32(buf.count))
            }
            guard len > 0 else { continue }
            map[String(cString: pathBuf)] = pid
        }
        return map
    }

    // MARK: - 桥直挂（StikJIT 1.0.7 enableOnceDetailed 同款）

    /// 调宿主桥 GnoixMultitaskJITBridge.enableJITForPID:completion:。
    /// 类或方法不存在（宿主版本过旧）返回失败 + 原话，不静默当成功。
    /// completion 是 @convention(block)，用 continuation 等它回来；
    /// 桥本身是 completion-block 回调，宿主在 MainActor 上调它。
    /// iOS 26+、非本机 PID 时桥内走 startTXMDebuggerSession（附加 +
    /// brk 常驻守护）；true = 附加成功且会话已起，false 带宿主原话。
    private static func attach(pid: pid_t) async -> (ok: Bool, error: String?) {
        guard let cls = NSClassFromString("GnoixMultitaskJITBridge") else {
            return (false, T("宿主版本过旧，不支持直挂"))
        }
        let sel = NSSelectorFromString("enableJITForPID:completion:")
        guard let m = class_getClassMethod(cls, sel) else {
            return (false, T("宿主版本过旧，不支持直挂"))
        }
        NSLog("androidcontainer: directjit 正在为 PID %d 直挂 JIT…", pid)
        typealias Done = @convention(block) (Bool, String?) -> Void
        typealias Fn = @convention(c) (AnyObject, Selector, pid_t, @escaping Done) -> Void
        let fn = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        // 桥 completion 加 8 秒超时：桥永不回调时不能让 busy 永久
        // 占用、之后每次启动都等满。超时后桥迟到回调被 OnceBox 吞掉，
        // 不重复 resume。
        final class OnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if resumed { return false }
                resumed = true
                return true
            }
        }
        let once = OnceBox()
        return await withCheckedContinuation { cont in
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
                if once.claim() {
                    NSLog("androidcontainer: directjit PID %d 桥 8 秒未回调，超时", pid)
                    cont.resume(returning: (false, T("宿主桥 8 秒未回调（隧道可能卡住），请确认回环已连接后重试")))
                }
            }
            fn(cls, sel, pid) { ok, err in
                Task { @MainActor in
                    guard once.claim() else { return }
                    if ok {
                        NSLog("androidcontainer: directjit PID %d 已挂上", pid)
                    } else {
                        NSLog("androidcontainer: directjit PID %d 挂失败：%@", pid, err ?? "未知错误")
                    }
                    cont.resume(returning: (ok, ok ? nil : ErrorZh.mapText(err ?? "", fallback: T("直挂失败，请重试"))))
                }
            }
        }
    }

    // MARK: - 上次结果（单独设置里的结果行）

    /// 单独设置里“上次直挂”那一行的文案。只认桥回来的成败与插件记的
    /// 记录，不编造：没记过 → “还没直挂过”；挂上了 → 写清“但本次启动
    /// 仍是 AOT”（prewarm 已跑过，救不回来）；没挂上 → 贴桥原话。
    static func lastResultText(for app: InstalledApp) -> String {
        guard let record = PluginSettings.lastDirectJITRecord(for: app.packageName) else {
            return T("还没直挂过")
        }
        let time = Self.timeText(Date(timeIntervalSince1970: record.time))
        let isLaunch = record.context == "launch"
        switch record.state {
        case "attached" where isLaunch:
            return T("上次自动直挂：已在预热前挂上 PID=") + "\(record.pid)" + "（" + "\(ErrorZh.source(record.source))" + T("）· 是否拿到 JIT 区看日志结论 · ") + "\(time)"
        case "attached":
            return T("上次直挂：已挂上 PID=") + "\(record.pid)" + "（" + "\(ErrorZh.source(record.source))" + T("）· 但本次启动仍是 AOT · ") + "\(time)"
        case "failed" where isLaunch:
            let reason = record.error.isEmpty ? T("未知错误") : ErrorZh.mapText(record.error, fallback: T("直挂失败，请重试"))
            return T("上次自动直挂：没挂上（") + "\(reason)" + T("）· 本次走 AOT · ") + "\(time)"
        case "failed":
            let reason = record.error.isEmpty ? T("未知错误") : ErrorZh.mapText(record.error, fallback: T("直挂失败，请重试"))
            return T("上次直挂：没挂上（") + "\(reason)" + "）· " + "\(time)"
        default:
            return T("还没直挂过")
        }
    }

    private static func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }
}

// MARK: - W16：libproc 声明（StikJIT 1.0.4 同款）
//
// <libproc.h>（proc_listallpids / proc_pidpath）不在 Swift 的 Darwin
// 模块里导出（直接调会报 cannot find in scope，StikJIT 2026-12-05
// 构建时已证实），所以用 @_silgen_name 声明——两个函数都在 libSystem
// 里，链接没问题。签名照抄 libproc.h：
//   int proc_listallpids(void *buffer, int buffersize);
//   int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
@_silgen_name("proc_listallpids")
private func directjit_proc_listallpids(_ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

@_silgen_name("proc_pidpath")
private func directjit_proc_pidpath(_ pid: pid_t, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32
