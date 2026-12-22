import Foundation

// TemplateUpdater — W21 新写：自动把新模板更新进已安装容器。
//
// Moss 不想每次模板更新都手动管理页 + 重装 Komi。装新版插件后
// 打开 安卓容器，ContainerHomeView 自动检测登记表里模板戳旧了的
// 应用，逐个原地更新：只换模板拥有的文件（模板可执行文件、
// libANGLE、shizuku-compat.dex、cacert.pem、cacerts/、
// java-runtime/、ASSETS-SHA256.txt），保留 app.apk、
// LCAppInfo.plist、图标文件、Info.plist 其余字段与未知文件；
// 客数据目录与登记表（含按应用开关）完全不动。
//
// 安全做法：先把整个旧容器复制到插件专属文件夹的暂存区，在暂存
// 区换模板、重做 AOT、签名、校验，全部通过才与原容器交换目录；
// 任一步失败都删暂存区、旧容器原样保留。交换中途崩溃留下的
// 备份在下次打开插件时由 recoverInterrupted() 恢复/清理。
//
// 签名：宿主启动容器时按 .gnoix_signed_tag 判断是否已签——标记
// 与当前证书/描述文件一致就走快速路径不重签（宿主源码
// GnoixContainerManager.launchAppInternal）。所以更新后必须删掉
// 暂存区里的 .gnoix_signed_tag，下次启动宿主才会把新模板
// 可执行文件 patch 成 dylib 并整包重签；多任务启动也走同一条
// launchAppInternal，不会绕过。插件自己仍按安装同款路径先签
// 模板/ANGLE/AOT dylib（dyld 同 Team ID 要求）。
//
// 运行中的应用不更新（换掉正在跑的容器文件会出事）：等它关掉后
// 主页 2 秒轮询会自动再查并更新，不用手动重装。
enum TemplateUpdater {
    /// 暂存/备份根目录（插件专属文件夹内，与容器同一卷，目录
    /// 移动是改名不是复制）。
    static var stagingRoot: URL {
        PluginHome.directory.appendingPathComponent("TemplateUpdates", isDirectory: true)
    }

    enum UpdateError: Error, LocalizedError {
        case running(String)
        case missingApk(String)
        case packageMismatch(String, String)
        case validationFailed(String)
        /// w71: UUID reconcile could not prove ownership;
        /// payload is the stable reason code (uuid-missing
        /// / uuid-invalid / uuid-foreign / uuid-claimed /
        /// uuid-unsafe / uuid-changed).
        case uuidFailed(String)
        case swapFailed(String)
        case runtimeMissing

        var errorDescription: String? {
            switch self {
            case .running(let label):
                return "《" + "\(label)" + T("》正在运行，关闭后会自动更新模板")
            case .missingApk(let label):
                return "《" + "\(label)" + T("》容器里没有 app.apk，无法自动更新，请在管理页 + 重装")
            case .packageMismatch(let expected, let actual):
                return T("容器内 APK 包名不一致（登记 ") + "\(expected)" + T("，实际 ") + "\(actual)" + T("），已停止自动更新")
            case .validationFailed(let why):
                return T("模板更新校验失败：") + "\(why)" + T("（旧容器未动）")
            case .uuidFailed:
                return T("模板更新校验失败：LCAppInfo 数据 UUID 与登记不一致（旧容器未动）")
            case .swapFailed(let why):
                return T("模板更新替换失败：") + "\(why)"
            case .runtimeMissing:
                return T("先下载运行包")
            }
        }

        /// w71: stable log reason code (template-update
        /// result=fail reason=…), no label/path in the log.
        var reasonCode: String {
            switch self {
            case .running: return "running"
            case .missingApk: return "missing-apk"
            case .packageMismatch: return "package-mismatch"
            case .validationFailed: return "validation"
            case .uuidFailed(let code): return code
            case .swapFailed: return "swap"
            case .runtimeMissing: return "runtime-missing"
            }
        }
    }

