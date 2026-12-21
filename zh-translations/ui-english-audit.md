# 安卓容器界面英文残留审计

- 审计时间：2026-12-17 19:56（Asia/Shanghai）起，源码快照为当日 19:16–19:27 修改的版本（模板戳 w53）。
- 范围：`Sources/AndroidContainerPlugin/*.swift`（24 个文件）+ `Template/Sources/ContainerTemplate/*.swift`（8 个文件）；topics 词频来自 `~/workspace/gnoix-plugins/komi-catalog/catalog-android-merged.json`（273 个应用）。
- 方法：抽取全部 UI 首参字面量（Text/Button/Label/TextField/Toggle/Picker/Section/LabeledContent/navigationTitle/alert/accessibilityLabel 等共 265 处）逐条核对，再查变量型文案（错误枚举、状态/提示赋值、compatWarnings、进度回调、权限说明、通知/生物识别文案、客侧浮层）。
- 排除：代码标识符、日志行（NSLog/TemplateBootLog/proof）、专有名词（GitHub/Komi/APK/JSON/Kotlin 等语言名）、应用名/包名/owner、URL、文件名与真实路径、SF Symbol 名、格式占位符。核对后保留的见 §4。

## 结论先行

**硬编码界面文案已经全中文，待翻译的硬编码英文为 0 条。** 商店页/详情/下载管理/来源页/添加链接、主界面、管理页、设置、按应用设置、客侧启动/失败屏的按钮、标题、空状态、错误提示均为中文（分类条 热门/最新/最受欢迎/隐私/媒体/效率/网络/开发，详情字段 来源/包名/版本/语言/许可，见 Store.swift:72-81、StoreView.swift:449-456）。

残留英文全部是**数据驱动或透传型**：

| 类别 | 条数（显示点） |
|---|---|
| 商店相关待处理 | 12（其中硬编码 0） |
| 其它界面待处理 | 32（其中客侧 Template 4） |
| topics 标签 | 当前界面**不显示** topics（仅 Store.swift:26-28 用于弱提示判定）；§3 给 top 60 + 并列 3 个的预备映射 |
| 核对后保留原文 | 见 §4，不计入待处理 |

---

## 1. 商店相关（StoreView.swift / Store.swift）

| 文件:行号 | 英文原文（来源） | 建议中文 |
|---|---|---|
| StoreView.swift:323 | `Text(app.description ?? "")` 列表行简介，数据源英文。catalog 273 个应用中 268 个有简介，208 个简介不含中文（如 "An open-source remote desktop application…"），60 个含中文，5 个为空 | 接中文简介表（按 fullName 查译文，查不到回退原文）；无译文时宁可隐藏该行也不要整行英文 |
| StoreView.swift:445 | `Text(desc)` 详情页简介，同上 | 同上，与列表行共用同一译文来源 |
| StoreView.swift:456 | `LabeledContent("许可", value: license)` 值是英文许可名。catalog 取值：GPL-3.0×86、Apache-2.0×30、AGPL-3.0×27、MIT×23、NOASSERTION×13、BSD-2-Clause×2、MPL-2.0×2、LGPL-3.0×2、Unlicense×2、BSD-3-Clause×1、GPL-2.0×1、EUPL-1.2×1、空×83；线上接口还可能给全称（如 GNU General Public License v3.0，Store.swift:224-225 兼容字符串/对象两种形态） | SPDX 短名保留原文；`NOASSERTION` → 未声明；`Unlicense` → 无许可限制（Unlicense）；全称先映射回短名再显示（映射表见 §1.1） |
| StoreView.swift:478 | 详情页资产文件名 `Text(asset.name)`，文件名里含 arm64-v8a / universal / armeabi-v7a / x86_64 等架构词，用户要靠它选包 | 文件名保留，行尾或次行加中文架构提示：arm64-v8a → 64 位（推荐）；universal → 通用；armeabi-v7a → 32 位（可能打不开）；x86/x86_64 → 电脑架构（打不开） |
| StoreView.swift:723 | 添加链接页资产文件名 `Text(asset.name)`，同上 | 同上 |
| StoreView.swift:480 | `ByteCountFormatter.string(...)` 未设 locale，英文系统下显示 "12.3 MB"（单位本身可接受，小文件可能出现 bytes） | 设 `formatter.locale = Locale(identifier: "zh_CN")`，或自写格式化为 字节/KB/MB/GB |
| StoreView.swift:725 | 同上（添加链接页） | 同上 |
| StoreView.swift:823, 825 | 自定义源名称直接用域名 `CustomSource(name: url.host ?? "自定义源", ...)`，来源页与分类条显示纯英文域名（StoreView.swift:626 显示 source.name） | 显示为「自定义源 · 域名」，域名保留作识别 |
| StoreView.swift:359 | `★\(app.stars)` 星标无文字标签 | 可保留 ★；若加详情字段，标签用「星标」（见 §1.2） |
| Store.swift:486 | 下载落盘失败 `error: error.localizedDescription`，系统错误原样进下载管理页红字（StoreView.swift:560） | 按错误码映射中文（见 §2.1 通用建议），原文只进日志 |
| Store.swift:498 | 网络下载失败 `error.localizedDescription`（断网/超时/连接重置时为系统文案，英文系统下全英文） | 同上：网络已断开 / 连接超时 / 服务器无响应 等 |
| Store.swift:543 | 安装失败 `error.localizedDescription`（含 ApkInstaller 的中文错误，但也含系统/引擎英文，见 §2） | 同上 |

