import SwiftUI
import UIKit
import GnoixPluginKit

// 主界面（W2）：标题“安卓容器”、搜索框、自建分类条、网格（只显示本插件
// 登记的 apk）、右上角“+”进管理页（一键安装）、版本号可见。
// W2 新增：点图标多任务启动（GnoixMultitaskBridge）、运行中的应用亮绿点、
// 长按删除（运行中先 terminateSession 再删文件，确认框 + 真实报错）。
// W7 新增：工具栏齿轮进全局设置（JIT/多任务开关、导出日志）；长按某应用
// 弹出该应用的单独设置（信息、按应用 JIT/多任务覆盖、导出日志、删除、
// 重装）；点图标按该应用的生效多任务走多任务桥或经典单开。删除只留在
// 按应用设置面板里。
// W8 删掉：主界面全宽大号“导入安装”按钮（W7 加的，分段之下、网格之上）。
// 导入功能只留在管理页（右上角“+”进管理页的“选择 APK 文件”→“一键安装”），
// 主界面不再放导入按钮、进度与结果区、文件选择器。
// W10：长按反馈与提速（见 ForEach 里的 onLongPressGesture：最短按压
// 0.25 秒，按下即触感 + 图标缩放/高亮，面板立即弹出）；登记表搬进
// 插件专属文件夹 Documents/AndroidContainer/（旧位置自动迁移）；
// 点图标启动前写权限交接文件（见 launch）。
// W14：launch 分支前先补写 LCAppInfo JIT 键、把全部决策值写进
// androidcontainer-launch.json 并 NSLog 一行；桥不可用时仍弹
// “多任务不可用”。
// W21：打开插件自动把新模板更新进已安装容器（TemplateUpdater），
// 不用再管理页 + 手动重装；运行中的应用等关掉后自动更新。
// W17：新鲜多任务+JIT 启动时，交接文件带 jitWait+requestID，模板
// 等直挂完成才 prewarm；spawn 后插件自动找 PID 调宿主桥直挂
// （DirectJITService.autoAttachAfterLaunch），不用外部应用。
/// w71: one template-update failure notice. id is the dedup
/// key (package|from-stamp|to-stamp): the same failure is
/// presented once per plugin session; dismissing it never
/// re-presents, retry is an explicit button.
private struct TemplateFailureNotice: Identifiable {
    let id: String
    let text: String
    let pendingPackage: String?
}

struct ContainerHomeView: View {
    @ObservedObject private var language = LanguageStore.shared
    /// 主页分类自建制（w71，Moss 定版）：默认只有「全部」，
    /// 无预设类目；用户新建/改名/删除分类，长按应用加入/移出。
    /// 存储见 HomeCategories.swift。搜索跨分类。

    @StateObject private var registry: AppRegistry
    @ObservedObject private var appearance = ACAppearance.shared
    @State private var query = ""
    @ObservedObject private var homeCategories =
        HomeCategoryStore.shared
    /// nil = 全部（默认）。
    @State private var selectedCategoryID: String?
    @State private var showNewCategory = false
    @State private var newCategoryName = ""
    @State private var renameTarget: HomeCategory?
    @State private var renameName = ""
    @State private var deleteTarget: HomeCategory?
    @State private var showManage = false
    @State private var showAdb = false
    @State private var showModifier = false
    @State private var showStore = false
    @State private var lockTarget: InstalledApp?
    @State private var showSettings = false
    @State private var showRuntime = false
    @State private var runtimePrompted = false
    @ObservedObject private var runtimeManager =
        RuntimePackManager.shared
    @ObservedObject private var geekManager =
        RuntimePackManager.geek
    @ObservedObject private var editionStore =
        EditionStore.shared
    @State private var appSettingsTarget: InstalledApp?
    @State private var runningUUIDs: Set<String> = []
    @State private var runningTimer: Timer?
    @State private var launchAlert: String?
    @State private var noticeText: String?
    // W10：长按反馈——当前被按下的应用（图标缩放/高亮用）与触感发生器。
    // W21：自动模板更新状态（横幅文案/进行中/本次打开已试过防重试刷屏）。
    @State private var templateUpdateText: String?
    @State private var isUpdatingTemplates = false
    @State private var attemptedTemplateUpdates: Set<String> = []
    // w71: failures already presented this session (same
    // dedup key); a dismissed failure never pops again.
    @State private var notifiedTemplateFailures: Set<String> = []
    @State private var templateFailure: TemplateFailureNotice?
    @State private var pressingPackage: String?
    @State private var impact = UIImpactFeedbackGenerator(style: .medium)