    /// w71 reason code for any update-path error.
    static func reasonCode(for error: Error) -> String {
        if let e = error as? UpdateError { return e.reasonCode }
        if let e = error as? ApkInstallError {
            switch e {
            case .noCertificate: return "no-cert"
            case .certUnreadable: return "cert-unreadable"
            case .certExpired: return "cert-expired"
            case .wrongTeam: return "wrong-team"
            case .noTemplate: return "no-template"
            case .aotFailed: return "aot"
            case .signatureMismatch: return "signature"
            case .lockedNeedsVerify: return "locked"
            case .runtimeMissing: return "runtime-missing"
            case .signFailed: return "sign"
            case .writeFailed: return "write"
            }
        }
        return "other"
    }

    /// w71 dual-package: geek stamp …-w71 and clean stamp
    /// …-w71-clean are the same template generation. Treating
    /// the other edition's stamp as outdated made the two
    /// editions flip the same container back and forth (and
    /// re-prompt on every open); only a different generation
    /// (or a missing asset, checked below) needs an update.
    static func stampIsCurrent(_ stamp: String?) -> Bool {
        // Single body: the stamp must match the selected
        // edition exactly, so switching edition updates
        // installed apps in place. (Keeping an old dual
        // package installed can flip the stamp back; the
        // body replaces both old packages.)
        guard let stamp else { return false }
        return stamp == ApkInstaller.currentTemplateStamp
    }

    /// 容器当前模板戳（Info.plist 的 HuskBuildCommit），读不到为 nil。
    static func installedStamp(for app: InstalledApp) -> String? {
        let infoURL = AppRegistry.applicationsDirectory
            .appendingPathComponent(app.folderName, isDirectory: true)
            .appendingPathComponent("Info.plist")
        guard let dict = NSDictionary(contentsOf: infoURL) as? [String: Any] else {
            return nil
        }
        return dict["HuskBuildCommit"] as? String
    }

    /// 是否需要更新：模板戳不是当前戳，或关键模板资产缺失
    /// （戳对但文件被删也要修）。容器目录不存在时登记表已过滤，
    /// 这里返回 false 不添乱。
    static func needsUpdate(_ app: InstalledApp) -> Bool {
        let fm = FileManager.default
        let dest = AppRegistry.applicationsDirectory
            .appendingPathComponent(app.folderName, isDirectory: true)
        guard fm.fileExists(atPath: dest.path) else { return false }
        if !stampIsCurrent(installedStamp(for: app)) {
            return true
        }
        let required = [
            "ContainerTemplate",
            "java-runtime/back-guard-overlay.dex",
            "java-runtime/gpu-count-overlay.dex",
        ]
        return required.contains {
            !fm.fileExists(atPath: dest.appendingPathComponent($0).path)
        }
    }

    /// 双确认运行态：多任务运行列表 + sceneVC 真有该会话 PID。
    @MainActor
    static func isRunning(_ app: InstalledApp) -> Bool {
        MultitaskLauncher.isRunning(dataUUID: app.dataUUID)
            || DirectJITService.sceneVCPIDs()[app.dataUUID] != nil
    }

    /// w71 outcome of one UUID reconcile pass.
    struct ReconcileOutcome {
        /// Record to use from now on (healed copy when the
        /// disk UUID was adopted, original otherwise).
        let app: InstalledApp
        /// "uuid" / "case" when healed, nil otherwise.
        let healedKind: String?
        /// Stable fail reason when ownership was unprovable.
        let failReason: String?
    }

    /// Session dedup for reconcile fail logging (home poll
    /// runs every 2 s; a permanently foreign container must
    /// not spam the log).
    private static var loggedUUIDFailures: Set<String> = []
    private static let uuidLogLock = NSLock()

