import Foundation
import HuskEngine

// TemplateJITVerdict — 4.0.0 W3 新写，W17 改等待时序。
//
// W3–W15：ContainerTemplateApp.init 里同步跑 verdict（装 brk 守卫 →
// 读下发开关 → prewarm 抢区 → 量 mapJITWorks）。问题是宿主在插件
// 启动路径下没有给多任务子进程挂调试器（W14 真机证实
// LCIgnoreJITOnLaunch=未下发、prewarm 失败走 AOT），而 prewarm
// 只跑一次、失败永不再试（husk_prewarm_done）。
//
// W17：把等待拿回模板自己手里。插件点图标时写
// androidcontainer-launch.json（jitWait+requestID+time），spawn 后
// 自动找 PID 调宿主桥 enableJITForPID 直挂；模板 init 只做
// prepare()：装守卫、读并消费交接文件、打 plugin: launch 行。
// jitWait 为真且交接新鲜时不立刻 prewarm，进等待态：轮询
// CS_DEBUGGED 与插件写的 androidcontainer-jit-attached.json，
// 任一成功信号出现后留 0.5 秒让守护循环就位再跑 verdict；
// 收到失败文件立即降级 AOT；最多等 12 秒超时降级，绝不卡死。
// 等待期间把 CS_DEBUGGED 状态写进 androidcontainer-jit-status.json，
// 插件据此判断宿主是否已自己挂上，避免重复 attach 顶掉宿主会话。
// jitWait 为假（经典链/JIT 关/会话已在跑/宿主容器页直接启动）
// 保持旧行为：init 里立即 verdict，零等待。
//
// verdict 本体顺序不变：读 LCIgnoreJITOnLaunch 与 CS_DEBUGGED →
// 查 .gnoix_jit_abort → prewarm 抢区 → 量 mapJITWorks → 结论行。
// 全部行只写 container_boot.log，不记证书材料。

enum TemplateJITVerdict {
    /// prewarm 要抢的区大小：与引擎 tl_find_stikdebug_prewarmed 的
    /// 懒调用一致（256MiB），Dalvik JIT 码区 + native 加载够用；
    /// 子进程是扩展，jetsam 上限低，区大了反而先被杀。
    static let prewarmBytes = 256 * 1024 * 1024

    /// 等待直挂的上限（秒）。无回环时插件根本不让等；
    /// 有回环误判/桥卡住时最多等这么久就降级 AOT 启动。
    static let waitTimeoutSeconds = 4.0
    /// 交接文件新鲜度上限（秒）：旧文件不触发等待。
    static let handoffFreshSeconds = 180.0

    struct PendingWait {
        let requestID: String
        let started: Date
    }

    enum PrepareOutcome {
        case done
        case waiting(PendingWait)
    }

    private static let launchFileName = "androidcontainer-launch.json"
    private static let attachedFileName = "androidcontainer-jit-attached.json"
    private static let statusFileName = "androidcontainer-jit-status.json"

    private static var documentsURL: URL? {
        FileManager.default.urls(for: .documentDirectory,
                                 in: .userDomainMask).first
    }

    /// init 里调：装守卫、读交接、决定立即 verdict 还是等直挂。
    static func prepare() -> PrepareOutcome {
        husk_ios_jit_install_trap_handler()
        let decision = readAndConsumeLaunchDecision()
        guard let decision, decision.jitWait else {
            runVerdict(waitReason: decision == nil ? "无交接" : "无需等待")
            return .done
        }
        let age = Date().timeIntervalSince1970 - decision.time
        guard age >= -5, age <= handoffFreshSeconds else {
            TemplateBootLog.write(
                "jit: 等待=交接过期（\(Int(age))秒前），不等待直接判定")
            runVerdict(waitReason: "交接过期")
            return .done
        }
        let pending = PendingWait(requestID: decision.requestID,
                                  started: Date())
        writeStatus(requestID: decision.requestID,
                    debugged: apkcontainer_cs_debugged())
        TemplateBootLog.write(
            "jit: 等待直挂 reqID=\(String(decision.requestID.prefix(8))) 最多\(Int(waitTimeoutSeconds))秒（prewarm 推迟到挂好之后）")
        return .waiting(pending)
    }