    init(context: GnoixModuleContext) {
        // W21：先恢复上次模板更新交换中途崩溃留下的备份，再建
        // 登记表（登记表会过滤目录不在的记录，顺序不能反）。
        TemplateUpdater.recoverInterrupted()
        // Single body: merge legacy clean data and infer
        // the edition before the registry loads.
        EditionStore.migrateLegacyIfNeeded()
        // W10：登记表进插件专属文件夹，旧位置（context.storage）自动迁移。
        _registry = StateObject(wrappedValue: AppRegistry(
            directory: PluginHome.directory,
            migratingFrom: context.storage.dataDirectory))
    }

    private var filteredApps: [InstalledApp] {
        var list = registry.apps
        if !PluginSettings.showHidden {
            list = list.filter { $0.hidden != true }
        }
        if PluginSettings.sortMode == "name" {
            list.sort { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        } else {
            list.sort {
                ($0.lastLaunchedAt ?? $0.installedAt)
                    > ($1.lastLaunchedAt ?? $1.installedAt)
            }
        }
        // 搜索跨分类；无搜索时按自建分类过滤（nil=全部）。
        guard !query.isEmpty else {
            if let cid = selectedCategoryID {
                list = list.filter {
                    homeCategories.contains(
                        package: $0.packageName, categoryID: cid)
                }
            }
            return list
        }
        return list.filter {
            $0.label.localizedCaseInsensitiveContains(query)
                || $0.packageName.localizedCaseInsensitiveContains(query)
        }
    }

    private var folderGroups: [(name: String, apps: [InstalledApp])] {
        let apps = filteredApps
        var groups: [(String, [InstalledApp])] = []
        let ungrouped = apps.filter { ($0.folder ?? "").isEmpty }
        if !ungrouped.isEmpty { groups.append(("", ungrouped)) }
        let names = Set(apps.compactMap { $0.folder }).filter { !$0.isEmpty }.sorted()
        for name in names {
            groups.append((name, apps.filter { $0.folder == name }))
        }
        return groups.map { (name: $0.0, apps: $0.1) }
    }

    /// w71: 网格列数按窗口宽自适应——目标卡宽约 88pt
    /// （间距 12、左右边距 16），4..10 列封顶封底：
    /// 375-430pt 手机 4 列，约 700pt 展开 7 列，
    /// 820pt iPad 竖屏 8 列，1180pt 横屏 10 列。
    static func gridColumns(width: CGFloat) -> [GridItem] {
        let avail = max(0, width - 32)
        let count = min(10, max(4,
            Int(((avail + 12) / 100).rounded())))
        return Array(repeating: GridItem(.flexible(), spacing: 12),
                     count: count)
    }

    @ViewBuilder
    private var runtimeBanner: some View {
        if !editionStore.isReady {
            RuntimeBannerView { showRuntime = true }
        }
    }

    @ViewBuilder
    private var templateBanner: some View {
        TemplateBannerView(
            text: templateUpdateText,
            updating: isUpdatingTemplates) {
            templateUpdateText = nil
        }
    }

    var body: some View {
        // No pack imported: no features, only the guide.
        // Installed apps/data are untouched and reappear
        // once the pack is imported and verified.
        if !editionStore.isReady {
            EditionPackView(embedded: true)
                .onAppear { guideEntered() }
        } else {
            homeBody
        }
    }

    private var homeBody: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 搜索框
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField(T("搜索"), text: $query)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .submitLabel(.search)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(T("清空搜索"))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ACTheme.cardBackground,
                            in: RoundedRectangle(cornerRadius: 16,
                                                 style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16,
                                           style: .continuous)
                    .strokeBorder(ACTheme.hairline, lineWidth: 1))
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .animation(.easeInOut(duration: 0.15), value: query.isEmpty)

