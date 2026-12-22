#if ANDROID_GEEK
import SwiftUI
import HuskEngine
import UniformTypeIdentifiers

// Magisk — w71 极客版面具沙箱模块版（Moss 2026-12-18
// 「都先做进极客版里」）。沙箱模拟，非真 Magisk：不真
// 挂载、不碰 iOS 系统。模块 zip 安装/启停/卸载；脚本
// （post-fs-data/service）在容器沙箱内由内置解释器跑
// 常用命令子集，超时/不支持明说；模块 system/ 等目录
// 映射到客 Documents/magisk-overlay 覆盖层，停用即撤。

enum MagiskLog {
    static func note(_ body: String) {
        let line = "magisk: \(body) src=0a894934"
        NSLog("apkcontainer %@", line)
        let url = PluginHome.logsDirectory
            .appendingPathComponent("magisk.log")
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
}

struct MagiskModule: Identifiable {
    var id: String
    var name: String
    var version: String
    var author: String
    var enabled: Bool
    var dir: URL
}

enum MagiskStore {
    static var root: URL {
        let d = PluginHome.directory
            .appendingPathComponent("magisk/modules",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(
            at: d, withIntermediateDirectories: true)
        return d
    }

    static func modules() -> [MagiskModule] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir in
            let prop = dir.appendingPathComponent("module.prop")
            guard let text = try? String(contentsOf: prop,
                                         encoding: .utf8)
            else { return nil }
            var kv: [String: String] = [:]
            for ln in text.split(separator: "\n") {
                let parts = ln.split(separator: "=",
                                     maxSplits: 1)
                if parts.count == 2 {
                    kv[String(parts[0])] = String(parts[1])
                }
            }
            return MagiskModule(
                id: kv["id"] ?? dir.lastPathComponent,
                name: kv["name"] ?? dir.lastPathComponent,
                version: kv["version"] ?? "",
                author: kv["author"] ?? "",
                enabled: !fm.fileExists(atPath: dir
                    .appendingPathComponent("disable").path),
                dir: dir)
        }.sorted { $0.name < $1.name }
    }

