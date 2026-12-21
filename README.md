# 安卓容器

Gnoix 插件：在 iOS 上运行安卓 APK。版本 1.0.0。

- 单本体：首次打开选择极客版或纯净版，下载运行包
  （极客版另有极客包）；可切换，保应用和数据
- 未导入包时只显示导入引导；极客包未导入时极客功能
  （修改器/ADB/Root/Shizuku/面具等）不显示
- 设置「检查更新」：默认源为本仓库 Release，可改源
- 一键安装 APK（管理页「+」），模板自动更新，
  已装应用不用重装
- 商店（Komi + 自定义源）、备份/导入、容器文件
- 权限开关：定位/相机/麦克风/通知/相册/蓝牙/
  通讯录（默认关）等

## 下载

Release 资产（稳定文件名）：

- `AndroidContainer-1.0.0.gnoixplugin` 本体
- `AndroidContainerRunPack-1.0.0.acpack` 运行包
- `AndroidContainerGeek-1.0.0.acpack` 极客包
- `update-manifest.json` 更新清单（版本标识与各包
  sha256/大小/直链，检查更新比对用）

导入本体后打开安卓容器，选版即自动下载对应包；
也可本地导入包文件。

## 构建

需 xtool/Swift 工具链与 Husk java-runtime 资产
（未包含在本仓库）。脚本里工具路径可用环境变量
`SWIFT_BIN` / `XTOOL` / `SDK_SRC` 覆盖。

## 来源与许可证

基于 Husk（GPL-2.0-or-later），见 LICENSE。
GnoixPluginKit 为 Gnoix 宿主插件合约的构建期副本，
不打进插件包。