### 1.1 许可全称 → 显示名映射（建议）

| 英文原文 | 建议中文/显示 |
|---|---|
| GNU General Public License v3.0 | GPL-3.0（保留短名） |
| GNU Affero General Public License v3.0 | AGPL-3.0（保留短名） |
| GNU Lesser General Public License v3.0 | LGPL-3.0（保留短名） |
| Apache License 2.0 | Apache-2.0（保留短名） |
| MIT License | MIT（保留短名） |
| Mozilla Public License 2.0 | MPL-2.0（保留短名） |
| BSD 2-Clause "Simplified" License | BSD-2-Clause（保留短名） |
| BSD 3-Clause "New" or "Revised" License | BSD-3-Clause（保留短名） |
| European Union Public License 1.2 | EUPL-1.2（保留短名） |
| The Unlicense | 无许可限制 |
| NOASSERTION | 未声明 |
| Other / 未知全称 | 保留原文 |

### 1.2 当前未显示、若新增详情字段时的标签（预备）

catalog 里有但 StoreApp 未解析/界面未显示的字段（Store.swift:8-23 无此三项）：

| 英文字段 | 建议中文 |
|---|---|
| Language（已显示，标签已是「语言」StoreView.swift:453；值 Kotlin/Dart/Java/TypeScript/Rust/Go/C++/Python/C/Swift/Clojure/Ruby/JavaScript/C#/HTML/Lua/Jupyter Notebook 为语言名） | 标签保持「语言」，值保留原文；Jupyter Notebook 可显示为 Jupyter 笔记本 |
| License（已显示，标签已是「许可」） | 标签保持「许可」，值按 §1.1 |
| Stars / stargazersCount | 星标 |
| Downloads / downloadCount | 下载量（数字建议格式化为 万/亿，如 9,174.6 万） |
| Updated / latestReleaseDate | 更新于（日期格式化为 yyyy-MM-dd 或「x 天前」，勿直显 ISO8601 英文串） |
| Forks | 派生（Fork） |
| Topics | 标签（值按 §3 映射） |
| Source / Owner | 来源 / 作者（现「来源」已用 owner 值，StoreView.swift:449） |
| Version / latestReleaseTag | 版本（已显示） |
| Size | 大小 |
| Homepage / Website | 主页 |

### 1.3 商店页已核对为中文的要点（供构建者放心）

- 搜索框「搜索」、后台下载条、仅显示有更新、空状态「暂无应用/下拉重试/加载失败/没找到」、状态按钮 获取/更新/已安装/继续/重试/安装中、长按菜单 启动/重新安装：StoreView.swift:53-390。
- 详情：应用详情、信息、来源/包名/版本/语言/许可、没有可下载的 APK、非 GitHub 来源暂不支持、加载失败稍后再试：StoreView.swift:424-535。
- 下载管理：下载、暂无下载、已暂停/安装中/已安装/失败、暂停/继续/重试/取消：StoreView.swift:538-605。
- 来源页：来源、内置、刷新目录、清缓存、添加链接、已刷新/已清缓存：StoreView.swift:607-685。
- 添加链接：粘贴链接、添加/处理中、选择 APK、历史、来源自加链接请确认可信、下载安装、链接不对/没找到 APK/已添加源：StoreView.swift:687-839。页脚「APK 直链 / GitHub 仓库 / 目录 JSON」为专有名词组合，保留。
- 弱提示「可能打不开」：Store.swift:31。分类条标题中文：Store.swift:72-81。

