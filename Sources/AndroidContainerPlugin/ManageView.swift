import SwiftUI
import UniformTypeIdentifiers

// 管理页：选 APK（可多选主包+分包，或 .apks/.xapk）→ 一键安装。
struct ManageView: View {
    @ObservedObject private var language = LanguageStore.shared
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var appearance = ACAppearance.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showPicker = false
    @State private var pickedInfo: ApkInfo?
    @State private var pickedURL: URL?
    @State private var pickedSplits: [URL] = []
    @State private var errorText: String?
    @State private var isWorking = false
    @State private var progressText = ""
    @State private var progressValue = 0.0
    @State private var doneText: String?
    // w71: 覆盖被锁应用先验证。
    @State private var showVerify = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let info = pickedInfo {
                    VStack(spacing: 10) {
                        AppIconTile(imageData: info.iconData, size: 60)
                            .shadow(color: .black.opacity(0.10),
                                    radius: 10, y: 4)
                        VStack(spacing: 3) {
                            Text(info.label)
                                .font(.title3.weight(.semibold))
                                .lineLimit(1)
                            Text(info.packageName)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Text(T("版本 ") + "\(info.versionName ?? "—")"
                             + (pickedSplits.isEmpty
                                ? "" : T(" · 分包 ") + "\(pickedSplits.count)" + T(" 个")))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color(.tertiarySystemFill),
                                        in: Capsule())
                        ForEach(info.compatWarnings, id: \.self) { warning in
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(warning)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.orange.opacity(0.12),
                                        in: RoundedRectangle(
                                            cornerRadius: 10,
                                            style: .continuous))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 18)
                    .acCard(radius: 20)
                    .padding(.horizontal, 16)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))

                    if isWorking {
                        VStack(spacing: 8) {
                            ProgressView(value: progressValue)
                                .tint(ACTheme.accent)
                            Text(progressText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .acCard(radius: 14)
                        .padding(.horizontal, 16)
                    }

                    Button {
                        install()
                    } label: {
                        Text(isWorking ? T("安装中…") : T("一键安装"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(ACTheme.accent)
                    .disabled(isWorking || info.isSplit)
                    .padding(.horizontal, 16)
                } else {
                    ACEmptyState(title: T("选一个 APK 安装"),
                                 hint: T("分包和主包一起选"))
                }

                if let doneText {
                    Label(doneText, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(ACTheme.accent)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(ACTheme.accentSoft,
                                    in: RoundedRectangle(cornerRadius: 12,
                                                         style: .continuous))
                        .padding(.horizontal, 16)
                }
                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.red.opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: 12,
                                                         style: .continuous))
                        .padding(.horizontal, 16)
                }

                Spacer()

                Button {
                    showPicker = true
                } label: {
                    Label(T("选择 APK"), systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .tint(ACTheme.accent)
                .disabled(isWorking)
                .padding(.horizontal, 16)

                VersionFooter()
            }
            // w71: iPad/展开时限宽居中，不拉成整屏宽卡。
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .padding(.top, 16)
            .acPage()
            .animation(.easeInOut(duration: 0.2), value: pickedInfo?.packageName)
            .navigationTitle(T("管理"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
            .fileImporter(isPresented: $showPicker,
                          allowedContentTypes: apkTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    pick(urls: urls)
                case .failure(let error):
                    errorText = ErrorZh.map(error, fallback: T("选文件失败，请重试"))
                }
            }
            .sheet(isPresented: $showVerify) {
                AppLockVerifyView(registry: registry) {
                    doInstall(allowLockedOverwrite: true)
                }
            }
        }
    }

    private var apkTypes: [UTType] {
        ["apk", "apks", "xapk", "apkm"].compactMap {
            UTType(filenameExtension: $0)
        } + [.data]
    }

    /// 选中文件 → 暂存副本 → 分出主包与分包。
    /// .apks/.xapk/.apkm 先解出里面的 APK。
    private func pick(urls: [URL]) {
        errorText = nil
        doneText = nil
        pickedInfo = nil
        pickedURL = nil
        pickedSplits = []
        do {
            var apkURLs: [URL] = []
            for url in urls {
                let didStart = url.startAccessingSecurityScopedResource()
                defer { if didStart { url.stopAccessingSecurityScopedResource() } }
                let ext = url.pathExtension.lowercased()
                if ext == "apk" {
                    apkURLs.append(try stageCopy(url))
                } else {
                    let bundle = try stageCopy(url)
                    let entries = ApkParser.bundleApkEntries(bundleURL: bundle)
                    guard !entries.isEmpty else {
                        throw ApkParserError.notAnApk(url.lastPathComponent)
                    }
                    for entry in entries {
                        guard let data = ApkParser.readEntry(
                            apkURL: bundle, name: entry,
                            limit: 1 << 30) else {
                            throw ApkParserError.unreadableEntry(entry)
                        }
                        let tmp = FileManager.default.temporaryDirectory
                            .appendingPathComponent(UUID().uuidString)
                            .appendingPathExtension("apk")
                        try data.write(to: tmp)
                        apkURLs.append(tmp)
                    }
                    try? FileManager.default.removeItem(at: bundle)
                }
            }
            let infos = try apkURLs.map { try ApkParser.apkInfo(apkURL: $0) }
            let bases = infos.filter { !$0.isSplit }
            guard bases.count == 1, let base = bases.first else {
                throw ApkParserError.notAnApk(
                    bases.isEmpty ? T("只有分包，缺主包") : T("选了多个主包"))
            }
            // w71: drop other-ABI config splits, keep arm64/
            // language/density/feature splits.
            let splits = ApkParser.selectSplits(
                infos.filter { $0.isSplit })
            guard splits.allSatisfy({ $0.packageName == base.packageName })
            else {
                throw ApkParserError.notAnApk(T("分包和主包不是同一个应用"))
            }
            pickedInfo = base
            pickedURL = base.apkURL
            pickedSplits = splits.map(\.apkURL)
        } catch {
            errorText = ErrorZh.map(error, fallback: T("操作失败，请重试"))
        }
    }

    private func stageCopy(_ url: URL) throws -> URL {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(url.pathExtension)
        try FileManager.default.copyItem(at: url, to: tmp)
        return tmp
    }

    private func install() {
        guard let info = pickedInfo else { return }
        // w71: 同包名已装且被锁先验证，取消/失败不安装；
        // 新装/未锁直行。安装器还会兜底重读。
        if registry.record(for: info.packageName)?.locked == true {
            showVerify = true
            return
        }
        doInstall(allowLockedOverwrite: false)
    }

    private func doInstall(allowLockedOverwrite: Bool) {
        guard let apkURL = pickedURL, pickedInfo != nil else { return }
        let splits = pickedSplits
        isWorking = true
        errorText = nil
        doneText = nil
        progressValue = 0
        progressText = T("开始安装…")
        Task {
            do {
                let record = try await ApkInstaller.install(
                    apkURL: apkURL, splitURLs: splits,
                    registry: registry,
                    allowLockedOverwrite: allowLockedOverwrite
                ) { value, text in
                    Task { @MainActor in
                        progressValue = value
                        progressText = text
                    }
                }
                await MainActor.run {
                    isWorking = false
                    doneText = T("已安装《") + "\(record.label)" + T("》，重启 Gnoix 后点图标启动")
                    pickedInfo = nil
                    pickedURL = nil
                    pickedSplits = []
                    try? FileManager.default.removeItem(at: apkURL)
                    for split in splits {
                        try? FileManager.default.removeItem(at: split)
                    }
                }
            } catch {
                await MainActor.run {
                    isWorking = false
                    errorText = ErrorZh.map(error, fallback: T("操作失败，请重试"))
                }
            }
        }
    }
}