    /// 安装模块 zip：解 module.prop + 全部文件（防穿越，
    /// 上限 2000 文件/单文件 64MB）。
    static func install(zipURL: URL) -> String {
        var z = tl_zip()
        var errBuf = [CChar](repeating: 0, count: 256)
        let ok = zipURL.path.withCString { cPath in
            tl_zip_open(&z, cPath, &errBuf, errBuf.count)
        }
        guard ok, let entries = z.entries else {
            MagiskLog.note("install=fail reason=zip")
            return T("不是模块包")
        }
        var names: [String] = []
        for i in 0..<Int(z.count) {
            if let cName = entries.advanced(by: i).pointee.name {
                names.append(String(cString: cName))
            }
        }
        tl_zip_close(&z)
        // module.prop 可能在根或一层目录下
        guard let propName = names.first(where: {
            $0 == "module.prop"
                || $0.hasSuffix("/module.prop")
        }), let propData = ApkParser.readEntry(
            apkURL: zipURL, name: propName, limit: 65536),
            let propText = String(data: propData,
                                  encoding: .utf8)
        else {
            MagiskLog.note("install=fail reason=noprop")
            return T("不是模块包")
        }
        let prefix = propName == "module.prop" ? ""
            : String(propName.dropLast("module.prop".count))
        var id = ""
        for ln in propText.split(separator: "\n") {
            if ln.hasPrefix("id=") {
                id = String(ln.dropFirst(3))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        guard !id.isEmpty, !id.contains("/"),
              !id.contains("..") else {
            MagiskLog.note("install=fail reason=id")
            return T("不是模块包")
        }
        let fm = FileManager.default
        let dir = root.appendingPathComponent(id,
                                              isDirectory: true)
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir,
                                withIntermediateDirectories: true)
        var count = 0
        for name in names where name.hasPrefix(prefix)
            && !name.hasSuffix("/") && count < 2000 {
            let rel = String(name.dropFirst(prefix.count))
            if rel.isEmpty || rel.contains("..") { continue }
            guard let data = ApkParser.readEntry(
                apkURL: zipURL, name: name,
                limit: 64 * 1024 * 1024) else { continue }
            let dst = dir.appendingPathComponent(rel)
            try? fm.createDirectory(
                at: dst.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? data.write(to: dst)
            count += 1
        }
        MagiskLog.note("install=ok id=\(id) files=\(count)")
        return T("已安装") + ": \(id)"
    }

    static func setEnabled(_ m: MagiskModule, _ on: Bool) {
        let flag = m.dir.appendingPathComponent("disable")
        if on {
            try? FileManager.default.removeItem(at: flag)
        } else {
            try? Data().write(to: flag)
        }
        MagiskLog.note("enable=\(on ? 1 : 0) id=\(m.id)")
    }

    static func uninstall(_ m: MagiskModule) {
        try? FileManager.default.removeItem(at: m.dir)
        MagiskLog.note("uninstall=ok id=\(m.id)")
    }

    /// 覆盖层：启用模块的 system/vendor/product 等目录
    /// 映射到客 Documents/magisk-overlay/，停用/关开关
    /// 即整层撤掉。返回映射文件数。
    @discardableResult
    static func applyOverlay(guestDocs: URL) -> Int {
        let fm = FileManager.default
        let overlay = guestDocs
            .appendingPathComponent("magisk-overlay",
                                    isDirectory: true)
        try? fm.removeItem(at: overlay)
        guard PluginSettings.magiskEnabled else {
            MagiskLog.note("overlay=0 off=1")
            return 0
        }
        var count = 0
        for m in modules() where m.enabled {
            for top in ["system", "vendor", "product",
                        "system_ext"] {
                let src = m.dir.appendingPathComponent(top)
                guard let en = fm.enumerator(
                    at: src,
                    includingPropertiesForKeys: [.isRegularFileKey])
                else { continue }
                for case let file as URL in en {
                    let rel = file.path.replacingOccurrences(
                        of: m.dir.path + "/", with: "")
                    let dst = overlay.appendingPathComponent(rel)
                    try? fm.createDirectory(
                        at: dst.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    try? fm.removeItem(at: dst)
                    if (try? fm.copyItem(at: file, to: dst))
                        != nil {
                        count += 1
                    }
                }
            }
        }
        MagiskLog.note("overlay=\(count)")
        return count
    }

    /// 阶段脚本：沙箱解释器跑常用命令子集，步数上限
    /// 防卡死；不支持的命令计数明说。
    @discardableResult
    static func runScripts(stage: String,
                           guestDocs: URL) -> String {
        guard PluginSettings.magiskEnabled else { return "" }
        var ran = 0, unsupported = 0
        for m in modules() where m.enabled {
            let script = m.dir.appendingPathComponent(
                stage + ".sh")
            guard let text = try? String(
                contentsOf: script, encoding: .utf8)
            else { continue }
            let r = MagiskShell.run(text, moduleDir: m.dir,
                                    guestDocs: guestDocs)
            ran += 1
            unsupported += r
            MagiskLog.note(
                "script=\(stage) id=\(m.id) unsupported=\(r)")
        }
        return ran > 0
            ? "magisk \(stage): \(ran)" : ""
    }
}

/// 沙箱 shell 子集：echo/mkdir/cp/mv/rm/chmod/touch/
/// setprop/resetprop/sleep(≤2s)/变量赋值/$MODDIR。
/// 其余命令不支持，计数返回。
enum MagiskShell {
    static func run(_ text: String, moduleDir: URL,
                    guestDocs: URL) -> Int {
        let fm = FileManager.default
        var vars: [String: String] = [
            "MODDIR": moduleDir.path,
            "MODPATH": moduleDir.path,
        ]
        var unsupported = 0
        var steps = 0
        func expand(_ s: String) -> String {
            var out = s
            for (k, v) in vars {
                out = out.replacingOccurrences(
                    of: "$" + k, with: v)
                out = out.replacingOccurrences(
                    of: "${" + k + "}", with: v)
            }
            return out
        }
        func sandbox(_ path: String) -> URL? {
            // /system/... 等映射到覆盖层；模块目录内直达；
            // 其余绝对路径映射客 Documents 下。
            if path.hasPrefix(moduleDir.path) {
                return URL(fileURLWithPath: path)
            }
            for top in ["/system", "/vendor", "/product",
                        "/system_ext"] where path.hasPrefix(top) {
                return guestDocs
                    .appendingPathComponent("magisk-overlay")
                    .appendingPathComponent(
                        String(path.dropFirst()))
            }
            if path.hasPrefix("/") {
                return guestDocs.appendingPathComponent(
                    String(path.dropFirst()))
            }
            return moduleDir.appendingPathComponent(path)
        }
        for rawLine in text.split(separator: "\n") {
            steps += 1
            if steps > 500 { break }
            var line = rawLine.trimmingCharacters(
                in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            line = expand(line)
            let parts = line.split(separator: " ")
                .map(String.init)
            guard let cmd = parts.first else { continue }
            let args = Array(parts.dropFirst())
                .filter { !$0.hasPrefix("-") }
            switch cmd {
            case "echo", "ui_print", "print":
                break
            case "mkdir":
                for a in args {
                    if let u = sandbox(a) {
                        try? fm.createDirectory(
                            at: u,
                            withIntermediateDirectories: true)
                    }
                }
            case "touch":
                for a in args {
                    if let u = sandbox(a) {
                        try? fm.createDirectory(
                            at: u.deletingLastPathComponent(),
                            withIntermediateDirectories: true)
                        if !fm.fileExists(atPath: u.path) {
                            try? Data().write(to: u)
                        }
                    }
                }
            case "rm":
                for a in args {
                    if let u = sandbox(a) {
                        try? fm.removeItem(at: u)
                    }
                }
            case "cp", "mv":
                if args.count >= 2,
                   let src = sandbox(args[0]),
                   let dst = sandbox(args[1]) {
                    try? fm.createDirectory(
                        at: dst.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    try? fm.removeItem(at: dst)
                    if cmd == "cp" {
                        try? fm.copyItem(at: src, to: dst)
                    } else {
                        try? fm.moveItem(at: src, to: dst)
                    }
                }
            case "chmod", "chown", "set_perm",
                 "set_perm_recursive", "setprop",
                 "resetprop", "export", "umask", "true",
                 "false", ":", "sleep":
                if cmd == "sleep", let a = args.first,
                   let secs = Double(a) {
                    Thread.sleep(forTimeInterval:
                        min(secs, 2))
                }
            default:
                if line.contains("="), !line.contains(" ") {
                    let kv = line.split(separator: "=",
                                        maxSplits: 1)
                    if kv.count == 2 {
                        vars[String(kv[0])] = String(kv[1])
                    }
                } else {
                    unsupported += 1
                }
            }
        }
        return unsupported
    }
}

struct MagiskView: View {
    @ObservedObject private var language = LanguageStore.shared
    @State private var on = PluginSettings.magiskEnabled
    @State private var mods: [MagiskModule] = []
    @State private var note: String?
    @State private var showImporter = false

    var body: some View {
        List {
            Section {
                Toggle(T("面具（沙箱模拟）"), isOn: $on)
                Text(T("沙箱模拟，非真 Magisk，不真挂载"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    showImporter = true
                } label: {
                    Label(T("安装模块 zip"),
                          systemImage: "plus")
                }
                .disabled(!on)
                if let note {
                    Text(note).font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section(T("模块") + " (\(mods.count))") {
                ForEach(mods) { m in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.name).lineLimit(1)
                            Text("\(m.id) \(m.version) \(m.author)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { m.enabled },
                            set: { v in
                                MagiskStore.setEnabled(m, v)
                                reload()
                            }))
                        .labelsHidden()
                        Button(role: .destructive) {
                            MagiskStore.uninstall(m)
                            reload()
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle(T("面具"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .onChange(of: on) { v in
            PluginSettings.magiskEnabled = v
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.zip]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            note = MagiskStore.install(zipURL: url)
            reload()
        }
    }

    private func reload() { mods = MagiskStore.modules() }
}
#endif
