import SwiftUI
import UniformTypeIdentifiers
import PhotosUI

// SettingsView — 4.0.0 W7 新写：全局设置。
//
// Gnoix 本身没有日志导出功能、没有容器设置（Moss 2026-12-10 确认），
// 所以插件自己带设置。两项开关默认都开、持久化（UserDefaults），
// 切换后下次启动生效，正在运行的会话不受影响；导出日志走系统分享单。
struct SettingsView: View {
    @ObservedObject private var language = LanguageStore.shared
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var appearance = ACAppearance.shared
    @State private var wallpaperItem: PhotosPickerItem?
    @Environment(\.dismiss) private var dismiss

    @State private var jitOn = PluginSettings.jitEnabled
    @State private var multitaskOn = PluginSettings.multitaskEnabled
    // W22：GPU 渲染总开关（默认开；图层缓存+GPU 合成+计数）。
    @State private var gpuOn = PluginSettings.gpuRenderingEnabled
    // W29：Skia 实验上屏独立开关（默认关；关=现有 GPU 合成/CPU 路径）。
    @State private var skiaOn = PluginSettings.skiaRecordingEnabled
    // W39：120 备选实验（默认关）。
    @State private var vsync120On = PluginSettings.vsync120Enabled
    @State private var fpsOn = PluginSettings.fpsOverlayEnabled
    @State private var shizukuOn = PluginSettings.shizukuEnabled
    @State private var rootOn = PluginSettings.rootEnabled
    @State private var modifierOn = PluginSettings.modifierEnabled
    @State private var adblockOn = PluginSettings.adblockEnabled
    @State private var tripleExitOn =
        PluginSettings.tripleExitEnabled
    // W10：全局权限开关（默认全开）。
    @State private var networkOn = PluginSettings.globalEnabled(.network)
    @State private var storageOn = PluginSettings.globalEnabled(.storage)
    @State private var clipboardOn = PluginSettings.globalEnabled(.clipboard)
    @State private var locationOn = PluginSettings.globalEnabled(.location)
    @State private var cameraOn = PluginSettings.globalEnabled(.camera)
    @State private var microphoneOn = PluginSettings.globalEnabled(.microphone)
    @State private var notificationsOn = PluginSettings.globalEnabled(.notifications)
    @State private var photosOn = PluginSettings.globalEnabled(.photos)
    @State private var bluetoothOn = PluginSettings.globalEnabled(.bluetooth)
    @State private var contactsOn = PluginSettings.globalEnabled(.contacts)
    @State private var calendarOn = PluginSettings.globalEnabled(.calendar)
    @State private var showHiddenOn = PluginSettings.showHidden
    @State private var gamepadOn = PluginSettings.gamepadEnabled
    @State private var inputPreset = PluginSettings.inputPreset
    @State private var sortMode = PluginSettings.sortMode
    @State private var applyNote: String?
    @State private var exportURLs: [String: URL] = [:]
    // w71: 被锁应用日志导出/删除先验证（本次打开设置页一次）。
    @State private var lockVerified = false
    @State private var showRuntime = false
    @ObservedObject private var editionStore =
        EditionStore.shared
    @State private var backupURL: URL?
    @State private var backupBusy = false
    @State private var backupNote: String?
    @State private var showBackupImporter = false
    @State private var stagedBackup: ContainerBackup.Staged?
    @State private var showBackupPicker = false
    @State private var showRestoreConfirm = false
    @State private var restoreSummary = ""
    @State private var filesApp: InstalledApp?
    @State private var pendingDataAction: (() -> Void)?
    // 单一呈现状态（同按应用设置，防多 sheet 冲突自消失）。
    @State private var lockSheet: LockSheet?
    private enum LockSheet: Identifiable {
        case flow(AppLockFlowView.Mode)
        case lockVerify
        var id: String {
            switch self {
            case .flow(let m): return "flow-\(m.id)"
            case .lockVerify: return "lockVerify"
            }
        }
    }
    // W17：回环状态（自动直挂的前置；只放状态与开关）。
    @State private var loopbackHost: String?
    @State private var loopbackChecked = false
    @State private var loopbackChecking = false

