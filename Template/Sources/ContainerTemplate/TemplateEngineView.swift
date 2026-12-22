import AVFoundation
import Darwin
import QuartzCore
import SwiftUI
import UIKit
import HuskEngine

// TemplateEngineView — 4.0.0 W2：容器模板的引擎屏。
//
// 一块 CAMetalLayer（上游 TLUnityView 的同款配置：framebufferOnly、
// contentsScale、drawableSize = 层像素全尺寸），Husk Java 引擎经 ANGLE
// 画进去；触摸按表面像素转发；FPS 状态写 container_boot.log。
//
// 渲染 1.0x 全分辨率（W10：W2–W9 的 0.75x 下 Java 界面以 75% 光栅化再放大，
// 字和图都糊，Moss 说分辨率低、0.75x 优化一点用没有，故改回全分辨率）：
// Java 位图与纹理上传是全屏像素 × 1.0，drawableSize 与 GL 视口钉全屏像素
// （W9 恢复 3.1.10 契约：CAMetalLayer 不拉伸小 drawable；1.0x 下渲染尺寸
// 等于显示尺寸，全屏四边形 1:1 走 GL_LINEAR（上游 ov_upload/ov_draw），
// density 就是屏 scale（scale × 1.0），dp 布局与设备档与全尺寸一致。
// 全尺寸取窗口屏 scale（window.screen.scale，退到 UIScreen.main.scale），
// 不用 contentScaleFactor——它在首次 layout 时还是 1.0（W9 根因之二）。
// 尺寸变了（转屏/换屏/窗口改大小）只重算设备档并记日志，
// 引擎表面在启动时定死——上游 Java 应用没有改表面尺寸的接口，
// 换尺寸要重进应用（见 REPORT-W2 未验证项）。
// W9：启动前窗口未满屏时有界等满屏（最多 3 秒，等多任务 toggle 生效），
// 超时按当前尺寸启动并记日志。
// W17：插件启动交接（androidcontainer-launch.json）改由
// TemplateJITVerdict.prepare() 读取、打 `plugin: launch …` 行并消费；
// 外部 StikDebug 流程已删除，resolve() 不再读任何 JIT 交接文件。
enum TemplateEngineStatus: Equatable {
    case starting
    case running(firstFrameMs: Int)
    case failed(String)
    case ended
    case freezeRestart
}

/// 启动一次所需的全部路径（安装器已把 APK 写进容器，见 ApkInstaller）。
struct TemplateLaunchConfig {
    let apkPath: String
    let dataDir: String
    let javaRoot: String
    let anglePath: String
    let caPath: String
    /// W11：Java 信任库目录（容器 .app 里的 cacerts/，113 个 PEM 根证书）。
    /// 与 caPath（cacert.pem，原生 TLS 用）不同：Java 的 TrustManager
    /// 只读 /system/etc/security/cacerts，靠引擎的 bionic 重定向映射到这里。
    let cacertsDir: String
    let frameworkResPath: String
    let aotDir: String
    let logPath: String
    /// W10：生效权限掩码（位 0 联网、位 1 存储、位 2 剪贴板；与引擎
    /// TL_PERM_* 一致）。插件在每次点图标启动前把
    /// androidcontainer-permissions.json 写进客 Documents，模板启动时
    /// 读它；文件缺失或解析失败默认全开（7），已装应用不受影响。
    /// 这是启动交接文件，不是插件数据：客 Documents 是宿主定的客沙盒
    /// （Data/Application/<uuid>/Documents），插件专属文件夹客进程读不到。
    let permissionsMask: Int32
    /// W22：设置页 GPU 渲染总开关（图层缓存+GPU 合成+计数）。
    /// 插件启动前把 androidcontainer-gpu.json 写进客 Documents，
    /// 模板读它传进引擎；缺失默认开。改完下次启动生效。
    let gpuEnabled: Bool
    /// W29：Skia 实验上屏独立开关（默认关，关走现有 GPU 合成/CPU 路径）。
    let skiaEnabled: Bool
    /// W39：120 备选实验（默认关）。
    let vsync120Enabled: Bool
    /// W44：帧率显示（默认关）。
    let fpsOverlayEnabled: Bool
    /// w71：内置 Shizuku / Root 仿真（默认关，容器内）。
    let shizukuEnabled: Bool
    let rootEnabled: Bool
    /// w71：修改器默认关、去广告默认开（开关文件缺失时）。
    let modifierEnabled: Bool
    let adblockEnabled: Bool
    let captureEnabled: Bool
    /// w71 三次划退（默认开；关=主页只停住震动不退出）。
    let tripleExitEnabled: Bool
    /// W43：容器 splits/ 里的分包。
    let splitPaths: [String]
    /// 按应用分辨率缩放（默认 1.0）。
    let renderScale: Double
    /// 按应用帧率上限（0 = 自动）。
    let fpsCap: Int
    let gamepadEnabled: Bool
    let inputPreset: String

    static func readExtras(dataDir: String)
        -> (Double, Int, Bool, String) {
        let url = URL(fileURLWithPath: dataDir)
            .appendingPathComponent("androidcontainer-gpu.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return (1.0, 0, true, "default")
        }
        let scale = (json["renderScale"] as? NSNumber)?.doubleValue ?? 1.0
        let cap = (json["fpsCap"] as? NSNumber)?.intValue ?? 0
        let gamepad = json["gamepad"] as? Bool ?? true
        let preset = json["inputPreset"] as? String ?? "default"
        TemplateBootLog.write(
            "template: 按应用 scale=\(scale) fpsCap=\(cap) gamepad=\(gamepad ? 1 : 0) preset=\(preset)")
        return (min(1.0, max(0.4, scale)), cap, gamepad, preset)
    }

