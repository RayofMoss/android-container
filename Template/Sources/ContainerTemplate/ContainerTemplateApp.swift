import SwiftUI
import UIKit
import HuskEngine

// ContainerTemplate — 4.0.0 W10：接完整 Husk Java 引擎 + 子进程 JIT 判定。
// W10：渲染倍率改回 1.0x 全分辨率（W2–W9 的 0.75x 下字和图都糊，Moss 说
// 分辨率低）；W9 的全屏布局修复沿用（恢复 3.1.10 display 尺寸：drawableSize
// 与 GL 视口钉全尺寸，渲染尺寸等于显示尺寸；scale 取窗口屏 scale；启动前
// 有界等满屏，见 DIAGNOSIS-4.0.0-W9）；W8 的 libcore 注册修复沿用；报错屏画日志 +
// AOT 校验沿用 W6；插件侧设置、按应用设置、经典启动沿用 W7，
// 主界面“导入安装”按钮已删（导入只留管理页“+”）。
//
// 启动 → JIT verdict（W17：新鲜多任务+JIT 启动先等插件自动直挂
// 完成再 prewarm，见 TemplateJITVerdict）→ Dalvik 起 → Java 应用起
// → CAMetalLayer + ANGLE 显示
// （软件位图路径：Java Canvas 画进 CPU 位图 → 整帧 glTexSubImage2D
// 上传 → 全屏四边形，见上游 husk-tl-dvm-android.c 的 ov_upload/ov_draw）。
// 首帧与 FPS 写 Documents/container_boot.log；退出按多任务会话语义——
// 模板不自己回宿主，等宿主覆盖层最小化/关闭会话。
// W1 的占位屏只在容器里没有 app.apk 时出现（安装诊断用）。

@main
struct ContainerTemplateApp: App {
    #if ANDROID_GEEK
    static let templateVersion = "1.0.1-52259de0"
    #else
    static let templateVersion = "1.0.1-52259de0-clean"
    #endif

    @Environment(\.scenePhase) private var scenePhase
    @State private var status: TemplateEngineStatus = .starting
    @State private var launchConfig: TemplateLaunchConfig?
    /// W17：等待自动直挂的请求（nil = 不用等，verdict 已在 init 跑完）。
    @State private var pendingWait: TemplateJITVerdict.PendingWait?
    @State private var waitStarted = false
    @State private var generation = 0
    @State private var restartCount = 0
    @State private var immersiveHidden = false
    @State private var orientationReq: Int32 = -1

    init() {
        // W17：prepare 只装守卫+读交接；要等直挂时 verdict 推迟到
        // 等待结束（onAppear 起轮询），否则 init 里立即判定。
        switch TemplateJITVerdict.prepare() {
        case .done:
            _pendingWait = State(initialValue: nil)
        case .waiting(let pending):
            _pendingWait = State(initialValue: pending)
        }
        TemplateBootLog.write("template: \(Self.templateVersion) 已启动")
        TemplateBootLog.write("boot: stage=template-init ms=0 src=0a894934")
        let info = Bundle.main.infoDictionary ?? [:]
        TemplateBootLog.write("template: bundle=\(Bundle.main.bundleIdentifier ?? "?")")
        TemplateBootLog.write("template: displayName=\(info["CFBundleDisplayName"] as? String ?? "?")")
        TemplateBootLog.write("template: version=\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))")
        // w71: echo the install-time AOT proof (per-library
        // conversion/signing, engine grade, shim table) into
        // the guest log; launch-time dlopen/bind lines follow
        // from the loader as libraries load.
        for line in Self.aotProofLines() {
            TemplateBootLog.write(line)
        }
    }

    /// Frameworks/aot-proof.txt lines (capped), written at
    /// install/template-update by husk_aot_prepare + installer.
    static func aotProofLines() -> [String] {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Frameworks/aot-proof.txt")
        guard let text = try? String(contentsOf: url,
                                     encoding: .utf8) else {
            return ["AOT证明 无安装证明文件（旧容器，更新模板后有） src=0a894934"]
        }
        return Array(text.split(separator: "\n")
            .map(String.init).prefix(24))
    }