    @ViewBuilder
    private var dataSection: some View {
                Section {
                    Button {
                        showRuntime = true
                    } label: {
                        HStack {
                            Label(T("版本"),
                                  systemImage:
                                    "arrow.down.circle")
                            Spacer()
                            Text(editionStore.edition?.title
                                 ?? T("未选择"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Label(T("安卓版本"),
                              systemImage: "cpu")
                        Spacer()
                        Text("安卓 17 · API 37")
                            .foregroundStyle(.secondary)
                    }
                    if let backupURL {
                        ShareLink(item: backupURL) {
                            Label(T("分享备份"),
                                  systemImage:
                                    "square.and.arrow.up")
                        }
                    }
                    Button {
                        gatedData { showBackupPicker = true }
                    } label: {
                        Label(T("备份容器"),
                              systemImage: "archivebox")
                    }
                    .disabled(backupBusy)
                    .sheet(isPresented: $showBackupPicker) {
                        BackupPickerView(registry: registry) {
                            selectedIDs in
                            showBackupPicker = false
                            runBackup(selectedIDs: selectedIDs)
                        }
                    }
                    Button {
                        gatedData {
                            showBackupImporter = true
                        }
                    } label: {
                        Label(T("导入备份"),
                              systemImage: "arrow.down.doc")
                    }
                    .disabled(backupBusy)
                    ForEach(registry.apps) { app in
                        Button {
                            if app.locked == true
                                && !lockVerified {
                                pendingDataAction = {
                                    filesApp = app
                                }
                                lockSheet = .lockVerify
                            } else {
                                filesApp = app
                            }
                        } label: {
                            Label(
                                T("容器文件") + " · "
                                    + app.label,
                                systemImage: "folder")
                        }
                    }
                    if let backupNote {
                        Text(backupNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(T("数据"))
                }

    }

    /// Locked apps in a whole-container backup/import are
    /// never bypassed: verify once this settings session.
    private func gatedData(_ action: @escaping () -> Void) {
        if registry.apps.contains(where: {
            $0.locked == true
        }) && !lockVerified {
            pendingDataAction = action
            lockSheet = .lockVerify
        } else {
            action()
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker(T("语言"), selection: Binding(
                        get: { language.code },
                        set: { language.set($0) })) {
                        Text("中文").tag("zh")
                        Text("English").tag("en")
                    }
                }
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 11) {
                            SettingIcon(systemName: "paintpalette.fill",
                                        color: ACTheme.accent)
                            Text(T("主题颜色"))
                            Spacer()
                            ColorPicker(T("自定义"), selection: Binding(
                                get: { ACTheme.accent },
                                set: { color in
                                    if let hex = ACTheme.hex(of: color) {
                                        appearance.setTheme(hex: hex)
                                    }
                                }), supportsOpacity: false)
                                .labelsHidden()
                        }
                        HStack(spacing: 12) {
                            ForEach(Array(ACTheme.presets.enumerated()),
                                    id: \.offset) { _, preset in
                                Button {
                                    appearance.setTheme(hex: preset.hex)
                                } label: {
                                    Circle()
                                        .fill(preset.hex.flatMap {
                                            ACTheme.color(hex: $0)
                                        } ?? Color(red: 0x12 / 255,
                                                   green: 0x9A / 255,
                                                   blue: 0x5B / 255))
                                        .frame(width: 32, height: 32)
                                        .overlay(Circle().strokeBorder(
                                            isSelectedTheme(preset.hex)
                                                ? Color.primary.opacity(0.55)
                                                : ACTheme.hairline,
                                            lineWidth: isSelectedTheme(preset.hex) ? 2 : 1))
                                        .overlay {
                                            if isSelectedTheme(preset.hex) {
                                                Image(systemName: "checkmark")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(preset.name)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.vertical, 4)
                    HStack(spacing: 11) {
                        if let wallpaper = appearance.wallpaper {
                            Image(uiImage: wallpaper)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(
                                    cornerRadius: 10, style: .continuous)
                                    .strokeBorder(ACTheme.hairline,
                                                  lineWidth: 1))
                        } else {
                            SettingIcon(systemName: "photo.fill",
                                        color: .indigo)
                        }
                        Text(T("壁纸"))
                        Spacer()
                        if appearance.hasWallpaper {
                            Button(T("清除"), role: .destructive) {
                                appearance.clearWallpaper()
                            }
                            .buttonStyle(.borderless)
                        }
                        PhotosPicker(selection: $wallpaperItem,
                                     matching: .images) {
                            Text(T("选择"))
                        }
                    }
                } header: {
                    Text(T("外观"))
                }

                Section {
                    SettingToggle(title: T("JIT 加速"), systemName: "bolt.fill",
                                  color: .orange, isOn: $jitOn)
                    SettingToggle(title: T("多任务启动"), systemName: "square.stack.3d.up.fill",
                                  color: .blue, isOn: $multitaskOn)
                    // W17：回环状态（自动直挂前置）。
                    HStack(spacing: 10) {
                        SettingIcon(systemName: "arrow.triangle.2.circlepath",
                                    color: .indigo)
                        Text(T("回环"))
                        Spacer()
                        Circle()
                            .fill(loopbackStatusColor)
                            .frame(width: 8, height: 8)
                        Text(loopbackStatusText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Button(loopbackChecking ? T("检查中…") : T("检查")) {
                            checkLoopback()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(loopbackChecking)
                        Button(loopbackHost == nil ? T("开启回环") : T("关闭回环")) {
                            toggleLoopback()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(loopbackChecking)
                        Spacer()
                    }
                    if let applyNote {
                        Text(applyNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(T("启动"))
                } footer: {
                    Text(T("下次启动生效"))
                }

                // W22：GPU 渲染总开关。开走图层缓存+GPU 合成，
                // 关走 W21 现有 CPU 路径；下次启动生效。
                Section {
                    SettingToggle(title: T("GPU 渲染"), systemName: "cpu.fill",
                                  color: .purple, isOn: $gpuOn)
                    SettingToggle(title: T("Skia 上屏"), systemName: "paintbrush.fill",
                                  color: .pink, isOn: $skiaOn)
                    SettingToggle(title: T("120 帧"), systemName: "gauge.with.dots.needle.100percent",
                                  color: ACTheme.accent, isOn: $vsync120On)
                    SettingToggle(title: T("帧率显示"), systemName: "chart.line.uptrend.xyaxis",
                                  color: .teal, isOn: $fpsOn)
                } header: {
                    Text(T("渲染"))
                } footer: {
                    Text(T("下次启动生效"))
                }

                #if ANDROID_GEEK
                if editionStore.geekFeaturesVisible {
                Section {
                    SettingToggle(title: "Shizuku", systemName: "key.fill",
                                  color: .green, isOn: $shizukuOn)
                    SettingToggle(title: "Root", systemName: "lock.open.fill",
                                  color: .red, isOn: $rootOn)
                } header: {
                    Text("Shizuku / Root")
                } footer: {
                    Text(T("仅容器内 · 下次启动生效"))
                }
                }
                #endif

                // W10：权限。接通的三项开关真起作用（关了下次启动生效）；
                // 未接线的四项引擎里没有实现，只标“未接入”，没有开关。
                Section {
                    SettingToggle(title: T("联网"), systemName: "wifi",
                                  color: .blue, isOn: $networkOn)
                    SettingToggle(title: T("存储"), systemName: "folder.fill",
                                  color: .yellow, isOn: $storageOn)
                    SettingToggle(title: T("剪贴板"), systemName: "doc.on.clipboard.fill",
                                  color: .gray, isOn: $clipboardOn)
                    SettingToggle(title: T("位置"), systemName: "location.fill",
                                  color: .blue, isOn: $locationOn)
                    SettingToggle(title: T("摄像头"), systemName: "camera.fill",
                                  color: .gray, isOn: $cameraOn)
                    SettingToggle(title: T("麦克风"), systemName: "mic.fill",
                                  color: .orange, isOn: $microphoneOn)
                    SettingToggle(title: T("通知"), systemName: "bell.fill",
                                  color: .red, isOn: $notificationsOn)
                    SettingToggle(title: T("相册"), systemName: "photo.fill",
                                  color: .pink, isOn: $photosOn)
                    SettingToggle(title: T("蓝牙"), systemName: "antenna.radiowaves.left.and.right",
                                  color: .blue, isOn: $bluetoothOn)
                    SettingToggle(title: T("通讯录"), systemName: "person.crop.circle.fill",
                                  color: .gray, isOn: $contactsOn)
                    SettingToggle(title: T("日历"), systemName: "calendar",
                                  color: .red, isOn: $calendarOn)
                } header: {
                    Text(T("权限"))
                } footer: {
                    Text(T("下次启动生效"))
                }

                Section {
                    SettingToggle(title: T("显示隐藏"), systemName: "eye.fill",
                                  color: .gray, isOn: $showHiddenOn)
                    SettingToggle(title: T("手柄/键鼠"), systemName: "gamecontroller.fill",
                                  color: .purple, isOn: $gamepadOn)
                    Picker(T("映射"), selection: $inputPreset) {
                        Text(T("默认")).tag("default")
                        Text(T("方向键")).tag("arrows")
                        Text("WASD").tag("wasd")
                    }
                    Picker(T("排序"), selection: $sortMode) {
                        Text(T("最近")).tag("recent")
                        Text(T("名称")).tag("name")
                    }
                } header: {
                    Text(T("应用"))
                } footer: {
                    Text(T("下次启动生效"))
                }

                Section {
                    #if ANDROID_GEEK
                    if editionStore.geekFeaturesVisible {
                    SettingToggle(title: T("修改器"),
                                  systemName: "wrench.and.screwdriver.fill",
                                  color: .green, isOn: $modifierOn)
                    }
                    #endif
                    SettingToggle(title: T("去广告"),
                                  systemName: "shield.fill",
                                  color: .teal, isOn: $adblockOn)
                    SettingToggle(title: T("三次划退"),
                                  systemName:
                                    "arrow.uturn.backward",
                                  color: .blue,
                                  isOn: $tripleExitOn)
                    #if ANDROID_GEEK
                    if editionStore.geekFeaturesVisible {
                    NavigationLink {
                        GeekTimeLocView(registry: registry)
                    } label: {
                        HStack(spacing: 11) {
                            SettingIcon(systemName: "clock.fill",
                                        color: .orange)
                            Text(T("时间与定位"))
                        }
                    }
                    NavigationLink {
                        MagiskView()
                    } label: {
                        HStack(spacing: 11) {
                            SettingIcon(systemName: "theatermasks.fill",
                                        color: .purple)
                            Text(T("面具"))
                        }
                    }
                    NavigationLink {
                        AdbView(registry: registry)
                    } label: {
                        HStack(spacing: 11) {
                            SettingIcon(systemName: "terminal.fill",
                                        color: .gray)
                            Text("ADB")
                        }
                    }
                    NavigationLink {
                        GeekToolsHubView(registry: registry)
                    } label: {
                        HStack(spacing: 11) {
                            SettingIcon(
                                systemName:
                                    "square.grid.2x2.fill",
                                color: ACTheme.accent)
                            Text(T("全部工具"))
                        }
                    }
                    }
                    #endif
                } header: {
                    Text(T("工具"))
                } footer: {
                    Text(T("下次启动生效 · 去广告误杀关掉即恢复"))
                }

                dataSection

                UpdateCheckSection()

                Section {
                    AppLockSettingsRows(registry: registry) { lockSheet = .flow($0) }
                } header: {
                    Text(T("应用锁"))
                }

                Section {
                    if registry.apps.isEmpty {
                        Text(T("还没有安装 APK"))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(registry.apps) { app in
                        HStack(spacing: 10) {
                            AppIconTile(
                                imageData: registry.iconURL(for: app)
                                    .flatMap { try? Data(contentsOf: $0) },
                                size: 38)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.label)
                                    .lineLimit(1)
                                Text(app.packageName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            if let url = exportURLs[app.packageName] {
                                if app.locked != true || lockVerified {
                                    ShareLink(item: url,
                                              preview: SharePreview("container_boot.log",
                                                                    image: Image(systemName: "doc.text"))) {
                                        Label(T("导出"), systemImage: "square.and.arrow.up")
                                    }
                                    Button(role: .destructive) {
                                        LogExporter.deleteLog(for: app)
                                        exportURLs[app.packageName] = nil
                                    } label: {
                                        Label(T("删除"), systemImage: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                } else {
                                    Button {
                                        lockSheet = .lockVerify
                                    } label: {
                                        Label(T("导出"),
                                              systemImage: "lock.fill")
                                    }
                                    .buttonStyle(.borderless)
                                }
                            } else {
                                Text(T("暂无日志"))
                                    .font(.footnote)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                } header: {
                    Text(T("导出日志"))
                }

                Section {
                    HStack(spacing: 10) {
                        Spacer()
                        BugdroidIcon(size: 26)
                            .frame(width: 40, height: 40)
                            .background(ACTheme.accentSoft, in: Circle())
                        Text(T(PluginVersion.displayName) + " " + PluginVersion.current)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("设置"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("完成")) { dismiss() }
                }
            }
            .sheet(item: $lockSheet) { sheet in
                switch sheet {
                case .flow(let mode):
                    AppLockFlowView(mode: mode,
                                    registry: registry) { _ in }
                        .interactiveDismissDisabled(true)
                case .lockVerify:
                    AppLockVerifyView(registry: registry) {
                        lockVerified = true
                        let action = pendingDataAction
                        pendingDataAction = nil
                        action?()
                    }
                }
            }
            .sheet(isPresented: $showRuntime) {
                EditionPackView()
            }
            .sheet(item: $filesApp) { app in
                NavigationStack {
                    ContainerFileBrowserView(
                        root: AppExtras.dataDirectory(for: app),
                        title: app.label)
                        .toolbar {
                            ToolbarItem(
                                placement: .confirmationAction) {
                                Button(T("好")) {
                                    filesApp = nil
                                }
                            }
                        }
                }
            }
            .fileImporter(
                isPresented: $showBackupImporter,
                allowedContentTypes: [.zip]) { result in
                guard case .success(let url) = result
                else { return }
                backupBusy = true
                backupNote = T("正在校验…")
                Task.detached(priority: .userInitiated) {
                    do {
                        let staged = try ContainerBackup
                            .validateAndStage(zipURL: url)
                        await MainActor.run {
                            stagedBackup = staged
                            restoreSummary =
                                "\(staged.manifest.apps.count) "
                                + T("个应用")
                                + (staged.manifest.selected
                                   == true
                                   ? " · " + T("选择备份")
                                   : "")
                                + " · "
                                + staged.manifest.created
                            backupBusy = false
                            backupNote = nil
                            showRestoreConfirm = true
                        }
                    } catch {
                        await MainActor.run {
                            backupBusy = false
                            backupNote = ErrorZh.map(
                                error,
                                fallback: T("恢复失败，未覆盖"))
                        }
                    }
                }
            }
            .alert(T("覆盖现有数据？"),
                   isPresented: $showRestoreConfirm) {
                Button(T("取消"), role: .cancel) {
                    if let stagedBackup {
                        try? FileManager.default.removeItem(
                            at: stagedBackup.dir)
                    }
                    stagedBackup = nil
                }
                Button(T("恢复数据")) {
                    guard let staged = stagedBackup
                    else { return }
                    stagedBackup = nil
                    backupBusy = true
                    backupNote = T("正在恢复…")
                    Task {
                        do {
                            try await ContainerBackup.apply(
                                staged, registry: registry)
                            backupNote = T("恢复完成")
                        } catch {
                            backupNote = ErrorZh.map(
                                error,
                                fallback: T("恢复失败，未覆盖"))
                        }
                        backupBusy = false
                    }
                }
            } message: {
                Text(restoreSummary)
            }
            .onAppear {
                refreshExportURLs()
                checkLoopback()
            }
            .onChange(of: wallpaperItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(
                        type: Data.self) {
                        await MainActor.run {
                            _ = appearance.setWallpaper(data: data)
                        }
                    }
                }
            }
            .onChange(of: jitOn) { _ in
                PluginSettings.jitEnabled = jitOn
                // 已装容器的 LCAppInfo 按各自生效值重写（有按应用覆盖的
                // 保持覆盖值），下次启动生效。
                let result = ApkInstaller.applyJITEnabled(to: registry.apps)
                if result.failed.isEmpty {
                    applyNote = nil
                } else {
                    applyNote = T("JIT 已应用到 ") + "\(result.applied)" + T(" 个应用，") + "\(result.failed.count)" + T(" 个失败（") + "\(result.failed.joined(separator: "、"))" + T("），请重装这些应用。")
                }
            }
            .onChange(of: multitaskOn) { _ in
                PluginSettings.multitaskEnabled = multitaskOn
                applyNote = nil
            }
            .onChange(of: gpuOn) { _ in
                PluginSettings.gpuRenderingEnabled = gpuOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: skiaOn) { _ in
                PluginSettings.skiaRecordingEnabled = skiaOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: vsync120On) { _ in
                PluginSettings.vsync120Enabled = vsync120On
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: fpsOn) { _ in
                PluginSettings.fpsOverlayEnabled = fpsOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: shizukuOn) { _ in
                PluginSettings.shizukuEnabled = shizukuOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: rootOn) { _ in
                PluginSettings.rootEnabled = rootOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: modifierOn) { _ in
                PluginSettings.modifierEnabled = modifierOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: adblockOn) { _ in
                PluginSettings.adblockEnabled = adblockOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: tripleExitOn) { _ in
                PluginSettings.tripleExitEnabled = tripleExitOn
                GpuSettingsFile.writeAll(to: registry.apps)
                applyNote = nil
            }
            .onChange(of: networkOn) { _ in
                PluginSettings.setGlobalEnabled(networkOn, for: .network)
                applyNote = nil
            }
            .onChange(of: storageOn) { _ in
                PluginSettings.setGlobalEnabled(storageOn, for: .storage)
                applyNote = nil
            }
            .onChange(of: clipboardOn) { _ in
                PluginSettings.setGlobalEnabled(clipboardOn, for: .clipboard)
                applyNote = nil
            }
            .onChange(of: locationOn) { _ in
                PluginSettings.setGlobalEnabled(locationOn, for: .location)
                applyNote = nil
            }
            .onChange(of: cameraOn) { _ in
                PluginSettings.setGlobalEnabled(cameraOn, for: .camera)
                applyNote = nil
            }
            .onChange(of: microphoneOn) { _ in
                PluginSettings.setGlobalEnabled(microphoneOn, for: .microphone)
                applyNote = nil
            }
            .onChange(of: notificationsOn) { _ in
                PluginSettings.setGlobalEnabled(notificationsOn, for: .notifications)
                applyNote = nil
            }
            .onChange(of: photosOn) { _ in
                PluginSettings.setGlobalEnabled(photosOn, for: .photos)
                applyNote = nil
            }
            .onChange(of: bluetoothOn) { _ in
                PluginSettings.setGlobalEnabled(bluetoothOn, for: .bluetooth)
                applyNote = nil
            }
            .onChange(of: contactsOn) { _ in
                PluginSettings.setGlobalEnabled(contactsOn, for: .contacts)
                applyNote = nil
            }
            .onChange(of: calendarOn) { _ in
                PluginSettings.setGlobalEnabled(calendarOn, for: .calendar)
                applyNote = nil
            }
            .onChange(of: showHiddenOn) { _ in
                PluginSettings.showHidden = showHiddenOn
            }
            .onChange(of: gamepadOn) { _ in
                PluginSettings.gamepadEnabled = gamepadOn
                GpuSettingsFile.writeAll(to: registry.apps)
            }
            .onChange(of: inputPreset) { _ in
                PluginSettings.inputPreset = inputPreset
                GpuSettingsFile.writeAll(to: registry.apps)
            }
            .onChange(of: sortMode) { _ in
                PluginSettings.sortMode = sortMode
            }
        }
    }

    private func isSelectedTheme(_ hex: String?) -> Bool {
        switch (appearance.themeHex, hex) {
        case (nil, nil): return true
        case let (current?, preset?):
            return current.uppercased() == preset.uppercased()
        default: return false
        }
    }

    private func unwiredIcon(_ title: String) -> String {
        switch title {
        case "通讯录", "Contacts": return "person.crop.circle.fill"
        case "日历", "Calendar": return "calendar"
        default: return "antenna.radiowaves.left.and.right"
        }
    }

    private func refreshExportURLs() {
        var urls: [String: URL] = [:]
        for app in registry.apps {
            if let url = LogExporter.exportURL(for: app) {
                urls[app.packageName] = url
            }
        }
        exportURLs = urls
    }

    // MARK: - W17：回环状态

    /// 回环状态文案：畅通=绿、未连接=橙、未检查=灰（StikJIT 同款三色）。
    private var loopbackStatusText: String {
        if !loopbackChecked { return T("回环未检查") }
        if let host = loopbackHost { return T("回环畅通 · ") + "\(host)" }
        return T("回环未连接")
    }

    private var loopbackStatusColor: Color {
        if !loopbackChecked { return .gray }
        return loopbackHost == nil ? .orange : .green
    }

    /// 测一次回环（防重叠：正在测的那一拍不重复跑）。
    private func checkLoopback() {
        guard !loopbackChecking else { return }
        loopbackChecking = true
        Task { @MainActor in
            loopbackHost = await DirectJITService.probeLoopback()
            loopbackChecked = true
            loopbackChecking = false
        }
    }

    /// 开/关回环（LocalDevVPN 约 1 秒后自动跳回 Gnoix；2.5 秒后重测
    /// 一次，成功与否以重测为准，不谎报）。
    private func toggleLoopback() {
        DirectJITService.setLoopback(enabled: loopbackHost == nil)
        loopbackChecking = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            loopbackHost = await DirectJITService.probeLoopback()
            loopbackChecked = true
            loopbackChecking = false
        }
    }
}


// MARK: - w72 备份选应用

extension SettingsView {
    fileprivate func runBackup(selectedIDs: Set<String>?) {
        backupBusy = true
        backupNote = T("正在备份…")
        Task.detached(priority: .userInitiated) {
            do {
                let url = try ContainerBackup.export(
                    registry: registry,
                    selectedIDs: selectedIDs)
                await MainActor.run {
                    backupURL = url
                    backupBusy = false
                    backupNote = T("备份完成")
                }
            } catch {
                await MainActor.run {
                    backupBusy = false
                    backupNote = ErrorZh.map(
                        error,
                        fallback: T("备份失败，请重试"))
                }
            }
        }
    }
}

/// 勾选要备份的应用（全选/单选，显示大小）；设置恒包含。
struct BackupPickerView: View {
    @ObservedObject var registry: AppRegistry
    var onBackup: (Set<String>?) -> Void
    @State private var selected: Set<String> = []
    @State private var sizes: [String: Int64] = [:]
    @Environment(\.dismiss) private var dismiss

    private var allSelected: Bool {
        !registry.apps.isEmpty
            && selected.count == registry.apps.count
    }
    private var totalSize: Int64 {
        selected.reduce(0) { $0 + (sizes[$1] ?? 0) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(allSelected ? T("取消全选")
                           : T("全选")) {
                        selected = allSelected
                            ? [] : Set(registry.apps.map(\.id))
                    }
                    HStack {
                        Text(T("已选")
                             + " \(selected.count)/"
                             + "\(registry.apps.count)")
                        Spacer()
                        Text(Self.sizeText(totalSize))
                            .foregroundStyle(.secondary)
                    }
                }
                Section(T("应用")) {
                    ForEach(registry.apps) { app in
                        Button {
                            if selected.contains(app.id) {
                                selected.remove(app.id)
                            } else {
                                selected.insert(app.id)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName:
                                    selected.contains(app.id)
                                    ? "checkmark.circle.fill"
                                    : "circle")
                                    .foregroundStyle(
                                        selected.contains(app.id)
                                        ? Color.accentColor
                                        : .secondary)
                                VStack(alignment: .leading,
                                       spacing: 2) {
                                    Text(app.label)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(app.packageName)
                                        .font(.caption)
                                        .foregroundStyle(
                                            .secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(sizes[app.id].map(
                                    Self.sizeText) ?? "…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section {
                    Text(T("只备份选中应用和设置"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(T("备份容器"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(
                    placement: .cancellationAction) {
                    Button(T("取消")) { dismiss() }
                }
                ToolbarItem(
                    placement: .confirmationAction) {
                    Button(T("开始备份")) {
                        onBackup(allSelected
                                 ? nil : selected)
                    }
                    .disabled(selected.isEmpty)
                }
            }
            .onAppear {
                selected = Set(registry.apps.map(\.id))
                let apps = registry.apps
                Task.detached(priority: .utility) {
                    var out: [String: Int64] = [:]
                    for app in apps {
                        out[app.id] =
                            ContainerBackup.appSize(app)
                    }
                    let done = out
                    await MainActor.run { sizes = done }
                }
            }
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 {
            return String(format: "%.2f GB", mb / 1024)
        }
        if mb >= 1 {
            return String(format: "%.1f MB", mb)
        }
        return "\(max(0, bytes / 1024)) KB"
    }
}
