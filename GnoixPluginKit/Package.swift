// swift-tools-version:5.9
// GnoixPluginKit：宿主插件合约的本地构建用包（见 README.md）。
// 动态库；只用于构建期链接，绝不打进 .gnoixplugin 包。
import PackageDescription

let package = Package(
    name: "GnoixPluginKit",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "GnoixPluginKit", type: .dynamic, targets: ["GnoixPluginKit"])
    ],
    targets: [
        .target(
            name: "GnoixPluginKit",
            swiftSettings: [
                // 宿主那份就是带 library evolution 编的；插件侧也带，
                // 访问共享符号时才走 getter，与宿主 ABI 一致。
                .unsafeFlags(["-enable-library-evolution"])
            ],
            linkerSettings: [
                // 安装名必须是 framework 形态：宿主自带的 GnoixPluginKit
                // 就是 @rpath/GnoixPluginKit.framework/GnoixPluginKit；
                // 插件链接本地这份时记录的路径必须与宿主那份一致，
                // 真机上 dyld 才能找到宿主的库（libGnoixPluginKit.dylib
                // 在宿主 Frameworks 里不存在，链接它会在真机上加载失败）。
                .unsafeFlags([
                    "-Xlinker", "-install_name",
                    "-Xlinker", "@rpath/GnoixPluginKit.framework/GnoixPluginKit",
                ])
            ]
        )
    ]
)
