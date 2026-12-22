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
    @State private var showCapture = false
    @State private var showGeekTools = false
    @State private var showGeekLogs = false
    @State private var showGeekFiles = false
    @State private var showGeekPerf = false
    @State private var showGeekNetwork = false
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
    @State private var launchFailureTarget: InstalledApp?
    @State private var launchProgress: Double?
    @State private var launchGeneration = 0
    #if ANDROID_GEEK
    @State private var geekToolsCollapsed =
        PluginSettings.geekToolsCollapsed
    #endif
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
                            NSLog("apkcontainer category: select name=all count=%d src=0a894934",
                                  registry.apps.count)
                        }
                        ForEach(homeCategories.categories) { c in
                            categoryChip(
                                title: c.name,
                                selected: selectedCategoryID == c.id) {
                                selectedCategoryID = c.id
                                NSLog("apkcontainer category: select name=%@ count=%d src=0a894934",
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
                // 工具区：4 列等高小卡，标题/副标题横排
                // 单行不换行（旧 3 卡横排图标+箭头占宽，
                // 标题被挤成竖排）。极客包未导入不显示；
                // 搜索应用时隐藏，不参与分类过滤。
                if query.isEmpty && editionStore.geekFeaturesVisible {
                    // 极客工具区可收起：标题行常驻，点按
                    // 收起/展开，状态持久记住。
                    Button {
                        withAnimation(
                            .easeInOut(duration: 0.2)) {
                            geekToolsCollapsed.toggle()
                        }
                        PluginSettings.geekToolsCollapsed =
                            geekToolsCollapsed
                    } label: {
                        HStack(spacing: 6) {
                            Text(T("极客工具"))
                                .font(.subheadline
                                    .weight(.semibold))
                            Spacer()
                            Image(systemName:
                                geekToolsCollapsed
                                ? "chevron.down"
                                : "chevron.up")
                                .font(.caption
                                    .weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        geekToolsCollapsed
                        ? T("展开极客工具")
                        : T("收起极客工具"))
                    if !geekToolsCollapsed {
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(
                                .flexible(), spacing: 10),
                            count: 4),
                        spacing: 10
                    ) {
                        Button { showModifier = true } label: {
                            toolCard(
                                icon: "wrench.and.screwdriver.fill",
                                color: .green,
                                title: T("修改器"),
                                sub: PluginSettings.modifierEnabled
                                    ? T("开") : T("关"))
                        }
                        .buttonStyle(.plain)
                        Button { showAdb = true } label: {
                            toolCard(icon: "terminal.fill",
                                     color: .gray,
                                     title: "ADB",
                                     sub: T("终端"))
                        }
                        .buttonStyle(.plain)
                        Button { showCapture = true } label: {
                            toolCard(
                                icon: "antenna.radiowaves.left.and.right",
                                color: .blue,
                                title: T("抓包"),
                                sub: PluginSettings.captureEnabled
                                    ? T("开") : T("关"))
                        }
                        .buttonStyle(.plain)
                        Button { showGeekLogs = true } label: {
                            toolCard(icon: "doc.text.fill",
                                     color: .orange,
                                     title: T("日志"),
                                     sub: T("查看"))
                        }
                        .buttonStyle(.plain)
                        Button { showGeekFiles = true } label: {
                            toolCard(icon: "folder.fill",
                                     color: .yellow,
                                     title: T("文件"),
                                     sub: T("管理"))
                        }
                        .buttonStyle(.plain)
                        Button { showGeekPerf = true } label: {
                            toolCard(
                                icon: "gauge.with.dots.needle.100percent",
                                color: .pink,
                                title: T("性能"),
                                sub: T("监控"))
                        }
                        .buttonStyle(.plain)
                        Button { showGeekNetwork = true } label: {
                            toolCard(icon: "wifi",
                                     color: .blue,
                                     title: T("网络"),
                                     sub: T("诊断"))
                        }
                        .buttonStyle(.plain)
                        Button { showGeekTools = true } label: {
                            toolCard(
                                icon: "square.grid.2x2.fill",
                                color: ACTheme.accent,
                                title: T("全部工具"),
                                sub: T("极客"))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    }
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
            .sheet(isPresented: $showCapture) {
                CaptureView(registry: registry)
            }
            .sheet(isPresented: $showGeekTools) {
                NavigationStack {
                    GeekToolsHubView(registry: registry)
                        .toolbar {
                            ToolbarItem(
                                placement: .topBarTrailing) {
                                Button(T("完成")) {
                                    showGeekTools = false
                                }
                            }
                        }
                }
            }
            .sheet(isPresented: $showGeekLogs) {
                NavigationStack {
                    GeekLogsView(registry: registry)
                        .toolbar {
                            ToolbarItem(
                                placement: .topBarTrailing) {
                                Button(T("完成")) {
                                    showGeekLogs = false
                                }
                            }
                        }
                }
            }
            .sheet(isPresented: $showGeekFiles) {
                NavigationStack {
                    GeekFilesView(registry: registry)
                        .toolbar {
                            ToolbarItem(
                                placement: .topBarTrailing) {
                                Button(T("完成")) {
                                    showGeekFiles = false
                                }
                            }
                        }
                }
            }
            .sheet(isPresented: $showGeekPerf) {
                NavigationStack {
                    GeekPerfView(registry: registry)
                        .toolbar {
                            ToolbarItem(
                                placement: .topBarTrailing) {
                                Button(T("完成")) {
                                    showGeekPerf = false
                                }
                            }
                        }
                }
            }
            .sheet(isPresented: $showGeekNetwork) {
                NavigationStack {
                    GeekNetworkView(registry: registry)
                        .toolbar {
                            ToolbarItem(
                                placement: .topBarTrailing) {
                                Button(T("完成")) {
                                    showGeekNetwork = false
                                }
                            }
                        }
                }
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
                // Launch state must not survive a return to
                // the plugin: a stale 100% progress or alert
                // from the previous tap blocked direct entry
                // until the plugin was left and re-entered.
                launchProgress = nil
                launchGeneration += 1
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
            .overlay(alignment: .bottom) {
                if let launchProgress {
                    VStack(spacing: 6) {
                        ProgressView(value: launchProgress)
                        Text(T("正在打开")
                             + " \(Int(launchProgress * 100))%")
                            .font(.footnote.weight(.medium))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(
                                    cornerRadius: 14))
                    .padding(.horizontal, 36)
                    .padding(.bottom, 28)
                }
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
            .alert(T("启动未生效"),
                   isPresented: Binding(
                    get: { launchFailureTarget != nil },
                    set: { if !$0 {
                        launchFailureTarget = nil } }),
                   presenting: launchFailureTarget) { app in
                Button(T("重试")) {
                    launchFailureTarget = nil
                    // Already opened meanwhile: dispatching
                    // again would toggle-minimize it.
                    if !(MultitaskLauncher.isRunning(
                            dataUUID: app.dataUUID)
                         && MultitaskLauncher
                            .focusedDataUUID()
                            == app.dataUUID) {
                        launch(app)
                    }
                }
                Button(T("经典单开")) {
                    launchFailureTarget = nil
                    if !(MultitaskLauncher.isRunning(
                            dataUUID: app.dataUUID)
                         && MultitaskLauncher
                            .focusedDataUUID()
                            == app.dataUUID) {
                        launchClassicOnly(app)
                    }
                }
                Button(T("取消"), role: .cancel) {
                    launchFailureTarget = nil
                }
            } message: { app in
                Text(T("《") + "\(app.label)"
                     + T("》没打开，可重试或经典单开。"))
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
                         + "kind=\(kind) src=0a894934")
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
        // 已装应用补图标（缺失/旧版存了 XML 解不出时从
        // app.apk 重提，不重装、不丢数据）。
        IconRepair.repairAll(registry: registry)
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
                                + "kind=\(kind) src=0a894934")
                        }
                        self.guestLog(
                            outcome.app,
                            "template-update: from=\(from) "
                            + "to=\(ApkInstaller.currentTemplateVersion) "
                            + "result=ok reason="
                            + "\(outcome.healedKind == nil ? "none" : "uuid-healed") "
                            + "notice=0 src=0a894934")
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
                            + "src=0a894934")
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
                     + "kind=\(kind) src=0a894934")
        }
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
                    + "notice=0 src=0a894934")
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
                                + "src=0a894934")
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
                            + "src=0a894934")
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
                            + "kind=\(kind) src=0a894934")
                    }
                    self.guestLog(
                        healedApp,
                        "template-update: from=\(from) "
                        + "to=\(ApkInstaller.currentTemplateVersion) "
                        + "result=ok reason="
                        + "\(healedKind == nil ? "none" : "uuid-healed") "
                        + "notice=0 src=0a894934")
                    self.launch(healedApp, skipTemplateUpdate: true)
                }
            }
            return
        }
        // Fresh = never launched (host list may not know
        // the container yet) or installed this process
        // and first launch not yet verified. Captured
        // before touchLaunched stamps it.
        let freshInstall = app.lastLaunchedAt == nil
            || FreshInstallTracker.contains(app.packageName)
        registry.touchLaunched(app)
        guestLog(
            app,
            "template-update: from=\(templateFromStamp(app)) "
            + "to=\(ApkInstaller.currentTemplateVersion) "
            + "result=current reason=none notice=0 src=0a894934")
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
        func proceed(loopback: Bool?) {
            let requestID = UUID().uuidString
            // 无回环不等待：模板不等直挂、立刻 AOT 启动；
                // 有回环才挂 JIT。loopback nil = 本次不测
                // （经典链/JIT 关/已运行）。
                let jitWait = effMultitask && effJIT && bridgeAvailable
                    && !wasRunning && loopback == true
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
                loopback: loopback,
                for: app)
            func word(_ value: Bool?) -> String {
                value == nil ? T("跟随全局") : (value == true ? T("开") : T("关"))
            }
            func diskWord(_ value: Bool?) -> String {
                value == nil ? T("无") : (value == true ? T("开") : T("关"))
            }
            NSLog("androidcontainer: launch 多任务=%@ JIT=%@ 链=%@ 全局多任务=%@ 按应用多任务=%@ 全局JIT=%@ 按应用JIT=%@ 桥=%@ JIT键=%@ 盘上JIT=%@/%@ 已运行=%@ jitWait=%@ loopback=%@ jit=%@ reqID=%@",
                  effMultitask ? T("开") : T("关"), effJIT ? T("开") : T("关"),
                  effMultitask ? T("多任务") : T("经典"),
                  globalMultitask ? T("开") : T("关"), word(multitaskOverride),
                  globalJIT ? T("开") : T("关"), word(jitOverride),
                  bridgeAvailable ? T("有") : T("无"), keys.state,
                  diskWord(keys.diskEnabled), diskWord(keys.diskNeeded),
                  wasRunning ? T("是") : T("否"), jitWait ? T("是") : T("否"),
                  loopback == nil ? T("未测") : (loopback! ? T("有") : T("无")),
                  jitWait ? T("挂") : T("跳过"),
                  String(requestID.prefix(8)))
            // Progress is monotonic and reaches 100 only
            // once a host session is verified (multitask)
            // or the classic handoff dispatched. The old
            // flow set 100 right after dispatch: for a
            // fresh install the host list did not know
            // the container, dispatch silently no-opped,
            // and 100% hung with no entry until the
            // plugin was left and re-entered (host
            // rescan). Now: fresh installs trigger a
            // host rescan before dispatch, dispatch is
            // verified against running/focused sessions,
            // one rescan+redispatch retry, then an
            // honest retry/classic alert. JIT attach
            // starts only after verification; failure
            // never blocks, guest downgrades to AOT.
            let generation = launchGeneration
            func setProgress(_ value: Double) {
                guard launchGeneration == generation else {
                    return
                }
                launchProgress = max(launchProgress ?? 0,
                                     value)
            }
            func finishVerified(attempt: Int) {
                guestLog(
                    app,
                    "launch: direct-focus=ok wasRunning="
                    + (wasRunning ? "1" : "0")
                    + " chain=" + chain
                    + " src=0a894934")
                guestLog(
                    app,
                    "launch: session-verified=1 attempt="
                    + "\(attempt) fresh="
                    + (freshInstall ? "1" : "0")
                    + " src=0a894934")
                FreshInstallTracker.clear(app.packageName)
                setProgress(1.0)
                if jitWait {
                    Task { @MainActor in
                        if let reason = await DirectJITService
                            .autoAttachAfterLaunch(
                                app: app,
                                requestID: requestID) {
                            NSLog("androidcontainer: jit 失败走 AOT（不挡启动）%@",
                                  reason)
                        }
                    }
                }
                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: 600_000_000)
                    if launchGeneration == generation {
                        launchProgress = nil
                    }
                }
                refreshRunning()
            }
            func sessionVerified() -> Bool {
                if wasRunning {
                    return MultitaskLauncher
                        .focusedDataUUID() == app.dataUUID
                }
                return MultitaskLauncher.isRunning(
                        dataUUID: app.dataUUID)
                    || MultitaskLauncher.focusedDataUUID()
                        == app.dataUUID
            }
            if effMultitask {
                guard bridgeAvailable else {
                    launchProgress = nil
                    guestLog(
                        app,
                        "launch: session-verified=0 "
                        + "attempt=0 fresh="
                        + (freshInstall ? "1" : "0")
                        + " reason=bridge-unavailable "
                        + "src=0a894934")
                    launchFailureTarget = app
                    return
                }
                Task { @MainActor in
                    if freshInstall && !wasRunning {
                        setProgress(0.4)
                        MultitaskLauncher.requestHostRescan(
                            reason: "fresh-install")
                        try? await Task.sleep(
                            nanoseconds: 450_000_000)
                        guard launchGeneration
                            == generation else { return }
                    }
                    for attempt in 1...2 {
                        setProgress(attempt == 1 ? 0.6 : 0.9)
                        _ = MultitaskLauncher.launch(
                            folderName: app.folderName,
                            dataUUID: app.dataUUID)
                        // Host first-launch signing can
                        // take seconds before the session
                        // exists; poll generously. A
                        // running-but-unfocused session
                        // (dispatch toggled it minimized)
                        // gets one early redispatch.
                        let deadline = Date()
                            .addingTimeInterval(
                                attempt == 1 ? 10 : 8)
                        var earlyRedispatched = false
                        while Date() < deadline {
                            if launchGeneration
                                != generation {
                                return
                            }
                            if sessionVerified() {
                                finishVerified(
                                    attempt: attempt)
                                return
                            }
                            if wasRunning
                                && !earlyRedispatched
                                && MultitaskLauncher
                                    .isRunning(
                                        dataUUID:
                                            app.dataUUID)
                                && Date()
                                    .timeIntervalSince(
                                        deadline) > -8.8 {
                                earlyRedispatched = true
                                _ = MultitaskLauncher
                                    .launch(
                                        folderName:
                                            app.folderName,
                                        dataUUID:
                                            app.dataUUID)
                            }
                            try? await Task.sleep(
                                nanoseconds: 200_000_000)
                        }
                        if attempt == 1 {
                            guestLog(
                                app,
                                "launch: session-verified=0 "
                                + "attempt=1 fresh="
                                + (freshInstall
                                   ? "1" : "0")
                                + " retry=rescan "
                                + "src=0a894934")
                            MultitaskLauncher
                                .requestHostRescan(
                                    reason: "launch-retry")
                            try? await Task.sleep(
                                nanoseconds: 450_000_000)
                            guard launchGeneration
                                == generation else {
                                return
                            }
                        }
                    }
                    guard launchGeneration == generation
                    else { return }
                    if sessionVerified() {
                        finishVerified(attempt: 2)
                        return
                    }
                    launchProgress = nil
                    guestLog(
                        app,
                        "launch: session-verified=0 "
                        + "attempt=2 fresh="
                        + (freshInstall ? "1" : "0")
                        + " src=0a894934")
                    launchFailureTarget = app
                    refreshRunning()
                }
            } else {
                switch ClassicLauncher.launch(
                    folderName: app.folderName,
                    dataUUID: app.dataUUID,
                    jitEnabled: effJIT) {
                case .launched:
                    finishVerified(attempt: 1)
                case .unavailable:
                    launchProgress = nil
                    launchFailureTarget = app
                }
            }
        }
        let jitCandidate = effMultitask && effJIT
            && bridgeAvailable && !wasRunning
        // New generation per tap: stale verify polling
        // from a previous tap can never clear or
        // complete this launch's progress.
        launchGeneration += 1
        launchProgress = 0.2
        if jitCandidate {
            // 快探回环（并行短超时）：无回环跳过等待立刻
            // 启动走 AOT，有回环才让模板等直挂。
            // 无回环立刻 AOT，不弹窗不阻断。
            Task { @MainActor in
                let loopback = await DirectJITService
                    .probeLoopback() != nil
                proceed(loopback: loopback)
            }
        } else {
            proceed(loopback: nil)
        }
    }

    /// Classic single-open fallback from the launch
    /// failure alert: reads the container from disk, so
    /// it works even when the host list never rescanned.
    private func launchClassicOnly(_ app: InstalledApp) {
        launchGeneration += 1
        let generation = launchGeneration
        launchProgress = 0.6
        let effJIT = PluginSettings.effectiveJIT(for: app)
        PermissionFile.write(for: app)
        GpuSettingsFile.write(for: app)
        switch ClassicLauncher.launch(
            folderName: app.folderName,
            dataUUID: app.dataUUID,
            jitEnabled: effJIT) {
        case .launched:
            guestLog(
                app,
                "launch: direct-focus=ok wasRunning=0 "
                + "chain=classic-fallback src=0a894934")
            guestLog(
                app,
                "launch: session-verified=1 attempt=classic "
                + "src=0a894934")
            FreshInstallTracker.clear(app.packageName)
            launchProgress = 1.0
            Task { @MainActor in
                try? await Task.sleep(
                    nanoseconds: 600_000_000)
                if launchGeneration == generation {
                    launchProgress = nil
                }
            }
        case .unavailable:
            launchProgress = nil
            launchAlert = T("启动不可用")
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

    /// 工具卡：图标上、标题/副标题下，横排单行
    /// 不换行、定高等宽对齐；深浅色走 ACTheme。
    fileprivate func toolCard(icon: String, color: Color,
                              title: String,
                              sub: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(
                    LinearGradient(
                        colors: [color,
                                 color.opacity(0.72)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    in: RoundedRectangle(
                        cornerRadius: 10,
                        style: .continuous))
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
            Text(sub)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 92,
               maxHeight: 92)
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
                Section(T("面板功能")) {
                    Label(T("精确/模糊搜索数值"),
                          systemImage: "magnifyingglass")
                    Label(T("变化筛选"),
                          systemImage: "arrow.up.arrow.down")
                    Label(T("改值 / 冻结 / 保存"),
                          systemImage: "lock.fill")
                    Label(T("变速 0.5x–5x"),
                          systemImage: "gauge.with.dots.needle.50percent")
                    Text(T("重启后地址失效，要重新搜索"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
