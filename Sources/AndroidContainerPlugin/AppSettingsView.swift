import SwiftUI
import UniformTypeIdentifiers

// AppSettingsView — 4.0.0 W7 新写：长按某应用弹出的单独设置。
//
// 不是全局设置：这里的 JIT/多任务开关是按应用覆盖全局的——
// “跟随全局”（默认）= 用全局设置；“开/关”只对这个应用生效，
// 状态记在登记表里（InstalledApp.jitOverride/multitaskOverride），
// 下次启动生效。JIT 改完立即重写该容器的 LCAppInfo；
// 多任务只影响下次点图标走哪条启动链。
// 面板里另有：该应用的信息（含 W19 应用大小：本体/数据/总计，
// 后台异步算）、导出该应用的日志、删除、重新安装。
struct AppSettingsView: View {
    @ObservedObject private var language = LanguageStore.shared
    let packageName: String
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var appearance = ACAppearance.shared
    @ObservedObject private var homeCategories =
        HomeCategoryStore.shared
    @State private var showNewCategory = false
    @State private var newCategoryName = ""
    var isRunning: Bool
    var onDeleted: () -> Void
    @Environment(\.dismiss) private var dismiss

    // 0 = 跟随全局，1 = 开，2 = 关。
    @State private var jitSelection = 0
    @State private var multitaskSelection = 0
    // W10：按应用权限覆盖（同款三段，默认跟随全局）。
    @State private var networkSelection = 0
    @State private var storageSelection = 0
    @State private var clipboardSelection = 0
    @State private var locationSelection = 0
    @State private var cameraSelection = 0
    @State private var microphoneSelection = 0
    @State private var notificationsSelection = 0
    @State private var photosSelection = 0
    @State private var bluetoothSelection = 0
    @State private var contactsSelection = 0
    @State private var calendarSelection = 0
    @State private var folderName = ""
    @State private var backupURL: URL?
    // 备份已通过应用锁验证才可分享（锁着时导出须先验证）。
    @State private var backupVerified = false
    @State private var showFiles = false
    @State private var showBackupImport = false
    // 单一呈现状态：多 .sheet 并挂 + 行内 sheet 真机冲突
    // 一闪自消失，应用锁四流程全走这一个 sheet。
    @State private var lockSheet: LockSheet?
    private enum LockSheet: Identifiable {
        case flow(AppLockFlowView.Mode)
        case sensitive(SensitiveAction)
        case lockVerify
        var id: String {
            switch self {
            case .flow(let m): return "flow-\(m.id)"
            case .sensitive(let a): return "sensitive-\(a.id)"
            case .lockVerify: return "lockVerify"
            }
        }
    }
    // w71: 被锁应用的权限覆盖/JIT/多任务/直挂/日志导出：
    // 本次打开设置页先验证一次，之后可改；关页即失效。
    @State private var lockVerified = false
    @State private var pendingLockAction: (() -> Void)?

    private enum SensitiveAction: Identifiable {
        case unlockOff   // 关应用锁开关
        case clone
        case backupExport
        case backupRestore
        case deleteApp
        case reinstall
        var id: Int {
            switch self {
            case .unlockOff: return 1
            case .clone: return 2
            case .backupExport: return 3
            case .backupRestore: return 4
            case .deleteApp: return 5
            case .reinstall: return 6
            }
        }
    }
    @State private var applyNote: String?
    @State private var exportURL: URL?
    @State private var showDeleteConfirm = false
    @State private var isWorking = false
    @State private var progressValue = 0.0
    @State private var progressText = ""
    @State private var doneText: String?
    @State private var errorText: String?
    // W16：内置直挂（已启动的客，StikJIT 机制移植）。按钮进行中文案
    // 存在 directPhaseText；PID 找不到 / 挂失败走 directAlert，
    // 回环不通另走 showDirectLoopbackAlert（三选一：开启回环 /
    // 仍要继续 / 取消）。直挂只对正在跑的多任务会话有效，按钮只在
    // isRunning 时可用；没在跑时不给点（先点图标启动）。
    @State private var directBusy = false
    @State private var directPhaseText: String?
    @State private var directResultText = T("还没直挂过")
    @State private var directAlert: DirectJITAlert?
    @State private var showDirectLoopbackAlert = false
    // W19：应用大小（本体/数据/总计）。后台遍历目录算，算完才填；
    // sizeResultKey 记这份结果属于哪个应用（包名+容器目录+数据
    // UUID+刷新代次），对不上当前应用就不显示，防切换应用/视图
    // 消失后旧结果写到新应用上。重装成功后代次 +1 触发重算。
    @State private var sizeBreakdown: AppSizeBreakdown?
    @State private var sizeResultKey: String?
    @State private var sizeRefreshNonce = 0