    /// 等待态轮询（异步，不阻塞主线程）：成功信号（attached 文件
    /// 成功或 CS_DEBUGGED 置位）出现后留 0.5 秒守护就位时间；
    /// 失败文件立即结束；超时结束。返回结束原因，随后调
    /// finishWaiting 跑 verdict。
    static func waitForAttach(_ pending: PendingWait) async -> String {
        var successSince: Date?
        var lastDebugged = apkcontainer_cs_debugged()
        // 无条件回写一次：防宿主在 prepare 写 false 后、首采样前
        // 挂上，status 永远停 false 导致插件重复 attach 顶掉宿主会话。
        writeStatus(requestID: pending.requestID, debugged: lastDebugged)
        if lastDebugged { successSince = Date() }
        while true {
            let elapsed = Date().timeIntervalSince(pending.started)
            if elapsed >= waitTimeoutSeconds {
                return "等待超时\(Int(waitTimeoutSeconds))秒"
            }
            if let attached = readAttached(requestID: pending.requestID) {
                if attached.state == "attached" {
                    if successSince == nil { successSince = Date() }
                    if Date().timeIntervalSince(successSince!) >= 0.5 {
                        return "直挂完成（\(attached.source) pid=\(attached.pid)）"
                    }
                } else if attached.state == "failed" {
                    if apkcontainer_cs_debugged() {
                        return "插件直挂失败但已置位（\(attached.error)）"
                    }
                    return "直挂失败（\(attached.error)）"
                }
            }
            let debugged = apkcontainer_cs_debugged()
            if debugged != lastDebugged {
                lastDebugged = debugged
                writeStatus(requestID: pending.requestID, debugged: debugged)
                TemplateBootLog.write(
                    "jit: 等待中 CS_DEBUGGED=\(debugged ? "YES" : "NO")（\(Int(elapsed * 1000))ms）")
            }
            if debugged, successSince == nil {
                successSince = Date()
            }
            if let since = successSince,
               Date().timeIntervalSince(since) >= 0.5 {
                return "CS_DEBUGGED 已置位"
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// 等待结束：跑 verdict，清理本次交接文件（status 留到 verdict
    /// 跑完才删，防插件在 prewarm 中途误判未挂上而重复 attach）。
    static func finishWaiting(_ pending: PendingWait, reason: String) {
        runVerdict(waitReason: reason)
        if let docs = documentsURL {
            try? FileManager.default.removeItem(
                at: docs.appendingPathComponent(attachedFileName))
            try? FileManager.default.removeItem(
                at: docs.appendingPathComponent(statusFileName))
        }
    }

    // MARK: - 交接文件

    private struct LaunchDecision {
        let jitWait: Bool
        let requestID: String
        let time: Double
    }

    /// 读插件启动交接并打 `plugin: launch …` 行，读完即删（只归属
    /// 一次启动，防旧文件让下次宿主直启误等）。文件缺失/解析失败
    /// 返回 nil 且不打行（宿主容器页直接启动没有这行，正常）。
    private static func readAndConsumeLaunchDecision() -> LaunchDecision? {
        guard let docs = documentsURL else { return nil }
        let url = docs.appendingPathComponent(launchFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        guard let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let multitask = json["multitask"] as? Bool,
              let jit = json["jit"] as? Bool,
              let chain = json["chain"] as? String,
              let globalMultitask = json["globalMultitask"] as? Bool,
              let globalJIT = json["globalJIT"] as? Bool,
              let bridgeAvailable = json["bridgeAvailable"] as? Bool
        else { return nil }
        func word(_ value: Bool?) -> String {
            value == nil ? "跟随全局" : (value == true ? "开" : "关")
        }
        func diskWord(_ value: Bool?) -> String {
            value == nil ? "无" : (value == true ? "开" : "关")
        }
        let multitaskOverride = json["multitaskOverride"] as? Bool
        let jitOverride = json["jitOverride"] as? Bool
        let jitKeysState = json["jitKeysState"] as? String ?? "?"
        let diskEnabled = json["diskJITEnabled"] as? Bool
        let diskNeeded = json["diskJITNeeded"] as? Bool
        let wasRunning = json["wasRunning"] as? Bool ?? false
        let jitWait = json["jitWait"] as? Bool ?? false
        let loopback = json["loopback"] as? Bool
        let requestID = json["requestID"] as? String ?? ""
        let time = json["time"] as? Double ?? 0
        TemplateBootLog.write(
            "plugin: launch 多任务=\(multitask ? "开" : "关") JIT=\(jit ? "开" : "关") 链=\(chain == "multitask" ? "多任务" : "经典") 全局多任务=\(globalMultitask ? "开" : "关") 按应用多任务=\(word(multitaskOverride)) 全局JIT=\(globalJIT ? "开" : "关") 按应用JIT=\(word(jitOverride)) 桥=\(bridgeAvailable ? "有" : "无") JIT键=\(jitKeysState) 盘上JIT=\(diskWord(diskEnabled))/\(diskWord(diskNeeded)) 已运行=\(wasRunning ? "是" : "否") jitWait=\(jitWait ? "是" : "否") loopback=\(loopback == nil ? "未测" : (loopback! ? "有" : "无")) jit=\(jitWait ? "挂" : "跳过") reqID=\(String(requestID.prefix(8)))")
        // 无回环绝不等待（插件已判定，这里兜底旧交接）。
        let shouldWait = jitWait && multitask && jit
            && chain == "multitask" && !requestID.isEmpty
            && loopback != false
        return LaunchDecision(jitWait: shouldWait,
                              requestID: requestID, time: time)
    }

    private struct AttachedResult {
        let state: String
        let pid: Int
        let source: String
        let error: String
    }

    private static func readAttached(requestID: String) -> AttachedResult? {
        guard let docs = documentsURL,
              let data = try? Data(contentsOf:
                docs.appendingPathComponent(attachedFileName)),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              json["requestID"] as? String == requestID,
              let state = json["state"] as? String
        else { return nil }
        return AttachedResult(
            state: state,
            pid: json["pid"] as? Int ?? 0,
            source: json["source"] as? String ?? "?",
            error: json["error"] as? String ?? "")
    }

    private static func writeStatus(requestID: String, debugged: Bool) {
        guard let docs = documentsURL else { return }
        let json: [String: Any] = [
            "requestID": requestID,
            "state": "waiting",
            "debugged": debugged,
            "time": Date().timeIntervalSince1970,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json)
        else { return }
        try? data.write(to: docs.appendingPathComponent(statusFileName),
                        options: .atomic)
    }

    // MARK: - verdict 本体（W3 起顺序不变）

    static func runVerdict(waitReason: String) {
        TemplateBootLog.write("jit: 等待结束=\(waitReason)，开始判定")

        // 宿主下发的开关与调试器挂载状态。
        let ignoreValue = UserDefaults.standard.object(forKey: "LCIgnoreJITOnLaunch") as? Bool
        let ignoreText: String
        switch ignoreValue {
        case .some(true): ignoreText = "YES"
        case .some(false): ignoreText = "NO"
        case .none: ignoreText = "未下发"
        }
        let debugged = apkcontainer_cs_debugged()
        TemplateBootLog.write(
            "jit: 多任务 LCIgnoreJITOnLaunch=\(ignoreText) CS_DEBUGGED=\(debugged ? "YES" : "NO")")

        // 宿主挂载失败的中止标记（数据目录根；Documents 里也顺带看一眼）。
        // 注意：这是宿主场景控制器写的标记，可能是旧启动残留；
        // 只记日志，不单独决定去留，prewarm 结果才是判定依据。
        let docs = documentsURL
        var abortFound = false
        if let docs {
            let dataRoot = docs.deletingLastPathComponent()
            abortFound = FileManager.default.fileExists(
                atPath: dataRoot.appendingPathComponent(".gnoix_jit_abort").path)
                || FileManager.default.fileExists(
                    atPath: docs.appendingPathComponent(".gnoix_jit_abort").path)
        }
        TemplateBootLog.write(
            abortFound
            ? "jit: .gnoix_jit_abort=存在（可能是旧残留，以 prewarm 为准）"
            : "jit: .gnoix_jit_abort=无")

        // prewarm 抢区（调试器无关；无服务者时安全失败）。
        let prewarmed = husk_ios_jit_prewarm(prewarmBytes)
        let available = husk_ios_jit_is_available()
        TemplateBootLog.write(
            prewarmed
            ? "jit: prewarm 256MiB=OK"
            : "jit: prewarm 256MiB=FAILED（无调试器服务 brk，走 AOT）")

        // 引擎复用同一区：直接取映射（tl_find_stikdebug_prewarmed 经
        // dlsym 找的正是这个符号，直接引用也防止链接器把它当死代码 strip 掉，
        // 否则引擎会跌进 libqemu 静态偏移的旧路径）。
        let hasRegion: Bool
        if let mapping = husk_ios_jit_get_mapping() {
            hasRegion = true
            TemplateBootLog.write(
                "jit: prewarm区=\(mapping.pointee.size / (1024 * 1024))MiB")
        } else {
            hasRegion = false
            TemplateBootLog.write("jit: prewarm区=无")
        }

        // 实测 MAP_JIT 路径能不能执行自己写的内存。
        TemplateBootLog.write("jit: mapJITWorks 探测开始")
        let mapWorks = husk_ios_jit_mapjit_works()
        TemplateBootLog.write("jit: mapJITWorks=\(mapWorks ? "YES" : "NO")")

        TemplateBootLog.write(
            (hasRegion || prewarmed || available)
            ? "jit: 结论=JIT区已抢到，走 JIT"
            : "jit: 结论=未抢到区，走 AOT（解释器）")
    }
}
