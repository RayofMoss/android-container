import Foundation

// LogExporter — 4.0.0 W7 新写：导出容器启动日志。
//
// Gnoix 本身没有日志导出功能（Moss 2026-12-10 确认），所以插件自己带：
// 把容器数据目录里的 container_boot.log 拷一份到 tmp，再交给系统分享单
// （可存到“文件”或发出来）。日志路径与数据目录规范一致（W3）：
// Documents/Data/Application/<dataUUID>/Documents/container_boot.log；
// 旧位置 Data/<uuid>/Documents/container_boot.log 只作后备。
enum LogExporter {
    /// 该应用的 container_boot.log 原路径（不存在为 nil）。
    static func logURL(for app: InstalledApp) -> URL? {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let candidates = [
            docs.appendingPathComponent("Data/Application", isDirectory: true)
                .appendingPathComponent(app.dataUUID, isDirectory: true)
                .appendingPathComponent("Documents/container_boot.log"),
            docs.appendingPathComponent("Data", isDirectory: true)
                .appendingPathComponent(app.dataUUID, isDirectory: true)
                .appendingPathComponent("Documents/container_boot.log"),
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    /// 拷一份到插件专属文件夹的 Logs 里供分享单用（文件名带包名，方便区分）；
    /// 原文件不存在为 nil。W10：不放 tmp，放 Documents/AndroidContainer/Logs/。
    static func exportURL(for app: InstalledApp) -> URL? {
        guard let src = logURL(for: app) else { return nil }
        let dst = PluginHome.logsDirectory
            .appendingPathComponent("container_boot-\(app.packageName).log")
        try? FileManager.default.removeItem(at: dst)
        guard (try? FileManager.default.copyItem(at: src, to: dst)) != nil else {
            return nil
        }
        return dst
    }

    /// 删除该应用的日志（原文件 + 导出副本）。运行中的会话仍持有
    /// 旧文件句柄继续写已删除的 inode，不影响运行；下次启动重建。
    static func deleteLog(for app: InstalledApp) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let candidates = [
            docs.appendingPathComponent("Data/Application", isDirectory: true)
                .appendingPathComponent(app.dataUUID, isDirectory: true)
                .appendingPathComponent("Documents/container_boot.log"),
            docs.appendingPathComponent("Data", isDirectory: true)
                .appendingPathComponent(app.dataUUID, isDirectory: true)
                .appendingPathComponent("Documents/container_boot.log"),
            PluginHome.logsDirectory
                .appendingPathComponent("container_boot-\(app.packageName).log"),
        ]
        for url in candidates { try? fm.removeItem(at: url) }
    }
}