    /// Short engine hint for the ended page, from the proof
    /// file grade; nil for baseline Java apps.
    static var engineHint: String? {
        for line in aotProofLines() where line.hasPrefix("engine:") {
            if line.contains("grade=不支持") {
                return "此引擎不支持（Mono/Xamarin）"
            }
            if line.contains("grade=部分") {
                return "部分兼容，画面可能不全"
            }
        }
        return nil
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                if let config = launchConfig {
                    let gen = generation
                    TemplateEngineView(config: config) { newStatus in
                        guard gen == generation else { return }
                        handleStatus(newStatus)
                    }
                    .id(generation)
                    .ignoresSafeArea(.all)
                } else if let pending = pendingWait {
                    TemplateWaitingJITView(started: pending.started)
                } else {
                    TemplateReadyView()
                }

                // w71 修改器悬浮图标（开关开才有）。
                #if ANDROID_GEEK
            if let config = launchConfig,
                   config.modifierEnabled {
                    TemplateModifierOverlay(
                        dataDir: config.dataDir)
                }
            #endif

                // 启动中的状态提示；首帧上屏后消失，FPS 只进日志。
                switch status {
                case .starting:
                    VStack {
                        Spacer()
                        HStack(spacing: 7) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在启动…")
                                .font(.footnote.weight(.medium))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(
                            Color.primary.opacity(0.08), lineWidth: 1))
                        .shadow(color: .black.opacity(0.10), radius: 8, y: 2)
                        .padding(.bottom, 28)
                    }
                case .running:
                    EmptyView()
                case .failed(let message):
                    TemplateFailedView(message: message)
                case .ended:
                    VStack(spacing: 14) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 76, height: 76)
                            .background(Color(.secondarySystemBackground),
                                        in: Circle())
                        Text("应用已结束")
                            .font(.headline)
                        Text(ContainerTemplateApp.engineHint
                             ?? "可能不兼容")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("重新打开") { restartGuest(auto: false) }
                            .buttonStyle(.borderedProminent)
                        if restartCount >= 3 {
                            Button("回容器主页") {
                                TemplateBootLog.write(
                                    "ended: reason=limit restart=\(restartCount) home=1 src=0a894934")
                                apkcontainerExitToGnoix(
                                    logExit: false)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground))
                case .freezeRestart:
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text("正在重新打开…").font(.headline)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground))
                }
            }
            .statusBarHidden(immersiveHidden)
            .persistentSystemOverlays(
                immersiveHidden ? .hidden : .automatic)
            .onReceive(Timer.publish(every: 0.5, on: .main,
                                     in: .common).autoconnect()) { _ in
                let hidden = apkcontainer_immersive_hidden() != 0
                if hidden != immersiveHidden {
                    immersiveHidden = hidden
                }
                let req = apkcontainer_orientation_requested()
                if req != orientationReq {
                    orientationReq = req
                    Self.applyOrientation(req)
                }
            }
            .onAppear {
                if let pending = pendingWait {
                    // W17：等直挂完成（或失败/超时）才跑 verdict 并起引擎。
                    guard !waitStarted else { return }
                    waitStarted = true
                    Task {
                        let reason = await TemplateJITVerdict.waitForAttach(pending)
                        await Task.detached(priority: .userInitiated) {
                            TemplateJITVerdict.finishWaiting(pending, reason: reason)
                        }.value
                        await MainActor.run {
                            pendingWait = nil
                            resolveLaunchConfig()
                        }
                    }
                } else if launchConfig == nil {
                    resolveLaunchConfig()
                }
            }
            .onChange(of: scenePhase) { newPhase in
                // 前后台切换暂停/恢复应用（走 tl_javaapp_set_paused）。
                switch newPhase {
                case .background:
                    apkcontainer_java_set_paused(true)
                case .active:
                    apkcontainer_java_set_paused(false)
                default:
                    break
                }
            }
        }
    }

    static func applyOrientation(_ req: Int32) {
        // Android: landscape 0/6/8/11, portrait 1/7/9/12.
        let mask: UIInterfaceOrientationMask?
        switch req {
        case 0, 6, 8, 11: mask = .landscape
        case 1, 7, 9, 12: mask = .portrait
        default: mask = nil
        }
        guard let mask else { return }
        let name = mask == .landscape ? "landscape" : "portrait"
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            ws.requestGeometryUpdate(
                .iOS(interfaceOrientations: mask)) { _ in
                TemplateBootLog.write(
                    "orientation: applied=\(name) "
                    + "result=error src=0a894934")
            }
            TemplateBootLog.write(
                "orientation: applied=\(name) result=ok "
                + "src=0a894934")
            ws.keyWindow?.rootViewController?
                .setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private func handleStatus(_ newStatus: TemplateEngineStatus) {
        switch newStatus {
        case .ended:
            restartCount = Self.recentRestarts().count
            TemplateBootLog.write(
                "ended: reason=shown restart=\(restartCount) limit=\(restartCount >= 3 ? 1 : 0) src=0a894934")
            status = .ended
        case .freezeRestart:
            // Auto restart is capped: 3 in 10 minutes, then the
            // ended page (with 回容器主页) instead of a loop.
            if Self.recentRestarts().count >= 3 {
                restartCount = Self.recentRestarts().count
                TemplateBootLog.write(
                    "ended: reason=freeze-limit restart=\(restartCount) limit=1 src=0a894934")
                status = .ended
            } else {
                restartGuest(auto: true)
            }
        default:
            status = newStatus
        }
    }

    private func restartGuest(auto: Bool) {
        var times = Self.recentRestarts()
        times.append(Date().timeIntervalSince1970)
        UserDefaults.standard.set(times, forKey: "endedRestartTimes")
        restartCount = times.count
        TemplateBootLog.write(
            "ended: reason=\(auto ? "freeze" : "manual") restart=\(restartCount) limit=\(restartCount >= 3 ? 1 : 0) src=0a894934")
        status = .starting
        // Let the old engine finish stopping before relaunch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            generation += 1
        }
    }

    private static func recentRestarts() -> [Double] {
        let cutoff = Date().timeIntervalSince1970 - 600
        let times = (UserDefaults.standard.array(
            forKey: "endedRestartTimes") as? [Double]) ?? []
        return times.filter { $0 > cutoff }
    }

    private func resolveLaunchConfig() {
        launchConfig = TemplateLaunchConfig.resolve()
        if launchConfig == nil {
            status = .failed("容器里没有 app.apk")
        }
    }
}

