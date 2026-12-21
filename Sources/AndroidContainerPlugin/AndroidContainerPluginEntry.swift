import Foundation
import GnoixPluginKit

// 插件入口：宿主 dlopen 后用 NSClassFromString(entryClass) 找到本类并调 register()。
// 注册进 ModuleRegistry 即算加载成功（宿主加载器第 9 步会查注册表）。
// w71 双包同装隔离：极客/纯净同进程共存时 ObjC 类名全局唯一，
// 同名入口类会串台（宿主拿到先加载那份，注册的还是对方 id，
// 纯净版 androidcontainer.clean 永不进注册表而加载失败）。
// 故纯净版入口类独立命名；极客版保持原名（已装数据延续）。
@MainActor
private func registerAndroidContainerModule() {
    ModuleRegistry.shared.register(
        RegisteredModule(
            descriptor: GnoixModuleDescriptor(
                id: PluginVersion.id,
                title: T(PluginVersion.displayName),
                iconSystemName: "iphone",
                order: 100,
                version: PluginVersion.current
            ),
            capabilities: [],
            makeModule: { AndroidContainerModule() }
        )
    )
}

#if ANDROID_GEEK
@MainActor
@objc(AndroidContainerPluginEntry)
public final class AndroidContainerPluginEntry: NSObject, GnoixPluginEntryPoint {
    public static func register() {
        registerAndroidContainerModule()
    }
}
#else
@MainActor
@objc(AndroidContainerCleanPluginEntry)
public final class AndroidContainerCleanPluginEntry: NSObject, GnoixPluginEntryPoint {
    public static func register() {
        registerAndroidContainerModule()
    }
}
#endif
