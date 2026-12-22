import SwiftUI

// StoreView — 商店（参照 Gnoix 自带商店形态，数据源 Komi）。
// 标题「商店」/顶部搜索/横向分类条/卡片列表/状态按钮四态/
// 更新角标筛选/详情页/后台下载条/来源页/添加链接。

struct StoreView: View {
    @ObservedObject private var language = LanguageStore.shared
    @ObservedObject var registry: AppRegistry
    var onLaunch: (InstalledApp) -> Void
    @ObservedObject private var downloads = DownloadManager.shared
    @Environment(\.dismiss) private var dismiss

    // 两级分类：先分商店（komi/custom:…），
    // 再在商店内细分（Komi sections）。
    @State private var store = StoreService.selectedSource
    @State private var section = "all"
    @State private var apps: [StoreApp] = []
    @State private var query = ""
    @State private var loading = false
    @State private var loadError: String?
    @State private var onlyUpdates = false
    @State private var detail: StoreApp?
    @State private var showDownloads = false
    @State private var showSources = false
    @State private var showAddLink = false
    @State private var customSources: [CustomSource] = []
    @State private var notice: String?
    // w71: 覆盖被锁应用（更新/重新安装）先验证再下载。
    @State private var verifyGetApp: StoreApp?
    @State private var detailVerifiedPackage: String?

    private var repoMap: [String: String] { StoreService.shared.repoMap() }

    private func installedRecord(_ app: StoreApp) -> InstalledApp? {
        guard let pkg = repoMap[app.fullName] else { return nil }
        return registry.record(for: pkg)
    }