    /// Append one template-uuid proof line to the plugin
    /// log file + NSLog. Guest container_boot.log gets the
    /// same line from the caller once the healed record is
    /// known (the stale record points at the wrong data
    /// directory, so it cannot be the only copy).
    static func logUUIDLine(_ line: String) {
        NSLog("apkcontainer %@", line)
        let url = PluginHome.logsDirectory
            .appendingPathComponent("template-uuid.log")
        let text = "[\(ISO8601DateFormatter().string(from: Date()))] "
            + line + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    /// w71: adopt the on-disk LCDataUUID into the registry
    /// when container ownership is proven (see
    /// UUIDReconcile for who legitimately rewrites it:
    /// other edition install, host data-profile switch,
    /// host migration relink, host scan regeneration).
    /// The old data directory is never deleted; the healed
    /// data directory gets the standard subdirectories if
    /// the host has not created them yet. Unprovable
    /// ownership leaves registry and container untouched
    /// and reports a stable fail reason.
    ///
    /// Caller must already have verified the container
    /// app.apk package name when it matters (update path);
    /// the home poll passes apkVerified=false and relies
    /// on folder + both bundle-id witnesses, which is
    /// enough to fix launch handoff paths.
    @MainActor
    static func reconcileUUID(_ app: InstalledApp,
                              registry: AppRegistry,
                              apkVerified: Bool) -> ReconcileOutcome {
        let fm = FileManager.default
        let dest = AppRegistry.applicationsDirectory
            .appendingPathComponent(app.folderName, isDirectory: true)
        // Symlink escape: the resolved container must stay
        // directly under Applications/.
        let appsResolved = AppRegistry.applicationsDirectory
            .resolvingSymlinksInPath().path
        let destResolved = dest.resolvingSymlinksInPath().path
        guard (destResolved as NSString).deletingLastPathComponent
                == appsResolved
        else {
            return uuidFailure(app, reason: "uuid-unsafe")
        }
        let lc = NSDictionary(contentsOf: dest.appendingPathComponent(
            "LCAppInfo.plist")) as? [String: Any]
        let info = NSDictionary(contentsOf: dest.appendingPathComponent(
            "Info.plist")) as? [String: Any]
        let diskUUID = lc?["LCDataUUID"] as? String
        let claimed = diskUUID.map { disk in
            registry.apps.contains {
                $0.id != app.id
                    && $0.dataUUID.uppercased() == disk.uppercased()
            }
        } ?? false
        let decision = UUIDReconcile.decide(
            packageName: app.packageName, recordID: app.id,
            folderName: app.folderName,
            registryUUID: app.dataUUID, diskUUID: diskUUID,
            infoBundleID: info?["CFBundleIdentifier"] as? String,
            lcBundleID: lc?["LCOrignalBundleIdentifier"] as? String,
            claimedByOther: claimed)
        switch decision {
        case .match:
            return ReconcileOutcome(app: app, healedKind: nil,
                                    failReason: nil)
        case .fail(let reason):
            return uuidFailure(app, reason: reason)
        case .heal(let healedUUID, let kind):
            var healed = app
            healed.dataUUID = healedUUID
            // Ensure the healed data directory exists with
            // the standard subdirectories (host normally
            // created it; never delete the stale one).
            let docs = fm.urls(for: .documentDirectory,
                               in: .userDomainMask)[0]
            let dataDir = docs.appendingPathComponent(
                "Data/Application", isDirectory: true)
                .appendingPathComponent(healedUUID, isDirectory: true)
            let dataExisted = fm.fileExists(atPath: dataDir.path)
            for sub in ["Documents", "Documents/Inbox",
                        "Library/Preferences", "Library/Caches",
                        "Library/Application Support",
                        "Library/Cookies", "Library/WebKit",
                        "SystemData", "tmp"] {
                try? fm.createDirectory(
                    at: dataDir.appendingPathComponent(
                        sub, isDirectory: true),
                    withIntermediateDirectories: true)
            }
            registry.update(healed)
            logUUIDLine(
                "template-uuid: result=healed kind=\(kind) "
                + "apk=\(apkVerified ? 1 : 0) "
                + "data=\(dataExisted ? "present" : "created") "
                + "src=0a894934")
            return ReconcileOutcome(app: healed,
                                    healedKind: kind,
                                    failReason: nil)
        }
    }

    @MainActor
    private static func uuidFailure(
        _ app: InstalledApp, reason: String) -> ReconcileOutcome {
        let key = app.id + "|" + reason
        uuidLogLock.lock()
        let first = !loggedUUIDFailures.contains(key)
        if first { loggedUUIDFailures.insert(key) }
        uuidLogLock.unlock()
        if first {
            logUUIDLine("template-uuid: result=fail "
                        + "reason=\(reason) src=0a894934")
        }
        return ReconcileOutcome(app: app, healedKind: nil,
                                failReason: reason)
    }

    /// 交换中途崩溃的恢复：备份在、原容器不在 → 把备份搬回去；
    /// 两者都在 → 交换已成功，删备份；暂存残留一律删。
    /// ContainerHomeView 建登记表前调（登记表会过滤掉目录不在的
    /// 记录，恢复必须排在它前面）。
    static func recoverInterrupted() {
        let fm = FileManager.default
        let root = stagingRoot
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else {
            return
        }
        for name in names {
            let item = root.appendingPathComponent(name, isDirectory: true)
            if name.contains(".staging-") {
                try? fm.removeItem(at: item)
            } else if let range = name.range(of: ".backup-") {
                let folderName = String(name[..<range.lowerBound])
                let dest = AppRegistry.applicationsDirectory
                    .appendingPathComponent(folderName, isDirectory: true)
                if fm.fileExists(atPath: dest.path) {
                    try? fm.removeItem(at: item)
                } else {
                    try? fm.moveItem(at: item, to: dest)
                }
            }
        }
    }

    /// w71 update outcome: healed record + heal kind so
    /// the caller logs reason=uuid-healed into the correct
    /// guest data directory and launches the healed app.
    struct UpdateOutcome {
        let app: InstalledApp
        let healedKind: String?
    }

    /// 原地更新一个应用的模板。progress 是阶段文案（调用方负责
    /// 跳回主线程刷 UI）。失败抛错，旧容器保持原样。
    @discardableResult
    static func update(_ appIn: InstalledApp,
                       registry: AppRegistry,
                       progress: @escaping @Sendable (String) -> Void) async throws -> UpdateOutcome {
        let fm = FileManager.default
        let dest = AppRegistry.applicationsDirectory
            .appendingPathComponent(appIn.folderName, isDirectory: true)
        let apkInContainer = dest.appendingPathComponent("app.apk")
        guard fm.fileExists(atPath: apkInContainer.path) else {
            throw UpdateError.missingApk(appIn.label)
        }
        // 先验容器内 APK 与登记一致，再碰任何文件。包名对上
        // 之后才允许 UUID 自愈（所有权三证：文件夹名、双
        // bundle id、容器内 APK 包名）。
        let info = try ApkParser.apkInfo(apkURL: apkInContainer)
        guard info.packageName == appIn.packageName else {
            throw UpdateError.packageMismatch(appIn.packageName, info.packageName)
        }
        // w71: disk LCDataUUID is host truth; adopt it into
        // the registry when ownership is proven instead of
        // failing validation forever (device screenshot
        // 2026-12-20). Unprovable ownership fails here with
        // a stable uuid-* reason, old container untouched.
        let reconciled = await MainActor.run {
            reconcileUUID(appIn, registry: registry,
                          apkVerified: true)
        }
        if let reason = reconciled.failReason {
            throw UpdateError.uuidFailed(reason)
        }
        let app = reconciled.app
        if await isRunning(app) {
            throw UpdateError.running(app.label)
        }
        progress(T("正在更新《") + "\(app.label)" + "》…")
        let credentials = try ApkInstaller.loadSigningCredentials()
        let templateURL = try ApkInstaller.templateURL()

        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        let token = UUID().uuidString
        let staging = stagingRoot.appendingPathComponent(
            "\(app.folderName).staging-\(token).app", isDirectory: true)
        let backup = stagingRoot.appendingPathComponent(
            "\(app.folderName).backup-\(token).app", isDirectory: true)
        // 暂存区任何失败都清掉；备份只在交换成功后删。
        var swapped = false
        defer {
            if !swapped {
                try? fm.removeItem(at: staging)
            }
        }

        // 1) 暂存区先带保留文件：旧容器里除模板拥有的文件、
        //    Frameworks/（AOT 重建）与宿主签名标记外，其余全部
        //    原样复制（app.apk、LCAppInfo.plist、图标、未知文件）。
        progress(T("正在更新《") + "\(app.label)" + "》…")
        let templateOwned: Set<String> = [
            "ContainerTemplate", "libANGLE-shared.dylib",
            "shizuku-compat.dex", "cacert.pem", "cacerts",
            "java-runtime", "ASSETS-SHA256.txt", "SKIA-LICENSE.txt",
        ]
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for name in try fm.contentsOfDirectory(atPath: dest.path)
            where !templateOwned.contains(name)
                && name != "Frameworks"
                && name != ".gnoix_signed_tag" {
                try fm.copyItem(at: dest.appendingPathComponent(name),
                                to: staging.appendingPathComponent(name))
            }
        } catch {
            throw UpdateError.validationFailed(T("准备暂存区失败，请重试"))
        }

        // 2) 模板拥有的文件从新模板复制。宿主签名标记不带过去：
        //    下次启动宿主才会 patch+重签新模板（见文件头注）；
        //    留着旧标记新可执行文件不会被处理。
        for name in templateOwned {
            // Single body: java-runtime + template assets
            // come from the verified runtime pack, the
            // template binary from the selected edition
            // (geek pack / body clean template).
            let src: URL
            if name == "java-runtime" {
                guard let cached = RuntimePack.runtimeSource()
                else {
                    throw UpdateError.runtimeMissing
                }
                src = cached
            } else if name == "ContainerTemplate" {
                guard let bin =
                        RuntimePack.templateBinarySource()
                else {
                    throw UpdateError.runtimeMissing
                }
                src = bin
            } else if let asset =
                        RuntimePack.assetSource(name) {
                src = asset
            } else {
                src = templateURL.appendingPathComponent(name)
            }
            let dst = staging.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path) else {
                throw UpdateError.validationFailed(T("新模板缺 ") + "\(name)")
            }
            do {
                try fm.copyItem(at: src, to: dst)
            } catch {
                throw UpdateError.validationFailed(T("换 ") + "\(name)" + T(" 失败，请重试"))
            }
        }

