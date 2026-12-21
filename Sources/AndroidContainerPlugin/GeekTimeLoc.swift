#if ANDROID_GEEK
import SwiftUI

// GeekTimeLoc — w71 极客版自定义时间 + 虚拟定位
// （Moss 2026-12-18）。默认关；只作用客应用，不影响
// iOS 系统时间/定位。经开关文件传模板，下次启动生效。

struct GeekTimeLocView: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language = LanguageStore.shared
    @State private var timeOn = PluginSettings.timeEnabled
    @State private var timeMode = PluginSettings.timeMode
    @State private var fixedDate = Date(
        timeIntervalSince1970:
            Double(PluginSettings.timeFixedMs) / 1000)
    @State private var timeSpeed = PluginSettings.timeSpeed
    @State private var locOn = PluginSettings.locEnabled
    @State private var latText = String(PluginSettings.locLat)
    @State private var lngText = String(PluginSettings.locLng)
    @State private var showMapPicker = false
    @State private var ipOn = PluginSettings.ipEnabled
    @State private var ipText = PluginSettings.ipValue

    private let presets: [(String, Double, Double)] = [
        ("北京", 39.9042, 116.4074),
        ("上海", 31.2304, 121.4737),
        ("广州", 23.1291, 113.2644),
        ("深圳", 22.5431, 114.0579),
        ("成都", 30.5728, 104.0668),
        ("东京", 35.6762, 139.6503),
        ("纽约", 40.7128, -74.0060),
        ("伦敦", 51.5074, -0.1278),
    ]

    var body: some View {
        List {
            Section {
                Toggle(T("自定义时间"), isOn: $timeOn)
                if !timeOn {
                    Text(T("系统时间"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if timeOn {
                    Picker(T("模式"), selection: $timeMode) {
                        Text(T("固定时间")).tag(1)
                        Text(T("正常流逝")).tag(3)
                        Text(T("倍速流逝")).tag(2)
                    }
                    DatePicker(T("设定时间"),
                               selection: $fixedDate)
                    if timeMode == 2 {
                        Picker(T("倍速"),
                               selection: $timeSpeed) {
                            Text("0.5x").tag(0.5)
                            Text("2x").tag(2.0)
                            Text("10x").tag(10.0)
                            Text("60x").tag(60.0)
                        }
                    }
                }
            } footer: {
                Text(T("只改容器内应用时间，下次启动生效"))
            }
            Section {
                Toggle(T("虚拟定位"), isOn: $locOn)
                if !locOn {
                    Text(T("真定位"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if locOn {
                    Button(T("地图选点")) {
                        showMapPicker = true
                    }
                    HStack {
                        Text(T("纬度"))
                        TextField("39.9042", text: $latText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text(T("经度"))
                        TextField("116.4074", text: $lngText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    ForEach(presets, id: \.0) { p in
                        Button(p.0) {
                            latText = String(p.1)
                            lngText = String(p.2)
                            save()
                        }
                    }
                }
            } footer: {
                Text(T("定位权限关时不给，下次启动生效"))
            }
            Section {
                Toggle(T("自定义 IP"), isOn: $ipOn)
                if !ipOn {
                    Text(T("真 IP"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if ipOn {
                    TextField("192.168.1.100", text: $ipText)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                    if !Self.isValidIPv4(ipText) {
                        Text(T("IP 格式不对"))
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            } footer: {
                Text(T("只改应用读到的本机 IP，服务器看到的出口 IP 不变"))
            }
        }
        .sheet(isPresented: $showMapPicker) {
            GeekMapPickerView(
                lat: Double(latText) ?? 39.9042,
                lng: Double(lngText) ?? 116.4074) { lat, lng in
                latText = String(format: "%.6f", lat)
                lngText = String(format: "%.6f", lng)
                locOn = true
                save()
            }
        }
        .navigationTitle(T("时间与定位"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: timeOn) { _ in save() }
        .onChange(of: timeMode) { _ in save() }
        .onChange(of: fixedDate) { _ in save() }
        .onChange(of: timeSpeed) { _ in save() }
        .onChange(of: locOn) { _ in save() }
        .onChange(of: latText) { _ in save() }
        .onChange(of: lngText) { _ in save() }
        .onChange(of: ipOn) { _ in save() }
        .onChange(of: ipText) { _ in save() }
    }

    static func isValidIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".",
                               omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy {
            !$0.isEmpty && $0.count <= 3
                && $0.allSatisfy(\.isNumber)
                && (Int($0) ?? 256) <= 255
        }
    }

    private func save() {
        PluginSettings.timeEnabled = timeOn
        PluginSettings.timeMode = timeMode
        PluginSettings.timeFixedMs = Int64(
            fixedDate.timeIntervalSince1970 * 1000)
        PluginSettings.timeSpeed = timeSpeed
        PluginSettings.locEnabled = locOn
        PluginSettings.locLat = Double(latText) ?? 0
        PluginSettings.locLng = Double(lngText) ?? 0
        PluginSettings.ipEnabled = ipOn
            && Self.isValidIPv4(ipText)
        if Self.isValidIPv4(ipText) {
            PluginSettings.ipValue = ipText
        }
        GpuSettingsFile.writeAll(to: registry.apps)
    }
}
#endif