/// W17：等待自动直挂的占位屏（模板等插件调宿主桥挂调试器，
/// 挂好才 prewarm；失败或超时自动降级 AOT 继续启动）。
struct TemplateWaitingJITView: View {
    let started: Date
    var body: some View {
        VStack(spacing: 16) {
            TimelineView(.periodic(from: started, by: 0.1)) { ctx in
                let elapsed = ctx.date.timeIntervalSince(started)
                let frac = min(0.95, elapsed
                    / TemplateJITVerdict.waitTimeoutSeconds)
                VStack(spacing: 8) {
                    ProgressView(value: frac)
                        .tint(Color(red: 0x12 / 255,
                                    green: 0x9A / 255,
                                    blue: 0x5B / 255))
                    Text("正在打开… \(Int(frac * 100))%")
                        .font(.headline)
                }
            }
            Text("挂不上会自动降级继续。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("安卓容器")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

/// W6：报错屏。错误文案之外，加可滚动的等宽文本块，显示
/// container_boot.log 最后 25 行 + 模板版本戳；以后失败不再依赖导日志，
/// 截图即定位。日志在 init 时现读（宽限期后日志已落盘）。
/// 只改 .failed 屏，.ended 与占位屏不动。
struct TemplateFailedView: View {
    let message: String
    let logTail: String

    init(message: String) {
        self.message = message
        self.logTail = TemplateBootLog.readTail(maxLines: 25)
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.orange)
                .frame(width: 76, height: 76)
                .background(Color.orange.opacity(0.12), in: Circle())
            VStack(spacing: 4) {
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("container_boot.log（最后 25 行）")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                Text(logTail)
                    .font(.system(.caption2, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14,
                                         style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14,
                                       style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
            .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

/// 占位屏：容器里没有 app.apk 时的安装诊断屏（W1 的“模板已就绪”改作此处）。
struct TemplateReadyView: View {
    private var displayName: String {
        Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String
            ?? Bundle.main.infoDictionary?["CFBundleName"] as? String
            ?? "模板"
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "shippingbox.fill")
                .font(.system(size: 34))
                .foregroundStyle(Color(red: 0x12 / 255, green: 0x9A / 255,
                                       blue: 0x5B / 255))
                .frame(width: 88, height: 88)
                .background(Color(red: 0x12 / 255, green: 0x9A / 255,
                                  blue: 0x5B / 255).opacity(0.10),
                            in: Circle())
            VStack(spacing: 4) {
                Text(displayName)
                    .font(.title2.weight(.semibold))
                Text("模板已就绪")
                    .font(.headline)
            }
            Text("安卓容器\n容器里没有 app.apk，无法启动引擎。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

/// 写客的启动日志：容器数据目录 Documents/container_boot.log。
/// 宿主排障就看这个文件；引擎 C 日志也经 tl_log_sink_fd 写进同一文件。
/// 只记模板自己的启动行，不记证书材料。
enum TemplateBootLog {
    static func write(_ line: String) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let docs else { return }
        let url = docs.appendingPathComponent("container_boot.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "[\(stamp)] \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    /// W6：读 container_boot.log 最后 maxLines 行（报错屏显示用）；
    /// 文件不存在/读不出时返回一句说明，不抛异常。
    static func readTail(maxLines: Int = 25) -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let docs else { return "（日志目录不可用）" }
        let url = docs.appendingPathComponent("container_boot.log")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "（container_boot.log 不存在）"
        }
        let tail = text.components(separatedBy: "\n").suffix(maxLines)
        let out = tail.joined(separator: "\n").trimmingCharacters(in: .newlines)
        return out.isEmpty ? "（日志为空）" : out
    }
}