    /// w71: 开关文件是混合类型（renderScale/fpsCap/inputPreset
    /// 与 Bool 同文件），旧版强转 [String: Bool] 必然失败、全部
    /// 回落默认（120 掉回 60Hz 的真因）。逐字段取 Bool。
    static func switchJSON(dataDir: String) -> [String: Any]? {
        let url = URL(fileURLWithPath: dataDir)
            .appendingPathComponent("androidcontainer-gpu.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        return json
    }
    static func switchBool(_ json: [String: Any]?,
                           _ keys: [String]) -> Bool? {
        guard let json else { return nil }
        for k in keys {
            if let b = json[k] as? Bool { return b }
            if let n = json[k] as? NSNumber { return n.boolValue }
        }
        return nil
    }
    /// 开关来源判读行：文件值 vs 默认，一行看清。
    static func logSwitchSource(dataDir: String) {
        let json = switchJSON(dataDir: dataDir)
        func v(_ keys: [String], _ def: Bool) -> String {
            if let b = switchBool(json, keys) {
                return "\(b ? 1 : 0)/file"
            }
            return "\(def ? 1 : 0)/default"
        }
        #if ANDROID_GEEK
        TemplateBootLog.write(
            "switches: gpu=\(v(["gpuRendering", "gpuCount"], true)) "
            + "skia=\(v(["skiaRecording"], false)) "
            + "vsync120=\(v(["vsync120"], false)) "
            + "fpsOverlay=\(v(["fpsOverlay"], false)) "
            + "shizuku=\(v(["shizuku"], false)) "
            + "root=\(v(["root"], false)) "
            + "modifier=\(v(["modifier"], false)) "
            + "adblock=\(v(["adblock"], true)) "
            + "capture=\(v(["capture"], false)) "
            + "tripleExit=\(v(["tripleExit"], true)) src=0a894934")
        #else
        TemplateBootLog.write(
            "switches: gpu=\(v(["gpuRendering", "gpuCount"], true)) "
            + "skia=\(v(["skiaRecording"], false)) "
            + "vsync120=\(v(["vsync120"], false)) "
            + "fpsOverlay=\(v(["fpsOverlay"], false)) "
            + "adblock=\(v(["adblock"], true)) "
            + "tripleExit=\(v(["tripleExit"], true)) src=0a894934")
        #endif
    }

    /// 从客 Documents 读 GPU 开关文件；缺省开。
    static func readGPUEnabled(dataDir: String) -> Bool {
        guard let enabled = switchBool(switchJSON(dataDir: dataDir),
                                       ["gpuRendering", "gpuCount"])
        else {
            TemplateBootLog.write("template: GPU 开关文件缺失或解析失败，默认开（GPU 合成+计数）")
            return true
        }
        TemplateBootLog.write(
            "template: GPU 渲染开关\(enabled ? "开" : "关")（图层缓存+GPU 合成+计数；关走 CPU 路径）")
        return enabled
    }

    /// 从客 Documents 读 Skia 开关（与 GPU 同文件）；缺省关。
    static func readSkiaEnabled(dataDir: String) -> Bool {
        guard let enabled = switchBool(switchJSON(dataDir: dataDir),
                                       ["skiaRecording"])
        else {
            TemplateBootLog.write("template: Skia 开关缺失，默认关（现有 GPU 合成/CPU 路径）")
            return false
        }
        TemplateBootLog.write(
            "template: Skia 实验上屏开关\(enabled ? "开（完整帧 GPU 上屏，失败自动回退）" : "关（现有 GPU 合成/CPU 路径）")")
        return enabled
    }

    /// 从客 Documents 读 120 实验开关（与 GPU 同文件）；缺省关。
    static func readVsync120Enabled(dataDir: String) -> Bool {
        guard let enabled = switchBool(switchJSON(dataDir: dataDir),
                                       ["vsync120"])
        else {
            TemplateBootLog.write("template: 120 实验开关缺失，默认关（60Hz）")
            return false
        }
        TemplateBootLog.write(
            "template: 120 实验开关\(enabled ? "开（备选，不承诺达成）" : "关（60Hz）")")
        return enabled
    }

    /// 从客 Documents 读帧率显示开关（与 GPU 同文件）；缺省关。
    static func readFpsOverlayEnabled(dataDir: String) -> Bool {
        guard let enabled = switchBool(switchJSON(dataDir: dataDir),
                                       ["fpsOverlay"])
        else {
            TemplateBootLog.write("template: 帧率显示开关缺失，默认关")
            return false
        }
        TemplateBootLog.write("template: 帧率显示开关\(enabled ? "开" : "关")")
        return enabled
    }

    /// w71：Shizuku/Root 开关（与 GPU 同文件）；缺省关。
    static func readPrivilege(dataDir: String)
        -> (shizuku: Bool, root: Bool) {
        let json = switchJSON(dataDir: dataDir)
        #if ANDROID_GEEK
        let shizuku = switchBool(json, ["shizuku"]) ?? false
        let root = switchBool(json, ["root"]) ?? false
        #else
        let shizuku = false
        let root = false
        #endif
        #if ANDROID_GEEK
        TemplateBootLog.write(
            "privilege: shizuku=\(shizuku ? 1 : 0) root=\(root ? 1 : 0) src=0a894934")
        #endif
        return (shizuku, root)
    }

    /// w71：修改器（默认关）/去广告（默认开）开关。
    static func readModAdblock(dataDir: String)
        -> (modifier: Bool, adblock: Bool) {
        let json = switchJSON(dataDir: dataDir)
        #if ANDROID_GEEK
        let modifier = switchBool(json, ["modifier"]) ?? false
        #else
        let modifier = false
        #endif
        let adblock = switchBool(json, ["adblock"]) ?? true
        #if ANDROID_GEEK
        TemplateBootLog.write(
            "mod: enabled=\(modifier ? 1 : 0) src=0a894934")
        #endif
        TemplateBootLog.write(
            "adblock: enabled=\(adblock ? 1 : 0) blocked=0 checked=0 src=0a894934")
        return (modifier, adblock)
    }

    /// w71 极客：自定义时间 + 虚拟定位（开关文件）。
    static func applyTimeLoc(dataDir: String) {
        #if ANDROID_GEEK
        let json = switchJSON(dataDir: dataDir)
        let mode = (json?["timeMode"] as? NSNumber)?.intValue
            ?? 0
        let fixed = (json?["timeFixedMs"] as? NSNumber)?
            .int64Value ?? 0
        let speed = (json?["timeSpeed"] as? NSNumber)?
            .doubleValue ?? 1
        apkcontainer_time_set(Int32(mode), fixed, speed)
        let ipOn = switchBool(json, ["ipEnabled"]) ?? false
        let ipValue = json?["ipValue"] as? String ?? ""
        apkcontainer_ip_set(ipOn, ipValue)
        let locOn = switchBool(json, ["locEnabled"]) ?? false
        let lat = (json?["locLat"] as? NSNumber)?
            .doubleValue ?? 0
        let lng = (json?["locLng"] as? NSNumber)?
            .doubleValue ?? 0
        LocationHub.shared.virtual = locOn ? (lat, lng) : nil
        if locOn {
            TemplateBootLog.write(
                "loc: lat=\(lat) lng=\(lng) src=0a894934")
        }
        #else
        apkcontainer_time_set(0, 0, 1)
        apkcontainer_ip_set(false, "")
        LocationHub.shared.virtual = nil
        #endif
    }

    /// 从客 Documents 读权限文件；缺省全开。
    static func readPermissions(dataDir: String) -> Int32 {
        let url = URL(fileURLWithPath: dataDir)
            .appendingPathComponent("androidcontainer-permissions.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Bool]
        else {
            TemplateBootLog.write("template: 权限文件缺失或解析失败，默认全开")
            return 1535
        }
        var mask: Int32 = 0
        let bits: [(String, Int32)] = [
            ("network", 1), ("storage", 2), ("clipboard", 4),
            ("location", 8), ("camera", 16), ("microphone", 32),
            ("notifications", 64), ("photos", 128), ("bluetooth", 256),
            ("contacts", 512), ("calendar", 1024),
        ]
        for (key, bit) in bits
        where json[key] ?? (key != "contacts") { mask |= bit }
        TemplateBootLog.write("template: 权限 mask=\(mask)")
        return mask
    }

    /// W43：容器 splits/*.apk（排序稳定；无目录返回空）。
    static func splitPaths(in bundlePath: String) -> [String] {
        let dir = bundlePath + "/splits"
        let names = (try? FileManager.default
            .contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.lowercased().hasSuffix(".apk") }
            .sorted().map { dir + "/" + $0 }
    }

    /// 从容器 .app 里解析；缺 APK 返回 nil（App 显示占位屏并记日志）。
    static func resolve() -> TemplateLaunchConfig? {
        let bundle = Bundle.main
        guard let apk = bundle.url(forResource: "app", withExtension: "apk") else {
            TemplateBootLog.write("template: 容器里没有 app.apk，无法启动引擎")
            return nil
        }
        guard let docs = FileManager.default.urls(for: .documentDirectory,
                                                  in: .userDomainMask).first else {
            return nil
        }
        guard let resource = bundle.resourcePath else { return nil }
        let javaRoot = resource + "/java-runtime"
        guard FileManager.default.fileExists(atPath: javaRoot) else {
            TemplateBootLog.write("template: 容器里没有 java-runtime")
            return nil
        }
        // W11：Java 信任库目录。缺失只记日志、传空串（引擎保持旧行为，
        // Java HTTPS 会失败，启动日志里的“信任库 未设置”行可核对）。
        let cacertsDir = resource + "/cacerts"
        if !FileManager.default.fileExists(atPath: cacertsDir) {
            TemplateBootLog.write("template: 容器里没有 cacerts/，Java 信任库为空")
        }
        logSwitchSource(dataDir: docs.path)
        let privilege = readPrivilege(dataDir: docs.path)
        let modAdblock = readModAdblock(dataDir: docs.path)
        return TemplateLaunchConfig(
            apkPath: apk.path,
            dataDir: docs.path,
            javaRoot: javaRoot,
            anglePath: bundle.path(forResource: "libANGLE-shared", ofType: "dylib") ?? "",
            caPath: bundle.path(forResource: "cacert", ofType: "pem") ?? "",
            cacertsDir: cacertsDir,
            frameworkResPath: javaRoot + "/framework-res.apk",
            aotDir: bundle.bundlePath + "/Frameworks",
            logPath: docs.appendingPathComponent("container_boot.log").path,
            permissionsMask: readPermissions(dataDir: docs.path),
            gpuEnabled: readGPUEnabled(dataDir: docs.path),
            skiaEnabled: readSkiaEnabled(dataDir: docs.path),
            vsync120Enabled: readVsync120Enabled(dataDir: docs.path),
            fpsOverlayEnabled: readFpsOverlayEnabled(dataDir: docs.path),
            shizukuEnabled: privilege.shizuku,
            rootEnabled: privilege.root,
            modifierEnabled: modAdblock.modifier,
            adblockEnabled: modAdblock.adblock,
            captureEnabled: {
                #if ANDROID_GEEK
                return switchBool(
                    switchJSON(dataDir: docs.path),
                    ["capture"]) ?? false
                #else
                return false
                #endif
            }(),
            tripleExitEnabled: switchBool(
                switchJSON(dataDir: docs.path),
                ["tripleExit"]) ?? true,
            splitPaths: splitPaths(in: bundle.bundlePath),
            renderScale: readExtras(dataDir: docs.path).0,
            fpsCap: readExtras(dataDir: docs.path).1,
            gamepadEnabled: readExtras(dataDir: docs.path).2,
            inputPreset: readExtras(dataDir: docs.path).3)
    }
}

struct TemplateEngineView: UIViewRepresentable {
    let config: TemplateLaunchConfig
    var onStatus: (TemplateEngineStatus) -> Void

    func makeUIView(context: Context) -> TemplateMetalView {
        let view = TemplateMetalView()
        view.config = config
        view.onStatus = onStatus
        return view
    }

    func updateUIView(_ uiView: TemplateMetalView, context: Context) {}
}

// W49 IME proxy: a hidden UITextField is the first responder.
// W48 device log proved the break was iOS-side composition:
// TemplateMetalView only conformed to UIKeyInput, so the
// Chinese pinyin keyboard held every letter in its own marked
// (composing) state and insertText was never called
// (insert=0 chars=0, only the return-key action crossed).
// UITextField implements UITextInput properly: pinyin marked
// text, candidate selection, English, digits, delete and
// return all land in the field, and the diff engine below
// forwards committed text to the guest InputConnection and
// marked text as the guest composing region.
final class ImeProxyField: UITextField {
    var onEdit: ((_ deleteOnEmpty: Bool) -> Void)?
    var onReturnKey: (() -> Void)?
    var multiLine = false
    override func insertText(_ text: String) {
        if (text == "\n" || text == "\r") && !multiLine {
            onReturnKey?()
            return
        }
        super.insertText(text)
        onEdit?(false)
    }
    override func deleteBackward() {
        let wasEmpty = (text?.isEmpty ?? true)
            && markedTextRange == nil
        super.deleteBackward()
        onEdit?(wasEmpty)
    }
    override func setMarkedText(_ markedText: String?,
                                selectedRange: NSRange) {
        super.setMarkedText(markedText,
                            selectedRange: selectedRange)
        onEdit?(false)
    }
    override func unmarkText() {
        super.unmarkText()
        onEdit?(false)
    }
}

final class TemplateMetalView: UIView, UIKeyInput,
    UITextFieldDelegate {
    // Guest showSoftInput lands here (see apkcontainer_ime_
    // request below); the hidden proxy field becomes first
    // responder and typed text goes back through
    // tl_javaapp_text/delete/action/composing to the guest.
    static weak var current: TemplateMetalView?
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var keyboardType: UIKeyboardType = .default
    var keyboardAppearance: UIKeyboardAppearance = .default
    var returnKeyType: UIReturnKeyType = .done
    var isSecureTextEntry = false
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    private var imeInsetsPx: [Int32] = [0, 0, 0, 0]
    private var imeScale: CGFloat = 3
    // W49 proof: every insert/delete/action/composing event
    // iOS delivers, logged each time (lengths only). Guest
    // logs ime-guest commit=/composing=; both must grow.
    private var imeInsert = 0, imeDelete = 0, imeAction = 0
    private var imeChars = 0, imeComposing = 0, imeMarkedLen = 0
    private var imeField: ImeProxyField?
    private var imeShadow = ""
    private var imeComposingSent = ""
    private var imeMultiLine = false
    private var imeLastActionAt = Date.distantPast
    private var imeLastActionSource = 0
    private var imeSuppress = false
    private func imeLogInput() {
        TemplateBootLog.write(
            "ime: input insert=\(imeInsert) delete=\(imeDelete) action=\(imeAction) chars=\(imeChars) composing=\(imeComposing) marked=\(imeMarkedLen) proxy=\(imeField?.isFirstResponder == true ? 1 : 0)")
    }
    // source: 1 delegate, 2 proxy insertText, 3 view fallback.
    private func imeForwardAction(source: Int = 2) {
        // Return can arrive via delegate and insertText for
        // one physical press; dedup only that cross-source
        // pair. A second genuine press arrives via the same
        // source as the first and must not be swallowed by
        // a blanket 0.3s window.
        if source != imeLastActionSource
            && Date().timeIntervalSince(imeLastActionAt) < 0.3 {
            return
        }
        imeLastActionAt = Date()
        imeLastActionSource = source
        // Marked (pinyin) text first: accept it as committed
        // (unmark -> diff commit replaces the guest
        // composing region) before the action, so a search
        // does not run with the composing region still open.
        if let f = imeField, f.markedTextRange != nil {
            f.unmarkText()
        }
        imeAction += 1
        tl_javaapp_text_action()
        imeLogInput()
    }
    // Fallback if this view itself is first responder.
    func insertText(_ text: String) {
        if text == "\n" || text == "\r" {
            imeForwardAction(source: 3)
        } else {
            imeInsert += 1
            imeChars += text.count
            text.withCString { tl_javaapp_text($0) }
            imeLogInput()
        }
    }
    func deleteBackward() {
        imeDelete += 1
        tl_javaapp_text_delete()
        imeLogInput()
    }
    func textFieldShouldReturn(
        _ textField: UITextField) -> Bool {
        if !imeMultiLine { imeForwardAction(source: 1) }
        return imeMultiLine
    }
    // Diff the proxy field against what was already sent:
    // committed part -> guest commit/delete, marked part ->
    // guest composing region. Candidate selection turns
    // marked pinyin into committed text in one step; the
    // guest commitText replaces its composing region, so no
    // finish/clear is sent before a commit (finish would
    // keep the pinyin). A cancelled composition (marked
    // cleared, committed unchanged) sends composing="" to
    // clear the guest region instead of keeping pinyin.
    private func imeFieldChanged(deleteOnEmpty: Bool) {
        guard let f = imeField, !imeSuppress else { return }
        var forwarded = false
        let full = f.text ?? ""
        var marked = ""
        var committed = full
        if let mr = f.markedTextRange,
           let mt = f.text(in: mr) {
            marked = mt
            let loc = f.offset(
                from: f.beginningOfDocument, to: mr.start)
            let len = f.offset(from: mr.start, to: mr.end)
            let ns = full as NSString
            if loc >= 0 && loc + len <= ns.length {
                committed = ns.replacingCharacters(
                    in: NSRange(location: loc, length: len),
                    with: "")
            }
        }
        imeMarkedLen = marked.count
        if committed != imeShadow {
            let old = Array(imeShadow)
            let new = Array(committed)
            var pre = 0
            while pre < old.count && pre < new.count
                && old[pre] == new[pre] { pre += 1 }
            var suf = 0
            while suf < old.count - pre
                && suf < new.count - pre
                && old[old.count - 1 - suf]
                    == new[new.count - 1 - suf] { suf += 1 }
            let deletes = old.count - pre - suf
            let inserted = String(
                new[pre..<(new.count - suf)])
            for _ in 0..<deletes {
                imeDelete += 1
                forwarded = true
                tl_javaapp_text_delete()
            }
            if !inserted.isEmpty {
                imeInsert += 1
                imeChars += inserted.count
                forwarded = true
                inserted.withCString { tl_javaapp_text($0) }
            }
            imeShadow = committed
            if marked.isEmpty { imeComposingSent = "" }
        }
        if marked != imeComposingSent {
            imeComposing += 1
            forwarded = true
            marked.withCString {
                tl_javaapp_text_composing($0)
            }
            imeComposingSent = marked
        }
        if deleteOnEmpty && full.isEmpty && marked.isEmpty {
            // Proxy empty but guest may hold earlier text.
            imeDelete += 1
            forwarded = true
            tl_javaapp_text_delete()
        }
        // editingChanged + subclass overrides both fire;
        // the idempotent second pass forwards nothing and
        // must not duplicate the proof line.
        if forwarded { imeLogInput() }
    }
    private func imeMakeField() -> ImeProxyField {
        if let f = imeField { return f }
        let f = ImeProxyField(
            frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        f.alpha = 0.01
        f.backgroundColor = .clear
        f.textColor = .clear
        f.tintColor = .clear
        f.borderStyle = .none
        f.delegate = self
        f.spellCheckingType = .no
        f.smartQuotesType = .no
        f.smartDashesType = .no
        f.smartInsertDeleteType = .no
        f.onEdit = { [weak self] del in
            self?.imeFieldChanged(deleteOnEmpty: del)
        }
        f.onReturnKey = { [weak self] in
            self?.imeForwardAction(source: 2)
        }
        f.addTarget(self, action: #selector(imeEditingChanged),
                    for: .editingChanged)
        addSubview(f)
        imeField = f
        return f
    }
    @objc private func imeEditingChanged() {
        imeFieldChanged(deleteOnEmpty: false)
    }
    func imeRequest(show: Bool, inputType: Int32, imeOptions: Int32) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                TemplateBootLog.write("ime: show 无视图 firstResponder=0")
                return
            }
            guard show else {
                let was = self.imeField?.isFirstResponder
                    == true || self.isFirstResponder
                if !self.imeComposingSent.isEmpty {
                    "".withCString {
                        tl_javaapp_text_composing($0)
                    }
                    self.imeComposingSent = ""
                    self.imeMarkedLen = 0
                }
                self.imeField?.resignFirstResponder()
                if self.isFirstResponder {
                    self.resignFirstResponder()
                }
                TemplateBootLog.write(
                    "ime: hide firstResponder=\(self.imeField?.isFirstResponder == true ? 1 : 0) was=\(was ? 1 : 0) proxy=1")
                self.imeLogInput()
                return
            }
            let cls = inputType & 0xF, variation = inputType & 0xFF0
            switch cls {
            case 2: self.keyboardType = variation == 0x10 ? .numberPad : .decimalPad
            case 3: self.keyboardType = .phonePad
            case 4: self.keyboardType = .numbersAndPunctuation
            default:
                self.keyboardType = (variation == 0x20 || variation == 0xD0)
                    ? .emailAddress : variation == 0x10 ? .URL : .default
            }
            self.isSecureTextEntry = (cls == 1 && (variation == 0x80 || variation == 0xE0))
                || (cls == 2 && variation == 0x10)
            let multiLine = cls == 1 && inputType & 0x20000 != 0
            self.imeMultiLine = multiLine
            switch imeOptions & 0xFF {
            case 2: self.returnKeyType = .go
            case 3: self.returnKeyType = .search
            case 4: self.returnKeyType = .send
            case 5: self.returnKeyType = .next
            default: self.returnKeyType = multiLine ? .default : .done
            }
            let caps = inputType & 0x7000
            self.autocapitalizationType = cls != 1 || self.isSecureTextEntry
                ? .none : caps & 0x1000 != 0 ? .allCharacters
                : caps & 0x2000 != 0 ? .words
                : caps & 0x4000 != 0 ? .sentences : .none
            self.autocorrectionType = cls == 1 && inputType & 0x8000 != 0 ? .yes : .no
            // Proxy field takes over first responder with the
            // same traits; reset its shadow so typing appends
            // at the guest cursor and empty-proxy deletes
            // still reach earlier guest text.
            let f = self.imeMakeField()
            f.keyboardType = self.keyboardType
            f.keyboardAppearance = self.keyboardAppearance
            f.returnKeyType = self.returnKeyType
            f.isSecureTextEntry = self.isSecureTextEntry
            f.autocapitalizationType = self.autocapitalizationType
            f.autocorrectionType = self.autocorrectionType
            f.multiLine = multiLine
            // Suppress diff while resetting: clearing the
            // proxy must never forward deletes into guest
            // text typed before a restartInput/show.
            self.imeSuppress = true
            self.imeShadow = ""
            self.imeComposingSent = ""
            self.imeMarkedLen = 0
            f.text = nil
            self.imeSuppress = false
            let ok = f.isFirstResponder
                ? { f.reloadInputViews(); return true }()
                : f.becomeFirstResponder()
            TemplateBootLog.write(
                "ime: show firstResponder=\(f.isFirstResponder ? 1 : 0) ok=\(ok ? 1 : 0) inputType=\(inputType) imeOptions=\(imeOptions) window=\(self.window != nil ? 1 : 0) proxy=1")
            self.imeLogInput()
        }
    }
    @objc private func imeKeyboardMoved(_ note: Notification) {
        guard let window,
              let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        else { return }
        let hiding = note.name == UIResponder.keyboardWillHideNotification
        let mine = convert(bounds, to: window)
        let covered = hiding ? 0
            : max(0, mine.maxY - window.convert(end, from: nil).minY)
        tl_javaapp_set_insets(imeInsetsPx[0], imeInsetsPx[1],
                              imeInsetsPx[2], imeInsetsPx[3],
                              Int32((covered * imeScale).rounded()))
        if hiding, !isFirstResponder,
           imeField?.isFirstResponder != true {
            tl_javaapp_keyboard_closed()
            TemplateBootLog.write("ime: hide firstResponder=0 closed=1")
        }
    }
    var config: TemplateLaunchConfig? {
        didSet {
            if let config {
                Self.tripleExitEnabled =
                    config.tripleExitEnabled
            }
        }
    }
    /// w71 三次划退开关（默认开），openUrl 处理读它。
    static var tripleExitEnabled = true
    var onStatus: ((TemplateEngineStatus) -> Void)?

