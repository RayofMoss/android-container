import SwiftUI
import GnoixPluginKit

// 容器模块：W1 接打包器与一键安装（主界面 + 管理页）。启动、引擎在后续阶段接。
@MainActor
public final class AndroidContainerModule: GnoixModule {
    public static var descriptor: GnoixModuleDescriptor {
        GnoixModuleDescriptor(
            id: PluginVersion.id,
            title: T(PluginVersion.displayName),
            iconSystemName: "iphone",
            order: 100,
            version: PluginVersion.current
        )
    }

    public init() {}

    public func makeRootView(context: GnoixModuleContext) -> AnyView {
        AnyView(ContainerHomeView(context: context))
    }
}
