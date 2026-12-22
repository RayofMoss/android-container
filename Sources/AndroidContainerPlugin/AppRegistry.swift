import Foundation

// AppRegistry — 4.0.0 新写：本插件登记表。
//
// 只记本插件自己装的 apk（包名 → 记录），网格只显示这里的东西，
// 不扫宿主的全部容器。存在插件专属存储目录（context.storage）。
// 记录里不放任何证书材料。

struct InstalledApp: Codable, Identifiable, Equatable {
    /// 记录唯一 id：原应用 = 包名；克隆 = 包名#cloneN（包名本身不变，
    /// guest 仍认原包名，数据目录与容器目录分开）。
    var recordID: String? = nil
    var id: String { recordID ?? packageName }
    let packageName: String
    let label: String
    let versionName: String?
    let versionCode: Int?
    /// 容器目录名，如 "zed.rainxch.githubstore.app"。
    let folderName: String
    /// LCAppInfo 里的 LCDataUUID（w71: var，宿主/双包改了
    /// 磁盘 UUID 时自愈回写登记，见 UUIDReconcile）。
    var dataUUID: String
    let installedAt: Date
    /// 图标在登记目录里的文件名（无图标为 nil）。
    var iconFile: String?
    /// W7：按应用覆盖全局设置。nil = 跟随全局；true/false = 只对这个应用开/关。
    /// 可选字段带默认值，旧版 installed-apps.json（无此键）仍能解出 nil。
    var jitOverride: Bool? = nil
    var multitaskOverride: Bool? = nil
    /// W10：按应用权限覆盖（同款可选字段，nil = 跟随全局）。
    /// 只含接通的三项；未接线的四项没有覆盖值。
    var networkOverride: Bool? = nil
    var storageOverride: Bool? = nil
    var clipboardOverride: Bool? = nil
    /// W51：位置/摄像头/麦克风/通知/相册覆盖（同款可选字段，
    /// 旧登记表无此键解出 nil = 跟随全局，向后兼容）。
    var locationOverride: Bool? = nil
    var cameraOverride: Bool? = nil
    var microphoneOverride: Bool? = nil
    var notificationsOverride: Bool? = nil
    var photosOverride: Bool? = nil
    /// W52：蓝牙覆盖（同款可选字段，旧登记表无此键 = 跟随全局）。
    var bluetoothOverride: Bool? = nil
    /// W52：通讯录覆盖（同款可选字段；全局默认关，nil = 跟随全局关）。
    var contactsOverride: Bool? = nil
    var calendarOverride: Bool? = nil
    /// 克隆来源包名（nil = 原应用）。
    var cloneOf: String? = nil
    /// 文件夹名（nil = 未分组）。
    var folder: String? = nil
    var hidden: Bool? = nil
    var locked: Bool? = nil
    /// 按应用分辨率缩放（nil = 1.0）。
    var renderScale: Double? = nil
    /// 按应用帧率上限（nil/0 = 自动）。
    var fpsCap: Int? = nil
    var lastLaunchedAt: Date? = nil
    /// w71: APK signing-cert fingerprint at install time
    /// (nil = old record / unreadable; signature intercept
    /// only fires when both sides are known and differ).
    var signerFingerprint: String? = nil
    /// android:appCategory at install (nil = old record /
    /// undefined; home category falls back to inference).
    var appCategory: Int? = nil
    /// w71: adb pm disable (nil/false = enabled; disabled
    /// apps refuse launch from home and adb am start).
    var disabled: Bool? = nil
}

final class AppRegistry: ObservableObject {
    @Published private(set) var apps: [InstalledApp] = []

    private let directory: URL
    /// 登记目录（安装器把图标文件写在这里）。
    var registryDirectory: URL { directory }
    private var fileURL: URL { directory.appendingPathComponent("installed-apps.json") }