        // 3) Info.plist 只改模板戳/日期，其余字段（包名、显示名、
        //    图标声明等）原样保留；图标文件缺失时从 APK 补写，
        //    写成功才补 CFBundleIcons 声明（W18 文件+声明缺一不可）。
        let infoURL = staging.appendingPathComponent("Info.plist")
        guard let guestInfo = NSDictionary(contentsOf: infoURL)?.mutableCopy()
                as? NSMutableDictionary else {
            throw UpdateError.validationFailed(T("读容器 Info.plist 失败"))
        }
        // 图标文件缺失或解不出（旧版 adaptive 前景
        // vector 时存了坏图）都从 APK 重写补齐。
        let iconFilesOK = ["AppIcon60x60@3x.png", "AppIcon60x60@2x.png"].allSatisfy {
            IconRepair.isValidIcon(
                try? Data(contentsOf:
                    staging.appendingPathComponent($0)))
        }
        if !iconFilesOK,
           ApkInstaller.writeGuestIcon(iconData: info.iconData, to: staging) {
            guestInfo["CFBundleIcons"] = [
                "CFBundlePrimaryIcon": [
                    "CFBundleIconFiles": ["AppIcon60x60"],
                    "CFBundleIconName": "AppIcon60x60",
                ]
            ]
        }
        guestInfo["CADisableMinimumFrameDurationOnPhone"] = true // W39
        // W51：用途串合并进已装容器（不重装也拿到）。
        GuestPermissions.merge(into: guestInfo, appName: app.label)
        guestInfo["HuskBuildCommit"] = ApkInstaller.currentTemplateStamp
        guestInfo["HuskBuildDate"] = ApkInstaller.currentTemplateBuildDate
        guard guestInfo.write(to: infoURL, atomically: true) else {
            throw UpdateError.validationFailed(T("写容器 Info.plist 失败"))
        }

