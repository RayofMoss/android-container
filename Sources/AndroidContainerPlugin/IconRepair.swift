import Foundation
import UIKit

// IconRepair — 已装应用自动补图标：登记图标缺失/解不出
// （旧版把 adaptive 前景 vector XML 当图标存下）时，从
// 容器内 app.apk 重新提取，写回登记图标 + 容器
// AppIcon 文件 + CFBundleIcons 声明。不重装、不动数据
// 目录与按应用开关。每应用每进程只试一次，失败不刷屏。
enum IconRepair {
    private static var attempted: Set<String> = []
    private static let lock = NSLock()

    static func isValidIcon(_ data: Data?) -> Bool {
        guard let data, !data.isEmpty,
              let img = UIImage(data: data) else { return false }
        return img.size.width > 0 && img.size.height > 0
    }

    /// Repair every app whose registry icon is missing or
    /// undecodable, or whose guest icon files are. Runs on
    /// home appear / template-check poll; the cheap validity
    /// check runs each time, extraction once per app.
    @MainActor
    static func repairAll(registry: AppRegistry) {
        for app in registry.apps {
            repair(app, registry: registry)
        }
    }

    @MainActor
    static func repair(_ app: InstalledApp,
                       registry: AppRegistry) {
        let fm = FileManager.default
        let registryData = registry.iconURL(for: app)
            .flatMap { try? Data(contentsOf: $0) }
        let container = AppRegistry.applicationsDirectory
            .appendingPathComponent(app.folderName,
                                    isDirectory: true)
        let guestOK = ["AppIcon60x60@3x.png",
                       "AppIcon60x60@2x.png"].allSatisfy {
            isValidIcon(try? Data(
                contentsOf: container
                    .appendingPathComponent($0)))
        }
        if isValidIcon(registryData), guestOK { return }

        lock.lock()
        let firstTry = !attempted.contains(app.id)
        if firstTry { attempted.insert(app.id) }
        lock.unlock()
        guard firstTry else { return }

        let apkURL = container.appendingPathComponent("app.apk")
        guard fm.fileExists(atPath: apkURL.path),
              let info = try? ApkParser.apkInfo(apkURL: apkURL),
              info.packageName == app.packageName,
              isValidIcon(info.iconData),
              let iconData = info.iconData else {
            NSLog("apkcontainer icon-repair: pkg=%@ "
                  + "result=fail src=0a894934", app.packageName)
            return
        }
        // Registry icon (home grid).
        let iconFile = "\(app.id).icon"
        let iconURL = registry.registryDirectory
            .appendingPathComponent(iconFile)
        var registryOK = false
        if (try? iconData.write(to: iconURL,
                                options: .atomic)) != nil {
            registryOK = true
            if app.iconFile != iconFile {
                var updated = app
                updated.iconFile = iconFile
                registry.update(updated)
            }
        }
        // Guest icon files + declaration (host container
        // page). Skipped while running: the template update
        // path rewrites them in staging instead.
        var guestWrote = guestOK
        if !guestOK, !TemplateUpdater.isRunning(app),
           ApkInstaller.writeGuestIcon(
            iconData: iconData, to: container) {
            let infoURL = container
                .appendingPathComponent("Info.plist")
            if let dict = NSDictionary(contentsOf: infoURL)?
                .mutableCopy() as? NSMutableDictionary {
                dict["CFBundleIcons"] = [
                    "CFBundlePrimaryIcon": [
                        "CFBundleIconFiles": ["AppIcon60x60"],
                        "CFBundleIconName": "AppIcon60x60",
                    ]
                ]
                guestWrote = dict.write(to: infoURL,
                                        atomically: true)
            }
        }
        NSLog("apkcontainer icon-repair: pkg=%@ "
              + "result=%@ registry=%d guest=%d src=0a894934",
              app.packageName,
              registryOK ? "ok" : "fail",
              registryOK ? 1 : 0, guestWrote ? 1 : 0)
    }
}