    private var launched = false
    private var launchBounds = CGSize.zero
    private var renderSize = CGSize.zero
    private var launchDate = Date()
    private var pollTimer: Timer?
    private var samples: [(Date, UInt)] = []
    private var tickCount = 0
    private var firstFrameLogged = false
    private var failureLogged = false
    private var endedGraceTicks = 0
    private var stopCalled = false
    // w71 freeze watchdog: swap RATE, not single frames. w54
    // cleared everything on any +1 swap and needed 8s frozen;
    // the device freeze crawled ~1 frame/s for ~6s, so it could
    // never fire. Now: <6 swaps in a trailing 3s window while
    // the user keeps inputting = frozen; recovery needs a real
    // rate (>=20 swaps in 2s), one squeezed frame changes
    // nothing.
    private var lastSwapFrames: UInt = 0
    private var inputsSinceAdvance = 0
    private var inputDates: [Date] = []
    private var freezeStage = 0
    private var freezeStageDate = Date()
    private var inputsAtStage = 0
    private var freezeRestartSent = false
    private var wasAppActive = true
    private var reenterDate: Date?
    private var reenterFrames: UInt = 0
    private var reenterKicked = false
    private var pointers: [ObjectIdentifier: Int32] = [:]
    private var lastProfileLabel = ""
    // W44：帧率悬浮（开关开才建；不挡触摸）。w71 改回原样式
    // （右上角小标签「N FPS」半透明黑底白字），并加性能占用
    // 三行：CPU%/内存 MB 准确值，GPU 为估算标「约」。
    private var fpsLabel: UILabel?
    private var fpsShown = -1
    private var perfLine = "CPU —\n整机 —\n内存 —\nGPU 约—"
    // w71 CPU accuracy: cumulative task/thread CPU time
    // deltas over the measured ~1s window (thread_basic_info
    // cpu_usage is a kernel decaying average, not a window
    // measurement, and integer-truncates per thread).
    private var perfPrevDate: Date?
    private var perfPrevTaskCpu = 0.0
    private var perfPrevThreadCpu: [UInt32: Double] = [:]
    private var overlayEnglish = false
    private var perfLastSample = Date.distantPast
    private var perfSamples = 0
    private var perfJavaMain = 0
    private var perfRender = 0
    private var perfHost = 0
    private var perfAux = 0
    private var perfOther = 0
    private var perfThreads = 0
    private var perfTop = "-"
    private var perfTopCpu = 0
    // W49: panel-rate request + proof (linkFps in fps line).
    private var displayLink: CADisplayLink?
    private var linkTicks = 0
    private var linkTicksAtPoll = 0
    private var linkPollDate = Date()
    private var linkFps = 0
    private func startDisplayLink(vsync120: Bool) {
        displayLink?.invalidate()
        let link = CADisplayLink(target: self,
                                 selector: #selector(displayTick))
        if vsync120 {
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 80, maximum: 120, preferred: 120)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
        TemplateBootLog.write(
            "display-0a894934: maxFps=\(window?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond) vsync120=\(vsync120 ? 1 : 0) linkRange=\(vsync120 ? "80to120" : "default")")
    }
    @objc private func displayTick() { linkTicks += 1 }
    // W9：等满屏再启动——首次 layout 时窗口可能还是浮窗（多任务 toggle
    // 未生效），表面按浮窗尺寸定死就再也长不大。最多等 3 秒，超时按当前
    // 尺寸启动并记日志；启动时已满屏则零等待。
    private var firstLayoutDate: Date?
    private var waitTimer: Timer?
    private var waitLogged = false
    private let launchWaitSeconds = 3.0
    // w72: w71 的「尺寸稳定 0.75 秒即启动」在多任务下是回归源：
    // 客窗口先以宿主浮窗尺寸出现、插件 pollFullscreen 随后才
    // toggle 到全屏，稳定捷径让引擎按浮窗小尺寸定死 surface，
    // 全屏后内容缩在左下、余下全黑（CAMetalLayer 不拉伸小
    // drawable）。多任务会话未全屏时禁用捷径并等满插件轮询窗
    // （8 秒）；经典/分屏（无多任务会话）保留稳定捷径。
    // 即使超时按小尺寸启动，layoutSubviews 的 surface 同步
    // 也会在窗口变大后把 drawable/视口跟上（见 syncSurface）。
    private var hostWantsFullscreen: Bool {
        guard let bridge = Self.multitaskBridge(),
              bridge.responds(to: NSSelectorFromString("isActive")),
              (bridge.value(forKey: "isActive") as? Bool) == true
        else { return false }
        let maximized = bridge.responds(
            to: NSSelectorFromString("isFocusedMaximized"))
            ? (bridge.value(forKey: "isFocusedMaximized")
               as? Bool) == true : false
        return !maximized
    }
    private var effectiveLaunchWaitSeconds: Double {
        hostWantsFullscreen ? 8.0 : launchWaitSeconds
    }
    private var lastWaitBounds = CGSize.zero
    private var lastWaitBoundsSince: Date?
    private var waitSizeStable: Bool {
        guard let since = lastWaitBoundsSince else { return false }
        return Date().timeIntervalSince(since) >= 0.75
    }
    // W4 左划返回、W20 再放宽阈值：每根边缘手指一个分类器
    // （起点 x≤36pt 才建，未分类前指针事件先缓冲；非边缘触摸
    // 保持现状立即发）。阈值见 TemplateBackGesture。
    private var edgeTrackers: [ObjectIdentifier: TemplateEdgeBackTracker] = [:]
    // W21：触感由 Java 层按返回结果发（AppRunner overlay：真实
    // 返回中震、根页面被吞轻震），模板这里只在边缘落指时预热
    // 发生器，不直接震，避免根页面也给成功确认。

    override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    deinit {
        pollTimer?.invalidate()
        waitTimer?.invalidate()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    /// 窗口是否已满屏（与屏点尺寸比，1pt 容差）。
    private var isFullscreen: Bool {
        guard let screen = window?.screen else { return false }
        let sb = screen.bounds.size
        return abs(bounds.width - sb.width) <= 1
            && abs(bounds.height - sb.height) <= 1
    }

    /// 等满屏是否已超时（从首次 layout 起算）。
    private var launchWaitExpired: Bool {
        guard let first = firstLayoutDate else { return false }
        return Date().timeIntervalSince(first)
            >= effectiveLaunchWaitSeconds
    }

    /// 宿主多任务桥（客在多任务时与宿主同进程，类可达；
    /// 经典单开时为 nil）。与退出路径同一取法。
    static func multitaskBridge() -> NSObject? {
        guard let cls = NSClassFromString("GnoixMultitaskBridge")
                as? NSObject.Type,
              cls.responds(to: NSSelectorFromString("shared"))
        else { return nil }
        return cls.perform(NSSelectorFromString("shared"))?
            .takeUnretainedValue() as? NSObject
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let fpsLabel {
            // w72: 避开状态栏/灵动岛。客 scene 的 safeAreaInsets
            // 常为 0（宿主 scene + ignoresSafeArea），旧版
            // y=safeTop+8 把标签压进状态栏与电池重叠。全屏时
            // 顶部至少留 59pt（灵动岛安全区）；非全屏（浮窗/
            // 分屏）用实际安全区。宽高放大防五行挤压重叠。
            let w: CGFloat = 152, h: CGFloat = 96
            let safeTop = max(safeAreaInsets.top,
                              window?.safeAreaInsets.top ?? 0)
            let top = isFullscreen ? max(safeTop, 59) : safeTop
            fpsLabel.frame = CGRect(x: bounds.width - w - 12,
                                    y: top + 8,
                                    width: w, height: h)
            bringSubviewToFront(fpsLabel)
        }
        guard bounds.width > 0, bounds.height > 0, window != nil else { return }
        if !launched, let config {
            // W9：窗口未满屏先不等着启动——等 toggle 切全屏，最多 3 秒。
            // 启动时已满屏（常见）零等待；超时按当前尺寸启动并记日志。
            if firstLayoutDate == nil { firstLayoutDate = Date() }
            if bounds.size != lastWaitBounds {
                lastWaitBounds = bounds.size
                lastWaitBoundsSince = Date()
            }
            if !isFullscreen, !launchWaitExpired,
               !(waitSizeStable && !hostWantsFullscreen) {
                if !waitLogged {
                    waitLogged = true
                    let sb = window?.screen.bounds.size ?? .zero
                    TemplateBootLog.write(
                        "template: 窗口未满屏（\(Int(bounds.width))x\(Int(bounds.height))pt vs 屏 \(Int(sb.width))x\(Int(sb.height))pt），等满屏再启动（最多 \(Int(effectiveLaunchWaitSeconds)) 秒）")
                }
                if waitTimer == nil {
                    waitTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                        self?.setNeedsLayout()
                    }
                }
                return
            }
            waitTimer?.invalidate()
            waitTimer = nil
            launched = true
            launchBounds = bounds.size
            if waitLogged {
                let ms = Int(Date().timeIntervalSince(firstLayoutDate ?? Date()) * 1000)
                TemplateBootLog.write(
                    "template: 等满屏 \(ms)ms 后启动（满屏：\(isFullscreen ? "是" : waitSizeStable ? "否，窗口尺寸已稳定按当前尺寸启动" : "否，超时按当前尺寸启动")，窗口 \(Int(bounds.width))x\(Int(bounds.height))pt）")
            }
            startEngine(config: config)
            return
        }
        // w72: 尺寸变了（宿主浮窗->全屏/转屏/分屏）：
        // surface 必须跟上窗口，否则 drawable/视口停在旧小
        // 尺寸，内容缩左下+全黑。动画中尺寸连变，防抖 0.35s
        // 稳定后一次性同步 drawableSize+引擎 display 尺寸；
        // Java 渲染尺寸不变，GL 四边形拉伸铺满。
        if launched, launchBounds != .zero,
           abs(bounds.width - launchBounds.width) > 1
            || abs(bounds.height - launchBounds.height) > 1 {
            scheduleSurfaceSync(reason: "resize")
        }
    }

    // MARK: - 启动

    private func startEngine(config: TemplateLaunchConfig) {
        TemplateBootLog.write(
            "boot: stage=engine-start ms="
            + "\(Int(Date().timeIntervalSince(launchDate) * 1000))"
            + " src=0a894934")
        isMultipleTouchEnabled = true
        backgroundColor = .black
        // W9：scale 取窗口屏 scale（退到 UIScreen.main.scale），不用
        // contentScaleFactor——它在首次 layout 时还是 1.0（W9 根因之二）。
        // 全尺寸 = 层像素（bounds × 屏 scale）；渲染尺寸 = 全尺寸 × 1.0（W10 全分辨率）；
        // drawableSize 钉全尺寸（3.1.10 契约：CAMetalLayer 不拉伸小 drawable，
        // 1.0x 下渲染尺寸等于显示尺寸，全屏四边形 1:1）。
        let contentScale = contentScaleFactor
        let scale = window?.windowScene?.screen.scale ?? UIScreen.main.scale
        let fullW = Int((bounds.width * scale).rounded())
        let fullH = Int((bounds.height * scale).rounded())
        let effScale = DeviceProfile.renderScale * config.renderScale
        let renderW = max(1, Int((Double(fullW) * effScale).rounded()))
        let renderH = max(1, Int((Double(fullH) * effScale).rounded()))
        renderSize = CGSize(width: renderW, height: renderH)
        // 上游 TLUnityView 的层配置：framebufferOnly、contentsScale、isOpaque，
        // drawableSize = 层像素全尺寸（不是渲染尺寸）。
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = scale
        metalLayer.isOpaque = true
        metalLayer.drawableSize = CGSize(width: fullW, height: fullH)
        logSurface(reason: "launch")
        // W47: drawable pool at the platform maximum and no CA
        // transaction sync, so a 60Hz-quantized flush wait cannot
        // hide behind a shallow pool (W46 flushMs~15, swaps~60
        // while Java submitted ~88/s; swap itself was 0.05ms).
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        // W49 break-60: iOS CAMetalLayer is always
        // display-synced (displaySyncEnabled is macOS-only;
        // ANGLE eglSwapInterval(0) cannot unpace it), and
        // nothing requested 120 from the panel: no
        // CADisplayLink preferredFrameRateRange. When the
        // adaptive panel sat at 60Hz the 3-drawable pool
        // starved flush (~15ms, W46/W47) and swaps quantized
        // to ~60 while Java submitted ~88/s. Request 120
        // explicitly when the experiment is on; linkFps in
        // the fps line proves the panel rate actually granted.
        startDisplayLink(vsync120: config.vsync120Enabled
                         || config.fpsCap >= 120)
        tl_set_frame_cap(Int32(config.fpsCap))
        TemplateInput.shared.start(enabled: config.gamepadEnabled,
                                   preset: config.inputPreset,
                                   view: self)
        let density = Double(scale) * effScale
        let profile = DeviceProfile.compute(widthPx: fullW, heightPx: fullH,
                                            density: Double(scale))
        lastProfileLabel = profile.label
        TemplateBootLog.write(
            "template: 启动 \(config.apkPath) 渲染 \(renderW)x\(renderH) 显示 \(fullW)x\(fullH)（×\(DeviceProfile.renderScale)，density \(String(format: "%.3f", density))，屏 scale \(scale)，contentScaleFactor \(contentScale)）")
        TemplateBootLog.write(
            "template: 设备档 \(profile.label)（\(fullW)x\(fullH)px / \(scale)，\(profile.sizeClass.rawValue)，窗口 \(Int(bounds.width))x\(Int(bounds.height))pt）")

        TemplateMetalView.current = self
        for name in [UIResponder.keyboardWillChangeFrameNotification,
                     UIResponder.keyboardWillHideNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(imeKeyboardMoved(_:)),
                name: name, object: nil)
        }
        let insets = safeAreaInsets
        var insetPx = [Int32](repeating: 0, count: 4)
        insetPx[0] = Int32((insets.left * scale * CGFloat(effScale)).rounded())
        insetPx[1] = Int32((insets.top * scale * CGFloat(effScale)).rounded())
        insetPx[2] = Int32((insets.right * scale * CGFloat(effScale)).rounded())
        insetPx[3] = Int32((insets.bottom * scale * CGFloat(effScale)).rounded())
        imeInsetsPx = insetPx
        imeScale = scale * CGFloat(effScale)
        let night = traitCollection.userInterfaceStyle == .dark ? 1 : 0
        launchDate = Date()
        // 上游 TLUnityView 的同款做法：应用走静音键、与别的音频混音。
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            TemplateBootLog.write("template: 音频会话设置失败：\(error.localizedDescription)")
        }
        // W43：分包先入队，引擎在主包后加载（库/资源/dex）。
        for split in config.splitPaths {
            split.withCString { apkcontainer_java_queue_split($0) }
        }
        if !config.splitPaths.isEmpty {
            TemplateBootLog.write("template: 分包 \(config.splitPaths.count) 个")
        }
        apkcontainer_set_privilege(config.shizukuEnabled,
                                   config.rootEnabled)
        // w71: ad blocking on before guest network starts;
        // extra rules from guest Documents (editable file).
        #if ANDROID_GEEK
        TemplateLaunchConfig.applyTimeLoc(
            dataDir: config.dataDir)
        #endif
        apkcontainer_adblock_set_enabled(config.adblockEnabled)
        if config.adblockEnabled {
            let rules = config.dataDir + "/adblock-rules.txt"
            _ = rules.withCString {
                apkcontainer_adblock_load_rules($0)
            }
        }
        apkcontainer_adblock_log_proof()
        #if ANDROID_GEEK
        // Geek capture: container HTTP stack only, HTTPS
        // metadata only (see husk-tl-http.h).
        (config.dataDir + "/capture.log").withCString {
            apkcontainer_capture_set(config.captureEnabled, $0)
        }
        TemplateBootLog.write(
            "capture: enabled=\(config.captureEnabled ? 1 : 0) "
            + "scope=http-stack https=metadata src=0a894934")
        #endif
        if config.modifierEnabled {
            var writable: UInt64 = 0
            _ = apkcontainer_mod_attach(&writable)
        }
        let layerPtr = Unmanaged.passUnretained(metalLayer).toOpaque()
        let ok = config.apkPath.withCString { apk in
            config.dataDir.withCString { data in
                config.javaRoot.withCString { root in
                    config.aotDir.withCString { aot in
                        config.frameworkResPath.withCString { fwres in
                            config.logPath.withCString { log in
                                config.anglePath.withCString { angle in
                                    config.caPath.withCString { ca in
                                        config.cacertsDir.withCString { cacerts in
                                        apkcontainer_java_launch(
                                            apk, data, layerPtr,
                                            Int32(renderW), Int32(renderH),
                                            Int32(fullW), Int32(fullH),
                                            angle, ca, root, Float(density),
                                            aot, fwres, log, Int32(night),
                                            &insetPx, config.permissionsMask,
                                            cacerts, config.gpuEnabled,
                                            config.skiaEnabled,
                                            config.vsync120Enabled)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if !ok {
            TemplateBootLog.write("template: 引擎启动被拒（已在启动或参数不对）")
            onStatus?(.failed("引擎启动被拒"))
            return
        }
        if config.fpsOverlayEnabled {
            overlayEnglish = (TemplateLaunchConfig.switchJSON(
                dataDir: config.dataDir)?["language"] as? String) == "en"
            if overlayEnglish {
                perfLine = "CPU —\nDEVICE —\nMEM —\nGPU ~—"
            }
            // 原样式（W44）：右上角小标签「N FPS」，半透明黑底
            // 白字，无胶囊描边/阴影；性能占用三行同标签内。
            let label = UILabel()
            label.text = "0 FPS\n\(perfLine)"
            label.numberOfLines = 5
            label.font = .monospacedDigitSystemFont(ofSize: 11,
                                                    weight: .medium)
            label.lineBreakMode = .byClipping
            label.adjustsFontSizeToFitWidth = false
            label.textColor = .white
            label.textAlignment = .left
            label.backgroundColor = UIColor.black.withAlphaComponent(0.5)
            label.layer.cornerRadius = 6
            label.layer.masksToBounds = true
            label.isUserInteractionEnabled = false
            addSubview(label)
            fpsLabel = label
            setNeedsLayout()
        }
        // fps 采样：0.25 秒一 tick。
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    /// 性能占用采样（约 1 秒一次）。w71 CPU 做准：
    /// 总量 = task 累计 user+system 时间差 / 实测窗口
    /// （100% = 一个核，可超 100；整机% = 总量 / 核数）；
    /// 分项 = 各线程累计时间差按名分桶并归一到总量，
    /// 显示值与日志 perf: 分项同源同值。内存 =
    /// phys_footprint；GPU 无公开真实占用 API，按渲染
    /// 线程 CPU 差估算，界面标「约」。
    private func samplePerf(overlayFps: Int) {
        perfSamples += 1
        let now = Date()
        let cores = max(
            1, ProcessInfo.processInfo.activeProcessorCount)
        var cpuText = "—", deviceText = "—"
        var memText = "—", gpuText = "—"
        var cpuPct = -1, cpuDevice = -1
        var memMB = -1, gpuEst = -1
        var windowMs = 0

        func seconds(_ t: time_value_t) -> Double {
            Double(t.seconds) + Double(t.microseconds) / 1e6
        }
        // Task cumulative CPU (all threads, incl. dead ones).
        var taskCpu: Double?
        var basic = task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(
            MemoryLayout<task_basic_info_data_t>.size
                / MemoryLayout<integer_t>.size)
        let basicKr = withUnsafeMutablePointer(to: &basic) {
            ptr in
            ptr.withMemoryRebound(
                to: integer_t.self,
                capacity: Int(basicCount)) {
                task_info(mach_task_self_,
                          task_flavor_t(TASK_BASIC_INFO),
                          $0, &basicCount)
            }
        }
        // w72: task_basic_info 的 user/system 只累计已终止
        // 线程，活线程不在内——旧版拿它做总量差，渲染中也
        // 恒 0%（截图 CPU/整机/GPU 全 0 的根源）。总量 =
        // 已终止累计 + 全部活线程累计（下方枚举求和），
        // 分项与总量同源。
        var terminatedCpu: Double?
        if basicKr == KERN_SUCCESS {
            terminatedCpu = seconds(basic.user_time)
                + seconds(basic.system_time)
        }
        let dt = perfPrevDate.map {
            now.timeIntervalSince($0)
        } ?? 0

        let windowOK = dt >= 0.5 && dt <= 3.0
            && terminatedCpu != nil && perfPrevTaskCpu > 0
        var threads: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &threads, &threadCount)
            == KERN_SUCCESS, let threads {
            var liveCpu = 0.0
            var bucketDelta = [0.0, 0.0, 0.0, 0.0, 0.0]
            // javaMain, render, host, aux, other
            var glFound = false
            var topName = "-"
            var topDelta = 0.0
            var curThreadCpu: [UInt32: Double] = [:]
            for i in 0..<Int(threadCount) {
                var info = thread_basic_info_data_t()
                var infoCount = mach_msg_type_number_t(
                    MemoryLayout<thread_basic_info_data_t>.size
                        / MemoryLayout<integer_t>.size)
                let kr = withUnsafeMutablePointer(to: &info) {
                    ptr in
                    ptr.withMemoryRebound(
                        to: integer_t.self,
                        capacity: Int(infoCount)) {
                        thread_info(
                            threads[i],
                            thread_flavor_t(THREAD_BASIC_INFO),
                            $0, &infoCount)
                    }
                }
                guard kr == KERN_SUCCESS else { continue }
                let cpu = seconds(info.user_time)
                    + seconds(info.system_time)
                liveCpu += cpu
                curThreadCpu[threads[i]] = cpu
                var tname = ""
                if let pthread =
                    pthread_from_mach_thread_np(threads[i]) {
                    var name = [CChar](repeating: 0, count: 64)
                    if pthread_getname_np(
                        pthread, &name, name.count) == 0 {
                        tname = String(cString: name)
                            .lowercased()
                    }
                }
                let bucket: Int
                if tname == "main" {
                    bucket = 0
                } else if tname.contains("glthread")
                    || tname.contains("render")
                    || tname.contains("egl")
                    || tname.contains("skia")
                    || tname.contains("metal") {
                    glFound = true
                    bucket = 1
                } else if tname.contains("main-thread") {
                    bucket = 2
                } else if tname.contains("vsync")
                    || tname.contains("audio")
                    || tname.contains("timerfd")
                    || tname.contains("aaudio") {
                    bucket = 3
                } else {
                    bucket = 4
                }
                if windowOK,
                   let prev = perfPrevThreadCpu[threads[i]] {
                    let d = max(0, cpu - prev)
                    bucketDelta[bucket] += d
                    if d > topDelta {
                        topDelta = d
                        topName = tname.isEmpty
                            ? "unnamed" : tname
                    }
                }
            }
            for i in 0..<Int(threadCount) {
                mach_port_deallocate(mach_task_self_, threads[i])
            }
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: threads),
                          vm_size_t(Int(threadCount)
                              * MemoryLayout<thread_act_t>.size))
            perfPrevThreadCpu = curThreadCpu
            perfThreads = Int(threadCount)
            if let terminatedCpu {
                taskCpu = terminatedCpu + liveCpu
            }
            if windowOK, let taskCpu {
                windowMs = Int((dt * 1000).rounded())
                let delta = max(0, taskCpu - perfPrevTaskCpu)
                let rawPct = delta / dt * 100
                cpuPct = Int(rawPct.rounded())
                cpuDevice = Int(
                    (rawPct / Double(cores)).rounded())
                cpuText = "\(cpuPct)%"
                deviceText = "\(cpuDevice)%"
            }
            if windowOK, cpuPct >= 0 {
                // Buckets normalized to the task total so
                // display, buckets and cpu= agree exactly
                // (dead/new threads make raw sums drift).
                let raw = bucketDelta.map {
                    $0 / dt * 100
                }
                let rawSum = raw.reduce(0, +)
                var buckets = [0, 0, 0, 0, 0]
                if rawSum > 0.5 {
                    for i in 0..<4 {
                        buckets[i] = Int(
                            (raw[i] * Double(cpuPct) / rawSum)
                                .rounded())
                    }
                    buckets[4] = max(
                        0, cpuPct - buckets[0] - buckets[1]
                            - buckets[2] - buckets[3])
                } else {
                    buckets[4] = cpuPct
                }
                perfJavaMain = buckets[0]
                perfRender = buckets[1]
                perfHost = buckets[2]
                perfAux = buckets[3]
                perfOther = buckets[4]
                perfTop = topName.replacingOccurrences(
                    of: " ", with: "_")
                perfTopCpu = Int(
                    (topDelta / dt * 100).rounded())
                if glFound {
                    gpuEst = min(100, perfRender)
                } else {
                    let maxFps = max(1, window?.screen
                        .maximumFramesPerSecond
                        ?? UIScreen.main
                            .maximumFramesPerSecond)
                    gpuEst = min(
                        100, overlayFps * 100 / maxFps)
                }
                gpuText = "\(gpuEst)%"
            }
        }
        if let taskCpu {
            perfPrevTaskCpu = taskCpu
            perfPrevDate = now
        }

        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size
                / MemoryLayout<integer_t>.size)
        let vmKr = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self,
                                  capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if vmKr == KERN_SUCCESS {
            memMB = Int(vmInfo.phys_footprint / 1_000_000)
            memText = "\(memMB) MB"
        }

        let logNow = cpuPct >= 0
            && (perfSamples == 2 || perfSamples % 10 == 0)
        if logNow {
            TemplateBootLog.write(
                "perf: cpu=\(cpuPct) cpuDevice=\(cpuDevice) "
                + "cores=\(cores) windowMs=\(windowMs) "
                + "javaMain=\(perfJavaMain) "
                + "render=\(perfRender) host=\(perfHost) "
                + "aux=\(perfAux) other=\(perfOther) "
                + "threads=\(perfThreads) top=\(perfTop) "
                + "topCpu=\(perfTopCpu) fps=\(overlayFps) "
                + "memMB=\(memMB) gpuEst=\(gpuEst) "
                + "src=0a894934")
        }
        // Caliber on the label itself: 100% = one core,
        // device line is the whole-device share.
        // 内存口径：phys_footprint 是宿主整进程（含其他
        // 会话），标签明说，不冒充单应用占用。
        perfLine = overlayEnglish
            ? "CPU \(cpuText) (100%=1 core)\n"
                + "DEVICE \(deviceText) (\(cores) cores)\n"
                + "MEM \(memText) (host proc)\n"
                + "GPU ~\(gpuText)"
            : "CPU \(cpuText)（100%=1核）\n"
                + "整机 \(deviceText)（\(cores)核）\n"
                + "内存 \(memText)（宿主进程）\n"
                + "GPU 约\(gpuText)"
        fpsLabel?.text = "\(max(0, fpsShown)) FPS\n\(perfLine)"
        if logNow {
            TemplateBootLog.write(
                "perf-overlay: cpu=\(cpuPct) "
                + "cpuDevice=\(cpuDevice) cores=\(cores) "
                + "windowMs=\(windowMs) memMB=\(memMB) "
                + "gpuEst=\(gpuEst) samples=\(perfSamples) "
                + "src=0a894934")
        }
    }

    // MARK: - FPS 状态与结束（0.25 秒一 tick）

    private func poll() {
        tickCount += 1
        // w71: shim fallback counters into the guest log every
        // ~10 s (first hit also emits from C).
        if tickCount % 40 == 0 {
            apkcontainer_engine_shim_proof()
        }
        // W34 看门狗外部驱动（iOS 主线程）：看门狗专用线程
        // 未起/卡死、Java/GL 卡住时，本路仍能锁存降级。
        apkcontainer_java_watchdog_tick()
        let now = Date()
        let frames = apkcontainer_java_frames()
        // Re-enter recovery: returning to an existing
        // session (second entry) could sit black at 0 FPS
        // with the guest still paused / surface not
        // presenting. On inactive->active, unpause and
        // prove frames advance within 1s; if stalled,
        // kick pause/resume once to force present.
        let appActive =
            UIApplication.shared.applicationState == .active
        if firstFrameLogged, appActive, !wasAppActive {
            reenterDate = now
            reenterFrames = frames
            reenterKicked = false
            apkcontainer_java_set_paused(false)
            TemplateBootLog.write(
                "reenter: resume swaps=\(frames) src=0a894934")
        }
        wasAppActive = appActive
        if let since = reenterDate,
           now.timeIntervalSince(since) >= 1.0 {
            let advanced = frames >= reenterFrames
                ? frames - reenterFrames : 0
            if advanced > 0 {
                TemplateBootLog.write(
                    "reenter: first-frame result=ok advanced=\(advanced) src=0a894934")
                reenterDate = nil
            } else if !reenterKicked {
                reenterKicked = true
                reenterDate = now
                TemplateBootLog.write(
                    "reenter: first-frame result=stalled kick=pause-resume src=0a894934")
                apkcontainer_java_set_paused(true)
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.3) {
                    apkcontainer_java_set_paused(false)
                }
            } else {
                TemplateBootLog.write(
                    "reenter: first-frame result=black-0fps src=0a894934")
                reenterDate = nil
            }
        }
        samples.append((now, frames))
        // w71: retain 12s so swapsAgo(10) is reachable
        // (pruning at 10 deleted every age>=10 sample,
        // making the stage-3 gate dead code).
        samples.removeAll { now.timeIntervalSince($0.0) > 12 }
        // W47 fps source: apkcontainer_java_frames() counts GL
        // thread eglSwapBuffers completions (A.frames, bumped
        // after each swap in gl_main) -- not Java submits
        // (presentRate), not CADisplayLink. No clamp anywhere:
        // W45 same code showed 115. Overlay = ~1s swap rate.
        var overlayFps = 0
        if let base = samples.last(where: {
            now.timeIntervalSince($0.0) >= 1.0
        }) ?? samples.first {
            let dt = now.timeIntervalSince(base.0)
            if dt >= 0.25, frames >= base.1 {
                overlayFps = Int((Double(frames - base.1) / dt).rounded())
            }
        }
        let linkDt = now.timeIntervalSince(linkPollDate)
        if linkDt >= 1.0 {
            linkFps = Int((Double(linkTicks - linkTicksAtPoll)
                           / linkDt).rounded())
            linkTicksAtPoll = linkTicks
            linkPollDate = now
        }
        if fpsLabel != nil {
            // 性能采样节流约 1 秒一次，采样本身是几次 mach
            // 调用，不拖帧；失败显示「—」。
            if now.timeIntervalSince(perfLastSample) >= 1.0 {
                perfLastSample = now
                samplePerf(overlayFps: overlayFps)
            }
            if overlayFps != fpsShown {
                fpsShown = overlayFps
                fpsLabel?.text = "\(overlayFps) FPS\n\(perfLine)"
            }
        }

        if !firstFrameLogged, frames > 0 {
            firstFrameLogged = true
            let ms = Int(now.timeIntervalSince(launchDate) * 1000)
            TemplateBootLog.write("fps: 首帧已上屏 \(ms)ms（\(frames) 帧）")
            tl_boot_stage_set("first-frame")
            TemplateBootLog.write(
                "boot: stage=first-frame ms=\(ms) src=0a894934")
            onStatus?(.running(firstFrameMs: ms))
        }

        // 每 10 秒一条：最近 10 秒内滚动 2 秒窗口的峰值帧率。
        if tickCount % 40 == 0, tickCount > 0, samples.count >= 2 {
            var peak = 0.0
            for i in samples.indices {
                let t0 = samples[i].0
                let f0 = samples[i].1
                var j = i
                while j + 1 < samples.count,
                      samples[j + 1].0.timeIntervalSince(t0) <= 2.0 {
                    j += 1
                }
                let dt = samples[j].0.timeIntervalSince(t0)
                if dt >= 0.5 { // W44 恢复 W42 峰值口径（W43 的 1 秒窗压低峰值）
                    let fps = Double(samples[j].1 - f0) / dt
                    if fps > peak { peak = fps }
                }
            }
            if firstFrameLogged {
                // swapRate10s: mean swap rate over the sample
                // window, beside the 2s peak and the overlay's
                // 1s rate, so submit-vs-swap gaps are numeric.
                var swapRate = 0.0
                if let first = samples.last(where: {
                    now.timeIntervalSince($0.0) >= 10
                }) ?? samples.first {
                    let dt = now.timeIntervalSince(first.0)
                    if dt >= 1.0, frames >= first.1 {
                        swapRate = Double(frames - first.1) / dt
                    }
                }
                TemplateBootLog.write(
                    "fps: 滚动 2 秒峰值 \(String(format: "%.0f", peak)) "
                    + "fpsSrc=swaps fpsWindow=2s overlayFps=\(overlayFps) "
                    + "swapRate10s=\(String(format: "%.1f", swapRate)) "
                    + "swaps=\(frames) linkFps=\(linkFps) "
                    + "displayMaxFps=\(window?.screen.maximumFramesPerSecond ?? 0) "
                    + "linkRange=\(config?.vsync120Enabled == true ? "80to120" : "default") "
                    + "vsync120=\(config?.vsync120Enabled == true ? 1 : 0)")
            }
        }

        // w71 freeze self-heal (rate-based, see state vars):
        // redraw -> bring home -> restart guest, escalating only
        // while input keeps coming. Static page, no input: never.
        if frames > lastSwapFrames { lastSwapFrames = frames }
        inputDates.removeAll { now.timeIntervalSince($0) > 6 }
        let inputs6s = inputDates.count
        func swapsAgo(_ sec: Double) -> UInt? {
            guard let base = samples.last(where: {
                now.timeIntervalSince($0.0) >= sec
            }) else { return nil }
            return frames >= base.1 ? frames - base.1 : 0
        }
        let rate3 = swapsAgo(3)
        let rate2 = swapsAgo(2)
        if freezeStage > 0, let r2 = rate2, r2 >= 20 {
            TemplateBootLog.write(
                "freeze-recovered: stage=\(freezeStage) swaps=\(frames) rate2s=\(r2) src=0a894934")
            freezeStage = 0
            inputsSinceAdvance = 0
        } else if firstFrameLogged, !stopCalled,
                  UIApplication.shared.applicationState == .active,
                  let r3 = rate3, r3 < 6, inputs6s >= 2 {
            if freezeStage == 0 {
                freezeStage = 1
                freezeStageDate = now
                inputsAtStage = inputsSinceAdvance
                TemplateBootLog.write(
                    "freeze-detected: stage=1 action=redraw swaps=\(frames) rate3s=\(r3) inputs=\(inputs6s) src=0a894934")
                apkcontainer_dump_stack()
                apkcontainer_java_set_paused(true)
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.3) {
                    apkcontainer_java_set_paused(false)
                }
            } else if freezeStage == 1,
                      now.timeIntervalSince(freezeStageDate) >= 4,
                      inputsSinceAdvance > inputsAtStage,
                      (swapsAgo(6) ?? 1) == 0 {
                // Home recovery only when swaps truly
                // stopped for 6s: a slow-but-moving app
                // (rate3s<6) must not be navigated home
                // under the user's fingers (Mihon).
                freezeStage = 2
                freezeStageDate = now
                inputsAtStage = inputsSinceAdvance
                TemplateBootLog.write(
                    "freeze-detected: stage=2 action=home swaps=\(frames) rate3s=\(r3) inputs=\(inputs6s) src=0a894934")
                apkcontainer_dump_stack()
                apkcontainer_bring_home()
            } else if freezeStage == 2,
                      now.timeIntervalSince(freezeStageDate) >= 4,
                      inputsSinceAdvance > inputsAtStage,
                      (swapsAgo(10) ?? 1) == 0,
                      !freezeRestartSent {
                // w71: restart only when swaps truly stopped
                // for 10s. A static page answering back
                // swipes (swaps still creeping) was restarted
                // in-process, then died on Koin re-start.
                freezeStage = 3
                freezeRestartSent = true
                TemplateBootLog.write(
                    "freeze-detected: stage=3 action=restart swaps=\(frames) rate3s=\(r3) inputs=\(inputs6s) src=0a894934")
                apkcontainer_dump_stack()
                stopCalled = true
                pollTimer?.invalidate()
                pollTimer = nil
                displayLink?.invalidate()
                displayLink = nil
                let status = onStatus
                DispatchQueue.global(qos: .userInitiated).async {
                    apkcontainer_java_stop()
                    DispatchQueue.main.async {
                        status?(.freezeRestart)
                    }
                }
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 4) {
                    status?(.ended)
                }
            }
        }

        switch apkcontainer_java_state() {
        case Int32(APK_JAVA_FAILED):
            if !failureLogged {
                failureLogged = true
                TemplateBootLog.write("template: 引擎启动失败（见上文 java: 行）")
                onStatus?(.failed("引擎启动失败"))
            }
        case Int32(APK_JAVA_ENDED):
            if !firstFrameLogged {
                // 首帧前结束：宽限 6 tick（3 秒）再判（3.1.6 已验证的数值，
                // 防首帧前 ended 瞬时误判）。
                endedGraceTicks += 1
                if endedGraceTicks >= 12, !failureLogged { // 0.25s一tick仍3秒
                    failureLogged = true
                    TemplateBootLog.write("ended: reason=crash-before-frame swaps=\(apkcontainer_java_frames()) src=0a894934")
                    TemplateBootLog.write("template: 启动失败：首帧前应用已结束（宽限 3 秒）")
                    finishEngine()
                    onStatus?(.failed("首帧前应用已结束"))
                }
            } else if !stopCalled {
                TemplateBootLog.write("ended: reason=guest-exit swaps=\(apkcontainer_java_frames()) src=0a894934")
                TemplateBootLog.write("template: 应用已结束")
                finishEngine()
                onStatus?(.ended)
            }
        default:
            break
        }
    }

    /// 应用结束后收尾一次（join 线程、复位会话）；进程本身留给宿主关。
    private func finishEngine() {
        stopCalled = true
        displayLink?.invalidate()
        displayLink = nil
        pollTimer?.invalidate()
        pollTimer = nil
        apkcontainer_java_stop()
    }

    // MARK: - 尺寸变了：重算设备档并记日志（引擎表面不动）

    // MARK: - 触摸 → 表面像素（上游 TLUnityView 的同款映射）

    private func id(for touch: UITouch) -> Int32 {
        let key = ObjectIdentifier(touch)
        if let existing = pointers[key] { return existing }
        var next: Int32 = 0
        while pointers.values.contains(next) { next += 1 }
        pointers[key] = next
        return next
    }

    private func sendPoint(phase: Int32, pid: Int32, point: CGPoint) {
        guard renderSize.width > 0, bounds.width > 0, bounds.height > 0 else { return }
        let x = Float(point.x / bounds.width * renderSize.width)
        let y = Float(point.y / bounds.height * renderSize.height)
        tl_javaapp_touch(phase, pid, x, y)
    }

    private func send(_ touches: Set<UITouch>, phase: Int32) {
        guard renderSize.width > 0, bounds.width > 0, bounds.height > 0 else { return }
        for t in touches {
            let p = t.location(in: self)
            let pid = id(for: t)
            sendPoint(phase: phase, pid: pid, point: p)
            if phase == 2 || phase == 3 { pointers[ObjectIdentifier(t)] = nil }
        }
    }

    /// W4：左划返回。4.0.0 模板没有 LaunchController（W1/W2 的模板是
    /// TemplateMetalView），back() 就长在这里：应用跑起来（首帧已上屏）
    /// 才发 BACK，未运行的快划忽略；发完记一行进 container_boot.log。
    /// W21：触感不在这里发——Java 层分发完 BACK 后按结果震
    /// （真实返回中震、根页面被吞轻震，见 back-guard overlay）。
    private var backHintLabel: UILabel?
    private var backHintHide: DispatchWorkItem?

    /// Triple stay-swipe exit hint (count 1/2), light + brief.
    func showBackHint(count: Int) {
        guard Self.tripleExitEnabled else {
            TemplateBootLog.write(
                "back: hint count=\(count) "
                + "tripleExit=0 src=0a894934")
            return
        }
        let en = config.flatMap {
            TemplateLaunchConfig.switchJSON(dataDir: $0.dataDir)
        }?["language"] as? String == "en"
        let text = count >= 2
            ? (en ? "Swipe once more to exit" : "再划一次退出")
            : (en ? "Swipe twice more to exit" : "再划两次退出")
        TemplateBootLog.write(
            "back: hint count=\(count) src=0a894934")
        let label = backHintLabel ?? {
            let l = UILabel()
            l.font = .systemFont(ofSize: 13, weight: .medium)
            l.textColor = .white
            l.textAlignment = .center
            l.backgroundColor = UIColor.black
                .withAlphaComponent(0.55)
            l.layer.cornerRadius = 14
            l.layer.masksToBounds = true
            l.isUserInteractionEnabled = false
            addSubview(l)
            backHintLabel = l
            return l
        }()
        label.text = text
        label.sizeToFit()
        label.frame = CGRect(
            x: (bounds.width - label.frame.width - 28) / 2,
            y: bounds.height - safeAreaInsets.bottom - 64,
            width: label.frame.width + 28, height: 28)
        label.isHidden = false
        bringSubviewToFront(label)
        backHintHide?.cancel()
        let hide = DispatchWorkItem { [weak label] in
            label?.isHidden = true
        }
        backHintHide = hide
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1.2, execute: hide)
    }

    /// Third stay swipe: leave the guest session to Gnoix.
    func exitToGnoix() {
        backHintLabel?.isHidden = true
        apkcontainerExitToGnoix()
    }

    private func back(diagnostic: String) {
        inputsSinceAdvance += 1
        inputDates.append(Date())
        guard firstFrameLogged else {
            TemplateBootLog.write("back: 左划返回，应用未运行，已忽略（\(diagnostic)）")
            return
        }
        apkcontainer_back()
        TemplateBootLog.write("back: 左划返回，已发 BACK（\(diagnostic)）")
    }

    // MARK: - surface 尺寸同步与判据

    private var surfaceSyncWork: DispatchWorkItem?

    func scheduleSurfaceSync(reason: String) {
        surfaceSyncWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.syncSurface(reason: reason)
        }
        surfaceSyncWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.35, execute: work)
    }

    /// drawable/contentsScale/引擎 display 尺寸跟上当前
    /// bounds（原点恒 0,0、transform 恒 identity）；渲染
    /// 尺寸不变，GL 四边形拉伸铺满窗口。
    func syncSurface(reason: String) {
        guard launched, bounds.width > 0, bounds.height > 0
        else { return }
        if !transform.isIdentity { transform = .identity }
        if layer.cornerRadius != 0 { layer.cornerRadius = 0 }
        if layer.borderWidth != 0 { layer.borderWidth = 0 }
        let scale = window?.windowScene?.screen.scale
            ?? UIScreen.main.scale
        let fullW = Int((bounds.width * scale).rounded())
        let fullH = Int((bounds.height * scale).rounded())
        metalLayer.contentsScale = scale
        if Int(metalLayer.drawableSize.width) != fullW
            || Int(metalLayer.drawableSize.height) != fullH {
            metalLayer.drawableSize = CGSize(
                width: fullW, height: fullH)
        }
        apkcontainer_java_set_display_size(
            Int32(fullW), Int32(fullH))
        launchBounds = bounds.size
        setNeedsLayout()
        logSurface(reason: reason)
    }

    /// 一行判据：drawable 应等于 window(pt) x scale，
    /// origin 应为 0,0（全屏时），transform 应为 1。
    func logSurface(reason: String) {
        let scale = window?.windowScene?.screen.scale
            ?? UIScreen.main.scale
        let dw = Int(metalLayer.drawableSize.width)
        let dh = Int(metalLayer.drawableSize.height)
        let expectW = Int((bounds.width * scale).rounded())
        let expectH = Int((bounds.height * scale).rounded())
        let origin = window.map {
            convert(bounds, to: $0).origin
        } ?? .zero
        let ok = abs(dw - expectW) <= 1
            && abs(dh - expectH) <= 1
            && transform.isIdentity
        TemplateBootLog.write(
            "surface: reason=\(reason) w=\(dw) h=\(dh) "
            + "scale=\(String(format: "%.2f", scale)) "
            + "origin=\(Int(origin.x.rounded())),"
            + "\(Int(origin.y.rounded())) "
            + "window=\(Int(bounds.width.rounded()))x"
            + "\(Int(bounds.height.rounded())) "
            + "render=\(Int(renderSize.width))x"
            + "\(Int(renderSize.height)) "
            + "fullscreen=\(isFullscreen ? 1 : 0) "
            + "result=\(ok ? "ok" : "mismatch") src=0a894934")
    }

    // MARK: - 左边缘右划返回（W4 接线、W20 再放宽、W21 振动反馈，分类器见 TemplateBackGesture）

    private func replayBuffered(_ tracker: TemplateEdgeBackTracker,
                                 pid: Int32) {
        for event in tracker.buffered {
            sendPoint(phase: event.phase, pid: pid, point: event.point)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        inputsSinceAdvance += 1
        inputDates.append(Date())
        for t in touches {
            let p = t.location(in: self)
            if p.x <= TemplateEdgeBackTracker.edgeX {
                // 边缘起点：先建分类器、缓冲 down，等分类后再发。
                // 指针 id 现在就占上，补发时与后续事件用同一个。
                // W21：只预热触感发生器，此时不震。
                apkcontainer_haptic_prepare()
                _ = id(for: t)
                edgeTrackers[ObjectIdentifier(t)] =
                    TemplateEdgeBackTracker(startPoint: p)
            } else {
                send([t], phase: 0)
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            guard let tracker = edgeTrackers[key] else {
                send([t], phase: 1)
                continue
            }
            if tracker.decidedDrag {
                send([t], phase: 1)
                continue
            }
            let p = t.location(in: self)
            if tracker.update(to: p) {
                // 逃逸成拖动：按序补发缓冲的 down/move，之后照常立即发。
                replayBuffered(tracker, pid: id(for: t))
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            guard let tracker = edgeTrackers[key] else {
                send([t], phase: 2)
                continue
            }
            edgeTrackers[key] = nil
            let pid = id(for: t)
            let p = t.location(in: self)
            let dx = p.x - tracker.startPoint.x
            let dy = p.y - tracker.startPoint.y
            let ms = Int(Date().timeIntervalSince(tracker.startTime) * 1000)
            let diagnostic = "x0=\(Int(tracker.startPoint.x))pt dx=\(Int(dx))pt dy=\(Int(dy))pt 耗时=\(ms)ms"
            switch tracker.finish(at: p) {
            case .back:
                // 快划：只发 BACK，缓冲的指针事件全部丢弃。
                pointers[key] = nil
                back(diagnostic: diagnostic)
            case .tap:
                // 边缘轻点：补发缓冲的 down，再发 up。
                replayBuffered(tracker, pid: pid)
                sendPoint(phase: 2, pid: pid, point: p)
                pointers[key] = nil
            case .drag:
                // W20/W21：接近返回距离或已明确逃逸时记诊断，含起点、
                // dx/dy、耗时与原因；下次日志直接看出是慢、长、斜，
                // 还是根本没进分类器（宿主 overlay 抢边缘触摸）。
                if dx >= TemplateEdgeBackTracker.minDistance
                    || (tracker.escapeReason != nil && dx >= 12) {
                    let reason = tracker.escapeReason ?? "unknown"
                    TemplateBootLog.write(
                        "back: 左边缘划未触发返回（\(diagnostic) reason=\(reason)），按拖动处理")
                }
                // 判过 drag 的缓冲已在 move 里补发过，这里只发 up；
                // 万一没经过 move（理论上到不了），再补发一次保底。
                if !tracker.decidedDrag {
                    replayBuffered(tracker, pid: pid)
                }
                sendPoint(phase: 2, pid: pid, point: p)
                pointers[key] = nil
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            if let tracker = edgeTrackers[key] {
                edgeTrackers[key] = nil
                let pid = id(for: t)
                replayBuffered(tracker, pid: pid)
                sendPoint(phase: 3, pid: pid, point: t.location(in: self))
                pointers[key] = nil
            } else {
                send([t], phase: 3)
            }
        }
    }
}

/// W47: C show_keyboard callback entry (weak in plugin).
@_cdecl("apkcontainer_ime_request")
func apkcontainerImeRequest(_ show: Int32, _ inputType: Int32,
                            _ imeOptions: Int32) {
    if let view = TemplateMetalView.current {
        view.imeRequest(show: show != 0, inputType: inputType,
                        imeOptions: imeOptions)
    } else {
        TemplateBootLog.write(
            "ime: \(show != 0 ? "show" : "hide") 无视图 firstResponder=0")
    }
}

/// w71 exit to Gnoix. Root cause of the w63-w71 failure:
/// exitToGnoix opened the bare "gnoix://" URL. In multitask
/// the guest runs in the host process; the host URL router
/// has no route for an empty host (handleLaunchURL only
/// takes launch/open-url hosts, isHostOnlyURL likewise), so
/// the URL was forwarded to the guest scene delegate and
/// nothing visibly happened -- open() even reported ok=1.
/// Correct paths, in order:
/// 1. Multitask (bridge has a live session): host bridge
///    minimizeAllSessions() -- the documented "tap home:
///    minimize all multitask windows, back to Gnoix home".
///    Proof: focusedSessionUUID must clear afterwards.
/// 2. Classic single-task (no live session): write the
///    launch handoff with selected="ui" (host main treats
///    "ui" as host UI) and relaunch direct, the same
///    channel ClassicLauncher uses in reverse.
/// 3. Last resort: open gnoix://ui (documented return URL).
/// Never relaunch while a multitask session is live: the
/// relaunch fallback self-kills, which would take the
/// whole host process (and every session) down.
func apkcontainerExitToGnoix(logExit: Bool = true) {
    if logExit {
        TemplateBootLog.write("back: level=exit count=3 src=0a894934")
    }
    let bridge: NSObject? = {
        guard let cls = NSClassFromString("GnoixMultitaskBridge")
                as? NSObject.Type,
              cls.responds(to: NSSelectorFromString("shared"))
        else { return nil }
        return cls.perform(NSSelectorFromString("shared"))?
            .takeUnretainedValue() as? NSObject
    }()
    if let bridge,
       bridge.responds(to: NSSelectorFromString("isActive")),
       bridge.responds(
           to: NSSelectorFromString("minimizeAllSessions")),
       (bridge.value(forKey: "isActive") as? Bool) == true {
        bridge.perform(
            NSSelectorFromString("minimizeAllSessions"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let focused = bridge.responds(
                to: NSSelectorFromString("focusedSessionUUID"))
                ? bridge.value(forKey: "focusedSessionUUID")
                    as? String
                : nil
            if focused == nil {
                TemplateBootLog.write(
                    "back: exit-open ok=1 "
                    + "reason=bridge-minimize src=0a894934")
                TemplateBootLog.write(
                    "back: exit-closed ok=1 "
                    + "reason=bridge-minimize src=0a894934")
            } else {
                bridge.perform(NSSelectorFromString(
                    "minimizeAllSessions"))
                TemplateBootLog.write(
                    "back: exit-open ok=0 "
                    + "reason=bridge-minimize-still-focused "
                    + "src=0a894934")
                TemplateBootLog.write(
                    "back: exit-closed ok=0 "
                    + "reason=bridge-minimize-still-focused "
                    + "src=0a894934")
            }
        }
        return
    }
    apkcontainer_host_write_handoff("ui", "", false, true)
    if apkcontainer_host_relaunch_direct() {
        TemplateBootLog.write(
            "back: exit-open ok=1 reason=classic-ui src=0a894934")
        return
    }
    if let url = URL(string: "gnoix://ui") {
        UIApplication.shared.open(url, options: [:]) { ok in
            TemplateBootLog.write(
                "back: exit-open ok=\(ok ? 1 : 0) "
                + "reason=url-ui src=0a894934")
        }
    } else {
        TemplateBootLog.write(
            "back: exit-open ok=0 reason=no-route src=0a894934")
    }
}