        // 4) AOT + 校验 + 签名（与安装同一条路径；共享缓存
        //    按内容哈希命中，同库不重转不重签）。
        progress(T("正在更新《") + "\(app.label)" + "》…")
        let updateStarted = Date()
        let outcome = try ApkInstaller.prepareAOTAndSign(
            containerURL: staging,
            apkURL: staging.appendingPathComponent("app.apk"),
            info: info, credentials: credentials) { done, total in
            let pct = total > 0 ? done * 100 / total : 100
            progress(T("正在更新《") + "\(app.label)" + "》"
                     + " AOT \(done)/\(total) " + T("库")
                     + " · \(pct)%")
        }
        ApkInstaller.appendInstallLine(
            containerURL: staging, pkg: app.packageName,
            totalMs: Int(Date().timeIntervalSince(updateStarted) * 1000),
            unpackMs: 0, outcome: outcome, registerMs: 0)

        // 5) 交换前校验暂存区完整性。
        try validate(staging: staging, app: app)

        // 6) 交换前再查一次运行态（转换期间用户可能启动了它）。
        if await isRunning(app) {
            throw UpdateError.running(app.label)
        }

        // 7) 目录交换：旧容器 → 备份，暂存 → 原位；第二步失败
        //    把备份搬回去。备份删除失败不算更新失败（下次打开
        //    插件 recoverInterrupted 会清）。
        progress(T("正在更新《") + "\(app.label)" + "》…")
        do {
            try fm.moveItem(at: dest, to: backup)
        } catch {
            throw UpdateError.swapFailed(T("移走旧容器失败，请重试"))
        }
        do {
            try fm.moveItem(at: staging, to: dest)
        } catch {
            try? fm.moveItem(at: backup, to: dest)
            throw UpdateError.swapFailed(T("放入新容器失败，已恢复旧容器，请重试"))
        }
        swapped = true
        try? fm.removeItem(at: backup)

