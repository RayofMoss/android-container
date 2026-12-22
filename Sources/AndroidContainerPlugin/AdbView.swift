#if ANDROID_GEEK
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// AdbView — w72 容器内 adb（甲壳虫 ADB 高级版功能面自研，界面逻辑
// 参考，不抄素材/代码）。五页：终端/应用/文件/设备/日志。
// 只在容器沙箱内：不开放电脑连入，不碰 iOS 系统/其他应用。
// install/uninstall 走现有安装链（含签名/应用锁验证）；
// shell 权限与 Root/Shizuku 开关联动，关时受限明说；
// 不支持的命令明确提示，不假装。判据行 adb: cmd= result=
// 写 NSLog + Logs/adb.log（真实执行计数）。

enum AdbSandbox {
    static var root: URL {
        let dir = PluginHome.directory
            .appendingPathComponent("adb-sandbox", isDirectory: true)
        for sub in ["sdcard/Download", "sdcard/DCIM", "tmp"] {
            try? FileManager.default.createDirectory(
                at: dir.appendingPathComponent(sub),
                withIntermediateDirectories: true)
        }
        return dir
    }

    /// Android 路径 → 沙箱 URL。映射外/穿越返回 nil。
    /// /sdcard、/storage/emulated/0 → 沙箱 sdcard；
    /// /data/local/tmp → 沙箱 tmp；
    /// /data/data/<包名>、/data/user/0/<包名> → 该客 Documents
    /// （调用方另判 Root/Shizuku 权限）。
    static func resolve(_ androidPath: String, cwd: String,
                        registry: AppRegistry) -> URL? {
        var path = androidPath
        if !path.hasPrefix("/") {
            path = cwd.hasSuffix("/")
                ? cwd + path : cwd + "/" + path
        }
        // 规范化 . / ..（只在 Android 路径层，越根即拒）
        var parts: [String] = []
        for comp in path.split(separator: "/") {
            if comp == "." { continue }
            if comp == ".." {
                if parts.isEmpty { return nil }
                parts.removeLast()
            } else {
                parts.append(String(comp))
            }
        }
        let fm = FileManager.default
        func under(_ base: URL, _ rest: [String]) -> URL? {
            var url = base
            for r in rest { url.appendPathComponent(r) }
            let std = url.standardizedFileURL.path
            let baseStd = base.standardizedFileURL.path
            guard std == baseStd
                    || std.hasPrefix(baseStd + "/") else {
                return nil
            }
            // 符号链接逃逸也拒
            let resolved = url.resolvingSymlinksInPath().path
            let baseResolved = base.resolvingSymlinksInPath().path
            if fm.fileExists(atPath: url.path),
               !(resolved == baseResolved
                 || resolved.hasPrefix(baseResolved + "/")) {
                return nil
            }
            return url
        }
        if parts.first == "sdcard" {
            return under(root.appendingPathComponent("sdcard"),
                         Array(parts.dropFirst()))
        }
        if parts.count >= 3, parts[0] == "storage",
           parts[1] == "emulated", parts[2] == "0" {
            return under(root.appendingPathComponent("sdcard"),
                         Array(parts.dropFirst(3)))
        }
        if parts.count >= 3, parts[0] == "data",
           parts[1] == "local", parts[2] == "tmp" {
            return under(root.appendingPathComponent("tmp"),
                         Array(parts.dropFirst(3)))
        }
        let pkgIndex: Int?
        if parts.count >= 3, parts[0] == "data",
           parts[1] == "data" {
            pkgIndex = 2
        } else if parts.count >= 4, parts[0] == "data",
                  parts[1] == "user", parts[2] == "0" {
            pkgIndex = 3
        } else {
            pkgIndex = nil
        }
        if let i = pkgIndex, parts.count > i,
           let app = registry.record(for: parts[i]),
           let docs = PermissionFile.documentsDirectory(for: app) {
            return under(docs, Array(parts.dropFirst(i + 1)))
        }
        return nil
    }

    static func isAppDataPath(_ androidPath: String) -> Bool {
        androidPath.hasPrefix("/data/data/")
            || androidPath.hasPrefix("/data/user/0/")
    }

    static func isWritableArea(_ androidPath: String) -> Bool {
        androidPath.hasPrefix("/sdcard")
            || androidPath.hasPrefix("/storage/emulated/0")
            || androidPath.hasPrefix("/data/local/tmp")
    }
}

enum AdbLog {
    private static var count = 0
    static func noteRaw(_ body: String) {
        count += 1
        let line = "adb: \(body) total=\(count) src=0a894934"
        NSLog("apkcontainer %@", line)
        let url = PluginHome.logsDirectory
            .appendingPathComponent("adb.log")
        let text = "[\(ISO8601DateFormatter().string(from: Date()))] "
            + line + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            try? h.seekToEnd()
            try? h.write(contentsOf: Data(text.utf8))
            try? h.close()
        } else {
            try? text.write(to: url, atomically: true,
                            encoding: .utf8)
        }
    }
    static func note(cmd: String, ok: Bool,
                     target: String = "local") {
        count += 1
        let line = "adb: cmd=\(cmd) target=\(target)"
            + " result=\(ok ? "ok" : "fail")"
            + " total=\(count) src=0a894934"
        NSLog("apkcontainer %@", line)
        let url = PluginHome.logsDirectory
            .appendingPathComponent("adb.log")
        let text = "[\(ISO8601DateFormatter().string(from: Date()))] "
            + line + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            try? h.seekToEnd()
            try? h.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }
}

struct AdbView: View {
    @ObservedObject var registry: AppRegistry
    var initialTab: Int = 0
    @ObservedObject private var language = LanguageStore.shared
    @State private var tab: Int

    init(registry: AppRegistry, initialTab: Int = 0) {
        _registry = ObservedObject(wrappedValue: registry)
        self.initialTab = initialTab
        _tab = State(initialValue: initialTab)
    }
    @State private var pendingVerify: (() -> Void)?
    @State private var showVerify = false
    @ObservedObject private var remote = AdbRemoteStore.shared
    @State private var useRemote = false

    var body: some View {
        VStack(spacing: 0) {
            targetBar
            tabs
        }
        .navigationTitle("ADB")
        .navigationBarTitleDisplayMode(.inline)
        .acPage()
        .sheet(isPresented: $showVerify) {
            AppLockVerifyView(registry: registry) {
                let action = pendingVerify
                pendingVerify = nil
                action?()
            }
        }
    }

