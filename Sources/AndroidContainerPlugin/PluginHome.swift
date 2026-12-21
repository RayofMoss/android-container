import Foundation

// PluginHome — 4.0.0 W10 新写：插件自己的专属文件夹。
//
// 宿主给每个模块的 context.storage.dataDirectory 本来就是模块专属
// （Documents/Modules/androidcontainer/，见宿主 ShellStorageService），
// 但那是宿主内部命名；W10 另开一个用户可见的专属文件夹
// Documents/AndroidContainer/，插件自己的数据（登记表、图标、导出的日志）
// 全放这里，与 Gnoix 自己的文件夹分开。旧位置的登记表首次启动时
// 自动搬过来（见 AppRegistry.init 的 migratingFrom），已装的 Komi 不丢。
//
// 留在宿主约定位置、动不了的东西（REPORT-W10 有说明）：
//   容器 .app 在 Documents/Applications/（多任务桥按 folderName 查
//     installedApps，客从那里启动）；
//   客数据在 Documents/Data/Application/<uuid>/（客沙盒家目录，模板的
//     Documents、container_boot.log、权限交接文件都在里面）；
//   app.apk 在容器 .app 里（模板从 Bundle.main 读）；
//   设置在宿主 UserDefaults 里（androidcontainer. 前缀的键，
//     UserDefaults 没有“文件夹”可搬）。
enum PluginHome {
    #if ANDROID_GEEK
    static let folderName = "AndroidContainer"
    #else
    static let folderName = "AndroidContainerClean"
    #endif

    /// 插件专属文件夹（不存在即建）。
    static var directory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 导出的日志放这里（不是 tmp：搬进专属文件夹，用户在“文件”里找得到）。
    static var logsDirectory: URL {
        let dir = directory.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
