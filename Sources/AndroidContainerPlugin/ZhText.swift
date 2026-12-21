import Foundation

// ZhText — 商店全中文：内置中文简介表 + 数据值映射 + 错误中文映射。
// 中文表随插件 framework 打包（store-descriptions-zh.json，273 条，
// key=owner/repo）；查不到显示原文简介，不联网机翻。
enum ZhDescriptions {
    private static let lock = NSLock()
    private static var table: [String: String]?
    private static var hitCount = 0
    private static var missCount = 0
    private final class Marker {}

    static var loadedCount: Int { load().count }
    static var hits: Int { lock.lock(); defer { lock.unlock() }; return hitCount }
    static var misses: Int { lock.lock(); defer { lock.unlock() }; return missCount }

    private static func load() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        if let table { return table }
        var found: [String: String] = [:]
        var bundles: [Bundle] = [Bundle(for: Marker.self), .main]
        bundles += Bundle.allFrameworks
        for bundle in bundles {
            guard let url = bundle.url(
                forResource: "store-descriptions-zh",
                withExtension: "json"),
                let data = try? Data(contentsOf: url),
                let dict = try? JSONDecoder().decode(
                    [String: String].self, from: data),
                !dict.isEmpty else { continue }
            found = dict
            break
        }
        table = found
        NSLog("apkcontainer zh: loaded=%d hit=%d miss=%d src=0e04bc77",
              found.count, hitCount, missCount)
        return found
    }

    /// 中文简介优先；表外（搜索/刷新新应用）回退原文。
    static func description(fullName: String,
                            original: String?) -> String? {
        // English 模式显示原文简介。
        if LanguageStore.shared.isEnglish { return original }
        let t = load()
        lock.lock()
        if let zh = t[fullName], !zh.isEmpty {
            hitCount += 1
            let h = hitCount, m = missCount
            lock.unlock()
            if h == 1 {
                NSLog("apkcontainer zh: loaded=%d hit=%d miss=%d src=0e04bc77",
                      t.count, h, m)
            }
            return zh
        }
        missCount += 1
        lock.unlock()
        return original
    }

    static var proofLine: String {
        "zh: loaded=\(loadedCount) hit=\(hits) miss=\(misses) src=0e04bc77"
    }
}

enum ZhText {
    static func license(_ raw: String) -> String {
        if LanguageStore.shared.isEnglish { return raw }
        let map: [String: String] = [
            "NOASSERTION": "未声明",
            "Unlicense": "无许可限制",
            "The Unlicense": "无许可限制",
            "GNU General Public License v3.0": "GPL-3.0",
            "GNU General Public License v2.0": "GPL-2.0",
            "GNU Affero General Public License v3.0": "AGPL-3.0",
            "GNU Lesser General Public License v3.0": "LGPL-3.0",
            "Apache License 2.0": "Apache-2.0",
            "MIT License": "MIT",
            "Mozilla Public License 2.0": "MPL-2.0",
            "BSD 2-Clause \"Simplified\" License": "BSD-2-Clause",
            "BSD 3-Clause \"New\" or \"Revised\" License": "BSD-3-Clause",
            "European Union Public License 1.2": "EUPL-1.2",
            "Other": "其他",
        ]
        return map[raw] ?? raw
    }

    static func language(_ raw: String) -> String {
        if LanguageStore.shared.isEnglish { return raw }
        return raw == "Jupyter Notebook" ? "Jupyter 笔记本" : raw
    }

    /// 资产文件名旁的中文架构提示；无架构词返回 nil。
    static func archHint(_ fileName: String) -> String? {
        let en = LanguageStore.shared.isEnglish
        let n = fileName.lowercased()
        if n.contains("arm64") || n.contains("aarch64") {
            return en ? "64-bit (recommended)" : "64 位（推荐）"
        }
        if n.contains("universal") { return en ? "Universal" : "通用" }
        if n.contains("armeabi") || n.contains("arm-v7")
            || n.contains("armv7") {
            return en ? "32-bit (may not open)" : "32 位（可能打不开）"
        }
        if n.contains("x86") { return en ? "PC arch (won't open)" : "电脑架构（打不开）" }
        return nil
    }

    /// ByteCountFormatter has no locale in Swift; format manually
    /// so units are Chinese on any system language.
    static func byteCount(_ size: Int64) -> String {
        let units = LanguageStore.shared.isEnglish ? ["B", "KB", "MB", "GB"] : ["字节", "KB", "MB", "GB"]
        var value = Double(size)
        var idx = 0
        while value >= 1000, idx < units.count - 1 {
            value /= 1000
            idx += 1
        }
        if idx == 0 { return "\(size) \(units[0])" }
        return String(format: "%.1f %@", value, units[idx])
    }

    /// 自定义源显示名：已存的纯域名显示为「自定义源 · 域名」。
    static func sourceName(_ raw: String) -> String {
        let en = LanguageStore.shared.isEnglish
        if raw.hasPrefix("自定义源") {
            return en ? raw.replacingOccurrences(
                of: "自定义源", with: "Custom source") : raw
        }
        return en ? "Custom source · \(raw)" : "自定义源 · \(raw)"
    }