    /// 目标选择：本地沙箱 / 远程设备（真 adb 协议）。
    private var targetBar: some View {
        VStack(spacing: 10) {
            Picker("", selection: $useRemote) {
                Text(T("本地沙箱")).tag(false)
                Text(T("远程设备")).tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: useRemote) { _ in
                AdbEngine.useRemote = useRemote
            }
            if useRemote {
                HStack(spacing: 8) {
                    TextField("192.168.1.10", text: $remote.host)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                    TextField("5555", text: $remote.port)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.numberPad)
                        .frame(width: 76)
                    if remote.connected {
                        Button(T("断开")) { remote.disconnect() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    } else {
                        Button(T("连接")) { remote.connect() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                HStack(spacing: 8) {
                    TextField(T("配对端口"), text: $remote.pairPort)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.numberPad)
                    TextField(T("6 位配对码"),
                              text: $remote.pairCode)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.numberPad)
                    Button(T("配对")) { remote.pair() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(remote.pairing)
                }
                if !remote.paired.isEmpty {
                    HStack(spacing: 8) {
                        Text(T("已配对") + ": "
                             + remote.paired.map(\.host)
                                .joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(T("忘记")) {
                            if let d = remote.paired.first {
                                remote.forgetPaired(d)
                            }
                        }
                        .font(.caption)
                    }
                }
                HStack(spacing: 6) {
                    Circle()
                        .fill(remote.connected
                              ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text(remote.status.isEmpty
                         ? T("同 WiFi：先配对，再填连接端口连接；5555 也可直连")
                         : remote.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(12)
        .acCard(radius: 16)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            AdbTerminalView(registry: registry,
                            gate: gate)
                .tabItem {
                    Label(T("终端"), systemImage: "terminal.fill")
                }
                .tag(0)
            AdbAppsView(registry: registry, gate: gate)
                .tabItem {
                    Label(T("应用"), systemImage: "square.grid.2x2.fill")
                }
                .tag(1)
            AdbFilesView(registry: registry)
                .tabItem {
                    Label(T("文件"), systemImage: "folder.fill")
                }
                .tag(2)
            AdbDeviceView(registry: registry)
                .tabItem {
                    Label(T("设备"), systemImage: "iphone")
                }
                .tag(3)
            AdbLogView(registry: registry, gate: gate)
                .tabItem {
                    Label(T("日志"), systemImage: "doc.text.fill")
                }
                .tag(4)
        }
    }

    /// 被锁应用的敏感操作先验证（与设置页同口径）。
    private func gate(_ app: InstalledApp?,
                      _ action: @escaping () -> Void) {
        if app?.locked == true {
            pendingVerify = action
            showVerify = true
        } else {
            action()
        }
    }
}

typealias AdbGate = (InstalledApp?, @escaping () -> Void) -> Void

// MARK: - 终端

struct AdbTerminalView: View {
    @ObservedObject var registry: AppRegistry
    var gate: AdbGate
    @State private var input = ""
    @State private var outputs: [[String]] = [[], [], []]
    @State private var session = 0
    @State private var cwd = "/sdcard"
    private var output: [String] { outputs[session] }
    @State private var busy = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $session) {
                Text(T("会话") + " 1").tag(0)
                Text(T("会话") + " 2").tag(1)
                Text(T("会话") + " 3").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(quickCommands, id: \.0) { q in
                        Button(q.0) {
                            input = q.1
                            run()
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ACTheme.accent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(ACTheme.accentSoft,
                                    in: Capsule())
                        .overlay(Capsule().strokeBorder(
                            ACTheme.hairline, lineWidth: 1))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(output.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                        .id("adb-tail")
                }
                .onChange(of: output.count) { _ in
                    proxy.scrollTo("adb-tail", anchor: .bottom)
                }
            }
            .background(ACTheme.cardBackground,
                        in: RoundedRectangle(
                            cornerRadius: 16,
                            style: .continuous))
            .overlay(RoundedRectangle(
                cornerRadius: 16, style: .continuous)
                .strokeBorder(ACTheme.hairline,
                              lineWidth: 1))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            HStack(spacing: 8) {
                TextField("adb shell …", text: $input)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focused)
                    .onSubmit { run() }
                Button(T("执行")) { run() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(busy || input.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
        .onAppear {
            if output.isEmpty {
                outputs[session] = [
                    T("容器内 adb，沙箱范围。输入 help 看命令"),
                    "adb devices / shell / install / logcat …",
                ]
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                focused = true
            }
        }
    }

    private var quickCommands: [(String, String)] {
        [(T("设备"), "devices"),
         (T("应用列表"), "pm list packages"),
         ("getprop", "getprop"),
         (T("进程"), "shell ps -A"),
         ("top", "shell top"),
         (T("电量"), "shell dumpsys battery"),
         (T("内存"), "shell dumpsys meminfo"),
         (T("存储"), "shell df -h"),
         (T("分辨率"), "shell wm size"),
         ("DPI", "shell wm density"),
         (T("动画缩放"), "shell settings get global window_animation_scale"),
         (T("服务"), "shell service list"),
         ("logcat", "logcat"),
         (T("帮助"), "help")]
    }

    private func print(_ s: String) {
        outputs[session].append(s)
        if outputs[session].count > 600 {
            outputs[session].removeFirst(
                outputs[session].count - 600)
        }
    }

    private func run() {
        let line = input.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        input = ""
        print("$ \(line)")
        AdbEngine.run(line, cwd: $cwd, registry: registry,
                      gate: gate, print: print,
                      setBusy: { busy = $0 })
    }
}

// MARK: - 命令引擎

@MainActor
enum AdbEngine {
    static func tokens(_ line: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var quote: Character?
        for ch in line {
            if let q = quote {
                if ch == q { quote = nil } else { cur.append(ch) }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == " " || ch == "\t" {
                if !cur.isEmpty { out.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static var useRemote = false
    static var rootOn: Bool { PluginSettings.rootEnabled }
    static var shizukuOn: Bool { PluginSettings.shizukuEnabled }
    static var privileged: Bool { rootOn || shizukuOn }

    static func run(_ line: String, cwd: Binding<String>,
                    registry: AppRegistry, gate: AdbGate,
                    print: @escaping (String) -> Void,
                    setBusy: @escaping (Bool) -> Void) {
        var args = tokens(line)
        if args.first == "adb" { args.removeFirst() }
        guard let cmd = args.first else { return }
        let rest = Array(args.dropFirst())
        func done(_ ok: Bool) {
            AdbLog.note(cmd: cmd, ok: ok,
                        target: useRemote ? "remote" : "local")
        }
        if useRemote {
            remoteRun(cmd: cmd, rest: rest, cwd: cwd.wrappedValue,
                      registry: registry, print: print,
                      setBusy: setBusy, done: done)
            return
        }
        switch cmd {
        case "help", "--help", "-h":
            print("""
            devices  shell <命令>  install <路径>  uninstall <包名>
            logcat [包名]  push <本地> <远程>  pull <远程> <本地>
            getprop [键]  pm list packages  am start -n <包名>
            shell: ls cat echo pwd cd mkdir rm cp mv id su getprop pm am
              ps top df dumpsys <battery|meminfo|package|activity|window>
              settings <get|put|list> <global|system|secure> <键> [值]
              wm <size|density> [值|reset]  service list  cmd <服务>
              screencap -p <路径>（宿主窗口，存沙箱）
            远程设备：切到远程后同命令走真 adb 协议。
            """)
            done(true)
        case "version":
            print("Android Debug Bridge (container) 1.0.1")
            done(true)
        case "devices":
            print("List of devices attached")
            print("androidcontainer\tdevice")
            done(true)
        case "getprop":
            print(getprop(rest.first))
            done(true)
        case "shell":
            if rest.isEmpty {
                print(T("用法：adb shell <命令>"))
                done(false)
            } else {
                let ok = shell(rest, cwd: cwd, registry: registry,
                               gate: gate, print: print,
                               setBusy: setBusy)
                done(ok)
            }
        case "install":
            install(rest, cwd: cwd.wrappedValue,
                    registry: registry, gate: gate,
                    print: print, setBusy: setBusy) { ok in
                AdbLog.note(cmd: "install", ok: ok)
            }
        case "uninstall":
            guard let pkg = rest.first,
                  let app = registry.record(for: pkg) else {
                print(T("没这个应用"))
                done(false)
                return
            }
            gate(app) {
                do {
                    if MultitaskLauncher.isRunning(
                        dataUUID: app.dataUUID) {
                        MultitaskLauncher.terminate(
                            dataUUID: app.dataUUID)
                    }
                    try registry.uninstall(app)
                    print("Success")
                    AdbLog.note(cmd: "uninstall", ok: true)
                } catch {
                    print(T("卸载失败，请重试"))
                    AdbLog.note(cmd: "uninstall", ok: false)
                }
            }
        case "logcat":
            logcat(rest, registry: registry, gate: gate,
                   print: print)
            done(true)
        case "push", "pull":
            let ok = copyFile(cmd: cmd, rest: rest,
                              cwd: cwd.wrappedValue,
                              registry: registry, print: print)
            done(ok)
        case "pm":
            done(pm(rest, registry: registry, gate: gate,
                    print: print, setBusy: setBusy,
                    cwd: cwd.wrappedValue))
        case "am":
            done(am(rest, registry: registry, gate: gate,
                    print: print))
        case "connect", "tcpip", "pair", "reboot", "sideload",
             "forward", "reverse", "root", "remount", "backup",
             "restore", "bugreport", "keygen":
            print(T("不支持：不开放电脑连入，只在容器内用"))
            done(false)
        default:
            print(T("不支持的命令：") + cmd)
            done(false)
        }
    }

    static func getprop(_ key: String?) -> String {
        let props: [String: String] = [
            "ro.build.version.sdk": "34",
            "ro.build.version.release": "14",
            "ro.product.model": UIDevice.current.model,
            "ro.product.manufacturer": "Apple",
            "ro.product.cpu.abi": "arm64-v8a",
            "ro.build.type": rootOn ? "userdebug" : "user",
            "ro.debuggable": rootOn ? "1" : "0",
            "sys.boot_completed": "1",
            "ro.product.brand": "Apple",
            "ro.product.device": UIDevice.current.model,
            "ro.hardware": "arm64",
            "ro.build.id": "androidcontainer-1.0.1",
            "ro.build.fingerprint":
                "androidcontainer/1.0.1/arm64:user/release-keys",
            "ro.sf.lcd_density":
                "\(AdbLocalState.densityDpi)",
            "persist.sys.timezone":
                TimeZone.current.identifier,
            "ro.boot.hardware": "container",
        ]
        if let key { return props[key] ?? "" }
        return props.sorted { $0.key < $1.key }
            .map { "[\($0.key)]: [\($0.value)]" }
            .joined(separator: "\n")
    }

    // MARK: shell

    static func shell(_ args: [String], cwd: Binding<String>,
                      registry: AppRegistry, gate: AdbGate,
                      print: @escaping (String) -> Void,
                      setBusy: @escaping (Bool) -> Void) -> Bool {
        guard let cmd = args.first else { return false }
        let rest = Array(args.dropFirst())
        let fm = FileManager.default
        func resolve(_ p: String) -> URL? {
            AdbSandbox.resolve(p, cwd: cwd.wrappedValue,
                               registry: registry)
        }
        func checkRead(_ p: String) -> Bool {
            if AdbSandbox.isAppDataPath(p) && !privileged {
                print(T("权限受限：开 Root 或 Shizuku 再试"))
                return false
            }
            return true
        }
        func checkWrite(_ p: String) -> Bool {
            if AdbSandbox.isWritableArea(p) { return true }
            if rootOn { return true }
            print(T("权限受限：开 Root 再试"))
            return false
        }
        switch cmd {
        case "pwd":
            print(cwd.wrappedValue)
            return true
        case "cd":
            let target = rest.first ?? "/sdcard"
            guard checkRead(target), let url = resolve(target),
                  fm.fileExists(atPath: url.path) else {
                print(T("没这个目录"))
                return false
            }
            cwd.wrappedValue = target.hasPrefix("/")
                ? target
                : cwd.wrappedValue + "/" + target
            return true
        case "ls":
            let target = rest.first { !$0.hasPrefix("-") }
                ?? cwd.wrappedValue
            guard checkRead(target), let url = resolve(target)
            else {
                print(T("路径不在沙箱内"))
                return false
            }
            let names = (try? fm.contentsOfDirectory(
                atPath: url.path)) ?? []
            print(names.sorted().joined(separator: "  "))
            return true
        case "cat":
            guard let target = rest.first, checkRead(target),
                  let url = resolve(target),
                  let data = try? Data(contentsOf: url) else {
                print(T("读不到"))
                return false
            }
            print(String(data: data.prefix(20000),
                         encoding: .utf8)
                  ?? T("二进制文件"))
            return true
        case "echo":
            // echo 文本 > 路径（沙箱内写文件）
            if let gt = rest.firstIndex(of: ">"),
               gt + 1 < rest.count {
                let text = rest[..<gt].joined(separator: " ")
                let target = rest[gt + 1]
                guard checkWrite(target),
                      let url = resolve(target) else {
                    print(T("路径不在沙箱内"))
                    return false
                }
                do {
                    try Data((text + "\n").utf8)
                        .write(to: url, options: .atomic)
                    return true
                } catch {
                    print(T("写失败"))
                    return false
                }
            }
            print(rest.joined(separator: " "))
            return true
        case "mkdir":
            guard let target = rest.first { !$0.hasPrefix("-") },
                  checkWrite(target), let url = resolve(target)
            else {
                print(T("路径不在沙箱内"))
                return false
            }
            do {
                try fm.createDirectory(at: url,
                                       withIntermediateDirectories: true)
                return true
            } catch {
                print(T("建目录失败"))
                return false
            }
        case "rm":
            let targets = rest.filter { !$0.hasPrefix("-") }
            guard !targets.isEmpty else { return false }
            var ok = true
            for target in targets {
                guard checkWrite(target),
                      let url = resolve(target),
                      url.path != AdbSandbox.root.path else {
                    print(T("删不了：") + target)
                    ok = false
                    continue
                }
                do { try fm.removeItem(at: url) } catch {
                    print(T("删不了：") + target)
                    ok = false
                }
            }
            return ok
        case "cp", "mv":
            guard rest.count >= 2 else {
                print(T("用法：cp <源> <目标>"))
                return false
            }
            guard checkRead(rest[0]), checkWrite(rest[1]),
                  let src = resolve(rest[0]),
                  let dst = resolve(rest[1]) else {
                print(T("路径不在沙箱内"))
                return false
            }
            do {
                if cmd == "cp" {
                    try fm.copyItem(at: src, to: dst)
                } else {
                    try fm.moveItem(at: src, to: dst)
                }
                return true
            } catch {
                print(T("失败，目标可能已存在"))
                return false
            }
        case "id", "whoami":
            if rootOn {
                print("uid=0(root) gid=0(root)")
            } else if shizukuOn {
                print("uid=2000(shell) gid=2000(shell)")
            } else {
                print("uid=10000(u0_a0) gid=10000(u0_a0) "
                      + T("（受限，开 Root/Shizuku 提升）"))
            }
            return true
        case "su":
            if rootOn {
                print("uid=0(root)")
                return true
            }
            print(T("Root 没开，设置里开 Root 再试"))
            return false
        case "getprop":
            print(getprop(rest.first))
            return true
        case "uname":
            print("Linux localhost 6.1.0-android14 aarch64")
            return true
        case "date":
            print(ISO8601DateFormatter().string(from: Date()))
            return true
        case "df":
            let free = (try? fm.attributesOfFileSystem(
                forPath: AdbSandbox.root.path))?[.systemFreeSize]
                as? Int64 ?? 0
            print("/data \(free / 1_048_576) MB free")
            return true
        case "ps":
            for app in registry.apps {
                let running = MultitaskLauncher.isRunning(
                    dataUUID: app.dataUUID)
                print("\(app.packageName) "
                      + (running ? "running" : "stopped"))
            }
            return true
        case "pm":
            return pm(rest, registry: registry, gate: gate,
                      print: print, setBusy: setBusy,
                      cwd: cwd.wrappedValue)
        case "am":
            return am(rest, registry: registry, gate: gate,
                      print: print)
        case "logcat":
            logcat(rest, registry: registry, gate: gate,
                   print: print)
            return true
        case "dumpsys":
            print(AdbLocalState.dumpsys(
                rest.first, registry: registry))
            return true
        case "settings":
            return AdbLocalState.settings(rest, print: print)
        case "wm":
            return AdbLocalState.wm(rest, print: print)
        case "top":
            print(AdbLocalState.top(registry: registry))
            return true
        case "service":
            if rest.first == "list" {
                print(AdbLocalState.serviceList)
                return true
            }
            print(T("用法：service list"))
            return false
        case "cmd":
            print(AdbLocalState.cmd(rest))
            return true
        case "screencap":
            return AdbLocalState.screencap(
                rest, cwd: cwd.wrappedValue,
                registry: registry, print: print)
        case "input", "screenrecord", "monkey":
            // 本地沙箱无客输入注入/录屏通道，明说不假装；
            // 远程设备上同命令走真 adb 可用。
            print(T("本地沙箱不支持：") + cmd
                  + T("（远程设备可用）"))
            return false
        default:
            print(T("不支持的命令：") + cmd)
            return false
        }
    }

    // MARK: pm / am

    static func pm(_ args: [String], registry: AppRegistry,
                   gate: AdbGate,
                   print: @escaping (String) -> Void,
                   setBusy: @escaping (Bool) -> Void,
                   cwd: String) -> Bool {
        guard let sub = args.first else { return false }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list":
            if rest.first == "packages" {
                for app in registry.apps {
                    print("package:\(app.packageName)"
                          + (app.disabled == true
                             ? " (disabled)" : ""))
                }
                return true
            }
            print(T("只支持 pm list packages"))
            return false
        case "path":
            guard let pkg = rest.first,
                  registry.record(for: pkg) != nil else {
                print(T("没这个应用"))
                return false
            }
            print("package:/data/app/\(pkg)/base.apk")
            return true
        case "install":
            install(rest, cwd: cwd, registry: registry,
                    gate: gate, print: print,
                    setBusy: setBusy) { _ in }
            return true
        case "uninstall":
            guard let pkg = rest.first,
                  let app = registry.record(for: pkg) else {
                print(T("没这个应用"))
                return false
            }
            gate(app) {
                do {
                    try registry.uninstall(app)
                    print("Success")
                } catch {
                    print(T("卸载失败，请重试"))
                }
            }
            return true
        case "disable", "enable":
            guard let pkg = rest.last,
                  let app = registry.record(for: pkg) else {
                print(T("没这个应用"))
                return false
            }
            gate(app) {
                var a = app
                a.disabled = (sub == "disable")
                registry.update(a)
                print(sub == "disable"
                      ? T("已禁用") : T("已启用"))
            }
            return true
        case "clear":
            guard let pkg = rest.first,
                  let app = registry.record(for: pkg),
                  let docs = PermissionFile
                    .documentsDirectory(for: app) else {
                print(T("没这个应用"))
                return false
            }
            gate(app) {
                let fm = FileManager.default
                let names = (try? fm.contentsOfDirectory(
                    atPath: docs.path)) ?? []
                for name in names {
                    try? fm.removeItem(
                        at: docs.appendingPathComponent(name))
                }
                print("Success")
            }
            return true
        default:
            print(T("不支持的命令：pm ") + sub)
            return false
        }
    }

    static func am(_ args: [String], registry: AppRegistry,
                   gate: AdbGate,
                   print: @escaping (String) -> Void) -> Bool {
        guard let sub = args.first else { return false }
        let rest = Array(args.dropFirst())
        switch sub {
        case "start":
            // am start -n <包名>[/<activity>] 或 am start <包名>
            var pkg = rest.last ?? ""
            if let slash = pkg.firstIndex(of: "/") {
                pkg = String(pkg[..<slash])
            }
            guard let app = registry.record(for: pkg) else {
                print(T("没这个应用"))
                return false
            }
            if app.disabled == true {
                print(T("应用已禁用"))
                return false
            }
            if TemplateUpdater.needsUpdate(app) {
                print(T("先回主页点一次更新模板"))
                return false
            }
            gate(app) {
                PermissionFile.write(for: app)
                GpuSettingsFile.write(for: app)
                _ = ApkInstaller.ensureJITKeysDetailed(
                    effectiveJIT: PluginSettings
                        .effectiveJIT(for: app),
                    folderName: app.folderName)
                registry.touchLaunched(app)
                if PluginSettings.effectiveMultitask(for: app) {
                    switch MultitaskLauncher.launch(
                        folderName: app.folderName,
                        dataUUID: app.dataUUID) {
                    case .launched, .alreadyFocused:
                        print("Starting: \(pkg)")
                    case .unavailable:
                        print(T("多任务不可用"))
                    }
                } else {
                    switch ClassicLauncher.launch(
                        folderName: app.folderName,
                        dataUUID: app.dataUUID,
                        jitEnabled: PluginSettings
                            .effectiveJIT(for: app)) {
                    case .launched:
                        print("Starting: \(pkg)")
                    case .unavailable:
                        print(T("启动不可用"))
                    }
                }
            }
            return true
        case "force-stop":
            guard let pkg = rest.first,
                  let app = registry.record(for: pkg) else {
                print(T("没这个应用"))
                return false
            }
            gate(app) {
                MultitaskLauncher.terminate(dataUUID: app.dataUUID)
                print(T("已停止"))
            }
            return true
        default:
            print(T("不支持的命令：am ") + sub)
            return false
        }
    }

    // MARK: 远程设备（真 adb 协议）

    static func remoteRun(cmd: String, rest: [String],
                          cwd: String, registry: AppRegistry,
                          print: @escaping (String) -> Void,
                          setBusy: @escaping (Bool) -> Void,
                          done: @escaping (Bool) -> Void) {
        let store = AdbRemoteStore.shared
        guard store.connected else {
            print(T("先连接远程设备"))
            done(false)
            return
        }
        func shellOut(_ command: String) {
            setBusy(true)
            store.run({ try $0.shell(command) }) { r in
                setBusy(false)
                switch r {
                case .success(let out):
                    print(out.isEmpty ? T("（无输出）") : out)
                    done(true)
                case .failure(let e):
                    print((e as? AdbClientError)?.text ?? "\(e)")
                    done(false)
                }
            }
        }
        switch cmd {
        case "devices":
            print("\(store.host):\(store.port)\tdevice")
            done(true)
        case "shell":
            shellOut(rest.isEmpty ? "echo ok"
                     : rest.joined(separator: " "))
        case "pm", "am", "getprop":
            shellOut(([cmd] + rest).joined(separator: " "))
        case "logcat":
            shellOut("logcat -d -t 200")
        case "uninstall":
            guard let pkg = rest.last else {
                print(T("用法：uninstall <包名>")); done(false)
                return
            }
            shellOut("pm uninstall \(pkg)")
        case "install":
            let path = rest.last { !$0.hasPrefix("-") } ?? ""
            guard let url = AdbSandbox.resolve(
                path, cwd: cwd, registry: registry),
                FileManager.default.fileExists(atPath: url.path)
            else {
                print(T("没这个文件，先 push 进沙箱"))
                done(false)
                return
            }
            setBusy(true)
            print(T("安装中…"))
            store.run({ c in
                try c.push(localURL: url,
                           remotePath: "/data/local/tmp/ac-install.apk")
                return try c.shell(
                    "pm install -r /data/local/tmp/ac-install.apk")
            }) { r in
                setBusy(false)
                switch r {
                case .success(let out):
                    print(out); done(out.contains("Success"))
                case .failure(let e):
                    print((e as? AdbClientError)?.text ?? "\(e)")
                    done(false)
                }
            }
        case "push", "pull":
            guard rest.count >= 2 else {
                print(T("用法：push <本地> <远程>"))
                done(false)
                return
            }
            if cmd == "push" {
                guard let src = AdbSandbox.resolve(
                    rest[0], cwd: cwd, registry: registry),
                    FileManager.default.fileExists(
                        atPath: src.path) else {
                    print(T("没这个文件，先 push 进沙箱"))
                    done(false)
                    return
                }
                var dst = rest[1]
                if dst.hasSuffix("/") {
                    dst += src.lastPathComponent
                }
                setBusy(true)
                store.run({ try $0.push(localURL: src,
                                        remotePath: dst) }) { r in
                    setBusy(false)
                    switch r {
                    case .success:
                        print("push ok: \(dst)"); done(true)
                    case .failure(let e):
                        print((e as? AdbClientError)?.text
                              ?? "\(e)")
                        done(false)
                    }
                }
            } else {
                let name = (rest[0] as NSString).lastPathComponent
                guard let dst = AdbSandbox.resolve(
                    rest[1], cwd: cwd, registry: registry)
                else {
                    print(T("路径不在沙箱内")); done(false)
                    return
                }
                var isDir: ObjCBool = false
                let target = FileManager.default.fileExists(
                    atPath: dst.path, isDirectory: &isDir)
                    && isDir.boolValue
                    ? dst.appendingPathComponent(name) : dst
                setBusy(true)
                store.run({ try $0.pull(remotePath: rest[0],
                                        localURL: target) }) { r in
                    setBusy(false)
                    switch r {
                    case .success:
                        print("pull ok: \(target.lastPathComponent)")
                        done(true)
                    case .failure(let e):
                        print((e as? AdbClientError)?.text
                              ?? "\(e)")
                        done(false)
                    }
                }
            }
        case "connect", "pair":
            print(T("在上方配对或填 IP:端口点连接"))
            done(false)
        default:
            print(T("远程不支持的命令：") + cmd)
            done(false)
        }
    }

    // MARK: install / logcat / push / pull

    static func install(_ args: [String], cwd: String,
                        registry: AppRegistry, gate: AdbGate,
                        print: @escaping (String) -> Void,
                        setBusy: @escaping (Bool) -> Void,
                        done: @escaping (Bool) -> Void) {
        let path = args.last { !$0.hasPrefix("-") } ?? ""
        guard let url = AdbSandbox.resolve(
            path, cwd: cwd, registry: registry),
            FileManager.default.fileExists(atPath: url.path)
        else {
            print(T("没这个文件，先 push 进沙箱"))
            done(false)
            return
        }
        let pkg = (try? ApkParser.apkInfo(apkURL: url))?
            .packageName
        let existing = pkg.flatMap { registry.record(for: $0) }
        gate(existing) {
            setBusy(true)
            print(T("安装中…"))
            Task {
                do {
                    let app = try await ApkInstaller.install(
                        apkURL: url, registry: registry,
                        allowLockedOverwrite:
                            existing?.locked == true) { _, _ in }
                    await MainActor.run {
                        setBusy(false)
                        print("Success: \(app.packageName)")
                        done(true)
                    }
                } catch {
                    await MainActor.run {
                        setBusy(false)
                        print(T("安装失败，请重试"))
                        done(false)
                    }
                }
            }
        }
    }

    static func logcat(_ args: [String],
                       registry: AppRegistry, gate: AdbGate,
                       print: @escaping (String) -> Void) {
        let pkg = args.first { !$0.hasPrefix("-") }
        let app = pkg.flatMap { registry.record(for: $0) }
            ?? registry.apps.first
        guard let app else {
            print(T("还没有应用"))
            return
        }
        gate(app) {
            guard let url = LogExporter.logURL(for: app),
                  let text = try? String(contentsOf: url,
                                         encoding: .utf8)
            else {
                print(T("暂无日志"))
                return
            }
            let lines = text.split(separator: "\n")
            print(lines.suffix(200).joined(separator: "\n"))
        }
    }

    static func copyFile(cmd: String, rest: [String],
                         cwd: String, registry: AppRegistry,
                         print: @escaping (String) -> Void)
        -> Bool {
        guard rest.count >= 2 else {
            print(T("用法：push <本地> <远程>"))
            return false
        }
        // 容器内 adb：本地与远程都在沙箱口径内互拷；
        // 手机文件用「文件」页 push 选文件。
        guard let src = AdbSandbox.resolve(
                rest[0], cwd: cwd, registry: registry),
              var dst = AdbSandbox.resolve(
                rest[1], cwd: cwd, registry: registry) else {
            print(T("路径不在沙箱内"))
            return false
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dst.path, isDirectory: &isDir),
           isDir.boolValue {
            dst = dst.appendingPathComponent(
                src.lastPathComponent)
        }
        do {
            try fm.createDirectory(
                at: dst.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: src, to: dst)
            let size = (try? fm.attributesOfItem(
                atPath: dst.path))?[.size] as? Int64 ?? 0
            print("\(rest[0]) -> \(rest[1]) (\(size) bytes)")
            return true
        } catch {
            print(T("拷贝失败"))
            return false
        }
    }
}


// MARK: - 本地沙箱状态（settings/wm/dumpsys/top/service）

/// w72: 本地 settings/wm 值存插件 UserDefaults，重启保留；
/// dumpsys/top 按真实设备/注册表数据生成，不编造进程。
@MainActor
enum AdbLocalState {
    private static let defaults = UserDefaults.standard
    private static func key(_ ns: String, _ k: String) -> String {
        "adb.settings.\(ns).\(k)"
    }
    static func setting(_ ns: String, _ k: String) -> String? {
        defaults.string(forKey: key(ns, k))
    }
    static func setSetting(_ ns: String, _ k: String,
                           _ v: String?) {
        if let v {
            defaults.set(v, forKey: key(ns, k))
        } else {
            defaults.removeObject(forKey: key(ns, k))
        }
    }
    static var densityDpi: Int {
        if let v = setting("wm", "density"), let n = Int(v) {
            return n
        }
        return Int((UIScreen.main.scale * 160).rounded())
    }
    static let animationKeys = [
        "window_animation_scale",
        "transition_animation_scale",
        "animator_duration_scale",
    ]
    static func setAnimationScale(_ v: String?) {
        for k in animationKeys { setSetting("global", k, v) }
    }
    static var animationScale: String {
        setting("global", animationKeys[0]) ?? "1.0"
    }

    static func settings(_ args: [String],
                         print: (String) -> Void) -> Bool {
        guard let op = args.first else {
            print(T("用法：settings get/put/list <global|system|secure> <键> [值]"))
            return false
        }
        if op == "list" {
            let ns = args.count > 1 ? args[1] : "global"
            let prefix = "adb.settings.\(ns)."
            let rows = defaults.dictionaryRepresentation()
                .filter { $0.key.hasPrefix(prefix) }
                .map { "\($0.key.dropFirst(prefix.count))=\($0.value)" }
                .sorted()
            print(rows.isEmpty ? T("（空）")
                  : rows.joined(separator: "\n"))
            return true
        }
        guard args.count >= 3 else {
            print(T("用法：settings get/put <global|system|secure> <键> [值]"))
            return false
        }
        let ns = args[1], k = args[2]
        switch op {
        case "get":
            print(setting(ns, k) ?? "null")
            return true
        case "put":
            guard args.count >= 4 else { return false }
            setSetting(ns, k, args[3])
            print("\(ns) \(k)=\(args[3])")
            return true
        case "delete":
            setSetting(ns, k, nil)
            print(T("已删除"))
            return true
        default:
            print(T("不支持的命令：settings ") + op)
            return false
        }
    }

    static func wm(_ args: [String],
                   print: (String) -> Void) -> Bool {
        let screen = UIScreen.main
        let px = screen.bounds.size
        switch args.first {
        case "size":
            if let v = args.dropFirst().first, v != "reset" {
                setSetting("wm", "size", v)
                print("Override size: \(v)")
            } else {
                if args.dropFirst().first == "reset" {
                    setSetting("wm", "size", nil)
                }
                print("Physical size: "
                      + "\(Int(px.width * screen.scale))x"
                      + "\(Int(px.height * screen.scale))")
                if let v = setting("wm", "size") {
                    print("Override size: \(v)")
                }
            }
            return true
        case "density":
            if let v = args.dropFirst().first {
                if v == "reset" {
                    setSetting("wm", "density", nil)
                    print(T("已恢复 DPI：")
                          + "\(densityDpi)")
                } else if Int(v) != nil {
                    setSetting("wm", "density", v)
                    print("Override density: \(v)")
                } else {
                    print(T("用法：wm density <数值|reset>"))
                    return false
                }
            } else {
                print("Physical density: \(densityDpi)")
            }
            return true
        default:
            print(T("用法：wm size/density [值|reset]"))
            return false
        }
    }

    static func dumpsys(_ what: String?,
                        registry: AppRegistry) -> String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let dev = UIDevice.current
        switch what {
        case "battery":
            let level = dev.batteryLevel
            let state: String
            switch dev.batteryState {
            case .charging: state = "charging"
            case .full: state = "full"
            case .unplugged: state = "discharging"
            default: state = "unknown"
            }
            return """
            level: \(level < 0 ? -1 : Int(level * 100))
            status: \(state)
            present: true
            technology: Li-ion
            """
        case "meminfo":
            let total = ProcessInfo.processInfo.physicalMemory
            return """
            Total RAM: \(total / 1_048_576) MB
            已装应用: \(registry.apps.count)
            运行中: \(registry.apps.filter {
                MultitaskLauncher.isRunning(dataUUID: $0.dataUUID)
            }.count)
            """
        case "package":
            return registry.apps.map {
                "package:\($0.packageName)"
                + ($0.disabled == true ? " disabled" : "")
            }.joined(separator: "\n")
        case "activity":
            let running = registry.apps.filter {
                MultitaskLauncher.isRunning(dataUUID: $0.dataUUID)
            }
            return running.isEmpty ? T("无运行中应用")
                : running.map {
                    "ACTIVITY \($0.packageName) running"
                }.joined(separator: "\n")
        case "window":
            let b = UIScreen.main.bounds
            return "mDisplaySize=\(Int(b.width))x\(Int(b.height))pt "
                + "densityDpi=\(densityDpi) "
                + "animationScale=\(animationScale)"
        case "cpuinfo", "cpu":
            return "cores: "
                + "\(ProcessInfo.processInfo.activeProcessorCount)"
                + "\nuptime: "
                + "\(Int(ProcessInfo.processInfo.systemUptime))s"
        default:
            return T("支持：dumpsys battery/meminfo/package/activity/window/cpuinfo")
        }
    }

    static func top(registry: AppRegistry) -> String {
        var rows = ["PID  STATE    PACKAGE"]
        for (i, app) in registry.apps.enumerated() {
            let running = MultitaskLauncher.isRunning(
                dataUUID: app.dataUUID)
            rows.append("\(1000 + i)  "
                        + (running ? "running " : "stopped ")
                        + app.packageName)
        }
        if registry.apps.isEmpty { rows.append(T("（无应用）")) }
        return rows.joined(separator: "\n")
    }

    static let serviceList = """
    Found 8 services:
    0\tactivity: [android.app.IActivityManager]
    1\tpackage: [android.content.pm.IPackageManager]
    2\twindow: [android.view.IWindowManager]
    3\tbattery: [android.os.IBatteryService]
    4\tpower: [android.os.IPowerManager]
    5\tclipboard: [android.content.IClipboard]
    6\tinput: [android.hardware.input.IInputManager]
    7\tsettings: [android.os.ISettingsService]
    """

    static func cmd(_ args: [String]) -> String {
        switch args.first {
        case "package":
            return T("用法：pm list packages")
        case "activity":
            return T("用法：am start -n <包名>")
        case "window":
            return T("用法：wm size/density")
        default:
            return T("支持：cmd package/activity/window")
        }
    }

    /// 本地截图：宿主窗口画面存沙箱（客画面在宿主窗口内）。
    static func screencap(_ args: [String], cwd: String,
                          registry: AppRegistry,
                          print: (String) -> Void) -> Bool {
        let path = args.last { !$0.hasPrefix("-") }
            ?? "/sdcard/Download/ac-shot.png"
        guard let dst = AdbSandbox.resolve(
            path, cwd: cwd, registry: registry) else {
            print(T("路径不在沙箱内"))
            return false
        }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        guard let window = scene?.windows.first(
            where: { $0.isKeyWindow }) ?? scene?.windows.first
        else {
            print(T("截图失败"))
            return false
        }
        let renderer = UIGraphicsImageRenderer(
            bounds: window.bounds)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds,
                                 afterScreenUpdates: false)
        }
        guard let data = image.pngData() else {
            print(T("截图失败"))
            return false
        }
        try? FileManager.default.createDirectory(
            at: dst.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        do {
            try data.write(to: dst)
            print("\(path) (\(data.count) bytes)")
            AdbLog.note(cmd: "screencap", ok: true)
            return true
        } catch {
            print(T("截图失败"))
            return false
        }
    }
}

// MARK: - 应用

struct AdbAppsView: View {
    @ObservedObject var registry: AppRegistry
    var gate: AdbGate
    @ObservedObject private var remote = AdbRemoteStore.shared
    @State private var remotePkgs: [String] = []
    @State private var showImporter = false
    @State private var note: String?
    @State private var confirmUninstall: InstalledApp?

    var body: some View {
        List {
            if remote.connected {
                Section(T("远程设备") + " (\(remotePkgs.count))") {
                    Button(T("刷新")) { loadRemote() }
                    ForEach(remotePkgs, id: \.self) { pkg in
                        HStack {
                            Text(pkg).font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Menu {
                                Button(T("启动")) {
                                    remoteShell(
                                        "monkey -p \(pkg) -c android.intent.category.LAUNCHER 1")
                                }
                                Button(T("强停")) {
                                    remoteShell(
                                        "am force-stop \(pkg)")
                                }
                                Button(T("清数据")) {
                                    remoteShell(
                                        "pm clear \(pkg)")
                                }
                                Button(T("禁用")) {
                                    remoteShell(
                                        "pm disable \(pkg)")
                                }
                                Button(T("启用")) {
                                    remoteShell(
                                        "pm enable \(pkg)")
                                }
                                Button(T("卸载"),
                                       role: .destructive) {
                                    remoteShell(
                                        "pm uninstall \(pkg)")
                                }
                            } label: {
                                Image(systemName:
                                    "ellipsis.circle")
                            }
                        }
                    }
                }
            }
            Section {
                Button {
                    showImporter = true
                } label: {
                    Label(T("安装 APK"), systemImage: "plus")
                }
                if let note {
                    Text(note).font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section(T("已装应用") + " (\(registry.apps.count))") {
                ForEach(registry.apps) { app in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.label).lineLimit(1)
                            Text(app.packageName
                                 + (app.disabled == true
                                    ? " · " + T("已禁用") : ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if MultitaskLauncher.isRunning(
                            dataUUID: app.dataUUID) {
                            Text(T("运行中"))
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        Menu {
                            Button(T("启动")) {
                                gate(app) {
                                    PermissionFile.write(
                                        for: app)
                                    GpuSettingsFile.write(
                                        for: app)
                                    let outcome =
                                        MultitaskLauncher.launch(
                                            folderName:
                                                app.folderName,
                                            dataUUID:
                                                app.dataUUID)
                                    note = outcome == .unavailable
                                        ? T("多任务不可用")
                                        : T("已启动")
                                    AdbLog.note(
                                        cmd: "am-start",
                                        ok: outcome
                                            != .unavailable)
                                }
                            }
                            Button(T("强停")) {
                                gate(app) {
                                    MultitaskLauncher.terminate(
                                        dataUUID: app.dataUUID)
                                    note = T("已强停")
                                    AdbLog.note(
                                        cmd: "am-force-stop",
                                        ok: true)
                                }
                            }
                            Button(app.disabled == true
                                   ? T("启用") : T("禁用")) {
                                gate(app) {
                                    var a = app
                                    a.disabled =
                                        !(app.disabled == true)
                                    registry.update(a)
                                    AdbLog.note(
                                        cmd: "pm-disable",
                                        ok: true)
                                }
                            }
                            Button(T("清数据")) {
                                gate(app) { clearData(app) }
                            }
                            Button(T("卸载"), role: .destructive) {
                                confirmUninstall = app
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result else { return }
            installPicked(url)
        }
        .confirmationDialog(T("卸载") + "?",
                            isPresented: Binding(
                                get: { confirmUninstall != nil },
                                set: { if !$0 {
                                    confirmUninstall = nil
                                } }),
                            presenting: confirmUninstall) { app in
            Button(T("卸载"), role: .destructive) {
                gate(app) {
                    do {
                        if MultitaskLauncher.isRunning(
                            dataUUID: app.dataUUID) {
                            MultitaskLauncher.terminate(
                                dataUUID: app.dataUUID)
                        }
                        try registry.uninstall(app)
                        note = "Success"
                        AdbLog.note(cmd: "uninstall", ok: true)
                    } catch {
                        note = T("卸载失败，请重试")
                        AdbLog.note(cmd: "uninstall", ok: false)
                    }
                }
            }
        }
    }

    private func loadRemote() {
        remote.run({ try $0.shell("pm list packages") }) { r in
            if case .success(let out) = r {
                remotePkgs = out.split(separator: "\n")
                    .map { $0.replacingOccurrences(
                        of: "package:", with: "") }
                    .filter { !$0.isEmpty }
                    .sorted()
                AdbLog.note(cmd: "pm-list", ok: true,
                            target: "remote")
            }
        }
    }

    private func remoteShell(_ command: String) {
        remote.run({ try $0.shell(command) }) { r in
            switch r {
            case .success(let out):
                note = out.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                AdbLog.note(cmd: "shell", ok: true,
                            target: "remote")
                loadRemote()
            case .failure(let e):
                note = (e as? AdbClientError)?.text ?? "\(e)"
                AdbLog.note(cmd: "shell", ok: false,
                            target: "remote")
            }
        }
    }

    private func clearData(_ app: InstalledApp) {
        guard let docs = PermissionFile
            .documentsDirectory(for: app) else { return }
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(
            atPath: docs.path)) ?? [] {
            try? fm.removeItem(
                at: docs.appendingPathComponent(name))
        }
        note = "Success"
        AdbLog.note(cmd: "pm-clear", ok: true)
    }

    private func installPicked(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        // 先拷进沙箱再装（与 adb push + install 同口径）。
        let dst = AdbSandbox.root
            .appendingPathComponent("sdcard/Download")
            .appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dst)
        let copied = (try? FileManager.default.copyItem(
            at: url, to: dst)) != nil
        if scoped { url.stopAccessingSecurityScopedResource() }
        guard copied else {
            note = T("读不到文件")
            return
        }
        let pkg = (try? ApkParser.apkInfo(apkURL: dst))?
            .packageName
        let existing = pkg.flatMap { registry.record(for: $0) }
        gate(existing) {
            note = T("安装中…")
            Task {
                do {
                    let app = try await ApkInstaller.install(
                        apkURL: dst, registry: registry,
                        allowLockedOverwrite:
                            existing?.locked == true) { _, _ in }
                    await MainActor.run {
                        note = "Success: \(app.packageName)"
                        AdbLog.note(cmd: "install", ok: true)
                    }
                } catch {
                    await MainActor.run {
                        note = T("安装失败，请重试")
                        AdbLog.note(cmd: "install", ok: false)
                    }
                }
            }
        }
    }
}

// MARK: - 文件

struct AdbFilesView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var remote = AdbRemoteStore.shared
    @State private var remotePath = "/sdcard"
    @State private var remoteEntries: [String] = []
    @State private var path = "/sdcard"
    @State private var entries: [String] = []
    @State private var showImporter = false
    @State private var note: String?
    @State private var shareURL: URL?

    var body: some View {
        List {
            if remote.connected {
                Section(T("远程设备") + ": " + remotePath) {
                    HStack {
                        Button(T("上级")) {
                            if remotePath != "/sdcard" {
                                remotePath = (remotePath
                                    as NSString)
                                    .deletingLastPathComponent
                                loadRemoteFiles()
                            }
                        }
                        Button(T("刷新")) { loadRemoteFiles() }
                    }
                    ForEach(remoteEntries, id: \.self) { name in
                        HStack {
                            Button(name) {
                                remotePath = remotePath + "/"
                                    + name
                                loadRemoteFiles()
                            }
                            .lineLimit(1)
                            Spacer()
                            Button("pull") {
                                pullRemote(name)
                            }
                            .font(.caption)
                        }
                    }
                }
            }
            Section {
                HStack {
                    Button {
                        if path != "/sdcard" {
                            path = (path as NSString)
                                .deletingLastPathComponent
                            if path.isEmpty { path = "/sdcard" }
                            refresh()
                        }
                    } label: {
                        Label(T("上级"),
                              systemImage: "chevron.left")
                    }
                    Text(path)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Button {
                        showImporter = true
                    } label: {
                        Label("push", systemImage: "arrow.up.doc")
                    }
                    Button {
                        let name = "dir-\(entries.count + 1)"
                        if let url = resolve(path + "/" + name) {
                            try? FileManager.default
                                .createDirectory(
                                    at: url,
                                    withIntermediateDirectories: true)
                            AdbLog.note(cmd: "mkdir", ok: true)
                            refresh()
                        }
                    } label: {
                        Label(T("新建文件夹"),
                              systemImage: "folder.badge.plus")
                    }
                }
                if let note {
                    Text(note).font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let shareURL {
                    ShareLink(item: shareURL) {
                        Label("pull: \(shareURL.lastPathComponent)",
                              systemImage: "square.and.arrow.up")
                    }
                }
            }
            Section {
                ForEach(entries, id: \.self) { name in
                    HStack {
                        Button {
                            let child = path + "/" + name
                            if isDir(child) {
                                path = child
                                refresh()
                            }
                        } label: {
                            Label(name,
                                  systemImage: isDir(path + "/" + name)
                                    ? "folder.fill" : "doc")
                                .lineLimit(1)
                        }
                        .foregroundStyle(.primary)
                        Spacer()
                        if !isDir(path + "/" + name) {
                            Button("pull") {
                                pull(name)
                            }
                            .font(.footnote)
                        }
                        Button(role: .destructive) {
                            if let url = resolve(path + "/" + name) {
                                try? FileManager.default
                                    .removeItem(at: url)
                                AdbLog.note(cmd: "rm", ok: true)
                                refresh()
                            }
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .onAppear { refresh() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result else { return }
            push(url)
        }
    }

    private func resolve(_ p: String) -> URL? {
        AdbSandbox.resolve(p, cwd: "/sdcard",
                           registry: registry)
    }

    private func isDir(_ p: String) -> Bool {
        guard let url = resolve(p) else { return false }
        var d: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: url.path, isDirectory: &d) && d.boolValue
    }

    private func loadRemoteFiles() {
        let p = remotePath
        remote.run({ try $0.shell("ls -1 \(p)") }) { r in
            if case .success(let out) = r {
                remoteEntries = out.split(separator: "\n")
                    .map(String.init)
                    .filter { !$0.isEmpty
                        && !$0.contains("No such") }
                AdbLog.note(cmd: "ls", ok: true,
                            target: "remote")
            }
        }
    }

    private func pullRemote(_ name: String) {
        let src = remotePath + "/" + name
        let dst = AdbSandbox.root
            .appendingPathComponent("sdcard/Download")
            .appendingPathComponent(name)
        remote.run({ try $0.pull(remotePath: src,
                                 localURL: dst) }) { r in
            switch r {
            case .success:
                note = "pull ok: \(name)"
                shareURL = dst
                AdbLog.note(cmd: "pull", ok: true,
                            target: "remote")
                refresh()
            case .failure(let e):
                note = (e as? AdbClientError)?.text ?? "\(e)"
                AdbLog.note(cmd: "pull", ok: false,
                            target: "remote")
            }
        }
    }

    private func refresh() {
        guard let url = resolve(path) else {
            entries = []
            return
        }
        entries = ((try? FileManager.default
            .contentsOfDirectory(atPath: url.path)) ?? [])
            .sorted()
    }

    private func push(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let dir = resolve(path) else { return }
        let dst = dir.appendingPathComponent(
            url.lastPathComponent)
        try? FileManager.default.removeItem(at: dst)
        if (try? FileManager.default.copyItem(
            at: url, to: dst)) != nil {
            note = "push: \(url.lastPathComponent)"
            AdbLog.note(cmd: "push", ok: true)
        } else {
            note = T("拷贝失败")
            AdbLog.note(cmd: "push", ok: false)
        }
        refresh()
    }

    private func pull(_ name: String) {
        guard let src = resolve(path + "/" + name) else {
            return
        }
        let dst = PluginHome.logsDirectory
            .appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dst)
        if (try? FileManager.default.copyItem(
            at: src, to: dst)) != nil {
            shareURL = dst
            note = "pull: \(name)"
            AdbLog.note(cmd: "pull", ok: true)
        } else {
            note = T("拷贝失败")
            AdbLog.note(cmd: "pull", ok: false)
        }
    }
}

// MARK: - 设备

struct AdbDeviceView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var remote = AdbRemoteStore.shared
    @State private var note: String?
    @State private var shareURL: URL?
    @State private var dpiText = ""
    @State private var confirmReboot = false

    var body: some View {
        List {
            Section(T("设备")) {
                row(T("型号"), UIDevice.current.model)
                row(T("系统"),
                    "\(UIDevice.current.systemName) "
                    + UIDevice.current.systemVersion)
                row(T("分辨率"), resolutionText)
                row("DPI", "\(AdbLocalState.densityDpi)")
                row(T("动画缩放"),
                    AdbLocalState.animationScale)
                row(T("电量"), batteryText)
                row(T("内存"),
                    "\(ProcessInfo.processInfo.physicalMemory / 1_048_576) MB")
                row(T("核数"),
                    "\(ProcessInfo.processInfo.activeProcessorCount)")
                row(T("运行时长"),
                    "\(Int(ProcessInfo.processInfo.systemUptime / 3600))h")
                row(T("可用空间"), freeText)
            }
            Section(T("本地工具")) {
                Button {
                    localCapture()
                } label: {
                    Label(T("截图（宿主窗口）"),
                          systemImage: "camera.viewfinder")
                }
                Button {
                    note = AdbLocalState.top(
                        registry: registry)
                } label: {
                    Label(T("进程"),
                          systemImage: "list.bullet.rectangle")
                }
                Button {
                    note = AdbLocalState.dumpsys(
                        "battery", registry: registry)
                } label: {
                    Label(T("电量详情"),
                          systemImage: "battery.100")
                }
                Button {
                    note = AdbLocalState.dumpsys(
                        "meminfo", registry: registry)
                } label: {
                    Label(T("内存详情"),
                          systemImage: "memorychip")
                }
                HStack {
                    TextField("DPI", text: $dpiText)
                        .keyboardType(.numberPad)
                    Button(T("改 DPI")) {
                        _ = AdbLocalState.wm(
                            ["density", dpiText]) {
                            note = $0
                        }
                    }
                    .disabled(dpiText.isEmpty)
                    Button(T("恢复 DPI")) {
                        _ = AdbLocalState.wm(
                            ["density", "reset"]) {
                            note = $0
                        }
                    }
                }
                HStack(spacing: 8) {
                    Label(T("动画缩放"),
                          systemImage: "gauge.with.dots.needle.50percent")
                    Spacer()
                    Button(T("关")) {
                        AdbLocalState.setAnimationScale("0")
                        note = T("动画缩放") + " 0"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("0.5") {
                        AdbLocalState.setAnimationScale("0.5")
                        note = T("动画缩放") + " 0.5"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("1.0") {
                        AdbLocalState.setAnimationScale("1.0")
                        note = T("动画缩放") + " 1.0"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button(T("恢复")) {
                        AdbLocalState.setAnimationScale(nil)
                        note = T("动画缩放") + " 1.0"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if !remote.connected, let note {
                    Text(note).font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                if !remote.connected, let shareURL {
                    ShareLink(item: shareURL) {
                        Label(shareURL.lastPathComponent,
                              systemImage:
                                "square.and.arrow.up")
                    }
                }
            }
            Section(T("容器")) {
                row("Android", "14 (SDK 34)")
                row("ABI", "arm64-v8a")
                row(T("已装应用"), "\(registry.apps.count)")
                row("Root", PluginSettings.rootEnabled
                    ? T("开") : T("关"))
                row("Shizuku", PluginSettings.shizukuEnabled
                    ? T("开") : T("关"))
                row(T("修改器"), PluginSettings.modifierEnabled
                    ? T("开") : T("关"))
                row(T("去广告"), PluginSettings.adblockEnabled
                    ? T("开") : T("关"))
            }
            if remote.connected {
                Section(T("远程工具")) {
                    Button(T("截图")) { capture(record: false) }
                    Button(T("录屏 10 秒")) {
                        capture(record: true)
                    }
                    HStack {
                        TextField("DPI", text: $dpiText)
                            .keyboardType(.numberPad)
                        Button(T("改 DPI")) {
                            remoteShell(
                                "wm density \(dpiText)")
                        }
                        .disabled(dpiText.isEmpty)
                        Button(T("恢复 DPI")) {
                            remoteShell("wm density reset")
                        }
                    }
                    Button(T("动画缩放关")) {
                        remoteShell(
                            "settings put global window_animation_scale 0; "
                            + "settings put global transition_animation_scale 0; "
                            + "settings put global animator_duration_scale 0")
                    }
                    Button(T("动画缩放恢复")) {
                        remoteShell(
                            "settings put global window_animation_scale 1; "
                            + "settings put global transition_animation_scale 1; "
                            + "settings put global animator_duration_scale 1")
                    }
                    Button(T("进程")) {
                        remoteShell("ps -A | head -n 50")
                    }
                    Button("top") {
                        remoteShell("top -n 1 | head -n 30")
                    }
                    Button(T("电量")) {
                        remoteShell("dumpsys battery")
                    }
                    Button(T("内存")) {
                        remoteShell(
                            "dumpsys meminfo | head -n 30")
                    }
                    Button(T("存储")) {
                        remoteShell("df -h /data /sdcard")
                    }
                    Button(T("分辨率")) {
                        remoteShell("wm size; wm density")
                    }
                    Button(T("网络")) {
                        remoteShell(
                            "ip -brief addr; dumpsys wifi | head -n 20")
                    }
                    Button(T("设备信息")) {
                        remoteShell(
                            "getprop ro.product.model; "
                            + "getprop ro.build.version.release; "
                            + "getprop ro.product.cpu.abi")
                    }
                    Button(T("重启设备"), role: .destructive) {
                        confirmReboot = true
                    }
                    if let note {
                        Text(note).font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    if let shareURL {
                        ShareLink(item: shareURL) {
                            Label(shareURL.lastPathComponent,
                                  systemImage:
                                    "square.and.arrow.up")
                        }
                    }
                }
            }
            Section {
                Text(T("只在容器内，不开放电脑连入"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            AdbLog.note(cmd: "devices", ok: true)
        }
        .confirmationDialog(T("重启设备") + "?",
                            isPresented: $confirmReboot) {
            Button(T("重启设备"), role: .destructive) {
                remoteShell("reboot")
            }
        }
    }

    private var resolutionText: String {
        let b = UIScreen.main.bounds
        let sc = UIScreen.main.scale
        return "\(Int(b.width * sc))x\(Int(b.height * sc))"
    }

    private func localCapture() {
        let dst = AdbSandbox.root
            .appendingPathComponent("sdcard/Download")
            .appendingPathComponent("ac-shot.png")
        let ok = AdbLocalState.screencap(
            ["-p", "/sdcard/Download/ac-shot.png"],
            cwd: "/sdcard", registry: registry) {
            note = $0
        }
        if ok {
            note = T("已保存")
            shareURL = dst
        }
    }

    private func remoteShell(_ command: String) {
        remote.run({ try $0.shell(command) }) { r in
            switch r {
            case .success(let out):
                note = out.isEmpty ? T("已执行") : out
                AdbLog.note(cmd: "shell", ok: true,
                            target: "remote")
            case .failure(let e):
                note = (e as? AdbClientError)?.text ?? "\(e)"
                AdbLog.note(cmd: "shell", ok: false,
                            target: "remote")
            }
        }
    }

    private func capture(record: Bool) {
        note = T("采集中…")
        let name = record ? "ac-record.mp4" : "ac-shot.png"
        let dst = AdbSandbox.root
            .appendingPathComponent("sdcard/Download")
            .appendingPathComponent(name)
        remote.run({ c in
            if record {
                _ = try c.shell(
                    "screenrecord --time-limit 10 "
                    + "/data/local/tmp/\(name)")
            } else {
                _ = try c.shell(
                    "screencap -p /data/local/tmp/\(name)")
            }
            try c.pull(remotePath: "/data/local/tmp/\(name)",
                       localURL: dst)
        }) { r in
            switch r {
            case .success:
                note = T("已保存")
                shareURL = dst
                AdbLog.note(cmd: record ? "screenrecord"
                            : "screencap", ok: true,
                            target: "remote")
            case .failure(let e):
                note = (e as? AdbClientError)?.text ?? "\(e)"
                AdbLog.note(cmd: record ? "screenrecord"
                            : "screencap", ok: false,
                            target: "remote")
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.subheadline)
            Spacer()
            Text(v)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private var batteryText: String {
        let level = UIDevice.current.batteryLevel
        if level < 0 { return T("未知") }
        return "\(Int(level * 100))%"
    }

    private var freeText: String {
        let free = (try? FileManager.default
            .attributesOfFileSystem(
                forPath: AdbSandbox.root.path))?[.systemFreeSize]
            as? Int64 ?? 0
        return "\(free / 1_048_576) MB"
    }
}

// MARK: - 日志

struct AdbLogView: View {
    @ObservedObject var registry: AppRegistry
    var gate: AdbGate
    @State private var selectedPkg: String?
    @State private var text = ""

    private var app: InstalledApp? {
        selectedPkg.flatMap { registry.record(for: $0) }
            ?? registry.apps.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker(T("应用"), selection: Binding(
                    get: { app?.packageName ?? "" },
                    set: { selectedPkg = $0; load() })) {
                    ForEach(registry.apps) { a in
                        Text(a.label).tag(a.packageName)
                    }
                }
                .pickerStyle(.menu)
                Button(T("刷新")) { load() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                if let app, let url = LogExporter.exportURL(
                    for: app) {
                    ShareLink(item: url) {
                        Label(T("导出"),
                              systemImage: "square.and.arrow.up")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            ScrollView {
                Text(text.isEmpty ? T("暂无日志") : text)
                    .font(.system(.caption2, design: .monospaced))
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .background(ACTheme.cardBackground,
                        in: RoundedRectangle(
                            cornerRadius: 16,
                            style: .continuous))
            .overlay(RoundedRectangle(
                cornerRadius: 16, style: .continuous)
                .strokeBorder(ACTheme.hairline,
                              lineWidth: 1))
            .padding(10)
        }
        .onAppear { load() }
    }

    private func load() {
        guard let app else {
            text = ""
            return
        }
        gate(app) {
            guard let url = LogExporter.logURL(for: app),
                  let s = try? String(contentsOf: url,
                                      encoding: .utf8) else {
                text = ""
                return
            }
            text = s.split(separator: "\n").suffix(300)
                .joined(separator: "\n")
            AdbLog.note(cmd: "logcat", ok: true)
        }
    }
}

#endif
