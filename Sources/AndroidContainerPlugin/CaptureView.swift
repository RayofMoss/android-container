import SwiftUI

// CaptureView — 极客抓包（极客包未导入不显示入口）。
// 记录容器 HTTP 栈请求（客 Documents/capture.log，模板
// 写入）；HTTPS 只记连接信息不解密，明文需应用信任容器
// CA、证书绑定应用看不到，自带网络栈的应用也记不到。
struct CaptureView: View {
    @ObservedObject private var language = LanguageStore.shared
    @ObservedObject var registry: AppRegistry
    @Environment(\.dismiss) private var dismiss
    @State private var on = PluginSettings.captureEnabled
    @State private var selectedID: String?
    @State private var text = ""
    @State private var exportURL: URL?
    @State private var query = ""
    @State private var onlyFailed = false
    @State private var stats = ""

    private var files: [(app: InstalledApp, url: URL)] {
        registry.apps.compactMap { app in
            guard let dir = PermissionFile
                .documentsDirectory(for: app) else { return nil }
            return (app, dir.appendingPathComponent(
                "capture.log"))
        }
    }

    private var current: (app: InstalledApp, url: URL)? {
        files.first { $0.app.id == selectedID } ?? files.first
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(T("开启抓包"), isOn: $on)
                        .onChange(of: on) { _ in
                            PluginSettings.captureEnabled = on
                            for app in registry.apps {
                                GpuSettingsFile.write(for: app)
                            }
                        }
                    Text(T("下次启动应用生效"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } footer: {
                    Text(T("HTTPS 只记连接信息，不解密")
                         + "；"
                         + T("明文需应用信任容器 CA，证书绑定应用看不到")
                         + "；"
                         + T("只记容器 HTTP 栈请求"))
                }
                if files.count > 1 {
                    Section {
                        Picker(T("应用"), selection: Binding(
                            get: { current?.app.id ?? "" },
                            set: { selectedID = $0; reload() }
                        )) {
                            ForEach(files, id: \.app.id) { f in
                                Text(f.app.label)
                                    .tag(f.app.id)
                            }
                        }
                    }
                }
                Section {
                    TextField(T("搜索域名/路径"), text: $query)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: query) { _ in reload() }
                    Toggle(T("只看失败"), isOn: $onlyFailed)
                        .onChange(of: onlyFailed) { _ in
                            reload()
                        }
                    if !stats.isEmpty {
                        Text(stats).font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    if text.isEmpty {
                        Text(T("暂无记录"))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(text)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                } header: {
                    Text(T("抓包记录"))
                }
                Section {
                    Button(T("刷新")) { reload() }
                    if let exportURL {
                        ShareLink(item: exportURL) {
                            Label(T("导出") + " .log",
                                  systemImage:
                                    "square.and.arrow.up")
                        }
                    }
                    Button(T("清空"), role: .destructive) {
                        if let cur = current {
                            try? FileManager.default
                                .removeItem(at: cur.url)
                        }
                        reload()
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("抓包"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
            .onAppear { reload() }
        }
    }

    private func reload() {
        guard let cur = current else {
            text = ""
            stats = ""
            exportURL = nil
            return
        }
        let raw = (try? String(contentsOf: cur.url,
                               encoding: .utf8)) ?? ""
        // Show the tail; the file itself is the export.
        var lines = raw.split(separator: "\n",
                              omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty }
        let total = lines.count
        let failed = lines.filter {
            $0.contains("status=0 ")
                || $0.range(of: "status=[45][0-9][0-9]",
                            options: .regularExpression)
                    != nil
        }.count
        stats = total == 0 ? ""
            : "\(total) " + T("条请求") + " · "
                + T("失败") + " \(failed)"
        if onlyFailed {
            lines = lines.filter {
                $0.contains("status=0 ")
                    || $0.range(
                        of: "status=[45][0-9][0-9]",
                        options: .regularExpression)
                        != nil
            }
        }
        if !query.isEmpty {
            lines = lines.filter {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
        text = lines.suffix(300).joined(separator: "\n")
        if raw.isEmpty {
            exportURL = nil
        } else {
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "capture-\(cur.app.packageName).log")
            try? raw.write(to: dst, atomically: true,
                           encoding: .utf8)
            exportURL = dst
        }
    }
}