    init(directory: URL, migratingFrom legacyDirectory: URL? = nil) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // W10：登记表搬进插件专属文件夹（Documents/AndroidContainer/）。
        // 旧位置（宿主给的 context.storage.dataDirectory，即
        // Documents/Modules/androidcontainer/）有登记表而新位置没有时，
        // 把登记表 + 图标文件搬过来，已装应用不丢。
        if let legacyDirectory, legacyDirectory != directory {
            let newFile = directory.appendingPathComponent("installed-apps.json")
            let oldFile = legacyDirectory.appendingPathComponent("installed-apps.json")
            if !FileManager.default.fileExists(atPath: newFile.path),
               FileManager.default.fileExists(atPath: oldFile.path) {
                try? FileManager.default.moveItem(at: oldFile, to: newFile)
                if let names = try? FileManager.default.contentsOfDirectory(atPath: legacyDirectory.path) {
                    for name in names where name.hasSuffix(".icon") {
                        try? FileManager.default.moveItem(
                            at: legacyDirectory.appendingPathComponent(name),
                            to: directory.appendingPathComponent(name))
                    }
                }
            }
        }
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([InstalledApp].self, from: data) else {
            apps = []
            return
        }
        // 只保留目录还在的记录（.app 被外部删了就掉出网格）。
        apps = list.filter { FileManager.default.fileExists(atPath: applicationsDirectory.appendingPathComponent($0.folderName).path) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(apps) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func upsert(_ app: InstalledApp) {
        apps.removeAll { $0.id == app.id }
        apps.append(app)
        apps.sort { $0.installedAt > $1.installedAt }
        save()
    }

    func remove(packageName: String) {
        apps.removeAll { $0.id == packageName }
        save()
    }

    /// 按记录 id 查（克隆传 id）；传包名时优先原应用记录。
    func record(for packageName: String) -> InstalledApp? {
        apps.first { $0.id == packageName }
            ?? apps.first { $0.packageName == packageName && $0.cloneOf == nil }
    }

    /// 改一条记录（克隆/锁/隐藏/文件夹/分辨率/帧率等），落盘。
    func update(_ app: InstalledApp) {
        guard let idx = apps.firstIndex(where: { $0.id == app.id })
        else { return }
        apps[idx] = app
        save()
    }

    func touchLaunched(_ app: InstalledApp) {
        guard let idx = apps.firstIndex(where: { $0.id == app.id })
        else { return }
        apps[idx].lastLaunchedAt = Date()
        save()
    }

    /// W7：改某应用的按应用覆盖（jit/multitask 传 nil = 改回跟随全局）。
    /// 只改登记表并落盘；JIT 的 LCAppInfo 由调用方另行重写（见
    /// ApkInstaller.applyJITEnabled），多任务只影响下次启动链选择。
    func setOverrides(for packageName: String,
                      jit jitOverride: Bool?, multitask multitaskOverride: Bool?) {
        guard let idx = apps.firstIndex(where: { $0.id == packageName })
        else { return }
        apps[idx].jitOverride = jitOverride
        apps[idx].multitaskOverride = multitaskOverride
        save()
    }

    /// W10：改某应用的按应用权限覆盖（传 nil = 改回跟随全局）。
    /// 只改登记表并落盘；生效值在下次点图标启动前写进权限交接文件。
    func setPermissionOverrides(for packageName: String,
                                network networkOverride: Bool?,
                                storage storageOverride: Bool?,
                                clipboard clipboardOverride: Bool?,
                                location locationOverride: Bool? = nil,
                                camera cameraOverride: Bool? = nil,
                                microphone microphoneOverride: Bool? = nil,
                                notifications notificationsOverride: Bool? = nil,
                                photos photosOverride: Bool? = nil,
                                bluetooth bluetoothOverride: Bool? = nil,
                                contacts contactsOverride: Bool? = nil,
                                calendar calendarOverride: Bool? = nil) {
        guard let idx = apps.firstIndex(where: { $0.id == packageName })
        else { return }
        apps[idx].networkOverride = networkOverride
        apps[idx].storageOverride = storageOverride
        apps[idx].clipboardOverride = clipboardOverride
        apps[idx].locationOverride = locationOverride
        apps[idx].cameraOverride = cameraOverride
        apps[idx].microphoneOverride = microphoneOverride
        apps[idx].notificationsOverride = notificationsOverride
        apps[idx].photosOverride = photosOverride
        apps[idx].bluetoothOverride = bluetoothOverride
        apps[idx].contactsOverride = contactsOverride
        apps[idx].calendarOverride = calendarOverride
        save()
    }

    /// 卸载一个已装 apk：只删它自己的三样东西——容器 .app 目录、
    /// 数据目录 Data/Application/<dataUUID>、登记目录里的图标文件——再掉登记。
    /// 调用方先判运行态：运行中先 terminateSession 再调这里（3.1.8 已验证的坑：
    /// 删前先清运行记录，删除报真实错误）。
    /// 任一删除失败即抛错，不掉登记、不报“已删”。
    func uninstall(_ app: InstalledApp) throws {
        let fm = FileManager.default
        let appDir = applicationsDirectory.appendingPathComponent(app.folderName)
        if fm.fileExists(atPath: appDir.path) {
            do {
                try fm.removeItem(at: appDir)
            } catch {
                throw UninstallError.removeFailed(appDir.lastPathComponent, error)
            }
        }
        let dataDir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Data/Application", isDirectory: true)
            .appendingPathComponent(app.dataUUID, isDirectory: true)
        if fm.fileExists(atPath: dataDir.path) {
            do {
                try fm.removeItem(at: dataDir)
            } catch {
                throw UninstallError.removeFailed(T("应用数据"), error)
            }
        }
        // W1/W2 装的数据目录写在旧位置 Data/<uuid>（缺 Application 一段）：
        // 卸载时顺带清掉，不留孤儿目录（里面只有插件建的空子目录与登记文件，
        // 客真正的数据在 Data/Application/<uuid>，已在上面删）。
        let legacyDataDir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Data", isDirectory: true)
            .appendingPathComponent(app.dataUUID, isDirectory: true)
        try? fm.removeItem(at: legacyDataDir)
        if let iconFile = app.iconFile,
           BackupValidation.isSafeIconFileName(iconFile) {
            try? fm.removeItem(at: directory.appendingPathComponent(iconFile))
        }
        remove(packageName: app.id)
    }

    /// 图标文件地址（登记目录内）。
    func iconURL(for app: InstalledApp) -> URL? {
        guard let iconFile = app.iconFile,
              BackupValidation.isSafeIconFileName(iconFile)
        else { return nil }
        return directory.appendingPathComponent(iconFile)
    }
    /// 宿主 Documents/Applications（插件跑在宿主进程内，Documents 即宿主的）。
    static var applicationsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Applications", isDirectory: true)
    }

    private var applicationsDirectory: URL { Self.applicationsDirectory }
}

enum UninstallError: Error, LocalizedError {
    case removeFailed(String, Error)

    var errorDescription: String? {
        switch self {
        case .removeFailed(let what, let error):
            return T("删除") + "\(what)" + T("失败，请重试")
        }
    }
}