    private func hasUpdate(_ app: StoreApp) -> Bool {
        guard let record = installedRecord(app),
              let tag = app.latestReleaseTag,
              let ver = record.versionName else { return false }
        let t = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        /* w71: 数值分段比较，字典序会漏报 1.10>1.9 类更新 */
        func parts(_ v: String) -> [Int] {
            v.split(whereSeparator: { !$0.isNumber })
                .map { Int($0) ?? 0 }
        }
        let a = parts(t), b = parts(ver)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private var updateCount: Int { apps.filter { hasUpdate($0) }.count }

    private var displayed: [StoreApp] {
        onlyUpdates ? apps.filter { hasUpdate($0) } : apps
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField(T("搜索"), text: $query)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .submitLabel(.search)
                        .onSubmit { Task { await runSearch() } }
                    if !query.isEmpty {
                        Button { query = ""; Task { await load() } } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ACTheme.cardBackground,
                            in: RoundedRectangle(cornerRadius: 16,
                                                 style: .continuous))
                .padding(.horizontal, 16)
                .padding(.top, 10)

                // 一级：商店
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chip("Komi", selected: store == "komi") {
                            selectSource("komi")
                        }
                        chip("HiWiki",
                             selected: store == "hiwiki") {
                            selectSource("hiwiki")
                        }
                        ForEach(customSources) { source in
                            chip(ZhText.sourceName(source.name),
                                 selected: store
                                    == "custom:\(source.url)") {
                                selectSource(
                                    "custom:\(source.url)")
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                }
                // 二级：商店内分类
                if store == "komi" {
                    ScrollView(.horizontal,
                               showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(StoreService.sections,
                                    id: \.id) { s in
                                chip(s.title,
                                     selected: section
                                        == s.id) {
                                    section = s.id
                                    query = ""
                                    Task { await load() }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                } else {
                    Spacer().frame(height: 10)
                }

                if downloads.activeCount > 0 {
                    Button { showDownloads = true } label: {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(T("后台下载中…"))
                                .font(.footnote)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(ACTheme.accentSoft,
                                    in: RoundedRectangle(cornerRadius: 12,
                                                         style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }

                if onlyUpdates {
                    HStack {
                        Text(T("仅显示有更新（") + "\(displayed.count)" + "）")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(T("全部")) { onlyUpdates = false }
                            .font(.footnote)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                }

                if loading && apps.isEmpty {
                    Spacer()
                    ProgressView()
                    Spacer()
                } else if displayed.isEmpty {
                    Spacer()
                    ACEmptyState(
                        title: loadError ?? T("暂无应用"),
                        hint: loadError != nil ? T("下拉重试") : nil)
                    Spacer()
                } else {
                    List {
                        ForEach(displayed) { app in
                            StoreRow(app: app,
                                     installed: installedRecord(app),
                                     update: hasUpdate(app),
                                     onTap: { detail = app },
                                     onGet: { get(app) },
                                     onLaunch: {
                                         if let r = installedRecord(app) {
                                             onLaunch(r)
                                         }
                                     })
                            .listRowBackground(Color.clear)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable { await load(force: true) }
                }
            }
            // w71: iPad/展开时限宽居中，列表行不拉伸变形。
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .acPage()
            .navigationTitle(T("商店"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onlyUpdates.toggle()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .overlay(alignment: .topTrailing) {
                                if updateCount > 0 {
                                    Text("\(updateCount)")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .background(Color.red, in: Capsule())
                                        .offset(x: 10, y: -8)
                                }
                            }
                    }
                    .accessibilityLabel(onlyUpdates ? T("显示全部") : T("仅显示有更新"))
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showAddLink = true } label: {
                        Image(systemName: "link.badge.plus")
                    }
                    .accessibilityLabel(T("添加链接"))
                    Button { showSources = true } label: {
                        Image(systemName: "list.bullet")
                    }
                    .accessibilityLabel(T("来源"))
                    Button(T("完成")) { dismiss() }
                }
            }
            .sheet(item: $detail,
                   onDismiss: { detailVerifiedPackage = nil }) { app in
                StoreDetailView(app: app,
                                registry: registry,
                                source: store,
                                onSwitchKomi: {
                                    detail = nil
                                    selectSource("komi")
                                },
                                verifiedPackage:
                                    detailVerifiedPackage,
                                installed: installedRecord(app),
                                update: hasUpdate(app),
                                onLaunch: {
                                    if let r = installedRecord(app) {
                                        detail = nil
                                        onLaunch(r)
                                    }
                                })
            }
            .sheet(isPresented: $showDownloads) {
                DownloadsView()
            }
            .sheet(isPresented: $showSources) {
                SourcesView(registry: registry,
                            customSources: $customSources,
                            selected: $store) {
                    Task { await load(force: true) }
                }
            }
            .sheet(isPresented: $showAddLink) {
                AddLinkView(registry: registry,
                            customSources: $customSources) { msg in
                    notice = msg
                }
            }
            .sheet(item: $verifyGetApp) { app in
                AppLockVerifyView(registry: registry) {
                    startGet(app, verifiedPackage:
                        installedRecord(app)?.packageName)
                }
            }
            // w71: 下载完落盘前待验证（添加链接未知包名 /
            // 下载期间新上锁）在这里弹验证，取消不安装。
            .sheet(isPresented: Binding(
                get: { downloads.pendingVerifyID != nil },
                set: { if !$0 { downloads.dismissVerifyPrompt() } }
            )) {
                if let id = downloads.pendingVerifyID {
                    AppLockVerifyView(registry: registry) {
                        downloads.confirmVerify(id)
                    }
                }
            }
            .alert(T("提示"),
                   isPresented: Binding(get: { notice != nil },
                                        set: { if !$0 { notice = nil } }),
                   presenting: notice) { _ in
                Button(T("好"), role: .cancel) {}
            } message: { text in Text(text) }
            .task {
                _ = ZhDescriptions.loadedCount
                downloads.registry = registry
                downloads.onWarnings = { notice = $0 }
                customSources = StoreService.shared.customSources()
                if store.hasPrefix("custom:"),
                   !customSources.contains(where: {
                       "custom:\($0.url)" == store }) {
                    store = "komi"
                    StoreService.selectedSource = "komi"
                }
                if store == "komi",
                   let cached = StoreService.shared.cached(section + "-v2") {
                    apps = cached
                }
                await load()
            }
        }
    }

    private func chip(_ title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(selected ? ACTheme.accent : ACTheme.cardBackground,
                            in: Capsule())
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func selectSource(_ next: String) {
        store = next
        StoreService.selectedSource = next
        query = ""
        apps = []
        Task { await load() }
    }

    private func load(force: Bool = false) async {
        loading = true
        loadError = nil
        if store == "hiwiki" {
            if let list = await StoreService.shared
                .loadHiWiki(force: force), !list.isEmpty {
                apps = list
            } else {
                apps = []
                loadError = T("HiWiki 加载失败")
            }
        } else if store.hasPrefix("custom:") {
            let url = String(store.dropFirst("custom:".count))
            if let source = customSources.first(where: { $0.url == url }) {
                if let list = await StoreService.shared.loadCustom(
                    source, force: force) {
                    apps = list
                } else {
                    loadError = T("加载失败")
                }
            }
        } else {
            let list = await StoreService.shared.loadSection(
                section, force: force)
            apps = list
            if list.isEmpty { loadError = T("加载失败") }
        }
        loading = false
    }

    private func runSearch() async {
        guard !query.isEmpty else { return }
        loading = true
        apps = store == "hiwiki"
            ? await StoreService.shared.searchHiWiki(query)
            : await StoreService.shared.search(query)
        if apps.isEmpty { loadError = T("没找到") }
        loading = false
    }

    private func get(_ app: StoreApp) {
        // w71: 已装且被锁（更新/重新安装）先验证；
        // 新装/未锁直行。落盘前还会按真实包名重读。
        if installedRecord(app)?.locked == true {
            verifyGetApp = app
            return
        }
        startGet(app, verifiedPackage: nil)
    }

    private func startGet(_ app: StoreApp,
                          verifiedPackage: String?) {
        if let direct = app.downloadURL, !direct.isEmpty {
            downloads.start(title: app.name, url: direct,
                            fileName: (direct as NSString).lastPathComponent,
                            repo: app.fullName,
                            verifiedPackage: verifiedPackage)
            return
        }
        detailVerifiedPackage = verifiedPackage
        detail = app
    }
}

private struct StoreRow: View {
    @ObservedObject private var language = LanguageStore.shared
    let app: StoreApp
    let installed: InstalledApp?
    let update: Bool
    var onTap: () -> Void
    var onGet: () -> Void
    var onLaunch: () -> Void
    @ObservedObject private var downloads = DownloadManager.shared

    private var item: DownloadItem? {
        downloads.items.first { $0.repo == app.fullName
            || $0.title == app.name }
    }

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: app.avatarUrl.flatMap(URL.init(string:))) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Image(systemName: "app.fill")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 48, height: 48)
            .background(ACTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(ZhDescriptions.description(fullName: app.fullName, original: app.description) ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(metaLine)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if let hint = app.weakHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 4)
            stateButton
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
        .contextMenu {
            if installed != nil {
                Button { onLaunch() } label: {
                    Label(T("启动"), systemImage: "play.fill")
                }
                Button { onGet() } label: {
                    Label(T("重新安装"), systemImage: "arrow.clockwise")
                }
            }
        }
    }

    private var metaLine: String {
        var parts: [String] = []
        if let tag = app.latestReleaseTag { parts.append(tag) }
        parts.append(app.owner.isEmpty ? "GitHub" : app.owner)
        if app.stars > 0 { parts.append(T("星标 ") + "\(app.stars)") }
        if let lang = app.language { parts.append(ZhText.language(lang)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var stateButton: some View {
        if let item {
            switch item.state {
            case .downloading:
                Text("\(Int(item.progress * 100))%")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ACTheme.accent)
            case .paused:
                Button(T("继续")) { downloads.resume(item.id) }
                    .buttonStyle(.bordered).controlSize(.small)
            case .installing:
                Text(T("安装中"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            case .awaitingVerify:
                Button(T("验证")) {
                    downloads.requestVerify(item.id)
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .tint(ACTheme.accent)
            case .failed:
                Button(T("重试")) { downloads.retry(item.id) }
                    .buttonStyle(.bordered).controlSize(.small)
            case .done:
                Text(T("已安装"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        } else if installed != nil && update {
            Button(T("更新")) { onGet() }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .tint(ACTheme.accent)
        } else if installed != nil {
            Text(T("已安装"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        } else {
            Button(T("获取")) { onGet() }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .tint(ACTheme.accent)
        }
    }
}

private struct StoreDetailView: View {
    @ObservedObject private var language = LanguageStore.shared
    let app: StoreApp
    let registry: AppRegistry
    var source: String = "komi"
    var onSwitchKomi: (() -> Void)? = nil
    var verifiedPackage: String? = nil
    let installed: InstalledApp?
    let update: Bool
    var onLaunch: () -> Void
    @ObservedObject private var downloads = DownloadManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var assets: [StoreAsset] = []
    @State private var loadingAssets = false
    @State private var assetError: String?
    // w71: 详情页资产/direct 覆盖被锁应用先验证。
    @State private var showVerify = false
    @State private var pendingStart: ((String?) -> Void)?
    @Environment(\.openURL) private var openURL

    private func gatedStart(_ action: @escaping (String?) -> Void) {
        let fresh = installed.flatMap {
            registry.record(for: $0.packageName)
        }
        if fresh?.locked == true,
           verifiedPackage != fresh?.packageName {
            pendingStart = action
            showVerify = true
        } else {
            action(verifiedPackage)
        }
    }

    private func loadAssets(force: Bool) async {
        guard app.downloadURL == nil else { return }
        if let host = app.sourceHost, !host.isEmpty,
           host.lowercased() != "github" {
            assetError = T("非 GitHub 来源，暂不支持")
            return
        }
        loadingAssets = true
        assetError = nil
        switch await StoreService.shared.latestAssetsResult(
            repo: app.fullName, force: force,
            source: source) {
        case .ok(let list, _):
            assets = list
        case .failed(let reason):
            assets = []
            switch reason {
            case "rate-limited":
                assetError = T("GitHub 限流，稍后再试")
            case "network":
                assetError = T("网络不通，检查连接后重试")
            case "no-apk":
                assetError = T("没有可下载的 APK")
            case "hiwiki-missing":
                assetError = T("HiWiki 未收录")
            default:
                assetError = T("加载失败") + "（" + reason + "）"
            }
        }
        loadingAssets = false
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        AsyncImage(url: app.avatarUrl.flatMap(URL.init(string:))) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                            } else {
                                Image(systemName: "app.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 72, height: 72)
                        .background(ACTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 16,
                                                    style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.name)
                                .font(.title3.weight(.semibold))
                            Text(app.fullName)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if let hint = app.weakHint {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    if let desc = ZhDescriptions.description(
                        fullName: app.fullName,
                        original: app.description), !desc.isEmpty {
                        Text(desc).font(.subheadline)
                    }
                    if !app.topics.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(app.topics.prefix(4)),
                                        id: \.self) { topic in
                                    Text(ZhText.topic(topic))
                                        .font(.caption2)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(ACTheme.cardBackground,
                                                    in: Capsule())
                                }
                            }
                        }
                    }
                }
                Section {
                    LabeledContent(T("来源"), value: app.owner.isEmpty ? "GitHub" : app.owner)
                    LabeledContent(T("包名"), value: installed?.packageName ?? T("安装后可见"))
                    LabeledContent(T("版本"),
                                   value: app.latestReleaseTag ?? "—")
                    if let lang = app.language {
                        LabeledContent(T("语言"), value: ZhText.language(lang))
                    }
                    if app.stars > 0 {
                        LabeledContent(T("星标"), value: "\(app.stars)")
                    }
                    if let license = app.license {
                        LabeledContent(T("许可"), value: ZhText.license(license))
                    }
                } header: {
                    Text(T("信息"))
                }
                Section {
                    if loadingAssets {
                        HStack { ProgressView(); Text(T("加载中…")) }
                    } else if let assetError {
                        Text(assetError).foregroundStyle(.secondary)
                        Button(T("重试")) {
                            Task { await loadAssets(force: true) }
                        }
                        if source == "hiwiki" {
                            Button(T("切回 Komi")) {
                                onSwitchKomi?()
                            }
                        }
                    } else if assets.isEmpty
                        && app.downloadURL == nil {
                        Text(T("没有可下载的 APK")).foregroundStyle(.secondary)
                    }
                    ForEach(assets) { asset in
                        Button {
                            gatedStart { vp in
                                downloads.start(
                                    title: app.name, url: asset.url,
                                    fileName: asset.name,
                                    digest: asset.digest,
                                    repo: app.fullName,
                                    verifiedPackage: vp)
                                dismiss()
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(asset.name).lineLimit(1)
                                    if let hint = ZhText.archHint(asset.name) {
                                        Text(hint).font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if asset.size > 0 {
                                    Text(ZhText.byteCount(asset.size))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let direct = app.downloadURL {
                        Button {
                            gatedStart { vp in
                                downloads.start(
                                    title: app.name, url: direct,
                                    fileName: (direct as NSString).lastPathComponent,
                                    repo: app.fullName,
                                    verifiedPackage: vp)
                                dismiss()
                            }
                        } label: {
                            Text(installed == nil ? T("获取") : (update ? T("更新") : T("重新安装")))
                        }
                    }
                    if installed != nil {
                        Button {
                            onLaunch()
                        } label: {
                            Label(T("启动"), systemImage: "play.fill")
                        }
                    }
                } header: {
                    Text(installed == nil ? T("获取") : (update ? T("更新") : T("已安装")))
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("应用详情"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
            .sheet(isPresented: $showVerify) {
                AppLockVerifyView(registry: registry) {
                    let action = pendingStart
                    pendingStart = nil
                    action?(installed?.packageName)
                }
            }
            .task { await loadAssets(force: false) }
        }
    }
}

private struct DownloadsView: View {
    @ObservedObject private var language = LanguageStore.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if downloads.items.isEmpty {
                    Text(T("暂无下载")).foregroundStyle(.secondary)
                }
                ForEach(downloads.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(item.title).lineLimit(1)
                            Spacer()
                            Text(stateText(item))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: item.progress)
                            .tint(ACTheme.accent)
                        if let error = item.error {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        HStack(spacing: 12) {
                            if item.state == .downloading {
                                Button(T("暂停")) { downloads.pause(item.id) }
                            }
                            if item.state == .paused {
                                Button(T("继续")) { downloads.resume(item.id) }
                            }
                            if item.state == .failed {
                                Button(T("重试")) { downloads.retry(item.id) }
                            }
                            if item.state == .awaitingVerify {
                                Button(T("验证")) {
                                    // 验证页在商店页呈现，
                                    // 先关下载页再弹。
                                    dismiss()
                                    DispatchQueue.main.asyncAfter(
                                        deadline: .now() + 0.4) {
                                        downloads.requestVerify(
                                            item.id)
                                    }
                                }
                            }
                            if item.state != .installing && item.state != .done {
                                Button(T("取消"), role: .destructive) {
                                    downloads.cancel(item.id)
                                }
                            }
                        }
                        .font(.subheadline)
                    }
                    .padding(.vertical, 4)
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("下载"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
        }
    }

    private func stateText(_ item: DownloadItem) -> String {
        switch item.state {
        case .downloading: return "\(Int(item.progress * 100))%"
        case .paused: return T("已暂停")
        case .installing: return item.stage ?? T("安装中")
        case .awaitingVerify: return T("待验证")
        case .done: return T("已安装")
        case .failed: return T("失败")
        }
    }
}

private struct SourcesView: View {
    @ObservedObject private var language = LanguageStore.shared
    let registry: AppRegistry
    @Binding var customSources: [CustomSource]
    @Binding var selected: String
    var onRefresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showAddLink = false
    @State private var notice: String?

    private func pick(_ id: String) {
        selected = id
        StoreService.selectedSource = id
        onRefresh()
    }

    private func sourceRow(name: String, tag: String,
                           id: String) -> some View {
        Button { pick(id) } label: {
            HStack {
                Text(name).foregroundStyle(.primary)
                Spacer()
                Text(tag).foregroundStyle(.secondary)
                if selected == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(ACTheme.accent)
                }
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    sourceRow(name: "Komi", tag: T("内置"),
                              id: "komi")
                    sourceRow(name: "HiWiki",
                              tag: T("内置备用"), id: "hiwiki")
                    ForEach(customSources) { source in
                        Button {
                            pick("custom:\(source.url)")
                        } label: {
                            HStack {
                                VStack(alignment: .leading,
                                       spacing: 2) {
                                    Text(ZhText.sourceName(
                                        source.name))
                                        .foregroundStyle(.primary)
                                    Text(source.url)
                                        .font(.caption)
                                        .foregroundStyle(
                                            .secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if selected
                                    == "custom:\(source.url)" {
                                    Image(systemName:
                                            "checkmark")
                                        .foregroundStyle(
                                            ACTheme.accent)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        customSources.remove(atOffsets: offsets)
                        StoreService.shared.saveCustomSources(customSources)
                    }
                } header: {
                    Text(T("来源"))
                }
                Section {
                    Button {
                        StoreService.shared.clearCache()
                        onRefresh()
                        notice = T("已刷新")
                    } label: {
                        Label(T("刷新目录"), systemImage: "arrow.clockwise")
                    }
                    Button {
                        StoreService.shared.clearCache()
                        notice = T("已清缓存")
                    } label: {
                        Label(T("清缓存"), systemImage: "trash")
                    }
                    Button {
                        showAddLink = true
                    } label: {
                        Label(T("添加链接"), systemImage: "link.badge.plus")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("来源"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
            .sheet(isPresented: $showAddLink) {
                AddLinkView(registry: registry,
                            customSources: $customSources) { msg in
                    notice = msg
                }
            }
            .alert(T("提示"),
                   isPresented: Binding(get: { notice != nil },
                                        set: { if !$0 { notice = nil } }),
                   presenting: notice) { _ in
                Button(T("好"), role: .cancel) {}
            } message: { text in Text(text) }
        }
    }
}

private struct AddLinkView: View {
    @ObservedObject private var language = LanguageStore.shared
    let registry: AppRegistry
    @Binding var customSources: [CustomSource]
    var onNotice: (String) -> Void
    @ObservedObject private var downloads = DownloadManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var history: [String] = []
    @State private var assets: [StoreAsset] = []
    @State private var repoForAssets: String?
    @State private var working = false
    @State private var confirmInstall: (title: String, url: String,
                                       fileName: String, digest: String?,
                                       repo: String?)?
    // w71: 链接指向已装被锁应用时先验证（直链未知包名
    // 由下载落盘前的待验证门兜底）。
    @State private var showVerify = false
    @State private var pendingConfirm: (title: String, url: String,
                                        fileName: String,
                                        digest: String?,
                                        repo: String?,
                                        packageName: String)?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField(T("粘贴链接"), text: $link)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                    Button(working ? T("处理中…") : T("添加")) {
                        Task { await handle(link) }
                    }
                    .disabled(link.isEmpty || working)
                } footer: {
                    Text(T("APK 直链 / GitHub 仓库 / 目录 JSON"))
                }
                if !assets.isEmpty {
                    Section {
                        ForEach(assets) { asset in
                            Button {
                                confirmInstall = (repoForAssets ?? asset.name,
                                                  asset.url, asset.name,
                                                  asset.digest, repoForAssets)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(asset.name).lineLimit(1)
                                        if let hint = ZhText.archHint(asset.name) {
                                            Text(hint).font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Text(ZhText.byteCount(asset.size))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        Text(T("选择 APK"))
                    }
                }
                if !history.isEmpty {
                    Section {
                        ForEach(history, id: \.self) { item in
                            Button {
                                link = item
                                Task { await handle(item) }
                            } label: {
                                Text(item).lineLimit(1)
                            }
                        }
                        .onDelete { offsets in
                            for i in offsets {
                                StoreService.shared.removeHistory(history[i])
                            }
                            history = StoreService.shared.linkHistory()
                        }
                    } header: {
                        Text(T("历史"))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("添加链接"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
            .onAppear { history = StoreService.shared.linkHistory() }
            .alert(T("来源自加链接，请确认可信"),
                   isPresented: Binding(
                    get: { confirmInstall != nil },
                    set: { if !$0 { confirmInstall = nil } })) {
                Button(T("下载安装")) {
                    if let c = confirmInstall {
                        let pkg = c.repo.flatMap {
                            StoreService.shared.repoMap()[$0]
                        }
                        if let pkg,
                           registry.record(for: pkg)?.locked
                            == true {
                            pendingConfirm = (c.title, c.url,
                                              c.fileName, c.digest,
                                              c.repo, pkg)
                            confirmInstall = nil
                            showVerify = true
                            return
                        }
                        downloads.start(title: c.title, url: c.url,
                                        fileName: c.fileName,
                                        digest: c.digest, repo: c.repo,
                                        fromLink: true)
                        StoreLog.hit("link")
                    }
                    confirmInstall = nil
                    dismiss()
                }
                Button(T("取消"), role: .cancel) { confirmInstall = nil }
            }
            .sheet(isPresented: $showVerify) {
                AppLockVerifyView(registry: registry) {
                    if let c = pendingConfirm {
                        downloads.start(
                            title: c.title, url: c.url,
                            fileName: c.fileName,
                            digest: c.digest, repo: c.repo,
                            fromLink: true,
                            verifiedPackage: c.packageName)
                        StoreLog.hit("link")
                    }
                    pendingConfirm = nil
                    dismiss()
                }
            }
        }
    }

    private func handle(_ raw: String) async {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text),
              url.scheme == "https" || url.scheme == "http" else {
            onNotice(T("链接不对"))
            return
        }
        working = true
        defer { working = false }
        StoreService.shared.addHistory(text)
        history = StoreService.shared.linkHistory()
        let ext = url.pathExtension.lowercased()
        // a) APK 直链
        if ["apk", "apks", "xapk", "apkm"].contains(ext) {
            confirmInstall = (url.lastPathComponent, text,
                              url.lastPathComponent, nil, nil)
            return
        }
        // b) GitHub 仓库 / releases
        if url.host?.contains("github.com") == true {
            let parts = url.path.split(separator: "/").map(String.init)
            if parts.count >= 2 {
                let repo = "\(parts[0])/\(parts[1])"
                if let list = await StoreService.shared.latestAssets(repo: repo),
                   !list.isEmpty {
                    assets = list
                    repoForAssets = repo
                    StoreLog.hit("link")
                    return
                }
                onNotice(T("没找到 APK"))
                return
            }
        }
        // c) 自定义目录源 JSON
        if let list = await StoreService.shared.loadCustom(
            CustomSource(name: url.host ?? T("自定义源"), url: text),
            force: true), !list.isEmpty {
            let source = CustomSource(name: url.host ?? T("自定义源"), url: text)
            if !customSources.contains(source) {
                customSources.append(source)
                StoreService.shared.saveCustomSources(customSources)
            }
            StoreLog.hit("link")
            onNotice(T("已添加源"))
            dismiss()
            return
        }
        // 响应为 APK 的直链（无扩展名）：试下载，安装链会校验。
        confirmInstall = (url.lastPathComponent, text,
                          url.lastPathComponent + ".apk", nil, nil)
    }
}
