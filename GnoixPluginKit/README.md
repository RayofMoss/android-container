# GnoixPluginKit（本地构建用包）

本包的 8 个 Swift 源文件**原样复制**自 Gnoix 插件合约（只读来源）：

- 来源：`Gnoix 宿主 PluginKit/`
- commit：`cd92872`
- 文件：`Plugin/GnoixPluginManifest.swift`、
  `Plugin/GnoixPluginEntryPoint.swift`、
  `Contract/GnoixModule.swift`、`Contract/GnoixModuleContext.swift`、
  `Contract/GnoixModuleBootstrap.swift`、`Contract/GnoixHostRouting.swift`、
  `Contract/ModuleRegistry.swift`、`Contract/ModuleDescriptorCatalog.swift`
- 复制时未改动任何内容；8 个文件自闭合，不依赖合约其余文件。
  唯一例外：`ModuleRegistry.swift` 顶部补了一行 `import Combine`
  （原文件只 import SwiftUI；SwiftPM 下 `ObservableObject` 需显式
  import Combine，否则 Swift 6.4 报 warning、Swift 6 语言模式下会
  报错；只加 import，不动任何逻辑）。

用途：构建期链接，让插件按宿主同一份合约编译；**绝不打进
`.gnoixplugin` 包**——真机上宿主自带 `GnoixPluginKit.framework`，
插件运行时用宿主那份。

构建要点：

- 动态库产品（`type: .dynamic`），install name 为
  `@rpath/GnoixPluginKit.framework/GnoixPluginKit`。
- `-enable-library-evolution`：宿主那份就是这么编的；插件访问
  `ModuleRegistry.shared` 等符号时走 getter，不走缺失的 addressor。