                // 分类条（自建制）：全部 + 自建分类 + 新建。
                // 长按自建分类改名/删除。
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        categoryChip(
                            title: T("全部"),
                            selected: selectedCategoryID == nil) {
                            selectedCategoryID = nil
                            NSLog("apkcontainer category: select name=all count=%d src=0e04bc77",
                                  registry.apps.count)
                        }
                        ForEach(homeCategories.categories) { c in
                            categoryChip(
                                title: c.name,
                                selected: selectedCategoryID == c.id) {
                                selectedCategoryID = c.id
                                NSLog("apkcontainer category: select name=%@ count=%d src=0e04bc77",
                                      c.name,
                                      registry.apps.filter {
                                          homeCategories.contains(
                                              package: $0.packageName,
                                              categoryID: c.id)
                                      }.count)
                            }
                            .contextMenu {
                                Button(T("改名")) {
                                    renameName = c.name
                                    renameTarget = c
                                }
                                Button(T("删除分类"),
                                       role: .destructive) {
                                    deleteTarget = c
                                }
                            }
                        }
                        Button {
                            newCategoryName = ""
                            showNewCategory = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(ACTheme.cardBackground,
                                            in: Capsule())
                                .foregroundStyle(Color.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(T("新建分类"))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                #if ANDROID_GEEK
                // w71 工具区：修改器/ADB 独立入口，与应用
                // 网格分开，不参与分类过滤；搜索应用时隐藏。
                if query.isEmpty && editionStore.geekFeaturesVisible {
                    HStack(spacing: 12) {
                        Button { showModifier = true } label: {
                            toolCard(
                                icon: "wrench.and.screwdriver.fill",
                                title: T("修改器"),
                                sub: PluginSettings.modifierEnabled
                                    ? T("开") : T("关"))
                        }
                        .buttonStyle(.plain)
                        Button { showAdb = true } label: {
                            toolCard(icon: "terminal.fill",
                                     title: "ADB",
                                     sub: T("终端"))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }

                #endif
                runtimeBanner
                templateBanner

                // 网格：只显示本插件登记的 apk。
                if filteredApps.isEmpty {
                    ACEmptyState(
                        title: query.isEmpty ? T("还没有应用") : T("没找到"),
                        hint: query.isEmpty ? T("点右上角 + 安装") : nil)
                } else {
                    GeometryReader { geo in
                    ScrollView {
                        ForEach(folderGroups, id: \.name) { group in
                            if !group.name.isEmpty {
                                HStack {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(ACTheme.accent)
                                    Text(group.name)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.top, 10)
                            }
                            // w71: 列数按窗口宽算（单应用不撑宽）：
                            // iPhone 4 列、iPad/展开 6-8 列（横屏至多
                            // 10），分屏/旋转/折叠随窗口重排。
                            LazyVGrid(
                                columns: Self.gridColumns(
                                    width: geo.size.width),
                                spacing: 12
                            ) {
                                ForEach(group.apps) { app in
                                    InstalledAppCell(
                                        app: app,
                                        iconURL: registry.iconURL(for: app),
                                        isRunning: runningUUIDs.contains(app.dataUUID),
                                        isPressed: pressingPackage == app.id
                                    )
                                    .onTapGesture { launchGated(app) }
                                    .onLongPressGesture(minimumDuration: 0.25, pressing: { pressing in
                                        if pressing {
                                            pressingPackage = app.id
                                            impact.impactOccurred()
                                        } else if pressingPackage == app.id {
                                            pressingPackage = nil
                                        }
                                    }) {
                                        appSettingsTarget = app
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 2)
                        }
                        Color.clear.frame(height: 20)
                    }
                    .scrollIndicators(.hidden)
                    .allowsHitTesting(!isUpdatingTemplates)
                    }
                }

                // 版本号可见
                VersionFooter()
            }
            .acPage()
            .animation(.easeInOut(duration: 0.2), value: templateUpdateText)
            .navigationTitle(T("安卓容器"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showStore = true
                    } label: {
                        Image(systemName: "bag.fill")
                            .fontWeight(.medium)
                    }
                    .accessibilityLabel(T("商店"))
                    .disabled(isUpdatingTemplates)
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                            .fontWeight(.medium)
                    }
                    .accessibilityLabel(T("设置"))
                    .disabled(isUpdatingTemplates)
                    Button {
                        showManage = true
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                    }
                    .accessibilityLabel(T("管理"))
                    .disabled(isUpdatingTemplates)
                }
            }
            .sheet(isPresented: $showManage) {
                ManageView(registry: registry)
            }
            .sheet(isPresented: $showStore) {
                StoreView(registry: registry) { app in
                    showStore = false
                    launchGated(app)
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(registry: registry)
            }
            .sheet(isPresented: $showRuntime) {
                EditionPackView()
            }
            #if ANDROID_GEEK
            .sheet(isPresented: $showAdb) {
                NavigationStack {
                    AdbView(registry: registry)
                        .toolbar {
                            ToolbarItem(
                                placement: .topBarTrailing) {
                                Button(T("完成")) {
                                    showAdb = false
                                }
                            }
                        }
                }
            }
            .sheet(isPresented: $showModifier) {
                ModifierSwitchView(registry: registry)
            }
            #endif
            .sheet(item: $appSettingsTarget) { app in
                AppSettingsView(
                    packageName: app.id,
                    registry: registry,
                    isRunning: runningUUIDs.contains(app.dataUUID)
                ) {
                    appSettingsTarget = nil
                    noticeText = T("已删除《") + "\(app.label)" + "》"
                    refreshRunning()
                }
            }
            .onAppear {
                // 无密码记录的孤儿 locked 标记（旧版半锁）清理，
                // 不锁死；有密码的正常锁不受影响。
                AppLock.clearOrphanLocks(registry: registry)
                impact.prepare()
                refreshRunning()
                // Home only exists once packs are ready
                // (guide otherwise), so template updates
                // never race the guide sheet/alerts.
                checkTemplateUpdates()
                runningTimer?.invalidate()
                runningTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                    refreshRunning()
                    // W21：运行中延后的模板更新，关掉后这一拍自动补上。
                    checkTemplateUpdates()
                }
            }
            .onChange(of: editionStore.edition) { _ in
                attemptedTemplateUpdates.removeAll()
                checkTemplateUpdates()
            }
            .onDisappear {
                runningTimer?.invalidate()
                runningTimer = nil
            }
            .alert(T("启动不可用"),
                   isPresented: Binding(
                    get: { launchAlert != nil },
                    set: { if !$0 { launchAlert = nil } }),
                   presenting: launchAlert) { _ in
                Button(T("好"), role: .cancel) {}
            } message: { text in
                Text(text)
            }
            .sheet(item: $lockTarget) { app in
                AppLockUnlockView(app: app, registry: registry) {
                    launch(app)
                }
            }
            .alert(T("提示"),
                   isPresented: Binding(
                    get: { noticeText != nil },
                    set: { if !$0 { noticeText = nil } }),
                   presenting: noticeText) { _ in
                Button(T("好"), role: .cancel) {}
            } message: { text in
                Text(text)
            }
            .alert(T("提示"),
                   isPresented: Binding(
                    get: { templateFailure != nil },
                    set: { if !$0 { templateFailure = nil } }),
                   presenting: templateFailure) { failure in
                Button(T("重试")) {
                    // Explicit retry: clear this key's dedup
                    // so exactly one new attempt runs.
                    attemptedTemplateUpdates.remove(failure.id)
                    notifiedTemplateFailures.remove(failure.id)
                    templateFailure = nil
                    if let pkg = failure.pendingPackage,
                       let app = registry.apps.first(
                           where: { $0.packageName == pkg }) {
                        launch(app)
                    } else {
                        checkTemplateUpdates()
                    }
                }
                Button(T("好"), role: .cancel) {
                    templateFailure = nil
                    if let pkg = failure.pendingPackage,
                       let app = registry.apps.first(
                           where: { $0.packageName == pkg }) {
                        launch(app, skipTemplateUpdate: true)
                    }
                }
            } message: { failure in
                Text(failure.text)
            }
            .alert(T("新建分类"), isPresented: $showNewCategory) {
                TextField(T("分类名"), text: $newCategoryName)
                Button(T("取消"), role: .cancel) {}
                Button(T("好")) {
                    if let c = homeCategories.create(
                        name: newCategoryName) {
                        selectedCategoryID = c.id
                    }
                }
            }
            .alert(T("改名"),
                   isPresented: Binding(
                    get: { renameTarget != nil },
                    set: { if !$0 { renameTarget = nil } }),
                   presenting: renameTarget) { c in
                TextField(T("分类名"), text: $renameName)
                Button(T("取消"), role: .cancel) {}
                Button(T("好")) {
                    homeCategories.rename(id: c.id,
                                          name: renameName)
                }
            }
            .confirmationDialog(
                T("删除分类"),
                isPresented: Binding(
                    get: { deleteTarget != nil },
                    set: { if !$0 { deleteTarget = nil } }),
                presenting: deleteTarget) { c in
                Button(T("删除分类"), role: .destructive) {
                    if selectedCategoryID == c.id {
                        selectedCategoryID = nil
                    }
                    homeCategories.delete(id: c.id)
                }
                Button(T("取消"), role: .cancel) {}
            } message: { c in
                Text(c.name)
            }
        }
    }

    // MARK: - 启动与运行态

    private func refreshRunning() {
        runningUUIDs = MultitaskLauncher.runningDataUUIDs()
    }

    // W21：自动模板更新。打开插件与每 2 秒轮询时检查：模板戳旧的
    // 应用逐个原地更新（保留 app.apk/数据/按应用开关/图标），
    // 不用管理页 + 重装。运行中的等关掉后自动更新；失败的本次
    // 打开不再重试（防每 2 秒刷一次），下次打开插件再试。
    /// w71 dedup key: same app + same from/to stamp = one
    /// attempt and at most one failure notice per session.
    private func templateAttemptKey(_ app: InstalledApp) -> String {
        "\(app.packageName)|"
            + "\(TemplateUpdater.installedStamp(for: app) ?? "none")|"
            + ApkInstaller.currentTemplateStamp
    }

    private func templateFromStamp(_ app: InstalledApp) -> String {
        // Log lines never carry a w-version: a pre-hash
        // stamp migrates in place and logs as legacy.
        let raw = (TemplateUpdater.installedStamp(for: app)
                   ?? "none")
            .replacingOccurrences(of: "android-container-",
                                  with: "")
        let legacy = raw.range(
            of: "(^|[^A-Za-z0-9])[Ww][0-9]",
            options: .regularExpression) != nil
        return legacy ? "legacy" : raw
    }

    /// Present a template failure once per dedup key.
    /// Returns true when presented; when suppressed and a
    /// launch is pending, the old version opens directly.
    @MainActor
    private func presentTemplateFailure(
        key: String, text: String,
        pending: InstalledApp?) -> Bool {
        if notifiedTemplateFailures.contains(key) {
            if let pending {
                launch(pending, skipTemplateUpdate: true)
            }
            return false
        }
        notifiedTemplateFailures.insert(key)
        templateFailure = TemplateFailureNotice(
            id: key, text: text,
            pendingPackage: pending?.packageName)
        return true
    }

    /// w71: heal registry dataUUID from disk LCAppInfo
    /// for every app (other-edition install / host profile
    /// switch / migration relink rewrite it behind our
    /// back). Runs before template checks and launch so
    /// running-state, handoff files and guest logs all use
    /// the data directory the host will actually open.
    @MainActor
    private func reconcileAllUUIDs() {
        for app in registry.apps {
            let outcome = TemplateUpdater.reconcileUUID(
                app, registry: registry, apkVerified: false)
            if let kind = outcome.healedKind {
                guestLog(outcome.app,
                         "template-uuid: result=healed "
                         + "kind=\(kind) src=0e04bc77")
            }
        }
    }

    /// Guide surface entered (no pack yet): log the step
    /// and auto-start the chosen edition's pack download
    /// from the default/configured link. No sheet, no
    /// template update, no feature entries behind it.
    private func guideEntered() {
        GuideLog.write(step: editionStore.guideStep,
                       result: "enter")
        guard editionStore.isChosen else { return }
        if !RuntimePack.isReady {
            runtimeManager.start()
        }
        if editionStore.isGeek && !GeekPack.isReady {
            geekManager.start()
        }
    }

    @MainActor
    private func checkTemplateUpdates() {
        guard editionStore.isReady,
              !isUpdatingTemplates else { return }
        reconcileAllUUIDs()
        let outdated = registry.apps.filter {
            TemplateUpdater.needsUpdate($0)
        }
        guard !outdated.isEmpty else {
            // w71: nothing outdated -> no stale banner.
            templateUpdateText = nil
            return
        }
        let ready = outdated.filter {
            !attemptedTemplateUpdates.contains(
                templateAttemptKey($0))
                && !TemplateUpdater.isRunning($0)
        }
        guard !ready.isEmpty else {
            // Running apps update after they close; already-
            // attempted failures stay quiet. Either way the
            // "updating" banner must not stick (w71 root
            // cause: this branch and the failure branch
            // below left templateUpdateText set forever).
            templateUpdateText = nil
            return
        }
        for app in ready {
            attemptedTemplateUpdates.insert(
                templateAttemptKey(app))
        }
        isUpdatingTemplates = true
        templateUpdateText = T("正在更新…")
        Task.detached(priority: .userInitiated) {
            var updated: [String] = []
            var failures: [(key: String, app: InstalledApp,
                            text: String, reason: String)] = []
            for app in ready {
                let from = await MainActor.run {
                    self.templateFromStamp(app)
                }
                do {
                    let outcome = try await TemplateUpdater.update(
                        app, registry: self.registry) { text in
                        Task { @MainActor in
                            // Late progress callbacks must
                            // not resurrect the banner after
                            // completion cleared it.
                            if self.isUpdatingTemplates {
                                self.templateUpdateText = text
                            }
                        }
                    }
                    updated.append(app.label)
                    await MainActor.run {
                        if let kind = outcome.healedKind {
                            self.guestLog(
                                outcome.app,
                                "template-uuid: result=healed "
                                + "kind=\(kind) src=0e04bc77")
                        }
                        self.guestLog(
                            outcome.app,
                            "template-update: from=\(from) "
                            + "to=\(ApkInstaller.currentTemplateVersion) "
                            + "result=ok reason="
                            + "\(outcome.healedKind == nil ? "none" : "uuid-healed") "
                            + "notice=0 src=0e04bc77")
                    }
                } catch {
                    // Started during conversion: not a failed
                    // attempt; retry after it closes, no
                    // notice, no stuck banner.
                    if case TemplateUpdater.UpdateError.running
                        = error {
                        await MainActor.run {
                            self.attemptedTemplateUpdates.remove(
                                self.templateAttemptKey(app))
                        }
                    } else {
                        failures.append((
                            key: await MainActor.run {
                                self.templateAttemptKey(app)
                            },
                            app: app,
                            text: ErrorZh.map(
                                error,
                                fallback: T("模板更新失败，请重试")),
                            reason: TemplateUpdater
                                .reasonCode(for: error)))
                    }
                }
            }
            await MainActor.run {
                self.isUpdatingTemplates = false
                self.refreshRunning()
                // w71: banner always resolves — updated
                // summary (dismissible) or cleared.
                self.templateUpdateText = updated.isEmpty
                    ? nil
                    : T("已更新《")
                        + "\(updated.joined(separator: "、"))"
                        + "》"
                if let first = failures.first {
                    let presented = self.presentTemplateFailure(
                        key: first.key,
                        text: T("更新失败：") + first.text,
                        pending: nil)
                    for failure in failures {
                        self.guestLog(
                            failure.app,
                            "template-update: from="
                            + "\(self.templateFromStamp(failure.app)) "
                            + "to=\(ApkInstaller.currentTemplateVersion) "
                            + "result=fail "
                            + "reason=\(failure.reason) "
                            + "notice=\(presented && failure.key == first.key ? 1 : 0) "
                            + "src=0e04bc77")
                    }
                }
            }
        }
    }

    // W7：按该应用的生效多任务选启动链——开走多任务桥，关走经典单开。
    // W10：启动前先写权限交接文件（该应用的生效权限掩码），模板启动时读。
    // W14：分支之前先算好全部决策值并补写 LCAppInfo JIT 键
    // （ApkInstaller.ensureJITKeys，搬回 3.1.13 的启动前补写，写生效
    // JIT 值），再把决策写进客 Documents 的 androidcontainer-launch.json
    // 并 NSLog 一行——下次 container_boot.log 里的 `plugin: launch …`
    // 行直接证明插件走了哪条链、开关到底算出什么值；写失败不阻塞启动。
    private func launchGated(_ app: InstalledApp) {
        if app.disabled == true {
            noticeText = T("应用已禁用")
            return
        }
        if app.locked == true {
            AppExtras.authenticate { ok in
                if ok {
                    launch(app)
                } else {
                    // 密码解锁页（含忘记密码入口）；
                    // 无密码记录时只能面容重设，不绕过。
                    lockTarget = app
                }
            }
            return
        }
        launch(app)
    }

    /// Append one proof line to the guest container_boot.log.
    private func guestLog(_ app: InstalledApp, _ line: String) {
        guard let dir = PermissionFile.documentsDirectory(for: app)
        else { return }
        let url = dir.appendingPathComponent("container_boot.log")
        let text = "[\(ISO8601DateFormatter().string(from: Date()))] \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    private func launch(_ appIn: InstalledApp,
                        skipTemplateUpdate: Bool = false) {
        // w71: heal a stale registry UUID before anything
        // keyed by it (running check, handoff files, JIT
        // attach, guest log) runs.
        let reconciled = TemplateUpdater.reconcileUUID(
            appIn, registry: registry, apkVerified: false)
        let app = reconciled.app
        if let kind = reconciled.healedKind {
            guestLog(app, "template-uuid: result=healed "
                     + "kind=\(kind) src=0e04bc77")
        }
        registry.touchLaunched(app)
        // Launching triggers the template update first.
        // w71 root cause of the stuck/repeating prompt: on
        // failure the old code set the notice and called
        // launch(app) again, which re-ran the same failing
        // update forever (notice re-presented, banner back
        // to "updating", old version never opened). Now:
        // one attempt per dedup key per session, failure
        // notice once with retry, and the follow-up launch
        // always skips the update so the old version opens.
        if !skipTemplateUpdate, !isUpdatingTemplates,
           TemplateUpdater.needsUpdate(app),
           !TemplateUpdater.isRunning(app) {
            let key = templateAttemptKey(app)
            if attemptedTemplateUpdates.contains(key) {
                guestLog(
                    app,
                    "template-update: from=\(templateFromStamp(app)) "
                    + "to=\(ApkInstaller.currentTemplateVersion) "
                    + "result=skipped reason=attempted "
                    + "notice=0 src=0e04bc77")
                launch(app, skipTemplateUpdate: true)
                return
            }
            attemptedTemplateUpdates.insert(key)
            let from = templateFromStamp(app)
            isUpdatingTemplates = true
            templateUpdateText = T("正在更新…")
            Task.detached(priority: .userInitiated) {
                var failure: Error?
                var healedKind: String?
                var healedApp = app
                do {
                    let outcome = try await TemplateUpdater.update(
                        app, registry: self.registry) { _ in }
                    healedKind = outcome.healedKind
                    healedApp = outcome.app
                } catch {
                    failure = error
                }
                await MainActor.run {
                    self.isUpdatingTemplates = false
                    self.templateUpdateText = nil
                    if let failure {
                        let reason = TemplateUpdater
                            .reasonCode(for: failure)
                        NSLog(
                            "androidcontainer template-update "
                            + "failed reason=%@ %@",
                            reason,
                            ErrorZh.map(
                                failure,
                                fallback: T("模板更新失败")))
                        if reason == "running" {
                            // Not a failed attempt: retry
                            // after it closes; open old now.
                            self.attemptedTemplateUpdates
                                .remove(key)
                            self.guestLog(
                                app,
                                "template-update: from=\(from) "
                                + "to=\(ApkInstaller.currentTemplateVersion) "
                                + "result=skipped "
                                + "reason=running notice=0 "
                                + "src=0e04bc77")
                            self.launch(
                                app, skipTemplateUpdate: true)
                            return
                        }
                        let presented =
                            self.presentTemplateFailure(
                                key: key,
                                text: T("模板更新失败，仍打开旧版"),
                                pending: app)
                        self.guestLog(
                            app,
                            "template-update: from=\(from) "
                            + "to=\(ApkInstaller.currentTemplateVersion) "
                            + "result=fail reason=\(reason) "
                            + "notice=\(presented ? 1 : 0) "
                            + "src=0e04bc77")
                        // Presented: 好 opens the old
                        // version, 重试 re-attempts once.
                        // Suppressed: presentTemplateFailure
                        // already opened the old version.
                        return
                    }
                    if let kind = healedKind {
                        self.guestLog(
                            healedApp,
                            "template-uuid: result=healed "
                            + "kind=\(kind) src=0e04bc77")
                    }
                    self.guestLog(
                        healedApp,
                        "template-update: from=\(from) "
                        + "to=\(ApkInstaller.currentTemplateVersion) "
                        + "result=ok reason="
                        + "\(healedKind == nil ? "none" : "uuid-healed") "
                        + "notice=0 src=0e04bc77")
                    self.launch(healedApp, skipTemplateUpdate: true)
                }
            }
            return
        }
        guestLog(
            app,
            "template-update: from=\(templateFromStamp(app)) "
            + "to=\(ApkInstaller.currentTemplateVersion) "
            + "result=current reason=none notice=0 src=0e04bc77")
        guestLog(app, ZhDescriptions.proofLine)
        // Template update in flight: container is swapping.
        guard !isUpdatingTemplates else {
            noticeText = T("正在更新，稍后再启动")
            return
        }
        let globalMultitask = PluginSettings.multitaskEnabled
        let multitaskOverride = app.multitaskOverride
        let effMultitask = PluginSettings.effectiveMultitask(for: app)
        let globalJIT = PluginSettings.jitEnabled
        let jitOverride = app.jitOverride
        let effJIT = PluginSettings.effectiveJIT(for: app)
        PermissionFile.write(for: app)
        // W21：GPU 开关交接文件（下次启动生效，见 PluginSettings）。
        GpuSettingsFile.write(for: app)
        let bridgeAvailable = MultitaskLauncher.isLaunchable
        let keys = ApkInstaller.ensureJITKeysDetailed(
            effectiveJIT: effJIT, folderName: app.folderName)
        let chain = effMultitask ? "multitask" : "classic"
        // W17：只有“新鲜多任务会话 + JIT 开 + 桥在”才让模板等直挂。
        // 会话已在跑时点图标只是置顶，prewarm 早跑过了，不等、不自动挂；
        // 要新鲜 JIT 先关掉旧会话再点图标。
        // wasRunning 双确认：运行列表 + sceneVC 真有该会话的 PID。
        // 只看列表会在会话刚终止、列表未刷新时误判已运行，导致
        // 新鲜 spawn 不等待、该次走 AOT。
        let wasRunning = effMultitask
            && MultitaskLauncher.isRunning(dataUUID: app.dataUUID)
            && DirectJITService.sceneVCPIDs()[app.dataUUID] != nil
        let requestID = UUID().uuidString
        let jitWait = effMultitask && effJIT && bridgeAvailable && !wasRunning
        // 只在新鲜等待启动时清交接文件：等待中重复点图标（wasRunning）
        // 不能把正在用的 status/attached 清掉。
        if jitWait {
            JITAttachFile.clear(for: app)
        }
        LaunchDecisionFile.write(
            multitask: effMultitask, jit: effJIT, chain: chain,
            globalMultitask: globalMultitask, multitaskOverride: multitaskOverride,
            globalJIT: globalJIT, jitOverride: jitOverride,
            bridgeAvailable: bridgeAvailable, jitKeysRewritten: keys.rewritten,
            requestID: requestID, time: Date().timeIntervalSince1970,
            jitWait: jitWait, wasRunning: wasRunning,
            jitKeysState: keys.state,
            diskJITEnabled: keys.diskEnabled, diskJITNeeded: keys.diskNeeded,
            for: app)
        func word(_ value: Bool?) -> String {
            value == nil ? T("跟随全局") : (value == true ? T("开") : T("关"))
        }
        func diskWord(_ value: Bool?) -> String {
            value == nil ? T("无") : (value == true ? T("开") : T("关"))
        }
        NSLog("androidcontainer: launch 多任务=%@ JIT=%@ 链=%@ 全局多任务=%@ 按应用多任务=%@ 全局JIT=%@ 按应用JIT=%@ 桥=%@ JIT键=%@ 盘上JIT=%@/%@ 已运行=%@ jitWait=%@ reqID=%@",
              effMultitask ? T("开") : T("关"), effJIT ? T("开") : T("关"),
              effMultitask ? T("多任务") : T("经典"),
              globalMultitask ? T("开") : T("关"), word(multitaskOverride),
              globalJIT ? T("开") : T("关"), word(jitOverride),
              bridgeAvailable ? T("有") : T("无"), keys.state,
              diskWord(keys.diskEnabled), diskWord(keys.diskNeeded),
              wasRunning ? T("是") : T("否"), jitWait ? T("是") : T("否"),
              String(requestID.prefix(8)))
        if effMultitask {
            switch MultitaskLauncher.launch(folderName: app.folderName, dataUUID: app.dataUUID) {
            case .launched:
                if jitWait {
                    // W17：spawn 后立刻自动直挂；模板在等结果才 prewarm。
                    Task { @MainActor in
                        if let reason = await DirectJITService
                            .autoAttachAfterLaunch(app: app,
                                                   requestID: requestID) {
                            launchAlert = T("JIT 失败：") + "\(reason)"
                        }
                    }
                }
            case .alreadyFocused:
                break
            case .unavailable:
                launchAlert = T("多任务不可用")
            }
        } else {
            switch ClassicLauncher.launch(
                folderName: app.folderName, dataUUID: app.dataUUID,
                jitEnabled: effJIT) {
            case .launched:
                break
            case .unavailable:
                launchAlert = T("启动不可用")
            }
        }
        refreshRunning()
    }
}

/// 网格里一个已装 apk：图标 + 名 + 包名；运行中亮绿点。
/// W10：无图标时用安卓机器人占位；被长按时图标轻微缩放 + 高亮。
private struct InstalledAppCell: View {
    @ObservedObject private var language = LanguageStore.shared
    let app: InstalledApp
    let iconURL: URL?
    let isRunning: Bool
    var isPressed = false

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                AppIconTile(
                    imageData: iconURL.flatMap { try? Data(contentsOf: $0) },
                    size: 50)
                if isRunning {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(
                            Color(.systemBackground), lineWidth: 2))
                        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                        .offset(x: 4, y: -4)
                        .accessibilityLabel(T("运行中"))
                }
            }
            VStack(spacing: 1) {
                Text(app.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(app.packageName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .acCard(radius: 16)
        .overlay(RoundedRectangle(cornerRadius: 16,
                                   style: .continuous)
            .strokeBorder(isPressed ? ACTheme.accent.opacity(0.55)
                                    : Color.clear,
                          lineWidth: 1.5))
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .animation(.easeInOut(duration: 0.12), value: isPressed)
        .contentShape(RoundedRectangle(cornerRadius: 16,
                                        style: .continuous))
    }
}


extension ContainerHomeView {
    fileprivate func categoryChip(
        title: String, selected: Bool,
        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(
                    selected ? .semibold : .regular))
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(selected ? ACTheme.accent
                                     : ACTheme.cardBackground,
                            in: Capsule())
                .foregroundStyle(selected ? Color.white
                                          : Color.primary)
        }
        .buttonStyle(.plain)
    }

    fileprivate func toolCard(icon: String, title: String,
                              sub: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(ACTheme.accent,
                            in: RoundedRectangle(
                                cornerRadius: 10,
                                style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(sub)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .acCard(radius: 16)
        .contentShape(RoundedRectangle(cornerRadius: 16,
                                       style: .continuous))
    }
}

#if ANDROID_GEEK
/// 主页修改器入口页：开关（默认关）+ 一句用法。
/// 面板在客应用内悬浮图标呼出，不在这里。
struct ModifierSwitchView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var on = PluginSettings.modifierEnabled

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(T("修改器"), isOn: $on)
                    Text(on
                         ? T("打开应用后点悬浮图标")
                         : T("开开关，下次启动生效"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } footer: {
                    Text(T("只改容器内应用 · Lua 脚本后续"))
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("修改器"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
            .onChange(of: on) { v in
                PluginSettings.modifierEnabled = v
                GpuSettingsFile.writeAll(to: registry.apps)
            }
        }
    }
}

#endif


// w71 banners as separate views: inline in the home body
// they pushed the type checker over the edge.
private struct RuntimeBannerView: View {
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ACTheme.accent)
                Text(T("先选择版本并下载"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(ACTheme.accentSoft,
                        in: RoundedRectangle(
                            cornerRadius: 12,
                            style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }
}

private struct TemplateBannerView: View {
    let text: String?
    let updating: Bool
    var dismiss: () -> Void
    var body: some View {
        if let text {
            HStack(spacing: 8) {
                if updating {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName:
                            "arrow.triangle.2.circlepath")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ACTheme.accent)
                }
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !updating {
                    Button(action: dismiss) {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(T("关闭"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(ACTheme.accentSoft,
                        in: RoundedRectangle(
                            cornerRadius: 12,
                            style: .continuous))
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            .transition(.opacity.combined(
                with: .move(edge: .top)))
        }
    }
}