---

## 2. 其它界面

### 2.1 系统/引擎错误透传（最大一类，共 22 个 localizedDescription 显示点，商店 3 个已计入 §1，其余 19 个在此）

中文 iOS 上系统错误多为中文，但英文系统、以及底层库错误仍会整句英文出现在界面上。建议统一走一个映射函数：常见 NSURLError/Cocoa 错误 → 中文短句，未知错误 → 「失败，请重试」+ 原文进日志，不要把 localizedDescription 直接上屏。

| 文件:行号 | 英文原文（来源） | 建议中文 |
|---|---|---|
| AppRegistry.swift:241 | 删除失败：`\(error.localizedDescription)` | 删除失败，请重试（原文进日志） |
| ManageView.swift:159 | 选文件失败：`\(error.localizedDescription)` | 选文件失败，请重试 |
| ManageView.swift:223, 267 | `errorText = error.localizedDescription`（解析/安装失败） | 按错误类型映射，兜底「安装失败，请重试」 |
| AppSettingsView.swift:429, 621, 771, 902, 922, 949 | `errorText/applyNote = error.localizedDescription`（克隆/恢复/设置/重装失败） | 同上，兜底「操作失败，请重试」 |
| ContainerHomeView.swift:388 | 模板更新失败列表 `failures.append(error.localizedDescription)`，经 noticeText 弹窗（:401） | 同上 |
| TemplateUpdater.swift:181, 196, 252, 258 | 准备暂存区/换文件/移走旧容器/放入新容器失败：`\(error.localizedDescription)` | 中文前缀已对，后半截原文改映射或去掉 |
| ApkInstaller.swift:211, 234, 298, 324 | `writeFailed(error.localizedDescription)` →「写容器失败：<原文>」 | 同上 |
| ApkInstaller.swift:140 | AOT 转换失败后接 C 引擎 errBuf 英文原文 `aotFailed(String(cString: errBuf))` | 界面只显示「AOT 转换失败，这个应用可能打不开」，errBuf 进日志 |
| ApkInstaller.swift:535 | 签名失败后接 C 引擎 errBuf 英文原文 `signFailed("文件名：\(errBuf)")` | 界面只显示「签名失败」，errBuf 进日志 |

### 2.2 直挂 JIT 结果行里的英文标识（AppSettingsView.swift:197 显示 directResultText）

| 文件:行号 | 英文原文 | 建议中文 |
|---|---|---|
| DirectJITService.swift:383 | 来源标识 `sceneVC`（手动直挂成功/失败记录，显示在「上次直挂：…（sceneVC）」） | 界面显示「场景」或不显示来源；标识本身可留在记录里，显示时映射 |
| DirectJITService.swift:399 | 来源标识 `libproc` | 显示「进程表」或不显示 |
| DirectJITService.swift:262, 299 | `自动直挂·sceneVC` | 自动直挂 |
| DirectJITService.swift:599 | 宿主未提供 `GnoixMultitaskJITBridge`（宿主版本过旧？） | 宿主版本过旧，不支持直挂 |
| DirectJITService.swift:603 | 桥接缺少方法 `enableJITForPID:completion:` | 宿主版本过旧，不支持直挂 |
| DirectJITService.swift:639 | 宿主桥错误原文 `err` 透传，显示于 ContainerHomeView.swift:500「JIT 失败：<原文>」、AppSettingsView.swift:545 弹窗；已知英文子串含 PairingFile / ServiceNotFound / Connection reset（见 :268-271 重试判定表） | 按子串映射：PairingFile → 配对文件有问题，请重新导入；ServiceNotFound → 调试服务未就绪，请确认回环已连接；Connection reset → 连接被重置，请重试；DDI → 开发者镜像未挂载；未知 → 直挂失败，请重试（原文进日志） |

### 2.3 客侧 Template 与其它零散

