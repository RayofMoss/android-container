#if ANDROID_GEEK
import SwiftUI
import UIKit
import Network
import UniformTypeIdentifiers

// GeekTools — 极客工具集（极客包未导入不显示入口，门控在
// 主页/设置）。复用现有修改器/ADB/抓包/面具/时间定位，
// 新增日志/文件/性能/网络/应用信息/权限/进程/备份/清理/
// 设备/调校。Root/Shizuku/Magisk 均为容器沙盒模拟，无真
// 特权；抓包 HTTPS 只记连接信息。全部只碰容器数据。

private func geekSize(_ bytes: Int64) -> String {
    BackupPickerView.sizeText(bytes)
}

private func geekDirSize(_ url: URL) -> Int64 {
    let fm = FileManager.default
    guard let en = fm.enumerator(
        at: url,
        includingPropertiesForKeys: [.fileSizeKey,
                                     .isRegularFileKey])
    else { return 0 }
    var total: Int64 = 0
    for case let f as URL in en {
        let v = try? f.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey])
        if v?.isRegularFile == true {
            total += Int64(v?.fileSize ?? 0)
        }
    }
    return total
}

private struct GeekRow: View {
    let icon: String
    let color: Color
    let title: String
    var sub: String = ""
    var body: some View {
        HStack(spacing: 11) {
            SettingIcon(systemName: icon, color: color)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !sub.isEmpty {
                    Text(sub).font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private func onOff(_ on: Bool) -> String {
    on ? T("开") : T("关")
}

// MARK: - 全部工具（枢纽）

struct GeekToolsHubView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var sheet: HubSheet?
    private enum HubSheet: Identifiable {
        case modifier, capture
        var id: Int { hashValue }
    }

    var body: some View {
        List {
            Section(T("常用")) {
                Button { sheet = .modifier } label: {
                    GeekRow(
                        icon: "wrench.and.screwdriver.fill",
                        color: .green, title: T("修改器"),
                        sub: onOff(
                            PluginSettings.modifierEnabled))
                }
                NavigationLink {
                    AdbView(registry: registry)
                } label: {
                    GeekRow(icon: "terminal.fill",
                            color: .gray, title: "ADB",
                            sub: T("终端"))
                }
                NavigationLink {
                    AdbView(registry: registry,
                            initialTab: 0)
                } label: {
                    GeekRow(icon: "chevron.left.forwardslash"
                                + ".chevron.right",
                            color: .indigo, title: T("终端"),
                            sub: T("本地沙箱"))
                }
                Button { sheet = .capture } label: {
                    GeekRow(
                        icon: "antenna.radiowaves"
                            + ".left.and.right",
                        color: .blue, title: T("抓包"),
                        sub: onOff(
                            PluginSettings.captureEnabled))
                }
                NavigationLink {
                    GeekLogsView(registry: registry)
                } label: {
                    GeekRow(icon: "doc.text.fill",
                            color: .orange,
                            title: T("日志查看"),
                            sub: T("搜索/导出"))
                }
                NavigationLink {
                    GeekFilesView(registry: registry)
                } label: {
                    GeekRow(icon: "folder.fill",
                            color: .yellow,
                            title: T("文件管理"),
                            sub: T("容器数据"))
                }
            }
            Section(T("系统模拟")) {
                NavigationLink {
                    GeekRootView(registry: registry)
                } label: {
                    GeekRow(icon: "lock.open.fill",
                            color: .red, title: "Root",
                            sub: onOff(
                                PluginSettings.rootEnabled)
                                + " · " + T("沙盒模拟"))
                }
                NavigationLink {
                    GeekRootView(registry: registry)
                } label: {
                    GeekRow(icon: "key.fill", color: .green,
                            title: "Shizuku",
                            sub: onOff(
                                PluginSettings.shizukuEnabled)
                                + " · " + T("沙盒模拟"))
                }
                NavigationLink { MagiskView() } label: {
                    GeekRow(icon: "theatermasks.fill",
                            color: .purple, title: T("面具"),
                            sub: onOff(
                                PluginSettings.magiskEnabled)
                                + " · " + T("沙盒模拟"))
                }
                NavigationLink {
                    GeekTimeLocView(registry: registry)
                } label: {
                    GeekRow(icon: "location.fill",
                            color: .blue,
                            title: T("虚拟定位"),
                            sub: onOff(
                                PluginSettings.locEnabled))
                }
                NavigationLink {
                    GeekTimeLocView(registry: registry)
                } label: {
                    GeekRow(icon: "clock.fill",
                            color: .orange,
                            title: T("自定义时间"),
                            sub: onOff(
                                PluginSettings.timeEnabled))
                }
                NavigationLink {
                    GeekTimeLocView(registry: registry)
                } label: {
                    GeekRow(icon: "network", color: .teal,
                            title: T("自定义 IP"),
                            sub: PluginSettings.ipEnabled
                                ? PluginSettings.ipValue
                                : T("关"))
                }
            }
            Section(T("诊断")) {
                NavigationLink {
                    GeekPerfView(registry: registry)
                } label: {
                    GeekRow(
                        icon: "gauge.with.dots.needle"
                            + ".100percent",
                        color: .pink, title: T("性能监控"),
                        sub: T("内存/温度/存储"))
                }
                NavigationLink {
                    GeekNetworkView(registry: registry)
                } label: {
                    GeekRow(icon: "wifi", color: .blue,
                            title: T("网络诊断"),
                            sub: "DNS/TCP/" + T("回环"))
                }
                NavigationLink {
                    GeekProcessesView(registry: registry)
                } label: {
                    GeekRow(icon: "list.bullet.rectangle",
                            color: .gray, title: T("进程"),
                            sub: T("容器会话"))
                }
                NavigationLink {
                    GeekDeviceView(registry: registry)
                } label: {
                    GeekRow(icon: "iphone", color: .gray,
                            title: T("设备信息"), sub: "")
                }
                NavigationLink {
                    GeekTuningView(registry: registry)
                } label: {
                    GeekRow(icon: "slider.horizontal.3",
                            color: .purple,
                            title: T("渲染调校"),
                            sub: "GPU/Skia/120/JIT")
                }
            }
            Section(T("数据")) {
                NavigationLink {
                    GeekAppsView(registry: registry)
                } label: {
                    GeekRow(
                        icon: "square.grid.2x2.fill",
                        color: .indigo,
                        title: T("应用信息"),
                        sub: "\(registry.apps.count) "
                            + T("个应用"))
                }
                NavigationLink {
                    GeekPermissionsView(registry: registry)
                } label: {
                    GeekRow(icon: "hand.raised.fill",
                            color: .orange,
                            title: T("权限管理"),
                            sub: T("全局开关"))
                }
                NavigationLink {
                    GeekBackupView(registry: registry)
                } label: {
                    GeekRow(icon: "archivebox.fill",
                            color: .brown, title: T("备份"),
                            sub: T("导出/导入"))
                }
                NavigationLink {
                    GeekCleanupView(registry: registry)
                } label: {
                    GeekRow(icon: "trash.fill", color: .red,
                            title: T("存储清理"),
                            sub: T("日志/抓包/临时"))
                }
            }
            Section {
            } footer: {
                Text(T("Root/Shizuku/面具为沙盒模拟，无真特权；抓包 HTTPS 只记连接信息"))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("全部工具"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $sheet) { s in
            switch s {
            case .modifier:
                ModifierSwitchView(registry: registry)
            case .capture:
                CaptureView(registry: registry)
            }
        }
    }
}

// MARK: - Root / Shizuku（沙盒模拟）

struct GeekRootView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var rootOn = PluginSettings.rootEnabled
    @State private var shizukuOn =
        PluginSettings.shizukuEnabled

    var body: some View {
        List {
            Section {
                SettingToggle(title: "Root",
                              systemName: "lock.open.fill",
                              color: .red, isOn: $rootOn)
                SettingToggle(title: "Shizuku",
                              systemName: "key.fill",
                              color: .green,
                              isOn: $shizukuOn)
            } footer: {
                Text(T("沙盒模拟：只在容器内给应用看 su/Shizuku 接口，无真特权，改不了 iOS 和其他应用。下次启动生效"))
            }
            Section(T("说明")) {
                GeekRow(icon: "terminal.fill", color: .gray,
                        title: T("终端里可用 su"),
                        sub: rootOn ? T("开") : T("关"))
                NavigationLink { MagiskView() } label: {
                    GeekRow(icon: "theatermasks.fill",
                            color: .purple, title: T("面具"),
                            sub: T("沙盒模拟"))
                }
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle("Root / Shizuku")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: rootOn) { v in
            PluginSettings.rootEnabled = v
            GpuSettingsFile.writeAll(to: registry.apps)
        }
        .onChange(of: shizukuOn) { v in
            PluginSettings.shizukuEnabled = v
            GpuSettingsFile.writeAll(to: registry.apps)
        }
    }
}

// MARK: - 日志查看

struct GeekLogsView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var selectedID: String?
    @State private var query = ""
    @State private var text = ""
    @State private var verified = false
    @State private var showVerify = false

    private struct Source: Identifiable {
        let id: String
        let title: String
        let url: URL
        let locked: Bool
    }

    private var sources: [Source] {
        var out: [Source] = []
        let fm = FileManager.default
        let logs = (try? fm.contentsOfDirectory(
            at: PluginHome.logsDirectory,
            includingPropertiesForKeys: nil)) ?? []
        for url in logs.filter({
            $0.pathExtension == "log"
        }).sorted(by: { $0.lastPathComponent
            < $1.lastPathComponent }) {
            out.append(Source(
                id: "plugin:" + url.lastPathComponent,
                title: url.lastPathComponent, url: url,
                locked: false))
        }
        for app in registry.apps {
            if let url = LogExporter.logURL(for: app) {
                out.append(Source(
                    id: "app:" + app.id,
                    title: app.label + " · boot",
                    url: url,
                    locked: app.locked == true))
            }
        }
        return out
    }

    private var current: Source? {
        sources.first { $0.id == selectedID }
            ?? sources.first
    }

    var body: some View {
        List {
            Section(T("日志")) {
                if sources.isEmpty {
                    Text(T("暂无日志"))
                        .foregroundStyle(.secondary)
                }
                ForEach(sources) { s in
                    Button {
                        if s.locked && !verified {
                            selectedID = s.id
                            showVerify = true
                        } else {
                            selectedID = s.id
                            reload()
                        }
                    } label: {
                        HStack {
                            Text(s.title).lineLimit(1)
                                .foregroundStyle(.primary)
                            if s.locked {
                                Image(systemName: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if s.id == current?.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(
                                        ACTheme.accent)
                            }
                        }
                    }
                }
            }
            if let cur = current,
               !cur.locked || verified {
                Section {
                    TextField(T("搜索日志"), text: $query)
                        .autocorrectionDisabled()
                        .onChange(of: query) { _ in
                            reload()
                        }
                    if text.isEmpty {
                        Text(T("暂无记录"))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(text)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                } header: {
                    Text(cur.title)
                }
                Section {
                    ShareLink(item: cur.url) {
                        Label(T("导出") + " .log",
                              systemImage:
                                "square.and.arrow.up")
                    }
                    Button(T("刷新")) { reload() }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("日志查看"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .sheet(isPresented: $showVerify) {
            AppLockVerifyView(registry: registry) {
                verified = true
                reload()
            }
        }
    }

    private func reload() {
        guard let cur = current,
              !cur.locked || verified else {
            text = ""
            return
        }
        let raw = (try? String(contentsOf: cur.url,
                               encoding: .utf8)) ?? ""
        var lines = raw.split(
            separator: "\n",
            omittingEmptySubsequences: false)
            .map(String.init)
        if !query.isEmpty {
            lines = lines.filter {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
        text = lines.suffix(400).joined(separator: "\n")
    }
}

// MARK: - 文件管理

struct GeekFilesView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var verified = false
    @State private var showVerify = false
    @State private var pendingApp: InstalledApp?

    var body: some View {
        List {
            Section(T("沙箱")) {
                NavigationLink {
                    ContainerFileBrowserView(
                        root: AdbSandbox.root
                            .appendingPathComponent("sdcard"),
                        title: "/sdcard")
                } label: {
                    GeekRow(icon: "sdcard.fill",
                            color: .blue, title: "/sdcard",
                            sub: T("ADB 沙箱"))
                }
                NavigationLink {
                    ContainerFileBrowserView(
                        root: AdbSandbox.root
                            .appendingPathComponent("tmp"),
                        title: "/data/local/tmp")
                } label: {
                    GeekRow(icon: "clock.fill",
                            color: .gray,
                            title: "/data/local/tmp",
                            sub: T("临时"))
                }
                NavigationLink {
                    ContainerFileBrowserView(
                        root: PluginHome.directory,
                        title: T("插件数据"))
                } label: {
                    GeekRow(icon: "shippingbox.fill",
                            color: .brown,
                            title: T("插件数据"),
                            sub: PluginHome.folderName)
                }
            }
            Section(T("应用数据")) {
                if registry.apps.isEmpty {
                    Text(T("还没有应用"))
                        .foregroundStyle(.secondary)
                }
                ForEach(registry.apps) { app in
                    if app.locked == true && !verified {
                        Button {
                            pendingApp = app
                            showVerify = true
                        } label: {
                            GeekRow(icon: "lock.fill",
                                    color: .gray,
                                    title: app.label,
                                    sub: app.packageName)
                        }
                    } else {
                        NavigationLink {
                            ContainerFileBrowserView(
                                root: AppExtras
                                    .dataDirectory(for: app),
                                title: app.label)
                        } label: {
                            GeekRow(icon: "folder.fill",
                                    color: .yellow,
                                    title: app.label,
                                    sub: app.packageName)
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("文件管理"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showVerify) {
            AppLockVerifyView(registry: registry) {
                verified = true
            }
        }
    }
}

// MARK: - 性能监控

struct GeekPerfView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var tick = 0
    @State private var fpsOn =
        PluginSettings.fpsOverlayEnabled
    @State private var lastCPU: (Double, Date)?
    @State private var cpuPct: Double = 0
    private let timer = Timer.publish(
        every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        List {
            Section(T("实时")) {
                row(T("本进程内存"),
                    geekSize(Self.footprint()))
                row(T("本进程 CPU"),
                    String(format: "%.0f%%", cpuPct)
                        + " (100%=1" + T("核") + ")")
                row(T("设备内存"),
                    geekSize(Int64(
                        ProcessInfo.processInfo
                            .physicalMemory)))
                row(T("温度"), Self.thermalText())
                row(T("电池"), Self.batteryText())
                row(T("运行中会话"),
                    "\(MultitaskLauncher.runningDataUUIDs().count)")
                row(T("已装应用"),
                    "\(registry.apps.count)")
            }
            Section(T("存储")) {
                row(T("可用空间"),
                    geekSize(Self.freeDisk()))
                row(T("插件数据"),
                    geekSize(geekDirSize(
                        PluginHome.directory)))
            }
            Section {
                SettingToggle(
                    title: T("帧率显示"),
                    systemName:
                        "chart.line.uptrend.xyaxis",
                    color: .teal, isOn: $fpsOn)
                NavigationLink {
                    GeekTuningView(registry: registry)
                } label: {
                    GeekRow(icon: "slider.horizontal.3",
                            color: .purple,
                            title: T("渲染调校"),
                            sub: "GPU/Skia/120/JIT")
                }
            } footer: {
                Text(T("帧率/CPU/内存看应用内悬浮窗；这里是插件进程与设备状态"))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("性能监控"))
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(timer) { _ in
            tick += 1
            sampleCPU()
        }
        .onAppear { sampleCPU() }
        .onChange(of: fpsOn) { v in
            PluginSettings.fpsOverlayEnabled = v
            GpuSettingsFile.writeAll(to: registry.apps)
        }
    }

    private func row(_ title: String,
                     _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func sampleCPU() {
        var info = task_basic_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_basic_info_data_t>.size
                / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(
                to: integer_t.self,
                capacity: Int(count)) {
                task_info(mach_task_self_,
                          task_flavor_t(TASK_BASIC_INFO),
                          $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let secs = Double(info.user_time.seconds)
            + Double(info.user_time.microseconds) / 1e6
            + Double(info.system_time.seconds)
            + Double(info.system_time.microseconds) / 1e6
        let now = Date()
        if let last = lastCPU {
            let dt = now.timeIntervalSince(last.1)
            if dt > 0 {
                cpuPct = max(0, (secs - last.0) / dt
                             * 100)
            }
        }
        lastCPU = (secs, now)
    }

    static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size
                / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(
                to: integer_t.self,
                capacity: Int(count)) {
                task_info(mach_task_self_,
                          task_flavor_t(TASK_VM_INFO),
                          $0, &count)
            }
        }
        return kr == KERN_SUCCESS
            ? Int64(info.phys_footprint) : 0
    }

    static func thermalText() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return T("正常")
        case .fair: return T("微热")
        case .serious: return T("较热")
        case .critical: return T("过热")
        @unknown default: return "?"
        }
    }

    static func batteryText() -> String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return "?" }
        return "\(Int(level * 100))%"
    }

    static func freeDisk() -> Int64 {
        let url = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask)[0]
        let v = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
            ?? 0
    }
}

// MARK: - 网络诊断

struct GeekNetworkView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var host = "example.com"
    @State private var port = "443"
    @State private var result = ""
    @State private var busy = false
    @State private var loopback = ""

    var body: some View {
        List {
            Section(T("本机")) {
                ForEach(Self.localIPs(), id: \.self) { ip in
                    HStack {
                        Text(T("本机 IP"))
                        Spacer()
                        Text(ip).foregroundStyle(.secondary)
                            .monospaced()
                    }
                }
                HStack {
                    Text(T("自定义 IP"))
                    Spacer()
                    Text(PluginSettings.ipEnabled
                         ? PluginSettings.ipValue
                         : T("关"))
                        .foregroundStyle(.secondary)
                }
                Text(T("只改应用读到的本机 IP，服务器看到的出口 IP 不变"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section(T("测试")) {
                HStack {
                    TextField(T("域名或 IP"), text: $host)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField(T("端口"), text: $port)
                        .keyboardType(.numberPad)
                        .frame(width: 64)
                }
                Button(T("DNS 解析")) { runDNS() }
                    .disabled(busy || host.isEmpty)
                Button(T("TCP 连通/延迟")) { runTCP() }
                    .disabled(busy || host.isEmpty)
                Button(T("检查回环")) { runLoopback() }
                    .disabled(busy)
                if busy {
                    ProgressView()
                }
                if !result.isEmpty {
                    Text(result)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
                if !loopback.isEmpty {
                    Text(loopback).font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("网络诊断"))
        .navigationBarTitleDisplayMode(.inline)
    }

    static func localIPs() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0,
              let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            if flags & IFF_UP != 0,
               flags & IFF_LOOPBACK == 0,
               let addr = cur.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                var host = [CChar](
                    repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    addr, socklen_t(addr.pointee.sa_len),
                    &host, socklen_t(host.count),
                    nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !out.contains(ip) { out.append(ip) }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return out
    }

    private func runDNS() {
        busy = true
        let h = host
        Task.detached(priority: .userInitiated) {
            let t0 = Date()
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var res: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(h, nil, &hints, &res)
            var lines: [String] = []
            if rc == 0, let first = res {
                defer { freeaddrinfo(res) }
                var ptr: UnsafeMutablePointer<addrinfo>?
                    = first
                while let cur = ptr {
                    if let addr = cur.pointee.ai_addr {
                        var buf = [CChar](
                            repeating: 0,
                            count: Int(NI_MAXHOST))
                        if getnameinfo(
                            addr,
                            socklen_t(cur.pointee.ai_addrlen),
                            &buf, socklen_t(buf.count),
                            nil, 0, NI_NUMERICHOST) == 0 {
                            let ip = String(cString: buf)
                            if !lines.contains(ip) {
                                lines.append(ip)
                            }
                        }
                    }
                    ptr = cur.pointee.ai_next
                }
            }
            let ms = Int(Date().timeIntervalSince(t0)
                         * 1000)
            let text = lines.isEmpty
                ? "DNS " + T("失败") + " (\(ms)ms)"
                : lines.joined(separator: "\n")
                    + "\n\(ms)ms"
            await MainActor.run {
                result = text
                busy = false
            }
        }
    }

    private func runTCP() {
        busy = true
        let h = host
        let p = NWEndpoint.Port(
            rawValue: UInt16(port) ?? 443) ?? .https
        let t0 = Date()
        let conn = NWConnection(
            host: NWEndpoint.Host(h), port: p,
            using: .tcp)
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let ms = Int(Date()
                    .timeIntervalSince(t0) * 1000)
                DispatchQueue.main.async {
                    result = "TCP \(h):\(p.rawValue) "
                        + T("通") + " \(ms)ms"
                    busy = false
                }
                conn.cancel()
            case .failed(let err):
                DispatchQueue.main.async {
                    result = "TCP " + T("失败")
                        + ": \(err)"
                    busy = false
                }
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: .global())
        DispatchQueue.global().asyncAfter(
            deadline: .now() + 8) {
            if conn.state != .cancelled {
                conn.cancel()
                DispatchQueue.main.async {
                    if busy {
                        result = "TCP " + T("超时")
                        busy = false
                    }
                }
            }
        }
    }

    private func runLoopback() {
        busy = true
        Task {
            let found =
                await DirectJITService.probeLoopback()
            await MainActor.run {
                loopback = found.map {
                    T("回环畅通 · ") + $0
                } ?? T("回环不通（JIT 需要回环）")
                busy = false
            }
        }
    }
}

// MARK: - 应用信息

struct GeekAppsView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var selectedID: String?
    @State private var sizes: [String: Int64] = [:]

    var body: some View {
        List {
            Section(T("应用")) {
                if registry.apps.isEmpty {
                    Text(T("还没有应用"))
                        .foregroundStyle(.secondary)
                }
                ForEach(registry.apps) { app in
                    Button { selectedID = app.id } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(MultitaskLauncher
                                    .isRunning(
                                        dataUUID:
                                            app.dataUUID)
                                      ? Color.green
                                      : Color.secondary
                                        .opacity(0.35))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading,
                                   spacing: 1) {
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
                            Text(sizes[app.id]
                                .map(geekSize) ?? "…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let app = registry.apps.first(where: {
                $0.id == selectedID
            }) ?? registry.apps.first {
                Section(app.label) {
                    info(T("包名"), app.packageName)
                    info(T("版本"),
                         (app.versionName ?? "?")
                         + " (\(app.versionCode ?? 0))")
                    info(T("大小"),
                         sizes[app.id].map(geekSize)
                         ?? "…")
                    info(T("安装"),
                         app.installedAt.formatted(
                            date: .abbreviated,
                            time: .shortened))
                    info(T("最近打开"),
                         app.lastLaunchedAt.map {
                            $0.formatted(
                                date: .abbreviated,
                                time: .shortened)
                         } ?? T("从未"))
                    info(T("状态"),
                         MultitaskLauncher.isRunning(
                            dataUUID: app.dataUUID)
                         ? T("运行中") : T("未运行"))
                    if app.disabled == true {
                        info(T("已禁用"), T("开"))
                    }
                    if let fp = app.signerFingerprint {
                        info(T("签名"),
                             String(fp.prefix(16)) + "…")
                    }
                    NavigationLink {
                        ContainerFileBrowserView(
                            root: AppExtras
                                .dataDirectory(for: app),
                            title: app.label)
                    } label: {
                        GeekRow(icon: "folder.fill",
                                color: .yellow,
                                title: T("文件管理"),
                                sub: T("应用数据"))
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("应用信息"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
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

    private func info(_ title: String,
                      _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }
}

// MARK: - 权限管理

struct GeekPermissionsView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var states: [String: Bool] = [:]

    var body: some View {
        List {
            Section {
                ForEach(AppPermission.allCases,
                        id: \.rawValue) { perm in
                    Toggle(perm.title, isOn: Binding(
                        get: {
                            states[perm.rawValue]
                            ?? PluginSettings
                                .globalEnabled(perm)
                        },
                        set: { v in
                            states[perm.rawValue] = v
                            PluginSettings
                                .setGlobalEnabled(
                                    v, for: perm)
                        }))
                }
            } footer: {
                Text(T("全局开关，下次启动生效；通讯录默认关。按应用覆盖在长按应用设置里"))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("权限管理"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 进程（容器会话）

struct GeekProcessesView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var running: Set<String> = []
    @State private var focused: String?
    @State private var killTarget: InstalledApp?
    private let timer = Timer.publish(
        every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        List {
            Section(T("运行中")) {
                let apps = registry.apps.filter {
                    running.contains($0.dataUUID)
                }
                if apps.isEmpty {
                    Text(T("没有运行中的应用"))
                        .foregroundStyle(.secondary)
                }
                ForEach(apps) { app in
                    HStack(spacing: 10) {
                        Circle().fill(Color.green)
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading,
                               spacing: 1) {
                            Text(app.label).lineLimit(1)
                            Text(app.packageName
                                 + (focused == app.dataUUID
                                    ? " · " + T("前台")
                                    : ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button(T("结束"),
                               role: .destructive) {
                            killTarget = app
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Section(T("未运行")) {
                ForEach(registry.apps.filter {
                    !running.contains($0.dataUUID)
                }) { app in
                    HStack {
                        Text(app.label).lineLimit(1)
                        Spacer()
                        Text(app.lastLaunchedAt.map {
                            $0.formatted(
                                date: .abbreviated,
                                time: .shortened)
                        } ?? T("从未"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
            } footer: {
                Text(T("只显示容器会话；iOS 不给插件看系统进程"))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("进程"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .onReceive(timer) { _ in refresh() }
        .confirmationDialog(
            T("结束应用？"),
            isPresented: Binding(
                get: { killTarget != nil },
                set: { if !$0 { killTarget = nil } }),
            titleVisibility: .visible) {
            Button(T("结束"), role: .destructive) {
                if let app = killTarget {
                    MultitaskLauncher.terminate(
                        dataUUID: app.dataUUID)
                }
                killTarget = nil
                refresh()
            }
            Button(T("取消"), role: .cancel) {
                killTarget = nil
            }
        }
    }

    private func refresh() {
        running = MultitaskLauncher.runningDataUUIDs()
        focused = MultitaskLauncher.focusedDataUUID()
    }
}

// MARK: - 备份

struct GeekBackupView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var showPicker = false
    @State private var showImporter = false
    @State private var backupURL: URL?
    @State private var note: String?
    @State private var busy = false
    @State private var staged: ContainerBackup.Staged?
    @State private var showRestore = false
    @State private var verified = false
    @State private var showVerify = false
    @State private var pending: (() -> Void)?

    var body: some View {
        List {
            Section {
                Button {
                    gated { showPicker = true }
                } label: {
                    GeekRow(icon: "archivebox.fill",
                            color: .brown,
                            title: T("备份容器"),
                            sub: T("可选应用"))
                }
                .disabled(busy)
                if let backupURL {
                    ShareLink(item: backupURL) {
                        Label(T("分享备份"),
                              systemImage:
                                "square.and.arrow.up")
                    }
                }
                Button {
                    gated { showImporter = true }
                } label: {
                    GeekRow(icon: "arrow.down.doc.fill",
                            color: .blue,
                            title: T("导入备份"),
                            sub: T("恢复数据"))
                }
                .disabled(busy)
                if busy { ProgressView() }
                if let note {
                    Text(note).font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text(T("备份含选中应用数据与设置；导入先校验再恢复"))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("备份"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPicker) {
            BackupPickerView(registry: registry) { ids in
                showPicker = false
                runExport(ids)
            }
        }
        .sheet(isPresented: $showVerify) {
            AppLockVerifyView(registry: registry) {
                verified = true
                let action = pending
                pending = nil
                action?()
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.zip]) { result in
            guard case .success(let url) = result
            else { return }
            runStage(url)
        }
        .confirmationDialog(
            T("恢复数据？"),
            isPresented: $showRestore,
            titleVisibility: .visible) {
            Button(T("恢复数据"), role: .destructive) {
                runApply()
            }
            Button(T("取消"), role: .cancel) {
                if let staged {
                    try? FileManager.default
                        .removeItem(at: staged.dir)
                }
                staged = nil
            }
        } message: {
            Text(staged.map {
                "\($0.manifest.apps.count) "
                + T("个应用") + " · "
                + $0.manifest.created
            } ?? "")
        }
    }

    private func gated(_ action: @escaping () -> Void) {
        if registry.apps.contains(where: {
            $0.locked == true
        }) && !verified {
            pending = action
            showVerify = true
        } else {
            action()
        }
    }

    private func runExport(_ ids: Set<String>?) {
        busy = true
        note = nil
        Task.detached(priority: .utility) {
            do {
                let url = try ContainerBackup.export(
                    registry: registry, selectedIDs: ids)
                await MainActor.run {
                    backupURL = url
                    busy = false
                }
            } catch {
                await MainActor.run {
                    note = T("备份失败，请重试")
                    busy = false
                }
            }
        }
    }

    private func runStage(_ url: URL) {
        busy = true
        note = nil
        Task.detached(priority: .utility) {
            let scoped =
                url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let s = try ContainerBackup
                    .validateAndStage(zipURL: url)
                await MainActor.run {
                    staged = s
                    busy = false
                    showRestore = true
                }
            } catch {
                await MainActor.run {
                    note = T("备份校验失败")
                    busy = false
                }
            }
        }
    }

    private func runApply() {
        guard let s = staged else { return }
        staged = nil
        busy = true
        Task {
            do {
                try await ContainerBackup.apply(
                    s, registry: registry)
                await MainActor.run {
                    note = T("恢复完成")
                    busy = false
                }
            } catch {
                await MainActor.run {
                    note = T("恢复失败")
                    busy = false
                }
            }
        }
    }
}

// MARK: - 存储清理

struct GeekCleanupView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var sizes: [String: Int64] = [:]
    @State private var confirm: String?
    @State private var note: String?

    private var captureURLs: [URL] {
        registry.apps.compactMap { app in
            PermissionFile.documentsDirectory(for: app)?
                .appendingPathComponent("capture.log")
        }
    }

    var body: some View {
        List {
            Section(T("可清理")) {
                cleanRow("logs", T("插件日志"),
                         PluginHome.logsDirectory)
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(T("抓包记录"))
                        Text(geekSize(sizes["capture"] ?? 0))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(T("清空"), role: .destructive) {
                        confirm = "capture"
                    }
                    .buttonStyle(.borderless)
                }
                cleanRow("tmp", T("ADB 临时"),
                         AdbSandbox.root
                            .appendingPathComponent("tmp"))
                cleanRow("sandbox", T("ADB 沙箱"),
                         AdbSandbox.root)
            }
            Section(T("占用")) {
                HStack {
                    Text(T("插件数据"))
                    Spacer()
                    Text(geekSize(sizes["plugin"] ?? 0))
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text(T("可用空间"))
                    Spacer()
                    Text(geekSize(GeekPerfView.freeDisk()))
                        .foregroundStyle(.secondary)
                }
                if let note {
                    Text(note).font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
            } footer: {
                Text(T("只清日志/抓包/临时文件，不动应用数据"))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("存储清理"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadSizes() }
        .confirmationDialog(
            T("清空？"),
            isPresented: Binding(
                get: { confirm != nil },
                set: { if !$0 { confirm = nil } }),
            titleVisibility: .visible) {
            Button(T("清空"), role: .destructive) {
                performClean()
            }
            Button(T("取消"), role: .cancel) {
                confirm = nil
            }
        }
    }

    private func cleanRow(_ key: String, _ title: String,
                          _ url: URL) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(geekSize(sizes[key] ?? 0))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(T("清空"), role: .destructive) {
                confirm = key
            }
            .buttonStyle(.borderless)
        }
    }

    private func reloadSizes() {
        let logs = PluginHome.logsDirectory
        let tmp = AdbSandbox.root
            .appendingPathComponent("tmp")
        let sandbox = AdbSandbox.root
        let plugin = PluginHome.directory
        let captures = captureURLs
        Task.detached(priority: .utility) {
            var out: [String: Int64] = [:]
            out["logs"] = geekDirSize(logs)
            out["tmp"] = geekDirSize(tmp)
            out["sandbox"] = geekDirSize(sandbox)
            out["plugin"] = geekDirSize(plugin)
            out["capture"] = captures.reduce(0) { sum, u in
                sum + Int64((try? u.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize
                    ?? 0)
            }
            let done = out
            await MainActor.run { sizes = done }
        }
    }

    private func performClean() {
        let fm = FileManager.default
        func clearContents(_ dir: URL) {
            for url in (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil))
                ?? [] {
                try? fm.removeItem(at: url)
            }
        }
        switch confirm {
        case "logs":
            clearContents(PluginHome.logsDirectory)
        case "capture":
            for url in captureURLs {
                try? fm.removeItem(at: url)
            }
        case "tmp":
            clearContents(AdbSandbox.root
                .appendingPathComponent("tmp"))
        case "sandbox":
            clearContents(AdbSandbox.root)
        default:
            break
        }
        confirm = nil
        note = T("已清理")
        reloadSizes()
    }
}

// MARK: - 设备信息

struct GeekDeviceView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared

    var body: some View {
        List {
            Section(T("设备")) {
                info(T("型号"), Self.machine())
                info("iOS",
                     UIDevice.current.systemVersion)
                info(T("屏幕"),
                     "\(Int(UIScreen.main.bounds.width))"
                     + "×"
                     + "\(Int(UIScreen.main.bounds.height))"
                     + " @\(Int(UIScreen.main.scale))x")
                info(T("最高刷新率"),
                     "\(UIScreen.main.maximumFramesPerSecond) Hz")
                info(T("电池"), GeekPerfView.batteryText())
                info(T("温度"), GeekPerfView.thermalText())
                info(T("可用空间"),
                     geekSize(GeekPerfView.freeDisk()))
            }
            Section(T("容器")) {
                info(T("安卓版本"), "安卓 17 · API 37")
                info(T("版本"),
                     EditionStore.shared.edition?.title
                     ?? T("未选择"))
                info(T("已装应用"),
                     "\(registry.apps.count)")
                info(T("运行中会话"),
                     "\(MultitaskLauncher.runningDataUUIDs().count)")
                info("JIT",
                     onOff(PluginSettings.jitEnabled))
                info(T("多任务"),
                     onOff(
                        PluginSettings.multitaskEnabled))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("设备信息"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func info(_ title: String,
                      _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    static func machine() -> String {
        var sys = utsname()
        uname(&sys)
        let mirror = Mirror(reflecting: sys.machine)
        let chars = mirror.children.compactMap {
            $0.value as? Int8
        }
        let bytes = chars.prefix { $0 != 0 }
            .map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
            ?? UIDevice.current.model
    }
}

// MARK: - 渲染调校

struct GeekTuningView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language =
        LanguageStore.shared
    @State private var jitOn = PluginSettings.jitEnabled
    @State private var multitaskOn =
        PluginSettings.multitaskEnabled
    @State private var gpuOn =
        PluginSettings.gpuRenderingEnabled
    @State private var skiaOn =
        PluginSettings.skiaRecordingEnabled
    @State private var vsync120On =
        PluginSettings.vsync120Enabled
    @State private var fpsOn =
        PluginSettings.fpsOverlayEnabled
    @State private var adblockOn =
        PluginSettings.adblockEnabled
    @State private var gamepadOn =
        PluginSettings.gamepadEnabled

    var body: some View {
        List {
            Section(T("启动")) {
                SettingToggle(title: T("JIT 加速"),
                              systemName: "bolt.fill",
                              color: .orange, isOn: $jitOn)
                SettingToggle(
                    title: T("多任务启动"),
                    systemName: "square.stack.3d.up.fill",
                    color: .blue, isOn: $multitaskOn)
            }
            Section(T("渲染")) {
                SettingToggle(title: T("GPU 渲染"),
                              systemName: "cpu.fill",
                              color: .purple, isOn: $gpuOn)
                SettingToggle(title: T("Skia 上屏"),
                              systemName: "paintbrush.fill",
                              color: .pink, isOn: $skiaOn)
                SettingToggle(
                    title: T("120 帧"),
                    systemName:
                        "gauge.with.dots.needle.100percent",
                    color: ACTheme.accent,
                    isOn: $vsync120On)
                SettingToggle(
                    title: T("帧率显示"),
                    systemName:
                        "chart.line.uptrend.xyaxis",
                    color: .teal, isOn: $fpsOn)
            }
            Section(T("其他")) {
                SettingToggle(title: T("去广告"),
                              systemName: "shield.fill",
                              color: .teal,
                              isOn: $adblockOn)
                SettingToggle(title: T("手柄/键鼠"),
                              systemName:
                                "gamecontroller.fill",
                              color: .purple,
                              isOn: $gamepadOn)
            }
            Section {
            } footer: {
                Text(T("下次启动生效；卡顿时先关 120 帧/Skia/GPU 排查"))
            }
        }
        .scrollContentBackground(.hidden)
        .acPage()
        .navigationTitle(T("渲染调校"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: jitOn) { v in
            PluginSettings.jitEnabled = v
            _ = ApkInstaller.applyJITEnabled(
                to: registry.apps)
        }
        .onChange(of: multitaskOn) { v in
            PluginSettings.multitaskEnabled = v
        }
        .onChange(of: gpuOn) { v in
            PluginSettings.gpuRenderingEnabled = v
            writeAll()
        }
        .onChange(of: skiaOn) { v in
            PluginSettings.skiaRecordingEnabled = v
            writeAll()
        }
        .onChange(of: vsync120On) { v in
            PluginSettings.vsync120Enabled = v
            writeAll()
        }
        .onChange(of: fpsOn) { v in
            PluginSettings.fpsOverlayEnabled = v
            writeAll()
        }
        .onChange(of: adblockOn) { v in
            PluginSettings.adblockEnabled = v
            writeAll()
        }
        .onChange(of: gamepadOn) { v in
            PluginSettings.gamepadEnabled = v
            writeAll()
        }
    }

    private func writeAll() {
        GpuSettingsFile.writeAll(to: registry.apps)
    }
}
#endif