    private enum DirectJITAlert: Identifiable {
        case noPID
        case failed(String)
        var id: Int {
            switch self {
            case .noPID: return 1
            case .failed: return 2
            }
        }
    }

    private var app: InstalledApp? {
        registry.record(for: packageName)
    }

    var body: some View {
        NavigationStack {
            if let app {
                List {
                    Section {
                        HStack(spacing: 14) {
                            AppIconTile(
                                imageData: registry.iconURL(for: app)
                                    .flatMap { try? Data(contentsOf: $0) },
                                size: 58)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.label)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(app.packageName)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if isRunning {
                                    Label(T("运行中"), systemImage: "circle.fill")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.green)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 4)
                        LabeledContent(T("版本"), value: "\(app.versionName ?? "—")（\(app.versionCode.map(String.init) ?? "—")）")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(T("数据目录"))
                                .font(.subheadline)
                            Text("Documents/Data/Application/\(app.dataUUID)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        // 应用大小。本体 = APK（app.apk + splits 分包），
                        // 不计共享运行环境/模板；数据 = 客数据目录。
                        // 后台算，没算完显示“计算中…”。
                        if let size = currentSize(for: app) {
                            LabeledContent(T("应用大小"),
                                           value: AppSizeCalculator.formatted(size.totalBytes))
                            LabeledContent(T("应用本体"),
                                           value: AppSizeCalculator.formatted(size.bundleBytes))
                            LabeledContent(T("数据"),
                                           value: AppSizeCalculator.formatted(size.dataBytes))
                        } else {
                            LabeledContent(T("应用大小"), value: T("计算中…"))
                        }
                    } header: {
                        Text(T("信息"))
                    }

                    // 主页自建分类：加入/移出（可多属），
                    // 也可在此新建（自动加入本应用）。
                    Section {
                        ForEach(homeCategories.categories) { c in
                            Toggle(c.name, isOn: Binding(
                                get: {
                                    homeCategories.contains(
                                        package: app.packageName,
                                        categoryID: c.id)
                                },
                                set: { _ in
                                    homeCategories.toggle(
                                        package: app.packageName,
                                        categoryID: c.id)
                                }))
                        }
                        Button(T("新建分类")) {
                            newCategoryName = ""
                            showNewCategory = true
                        }
                    } header: {
                        Text(T("分类"))
                    }

                    Section {
                        lockVerifyRow(app: app)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "bolt.fill", color: .orange)
                                Text("JIT")
                            }
                            Picker("JIT", selection: $jitSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "square.stack.3d.up.fill", color: .blue)
                                Text(T("多任务"))
                            }
                            Picker(T("多任务"), selection: $multitaskSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        if let applyNote {
                            Text(applyNote)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text(T("启动（只对这个应用）"))
                    } footer: {
                        Text(T("下次启动生效"))
                    }

                    // W16：JIT（内置直挂）——给已启动的客直挂调试器，
                    // StikJIT 机制移植（PID 三路探测 + 宿主桥
                    // enableJITForPID）。只对正在跑的多任务会话有效：
                    // 没在跑不给点；经典单开的客与宿主同一进程，没有
                    // 单独的客进程号可挂，也走不了这节（点图标启动时
                    // 多任务开着才进多任务会话）。
                    // W17：正常点图标启动已自动直挂（模板等挂好才
                    // prewarm）；这里的手动按钮只给已启动会话验链，
                    // 那次 prewarm 已跑过，手动挂上仍是 AOT。
                    Section {
                        Button {
                            gatedSession(app: app) {
                                directAttach(app: app)
                            }
                        } label: {
                            Label(directBusy ? (directPhaseText ?? T("正在找进程号…")) : T("为已启动的《") + "\(app.label)" + T("》直挂 JIT"),
                                  systemImage: "bolt.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ACTheme.accent)
                        .disabled(directBusy || !isRunning)
                        if !isRunning {
                        }
                        Text(directResultText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } header: {
                        Text(T("JIT（内置直挂）"))
                    }

                    // W10：按应用权限覆盖（跟随全局/开/关，默认跟随全局）。
                    // 接通的三项可覆盖；未接线的四项没有开关，只标“未接入”。
                    Section {
                        lockVerifyRow(app: app)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "wifi", color: .blue)
                                Text(T("联网"))
                            }
                            Picker(T("联网"), selection: $networkSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "folder.fill", color: .yellow)
                                Text(T("存储"))
                            }
                            Picker(T("存储"), selection: $storageSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "doc.on.clipboard.fill", color: .gray)
                                Text(T("剪贴板"))
                            }
                            Picker(T("剪贴板"), selection: $clipboardSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "location.fill", color: .blue)
                                Text(T("位置"))
                            }
                            Picker(T("位置"), selection: $locationSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "camera.fill", color: .gray)
                                Text(T("摄像头"))
                            }
                            Picker(T("摄像头"), selection: $cameraSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "mic.fill", color: .orange)
                                Text(T("麦克风"))
                            }
                            Picker(T("麦克风"), selection: $microphoneSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "bell.fill", color: .red)
                                Text(T("通知"))
                            }
                            Picker(T("通知"), selection: $notificationsSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "photo.fill", color: .pink)
                                Text(T("相册"))
                            }
                            Picker(T("相册"), selection: $photosSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "antenna.radiowaves.left.and.right", color: .blue)
                                Text(T("蓝牙"))
                            }
                            Picker(T("蓝牙"), selection: $bluetoothSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "person.crop.circle.fill", color: .gray)
                                Text(T("通讯录"))
                            }
                            Picker(T("通讯录"), selection: $contactsSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                SettingIcon(systemName: "calendar", color: .red)
                                Text(T("日历"))
                            }
                            Picker(T("日历"), selection: $calendarSelection) {
                                Text(T("跟随全局")).tag(0)
                                Text(T("开")).tag(1)
                                Text(T("关")).tag(2)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(app.locked == true && !lockVerified)
                        }
                        .padding(.vertical, 2)
                    } header: {
                        Text(T("权限（只对这个应用）"))
                    } footer: {
                        Text(T("下次启动生效"))
                    }

                    Section {
                        Toggle(T("应用锁"), isOn: Binding(
                            get: { app.locked == true },
                            set: { v in
                                guard v != (app.locked == true)
                                else { return }
                                if v {
                                    if AppLock.hasPassword {
                                        var a = app; a.locked = true
                                        registry.update(a)
                                        // 锁上后旧备份不再可分享。
                                        backupURL = nil
                                        backupVerified = false
                                        lockVerified = false
                                    } else {
                                        // 首次设置：密码设好前不落盘
                                        // locked，取消/下滑/杀进程
                                        // 不留半锁（成功回调里落盘）。
                                        lockSheet = .flow(.set)
                                    }
                                } else {
                                    // 关锁必须先验旧密码或面容，
                                    // 取消/失败保持锁定。
                                    lockSheet = .sensitive(.unlockOff)
                                }
                            }))
                        AppLockSettingsRows(registry: registry) { lockSheet = .flow($0) }
                        Toggle(T("隐藏"), isOn: Binding(
                            get: { app.hidden == true },
                            set: { v in
                                var a = app; a.hidden = v
                                registry.update(a)
                            }))
                        HStack {
                            Text(T("文件夹"))
                            Spacer()
                            TextField(T("无"), text: $folderName)
                                .multilineTextAlignment(.trailing)
                                .onSubmit {
                                    var a = app
                                    a.folder = folderName.isEmpty ? nil : folderName
                                    registry.update(a)
                                }
                        }
                        Picker(T("分辨率"), selection: Binding(
                            get: { app.renderScale ?? 1.0 },
                            set: { v in
                                var a = app; a.renderScale = v
                                registry.update(a)
                                GpuSettingsFile.write(for: a)
                            })) {
                            Text("50%").tag(0.5)
                            Text("75%").tag(0.75)
                            Text("100%").tag(1.0)
                        }
                        Picker(T("帧率"), selection: Binding(
                            get: { app.fpsCap ?? 0 },
                            set: { v in
                                var a = app; a.fpsCap = v
                                registry.update(a)
                                GpuSettingsFile.write(for: a)
                            })) {
                            Text(T("自动")).tag(0)
                            Text("30").tag(30)
                            Text("60").tag(60)
                            Text("120").tag(120)
                        }
                        Button {
                            gated(.clone, app: app)
                        } label: {
                            Label(T("克隆"), systemImage: "doc.on.doc")
                        }
                        if let backupURL,
                           app.locked != true || backupVerified {
                            ShareLink(item: backupURL) {
                                Label(T("分享备份"), systemImage: "square.and.arrow.up")
                            }
                        }
                        Button {
                            gated(.backupExport, app: app)
                        } label: {
                            Label(T("备份数据"), systemImage: "archivebox")
                        }
                        Button {
                            gated(.backupRestore, app: app)
                        } label: {
                            Label(T("恢复数据"), systemImage: "arrow.down.doc")
                        }
                        .disabled(isRunning)
                        Button {
                            gatedSession(app: app) {
                                showFiles = true
                            }
                        } label: {
                            Label(T("文件夹查看"),
                                  systemImage: "folder")
                        }
                    } header: {
                        Text(T("应用"))
                    } footer: {
                        Text(T("下次启动生效"))
                    }

                    Section {
                        if let exportURL {
                            if app.locked != true || lockVerified {
                                ShareLink(item: exportURL,
                                          preview: SharePreview("container_boot.log",
                                                                image: Image(systemName: "doc.text"))) {
                                    Label(T("导出日志"), systemImage: "square.and.arrow.up")
                                }
                            } else {
                                Button {
                                    gatedSession(app: app) {}
                                } label: {
                                    Label(T("导出日志"),
                                          systemImage: "lock.fill")
                                }
                            }
                        } else {
                            Text(T("暂无日志"))
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text(T("日志"))
                    }

                    Section {
                        Button {
                            gated(.reinstall, app: app)
                        } label: {
                            Label(isWorking ? T("重装中…") : T("重新安装"),
                                  systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ACTheme.accent)
                        .disabled(isWorking)
                        if isWorking {
                            VStack(spacing: 8) {
                                ProgressView(value: progressValue)
                                .tint(ACTheme.accent)
                                Text(progressText)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let doneText {
                            Text(doneText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if let errorText {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        Button(role: .destructive) {
                            gated(.deleteApp, app: app)
                        } label: {
                            Label(T("删除该应用"), systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isWorking)
                    } header: {
                        Text(T("操作"))
                    }
                }
                .scrollContentBackground(.hidden)
                .acPage()
                .navigationTitle(app.label)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(T("完成")) { dismiss() }
                    }
                }
                .alert(T("新建分类"),
                       isPresented: $showNewCategory) {
                    TextField(T("分类名"),
                              text: $newCategoryName)
                    Button(T("取消"), role: .cancel) {}
                    Button(T("好")) {
                        if let c = homeCategories.create(
                            name: newCategoryName) {
                            homeCategories.toggle(
                                package: app.packageName,
                                categoryID: c.id)
                        }
                    }
                }
                .alert(T("删除《") + "\(app.label)" + "》？",
                       isPresented: $showDeleteConfirm) {
                    Button(T("删除"), role: .destructive) { confirmDelete(app: app) }
                    Button(T("取消"), role: .cancel) {}
                } message: {
                    if isRunning {
                        Text(T("正在运行，删除会先关闭它"))
                    } else {
                        Text(T("删除后不可恢复"))
                    }
                }
                // W16：直挂的失败弹框（PID 找不到 / 桥挂失败贴原话）。
                .alert(item: $directAlert) { alert in
                    switch alert {
                    case .noPID:
                        return Alert(title: Text(T("没找到进程号")),
                                     message: Text(T("三路都没解析出《") + "\(app.label)" + T("》正在跑的客进程号（可能刚退出或还没起来）。重进一次再试。")),
                                     dismissButton: .default(Text(T("好"))))
                    case .failed(let reason):
                        return Alert(title: Text(T("直挂失败")),
                                     message: Text(reason),
                                     dismissButton: .default(Text(T("好"))))
                    }
                }
                // W16：直挂前回环不通（三选一；取消时解 busy）。
                .alert(T("回环未连接"), isPresented: $showDirectLoopbackAlert) {
                    Button(T("开启回环")) { openLoopbackAndDirectAttach(app: app) }
                    Button(T("仍要继续")) {
                        Task { @MainActor in await continueDirectAttachSkippingLoopback(app: app) }
                    }
                    Button(T("取消"), role: .cancel) {
                        directBusy = false
                        directPhaseText = nil
                    }
                } message: {
                    Text(T("桥连不上本机调试服务。先开回环，或仍要继续、把判断交给桥。"))
                }
                .onAppear {
                    AppLock.clearOrphanLocks(registry: registry)
                    syncSelections(app: app)
                    exportURL = LogExporter.exportURL(for: app)
                    directResultText = DirectJITService.lastResultText(for: app)
                }
                // W19：应用大小后台计算。task 的 id 绑应用身份+刷新
                // 代次：视图消失或切换应用时 SwiftUI 自动取消旧任务，
                // loadSize 里再校验取消与结果归属，旧结果不落新应用。
                .task(id: sizeKey(for: app)) {
                    await loadSize(app: app)
                }
                .onChange(of: jitSelection) { _ in
                    applyJITSelection()
                }
                .onChange(of: multitaskSelection) { _ in
                    applyMultitaskSelection()
                }
                .onChange(of: networkSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: storageSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: clipboardSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: locationSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: cameraSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: microphoneSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: notificationsSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: photosSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: bluetoothSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: contactsSelection) { _ in
                    applyPermissionSelection()
                }
                .onChange(of: calendarSelection) { _ in
                    applyPermissionSelection()
                }
                .fileImporter(isPresented: $showBackupImport,
                              allowedContentTypes: [.zip]) { result in
                    guard case .success(let url) = result else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let n = try AppExtras.importBackup(app, zipURL: url)
                        doneText = T("已恢复 ") + "\(n)" + T(" 个文件")
                    } catch {
                        errorText = ErrorZh.map(error, fallback: T("操作失败，请重试"))
                    }
                }
                .sheet(item: $lockSheet) { sheet in
                    switch sheet {
                    case .flow(let mode):
                        AppLockFlowView(mode: mode,
                                        registry: registry) { ok in
                            // 首次设置成功后才落盘 locked；
                            // 取消不留半锁。改/删完成
                            // 后行状态按 AppLock 现读刷新。
                            if mode == .set, ok,
                               AppLock.hasPassword {
                                var a = app
                                a.locked = true
                                registry.update(a)
                                backupURL = nil
                                backupVerified = false
                                lockVerified = false
                            }
                        }
                        .interactiveDismissDisabled(true)
                    case .sensitive(let action):
                        AppLockVerifyView(registry: registry) {
                            perform(action, app: app)
                        }
                    case .lockVerify:
                        AppLockVerifyView(registry: registry) {
                            lockVerified = true
                            let action = pendingLockAction
                            pendingLockAction = nil
                            action?()
                        }
                    }
                }
                .sheet(isPresented: $showFiles) {
                    NavigationStack {
                        ContainerFileBrowserView(
                            root: AppExtras
                                .dataDirectory(for: app),
                            title: app.label)
                            .toolbar {
                                ToolbarItem(
                                    placement:
                                        .confirmationAction) {
                                    Button(T("好")) {
                                        showFiles = false
                                    }
                                }
                            }
                    }
                }
            } else {
                VStack(spacing: 16) {
                    ACEmptyState(title: T("该应用已被删除"))
                        .frame(maxHeight: 260)
                    Button(T("关闭")) { dismiss() }
                        .buttonStyle(.bordered)
                        .tint(ACTheme.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .acPage()
            }
        }
    }

    private func unwiredIcon(_ title: String) -> String {
        switch title {
        case "通讯录", "Contacts": return "person.crop.circle.fill"
        case "日历", "Calendar": return "calendar"
        default: return "antenna.radiowaves.left.and.right"
        }
    }

    // MARK: - W19：应用大小

    /// 这份大小结果的归属键：应用身份或刷新代次变了，旧结果作废。
    private func sizeKey(for app: InstalledApp) -> String {
        "\(app.packageName)|\(app.folderName)|\(app.dataUUID)|\(sizeRefreshNonce)"
    }

    /// 当前应用的大小结果；还没算完（或结果属于别的应用）返回 nil，
    /// 界面显示“计算中…”。
    private func currentSize(for app: InstalledApp) -> AppSizeBreakdown? {
        guard sizeResultKey == sizeKey(for: app) else { return nil }
        return sizeBreakdown
    }

    /// 后台算大小，算完只刷新大小行。遍历在非主线程跑（见
    /// AppSizeCalculator.measure），不卡界面；任务被取消（视图消失/
    /// 切换应用）或结果归属对不上时直接丢弃，不写状态。
    @MainActor
    private func loadSize(app: InstalledApp) async {
        let key = sizeKey(for: app)
        let folderName = app.folderName
        let dataUUID = app.dataUUID
        guard let result = await AppSizeCalculator.measure(
            folderName: folderName, dataUUID: dataUUID)
        else { return }
        guard !Task.isCancelled, sizeKey(for: app) == key,
              packageName == app.id else { return }
        sizeBreakdown = result
        sizeResultKey = key
    }

    // MARK: - 开关

    private func syncSelections(app: InstalledApp) {
        jitSelection = switch app.jitOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        multitaskSelection = switch app.multitaskOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        networkSelection = switch app.networkOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        storageSelection = switch app.storageOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        clipboardSelection = switch app.clipboardOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        locationSelection = switch app.locationOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        cameraSelection = switch app.cameraOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        microphoneSelection = switch app.microphoneOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        notificationsSelection = switch app.notificationsOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        photosSelection = switch app.photosOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        bluetoothSelection = switch app.bluetoothOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        contactsSelection = switch app.contactsOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        calendarSelection = switch app.calendarOverride {
        case nil: 0
        case true: 1
        case false: 2
        }
        folderName = app.folder ?? ""
    }

    private func applyJITSelection() {
        let override: Bool? = jitSelection == 0 ? nil : (jitSelection == 1)
        registry.setOverrides(for: packageName, jit: override,
                              multitask: app?.multitaskOverride)
        guard let app else { return }
        let effective = PluginSettings.effectiveJIT(for: app)
        do {
            try ApkInstaller.setJITEnabled(effective, folderName: app.folderName)
            applyNote = T("JIT 已设为") + "\(override == nil ? T("跟随全局") : (effective ? T("开") : T("关")))" + T("，下次启动生效。")
        } catch {
            applyNote = ErrorZh.map(error, fallback: T("操作失败，请重试"))
        }
    }

    private func applyMultitaskSelection() {
        let override: Bool? = multitaskSelection == 0 ? nil : (multitaskSelection == 1)
        registry.setOverrides(for: packageName, jit: app?.jitOverride,
                              multitask: override)
        applyNote = T("多任务已设为") + "\(override == nil ? T("跟随全局") : (override == true ? T("开") : T("关")))" + T("，下次点图标生效。")
    }

    // W10：三个权限覆盖一起落盘（改任一都写全三个当前值）。
    private func applyPermissionSelection() {
        let network: Bool? = networkSelection == 0 ? nil : (networkSelection == 1)
        let storage: Bool? = storageSelection == 0 ? nil : (storageSelection == 1)
        let clipboard: Bool? = clipboardSelection == 0 ? nil : (clipboardSelection == 1)
        let location: Bool? = locationSelection == 0 ? nil : (locationSelection == 1)
        let camera: Bool? = cameraSelection == 0 ? nil : (cameraSelection == 1)
        let microphone: Bool? = microphoneSelection == 0 ? nil : (microphoneSelection == 1)
        let notifications: Bool? = notificationsSelection == 0 ? nil : (notificationsSelection == 1)
        let photos: Bool? = photosSelection == 0 ? nil : (photosSelection == 1)
        let bluetooth: Bool? = bluetoothSelection == 0 ? nil : (bluetoothSelection == 1)
        let contacts: Bool? = contactsSelection == 0 ? nil : (contactsSelection == 1)
        let calendar: Bool? = calendarSelection == 0 ? nil : (calendarSelection == 1)
        registry.setPermissionOverrides(for: packageName, network: network,
                                        storage: storage, clipboard: clipboard,
                                        location: location, camera: camera,
                                        microphone: microphone,
                                        notifications: notifications,
                                        photos: photos, bluetooth: bluetooth,
                                        contacts: contacts, calendar: calendar)
        func word(_ value: Bool?) -> String {
            value == nil ? T("跟随全局") : (value == true ? T("开") : T("关"))
        }
        applyNote = T("权限已保存，下次启动生效。")
    }

    // MARK: - W16：内置直挂（已启动的客，StikJIT 机制移植）

    /// 点“为已启动的《label》直挂 JIT”：解析 PID → 测回环 → 调桥。
    /// 回环不通弹三选一（选完再走 continueDirectAttach / 跳过预检直挂）；
    /// PID 找不到与挂失败弹框并解 busy；挂上了只刷新结果行（本次仍是
    /// AOT，结果行里已写清，不另弹“成功”框——免得让人以为拿到 JIT 了）。
    private func directAttach(app: InstalledApp) {
        directBusy = true
        directPhaseText = T("正在找进程号…")
        Task { @MainActor in
            await continueDirectAttach(app: app)
            directResultText = DirectJITService.lastResultText(for: app)
        }
    }

    private func continueDirectAttach(app: InstalledApp) async {
        let outcome = await DirectJITService.attachToRunningGuest(app: app) { phase in
            switch phase {
            case .resolving: directPhaseText = T("正在找进程号…")
            case .attaching: directPhaseText = T("正在直挂调试器…")
            }
        }
        switch outcome {
        case .attached:
            directBusy = false
            directPhaseText = nil
        case .noPID:
            directBusy = false
            directPhaseText = nil
            directAlert = .noPID
        case .loopbackDown:
            // 保持 busy（防重复点），弹选择框；取消时再解 busy。
            showDirectLoopbackAlert = true
        case .failed(let reason):
            directBusy = false
            directPhaseText = nil
            directAlert = .failed(reason)
        }
        directResultText = DirectJITService.lastResultText(for: app)
    }

    /// 直挂前回环不通、用户选了“仍要继续”：跳过回环预检直接调桥。
    private func continueDirectAttachSkippingLoopback(app: InstalledApp) async {
        let outcome = await DirectJITService.attachSkippingLoopbackCheck(app: app) { phase in
            switch phase {
            case .resolving: directPhaseText = T("正在找进程号…")
            case .attaching: directPhaseText = T("正在直挂调试器…")
            }
        }
        switch outcome {
        case .attached:
            directBusy = false
            directPhaseText = nil
        case .noPID:
            directBusy = false
            directPhaseText = nil
            directAlert = .noPID
        case .loopbackDown:
            // 跳过预检的路不会再回 loopbackDown；走到这里当失败处理。
            directBusy = false
            directPhaseText = nil
            directAlert = .failed(T("回环未连接"))
        case .failed(let reason):
            directBusy = false
            directPhaseText = nil
            directAlert = .failed(reason)
        }
        directResultText = DirectJITService.lastResultText(for: app)
    }

    /// 直挂前回环不通、选“开启回环”：开隧道，等 2.5 秒重测一次，
    /// 通不通都继续走正常直挂流程（不通交给桥报错）。
    private func openLoopbackAndDirectAttach(app: InstalledApp) {
        DirectJITService.setLoopback(enabled: true)
        directPhaseText = T("正在开启回环…")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            let host = await DirectJITService.probeLoopback()
            NSLog("androidcontainer: directjit 开回环后重测 回环=%@", host ?? "未连接")
            await continueDirectAttach(app: app)
            directResultText = DirectJITService.lastResultText(for: app)
        }
    }

    // MARK: - 被锁应用敏感操作（先验证）

    /// 被锁应用的关锁/克隆/备份/恢复/删除/重装先验旧密码
    /// 或面容；未锁应用直接执行。验证取消/失败不执行。
    private func gated(_ action: SensitiveAction,
                       app: InstalledApp) {
        if app.locked == true {
            lockSheet = .sensitive(action)
        } else {
            perform(action, app: app)
        }
    }

    /// w71: 权限覆盖/JIT/多任务/直挂/日志导出——被锁时
    /// 本次打开设置页先验证一次（防爆破共用计数，取消
    /// 不执行）；未锁直行。克隆/删除等敏感项仍逐项验证。
    private func gatedSession(app: InstalledApp,
                              _ action: @escaping () -> Void) {
        if app.locked == true && !lockVerified {
            pendingLockAction = action
            lockSheet = .lockVerify
        } else {
            action()
        }
    }

    @ViewBuilder
    private func lockVerifyRow(app: InstalledApp) -> some View {
        if app.locked == true && !lockVerified {
            Button {
                gatedSession(app: app) {}
            } label: {
                Label(T("验证"), systemImage: "lock.fill")
            }
        }
    }

    private func perform(_ action: SensitiveAction,
                         app: InstalledApp) {
        // 用登记表最新记录（验证期间状态可能已变）。
        let current = registry.record(for: packageName) ?? app
        switch action {
        case .unlockOff:
            var a = current; a.locked = false
            registry.update(a)
        case .clone:
            do {
                let c = try AppExtras.clone(current,
                                            registry: registry)
                doneText = T("已克隆《") + "\(c.label)" + "》"
            } catch {
                errorText = ErrorZh.map(
                    error, fallback: T("操作失败，请重试"))
            }
        case .backupExport:
            backupVerified = true
            Task.detached {
                let url = try? AppExtras.exportBackup(current)
                await MainActor.run { backupURL = url }
            }
        case .backupRestore:
            showBackupImport = true
        case .deleteApp:
            showDeleteConfirm = true
        case .reinstall:
            reinstall(app: current)
        }
    }

    // MARK: - 删除与重装

    private func confirmDelete(app: InstalledApp) {
        if isRunning {
            MultitaskLauncher.terminate(dataUUID: app.dataUUID)
        }
        do {
            try registry.uninstall(app)
            onDeleted()
        } catch {
            errorText = ErrorZh.map(error, fallback: T("操作失败，请重试"))
        }
    }

    private func reinstall(app: InstalledApp) {
        // 重装用容器里自己的 app.apk（W2 起安装器把它写进容器）；
        // 先拷到 tmp 再装（安装器会删容器目录重建，源文件不能在里面）。
        let containerAPK = AppRegistry.applicationsDirectory
            .appendingPathComponent(app.folderName, isDirectory: true)
            .appendingPathComponent("app.apk")
        guard FileManager.default.fileExists(atPath: containerAPK.path) else {
            errorText = T("容器里没有 app.apk，请在管理页点 + 重新安装。")
            return
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("apk")
        do {
            try FileManager.default.copyItem(at: containerAPK, to: tmp)
        } catch {
            errorText = ErrorZh.map(error, fallback: T("操作失败，请重试"))
            return
        }
        isWorking = true
        errorText = nil
        doneText = nil
        progressValue = 0
        progressText = T("开始重装…")
        Task {
            do {
                let record = try await ApkInstaller.install(
                    apkURL: tmp, registry: registry,
                    // 已过 gated 验证（被锁时）；未锁传 false，
                    // 重装期间新上锁仍被安装器拦。
                    allowLockedOverwrite: app.locked == true
                ) { value, text in
                    Task { @MainActor in
                        progressValue = value
                        progressText = text
                    }
                }
                await MainActor.run {
                    isWorking = false
                    doneText = T("已重装《") + "\(record.label)" + T("》。重启 Gnoix 后再点图标启动。")
                    // W19：容器已重建，大小重算（旧结果随代次作废）。
                    sizeRefreshNonce += 1
                    try? FileManager.default.removeItem(at: tmp)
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

// MARK: - W19：应用大小计算

/// 一次大小测量的拆分结果（字节）。本体 = APK 本体
/// （容器内 app.apk + splits/ 分包），数据 = 客数据目录
/// Documents/Data/Application/<dataUUID>/。
struct AppSizeBreakdown: Equatable {
    let bundleBytes: Int64
    let dataBytes: Int64
    var totalBytes: Int64 { bundleBytes + dataBytes }
}

/// 应用大小计算（只在插件侧、只读文件系统）。
///
/// 口径（正常值）：本体只计该应用自己的 APK 文件
/// （app.apk 与 splits/ 下的 .apk 分包），共享的运行环境/
/// 模板（每个容器都有一份约 81MB）不计，否则每个应用都
/// 显示一百多 MB。数据递归累加客数据目录。统一用逻辑大小
/// fileSize，本体数值与 APK 实际大小对得上。符号链接
/// 不跟、不计（防环与重复计）；目录本身不计；读不到的
/// 条目跳过；不存在按 0 计。克隆应用各有自己的容器与
/// app.apk，分别计。
enum AppSizeCalculator {
    /// 后台测量：nonisolated async，遍历不在主线程跑，不卡界面。
    /// 任务被取消（视图消失/切换应用）时返回 nil，调用方丢弃。
    nonisolated static func measure(folderName: String,
                                    dataUUID: String) async -> AppSizeBreakdown? {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory,
                                in: .userDomainMask)[0]
        let bundleDir = AppRegistry.applicationsDirectory
            .appendingPathComponent(folderName, isDirectory: true)
        let dataDir = documents
            .appendingPathComponent("Data/Application", isDirectory: true)
            .appendingPathComponent(dataUUID, isDirectory: true)
        guard let bundleBytes = apkBytes(in: bundleDir),
              let dataBytes = await directorySize(at: dataDir)
        else { return nil }
        return AppSizeBreakdown(bundleBytes: bundleBytes,
                                dataBytes: dataBytes)
    }

    /// 本体大小：app.apk + splits/ 下 .apk 分包的逻辑大小之和。
    /// 只看这两处，不遍历整个容器（运行环境/模板不计）。
    /// 符号链接不跟、不计；被取消返回 nil。
    private nonisolated static func apkBytes(in bundleDir: URL) -> Int64? {
        if Task.isCancelled { return nil }
        var total = fileSize(at: bundleDir
            .appendingPathComponent("app.apk"))
        let splitsDir = bundleDir.appendingPathComponent(
            "splits", isDirectory: true)
        let splits = (try? FileManager.default.contentsOfDirectory(
            at: splitsDir, includingPropertiesForKeys: nil)) ?? []
        for split in splits
        where split.pathExtension.lowercased() == "apk" {
            if Task.isCancelled { return nil }
            total += fileSize(at: split)
        }
        return total
    }

    /// 单个普通文件的逻辑大小；不存在/符号链接/读不到按 0。
    private nonisolated static func fileSize(at url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isSymbolicLink != true,
              values.isRegularFile == true
        else { return 0 }
        return Int64(values.fileSize ?? 0)
    }

    /// 递归累加数据目录普通文件的逻辑大小；被取消返回 nil。
    private nonisolated static func directorySize(at root: URL) async -> Int64? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return 0 }
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ]
        guard let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: [], errorHandler: { _, _ in true })
        else { return 0 }
        var total: Int64 = 0
        var seen = 0
        for case let url as URL in enumerator {
            seen += 1
            // 每 256 个条目查一次取消并让出线程，视图消失后尽快
            // 停遍历，大目录也不占满协作线程池。
            if seen % 256 == 0 {
                if Task.isCancelled { return nil }
                await Task.yield()
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        if Task.isCancelled { return nil }
        return total
    }

    /// 人类可读格式（如 128 MB、1.2 GB）；1 KB 以下显示字节数。
    static func formatted(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: bytes)
    }
}