| 文件:行号 | 英文原文 | 建议中文 |
|---|---|---|
| Template/Sources/ContainerTemplate/TemplateEngineView.swift:848 | FPS 浮层初值 `0 FPS` | 0 帧（与设置里「120 帧/帧率显示」口径一致）；或保留 FPS（二选一，勿混用） |
| Template/Sources/ContainerTemplate/TemplateEngineView.swift:910 | FPS 浮层 `\(overlayFps) FPS` | \(overlayFps) 帧 |
| Template/Sources/ContainerTemplate/TemplateFull.swift:953 | 导出文件默认名 `file.txt`（客应用没给文件名时，系统保存弹窗里可见） | 文件.txt |
| Template/Sources/ContainerTemplate/TemplateFull.swift:1235 | 选文件落盘前缀 `picked-<时间戳>-`（客应用读到的文件名） | 保留即可（内部文件名）；若要全中文化改「已选-」需同步客侧预期，低优先级 |
| AppSettingsView.swift:114 | 数据目录路径 `Documents/Data/Application/<uuid>`（标签「数据目录」已中文） | 真实路径保留；或只显示「数据目录」+ 长按复制，界面不露英文路径 |

客侧已核对为中文：启动中/正在获取 JIT/应用已结束/引擎启动失败等（ContainerTemplateApp.swift:62-245、TemplateEngineView.swift:843,964,975）、通知占位「新通知」（TemplatePermissions.swift:359）、生物识别「应用需要验证身份/验证身份/使用密码」（TemplatePermissions.swift:196、TemplateFull.swift:189,202）、17 条权限说明全中文（GuestPermissions.swift:18-34）。客侧失败屏会显示 container_boot.log 最后 25 行（ContainerTemplateApp.swift:197,202），日志行含 template:/jit:/fps: 等英文前缀——属日志，按审计口径排除，排障需要，建议保留。

主界面/管理页/设置/按应用设置已核对为中文：搜索、最新/全部、还没有应用、商店/设置/管理无障碍标签、选一个 APK 安装、一键安装、安装进度（已解析/证书就绪/模板已就绪/转换完成/签名完成/安装完成，ApkInstaller.swift:171-377）、兼容警告（这是分包/只有 x 原生库/Unity 应用可能打不开/含谷歌服务/需要安卓 x，ApkParser.swift:39-47）、主题颜色名 绿蓝紫粉橙青红（ACTheme.swift:72-80）、回环状态、权限开关、克隆/备份/恢复/应用锁/隐藏/文件夹/分辨率/帧率等。

---

## 3. topics 词频 top 60 与中文映射建议

数据：273 个应用，223 个有 topics，共 2426 个标签、1298 个不同词。当前界面不显示 topics（Store.swift:17 解析、:26-28 仅供弱提示判定）；下表供新增标签条时直接用。第 51-60 名均为 6 次且并列共 12 个词，top 60 截断会漏掉同为 6 次的 desktop-app / no-root / video-player，一并附在表尾（61-63）。

| # | topics | 次数 | 建议中文 |
|---|---|---|---|
| 1 | android | 138 | 安卓 |
| 2 | kotlin | 50 | 保留原文 Kotlin |
| 3 | flutter | 31 | 保留原文 Flutter |
| 4 | jetpack-compose | 26 | 保留原文 Jetpack Compose |
| 5 | windows | 25 | 保留原文 Windows |
| 6 | linux | 23 | 保留原文 Linux |
| 7 | ios | 20 | 保留原文 iOS |
| 8 | macos | 19 | 保留原文 macOS |
| 9 | material-design | 19 | 材料设计 |
| 10 | music-player | 17 | 音乐播放器 |
| 11 | privacy | 16 | 隐私 |
| 12 | open-source | 15 | 开源 |
| 13 | android-app | 15 | 安卓应用 |
| 14 | ai | 12 | 人工智能 |
| 15 | self-hosted | 12 | 自托管 |
| 16 | llm | 12 | 大语言模型 |
| 17 | mcp | 12 | 保留原文 MCP |
| 18 | dart | 11 | 保留原文 Dart |
| 19 | rust | 11 | 保留原文 Rust |
| 20 | local-first | 11 | 本地优先 |
| 21 | note-taking | 11 | 笔记 |
| 22 | music | 11 | 音乐 |
| 23 | java | 11 | 保留原文 Java |
| 24 | foss | 11 | 自由开源 |
| 25 | android-application | 11 | 安卓应用 |
| 26 | compose | 10 | 保留原文 Compose |
| 27 | proxy | 9 | 代理 |
| 28 | claude-code | 9 | 保留原文 Claude Code |
| 29 | codex | 9 | 保留原文 Codex |
| 30 | cross-platform | 9 | 跨平台 |
| 31 | productivity | 9 | 效率 |
| 32 | player | 9 | 播放器 |
| 33 | shizuku | 9 | 保留原文 Shizuku |
| 34 | ai-agent | 8 | AI 智能体 |
| 35 | ai-agents | 8 | AI 智能体（与 ai-agent 合并显示） |
| 36 | kotlin-multiplatform | 8 | Kotlin 跨平台 |
| 37 | video | 8 | 视频 |
| 38 | notes | 8 | 笔记 |
| 39 | f-droid | 8 | 保留原文 F-Droid |
| 40 | kotlin-android | 8 | Kotlin 安卓 |
| 41 | vpn | 7 | 保留原文 VPN |
| 42 | hacktoberfest | 7 | 保留原文（活动名） |
| 43 | deepseek | 7 | 保留原文 DeepSeek |
| 44 | youtube | 7 | 保留原文 YouTube |
| 45 | markdown | 7 | 保留原文 Markdown |
| 46 | compose-multiplatform | 7 | Compose 跨平台 |
| 47 | android-tv | 7 | 安卓电视 |
| 48 | root | 7 | 保留原文 Root |
| 49 | material-ui | 7 | 材料界面 |
| 50 | agent | 7 | 智能体 |
| 51 | jellyfin | 7 | 保留原文 Jellyfin |
| 52 | shadowsocks | 6 | 保留原文 Shadowsocks |
| 53 | terminal | 6 | 终端 |
| 54 | coding-agent | 6 | 编程智能体 |
| 55 | fdroid | 6 | 保留原文 F-Droid（与 f-droid 合并显示） |
| 56 | notes-app | 6 | 笔记应用 |
| 57 | golang | 6 | 保留原文 Go |
| 58 | app | 6 | 应用 |
| 59 | apk | 6 | 保留原文 APK |
| 60 | exoplayer | 6 | 保留原文 ExoPlayer |
| 61 | desktop-app | 6 | 桌面应用（并列附） |
| 62 | no-root | 6 | 无需 Root（并列附） |
| 63 | video-player | 6 | 视频播放器（并列附） |