        // GPU 开关交接文件同步当前值（数据目录本身没动）。
        GpuSettingsFile.write(for: app)
        progress("《" + "\(app.label)" + T("》已更新"))
        return UpdateOutcome(app: app,
                             healedKind: reconciled.healedKind)
    }

    /// 暂存区交换前校验：新戳、app.apk 在、模板与两个 overlay
    /// 在、LCAppInfo 的 dataUUID 与登记一致、无宿主签名标记。
    private static func validate(staging: URL, app: InstalledApp) throws {
        let fm = FileManager.default
        let infoURL = staging.appendingPathComponent("Info.plist")
        let stamp = (NSDictionary(contentsOf: infoURL) as? [String: Any])?["HuskBuildCommit"] as? String
        guard stamp == ApkInstaller.currentTemplateStamp else {
            NSLog("apkcontainer template stamp mismatch: %@",
                  stamp ?? "none")
            throw UpdateError.validationFailed(
                T("模板不对，请重新导入"))
        }
        for name in ["app.apk", "ContainerTemplate", "LCAppInfo.plist",
                     "java-runtime/back-guard-overlay.dex",
                     "java-runtime/gpu-count-overlay.dex"] {
            guard fm.fileExists(atPath: staging.appendingPathComponent(name).path) else {
                throw UpdateError.validationFailed(T("暂存缺 ") + "\(name)")
            }
        }
        let lcURL = staging.appendingPathComponent("LCAppInfo.plist")
        let dataUUID = (NSDictionary(contentsOf: lcURL) as? [String: Any])?["LCDataUUID"] as? String
        // w71: app here is the reconciled record, so staging
        // (copied from the live container) must carry the
        // same UUID, case-insensitively. A difference now
        // means the disk UUID changed mid-update; fail
        // rather than swap in a container pointing at a
        // data directory the registry does not know.
        guard let dataUUID,
              dataUUID.uppercased() == app.dataUUID.uppercased()
        else {
            throw UpdateError.uuidFailed("uuid-changed")
        }
        guard !fm.fileExists(atPath: staging.appendingPathComponent(".gnoix_signed_tag").path) else {
            throw UpdateError.validationFailed(T("宿主签名标记未删除"))
        }
    }
}