    static func topic(_ raw: String) -> String {
        if LanguageStore.shared.isEnglish {
            return raw.replacingOccurrences(of: "-", with: " ")
        }
        let map: [String: String] = [
            "android": "安卓", "material-design": "材料设计",
            "music-player": "音乐播放器", "privacy": "隐私",
            "open-source": "开源", "android-app": "安卓应用",
            "ai": "人工智能", "self-hosted": "自托管",
            "llm": "大语言模型", "local-first": "本地优先",
            "note-taking": "笔记", "music": "音乐",
            "foss": "自由开源", "android-application": "安卓应用",
            "proxy": "代理", "cross-platform": "跨平台",
            "productivity": "效率", "player": "播放器",
            "ai-agent": "AI 智能体", "ai-agents": "AI 智能体",
            "kotlin-multiplatform": "Kotlin 跨平台",
            "video": "视频", "notes": "笔记",
            "kotlin-android": "Kotlin 安卓", "android-tv": "安卓电视",
            "material-ui": "材料界面", "agent": "智能体",
            "terminal": "终端", "coding-agent": "编程智能体",
            "notes-app": "笔记应用", "app": "应用",
            "desktop-app": "桌面应用", "no-root": "无需 Root",
            "video-player": "视频播放器", "kotlin": "Kotlin",
            "flutter": "Flutter", "jetpack-compose": "Jetpack Compose",
            "windows": "Windows", "linux": "Linux", "ios": "iOS",
            "macos": "macOS", "mcp": "MCP", "dart": "Dart",
            "rust": "Rust", "java": "Java", "compose": "Compose",
            "claude-code": "Claude Code", "codex": "Codex",
            "shizuku": "Shizuku", "f-droid": "F-Droid",
            "fdroid": "F-Droid", "vpn": "VPN", "deepseek": "DeepSeek",
            "youtube": "YouTube", "markdown": "Markdown",
            "compose-multiplatform": "Compose 跨平台",
            "root": "Root", "jellyfin": "Jellyfin",
            "shadowsocks": "Shadowsocks", "golang": "Go",
            "apk": "APK", "exoplayer": "ExoPlayer",
            "hacktoberfest": "Hacktoberfest",
        ]
        if let zh = map[raw.lowercased()] { return zh }
        return raw.replacingOccurrences(of: "-", with: " ")
    }
}

/// 错误中文映射：界面只显示中文一句，原文进日志。
enum ErrorZh {
    static func map(_ error: Error, fallback: String) -> String {
        let raw = error.localizedDescription
        NSLog("apkcontainer error-zh: fallback=%@ raw=%@", fallback, raw)
        return mapText(raw, error: error, fallback: fallback)
    }

    static func mapText(_ raw: String, error: Error? = nil,
                        fallback: String) -> String {
        if LanguageStore.shared.isEnglish {
            let hasCJK = raw.unicodeScalars.contains {
                (0x4E00...0x9FFF).contains($0.value)
            }
            return hasCJK ? fallback : raw
        }
        // 本插件自有中文错误原样显示。
        if raw.unicodeScalars.contains(where: {
            (0x4E00...0x9FFF).contains($0.value)
        }) {
            // 中文前缀 + 英文尾巴时只留中文部分。
            if let idx = raw.firstIndex(where: {
                $0 == "：" || $0 == ":"
            }) {
                let tail = String(raw[raw.index(after: idx)...])
                let tailHasCJK = tail.unicodeScalars.contains {
                    (0x4E00...0x9FFF).contains($0.value)
                }
                if !tailHasCJK, tail.count > 3 {
                    return String(raw[...idx]).trimmingCharacters(
                        in: CharacterSet(charactersIn: "：: "))
                        + "，请重试"
                }
            }
            return raw
        }
        if let ns = error as NSError? {
            if ns.domain == NSURLErrorDomain {
                switch ns.code {
                case NSURLErrorNotConnectedToInternet,
                     NSURLErrorNetworkConnectionLost:
                    return "网络已断开，请重试"
                case NSURLErrorTimedOut:
                    return "连接超时，请重试"
                case NSURLErrorCannotConnectToHost,
                     NSURLErrorCannotFindHost,
                     NSURLErrorDNSLookupFailed:
                    return "服务器无响应，请重试"
                case NSURLErrorCancelled:
                    return "已取消"
                default:
                    break
                }
            }
            if ns.domain == NSCocoaErrorDomain {
                switch ns.code {
                case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                    return "文件不存在"
                case NSFileWriteOutOfSpaceError:
                    return "存储空间不足"
                case NSFileWriteNoPermissionError,
                     NSFileReadNoPermissionError:
                    return "没有权限"
                default:
                    break
                }
            }
        }
        let lower = raw.lowercased()
        let pairs: [(String, String)] = [
            ("pairingfile", "配对文件有问题，请重新导入"),
            ("servicenotfound", "调试服务未就绪，请确认回环已连接"),
            ("connection reset", "连接被重置，请重试"),
            ("connection refused", "连接被拒绝，请确认回环已连接"),
            ("timed out", "连接超时，请重试"),
            ("timeout", "连接超时，请重试"),
            ("not connected", "网络已断开，请重试"),
            ("network connection was lost", "网络已断开，请重试"),
            ("ddi", "开发者镜像未挂载"),
            ("developer disk image", "开发者镜像未挂载"),
            ("no space", "存储空间不足"),
            ("permission denied", "没有权限"),
            ("file exists", "文件已存在"),
            ("no such file", "文件不存在"),
            ("gnioxmultitaskjitbridge", "宿主版本过旧，不支持直挂"),
            ("enablejitforpid", "宿主版本过旧，不支持直挂"),
        ]
        for (key, zh) in pairs where lower.contains(key) {
            return zh
        }
        return fallback
    }

    /// 直挂来源标识显示映射（记录里保留原标识）。
    static func source(_ raw: String) -> String {
        raw.replacingOccurrences(of: "sceneVC", with: "场景")
            .replacingOccurrences(of: "libproc", with: "进程表")
    }
}