映射不到的长尾词（1298 个词里 top 63 之外还有 1235 个，多为项目名/库名）：建议规则为查表命中用中文，未命中保留原文但做美化（连字符换空格、首字母大写），且每应用最多显示 3-4 个标签，避免整行英文标签墙。

---

## 4. 核对后保留原文（不算残留）

| 文件:行号 | 英文原文 | 理由 |
|---|---|---|
| StoreView.swift:620 | Komi（来源页内置源名） | 专有名词，旁已有「内置」 |
| StoreView.swift:449, 522, 712 | GitHub / APK / JSON | 专有名词 |
| StoreView.swift:320, 434, 449-450, 551, 627, 743 | 应用名、fullName、owner、包名、来源 URL、历史链接 | 数据本身 |
| StoreView.swift:360, 453 | language 值（Kotlin/Dart/…） | 语言名 |
| AppSettingsView.swift:139, 141, 188, 201；SettingsView.swift:134 | JIT | 技术缩写，全插件统一口径；如需首现加注「即时编译」只加一处 |
| SettingsView.swift:180, 182 | GPU 渲染 / Skia 上屏 | 技术名 |
| SettingsView.swift:235 | WASD | 键位名 |
| ContainerHomeView.swift:500 等 | PID、AOT、prewarm（DirectJITService.swift:658-665 结果行） | 技术标识；prewarm 可考虑改「预热」，与客侧日志口径二选一 |
| ContainerTemplateApp.swift:197, 281；LogExporter.swift:31, 52 | container_boot.log、导出日志文件名 | 真实文件名 |
| GuestPermissions.swift:18-34 | NS*UsageDescription 键名 | 系统键，值已全中文 |

## 5. 汇总

- 商店相关待处理 **12 条**：简介英文 2 处显示点（覆盖 208/273 个应用）、许可值 1、资产架构词 2、容量格式 locale 2、自定义源域名 1、星标标签 1（可选）、错误透传 3。硬编码英文 **0 条**。
- 其它界面待处理 **32 条**：localizedDescription 透传 19、引擎 errBuf 2、直挂来源标识 3、桥类名/方法名 2、桥错误透传 1、客侧 FPS 2、file.txt 1、picked- 前缀 1（低优先级）、数据目录路径 1（可选）。硬编码英文句子 **0 条**。
- topics：当前不显示；top 60 中可译 32 个、保留原文 28 个（另并列 3 个：可译 3 个），映射表见 §3。
- 优先级建议：先接中文简介（用户感知最强）→ 错误透传统一映射 → 许可 NOASSERTION/全称映射 → 资产架构中文提示 → 其余零散。
