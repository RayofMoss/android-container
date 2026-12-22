import Foundation
import CryptoKit

// Store — Komi 目录（默认）+ HiWiki 内置备用目录 +
// GitHub releases + 添加链接。来源可切换（来源页/chip），
// 目录/搜索/详情按所选来源走；HiWiki 未收录诚实报错。
// 目录本地缓存先显示、后台刷新（6 小时节流）；GitHub 匿名
// 60 次/小时，releases 结果缓存 1 小时。下载支持暂停/继续
// （resumeData 断点续传）/取消/重试；digest 有则验 sha256。

struct StoreApp: Identifiable, Codable, Equatable {
    var id: String { fullName }
    var name: String
    var fullName: String
    var owner: String
    var avatarUrl: String?
    var description: String?
    var language: String?
    var topics: [String]
    var stars: Int
    var license: String?
    var htmlUrl: String?
    var latestReleaseTag: String?
    var sourceHost: String?
    /// 自定义源直链（有则不查 GitHub）。
    var downloadURL: String?

    var weakHint: String? {
        let lang = (language ?? "").lowercased()
        let t = topics.map { $0.lowercased() }
        // w71: shim+AOT integrated, so Flutter/RN/Unity/Godot
        // and WebView shells are 部分兼容 (render incomplete,
        // never promised); Xamarin/MAUI/C# (Mono) stays
        // 可能打不开. Native Kotlin/Java stays unmarked.
        if ["xamarin", "maui"].contains(where: {
            lang.contains($0) || t.contains($0) })
            || lang == "c#" {
            return T("可能打不开")
        }
        if ["flutter", "react-native", "unity", "dart",
            "godot", "capacitor", "cordova", "ionic"]
            .contains(where: {
                lang.contains($0) || t.contains($0) }) {
            return T("部分兼容")
        }
        if lang == "kotlin" || lang == "java" { return nil }
        return nil
    }
}

struct StoreAsset: Identifiable, Equatable, Codable {
    var id: String { url }
    var name: String
    var size: Int64
    var url: String
    var digest: String?
}

struct CustomSource: Identifiable, Codable, Equatable {
    var id: String { url }
    var name: String
    var url: String
}

enum StoreLog {
    static var counts: [String: Int] = [:]
    static func hit(_ key: String) {
        counts[key, default: 0] += 1
        NSLog("apkcontainer store: %@=%d catalog=%d search=%d download=%d verify=%d install=%d link=%d",
              key, counts[key] ?? 0, counts["catalog"] ?? 0,
              counts["search"] ?? 0, counts["download"] ?? 0,
              counts["verify"] ?? 0, counts["install"] ?? 0,
              counts["link"] ?? 0)
    }
}

final class StoreService {
    static let shared = StoreService()
    private var dir: URL {
        let d = PluginHome.directory.appendingPathComponent("Store", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // w71: API sections cap ~50 with no pagination; the
    // static backend carries more (most-popular 119, feed
    // 150, union ~292 measured 2026-12-18). Sections merge
    // API+static deduped; 全部 merges every section+feed.
    static let sections: [(id: String, title: String, path: String)] = [
        ("all", T("全部"), "all"),
        ("feed", T("推荐"), "feed/android"),
        ("trending", T("热门"), "categories/trending/android"),
        ("new-releases", T("最新"), "categories/new-releases/android"),
        ("most-popular", T("最受欢迎"), "categories/most-popular/android"),
        ("privacy", T("隐私"), "topics/privacy/android"),
        ("media", T("媒体"), "topics/media/android"),
        ("productivity", T("效率"), "topics/productivity/android"),
        ("networking", T("网络"), "topics/networking/android"),
        ("dev-tools", T("开发"), "topics/dev-tools/android"),
    ]

    // MARK: 缓存

    private func cacheURL(_ key: String) -> URL {
        dir.appendingPathComponent("cache-\(key).json")
    }
    func cached(_ key: String) -> [StoreApp]? {
        guard let data = try? Data(contentsOf: cacheURL(key)) else { return nil }
        return try? JSONDecoder().decode([StoreApp].self, from: data)
    }
    private func saveCache(_ key: String, _ apps: [StoreApp]) {
        if let data = try? JSONEncoder().encode(apps) {
            try? data.write(to: cacheURL(key), options: .atomic)
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: "androidcontainer.store.\(key)")
    }
    private func fresh(_ key: String, hours: Double) -> Bool {
        let t = UserDefaults.standard.double(forKey: "androidcontainer.store.\(key)")
        return t > 0 && Date().timeIntervalSince1970 - t < hours * 3600
    }
    func clearCache() {
        if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for n in names where n.hasPrefix("cache-") {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
            }
        }
        for s in Self.sections {
            UserDefaults.standard.removeObject(forKey: "androidcontainer.store.\(s.id)-v2")
        }
        StoreLog.hit("clearCache")
    }

    // MARK: 目录

    func loadSection(_ id: String, force: Bool = false) async -> [StoreApp] {
        let key = id + "-v2"
        if !force, fresh(key, hours: 6), let c = cached(key),
           !c.isEmpty { return c }
        guard let section = Self.sections.first(where: { $0.id == id })
        else { return cached(key) ?? [] }
        var merged: [StoreApp] = []
        if id == "all" {
            for s in Self.sections where s.id != "all" {
                merged = Self.merge(merged,
                    await loadSection(s.id, force: force))
            }
        } else {
            if id != "feed",
               let apps = await fetchJSON(
                "https://api.github-store.org/v1/\(section.path)") {
                merged = Self.merge(merged, apps)
            }
            if let apps = await fetchJSON(Self.staticURL(section)) {
                merged = Self.merge(merged, apps)
            }
        }
        if !merged.isEmpty {
            saveCache(key, merged)
            StoreLog.hit("catalog")
            NSLog("apkcontainer store: section=%@ count=%d src=0a894934",
                  id, merged.count)
            return merged
        }
        return cached(key) ?? []
    }

    static func staticURL(
        _ s: (id: String, title: String, path: String)) -> String {
        let rel = s.path.hasPrefix("categories/")
            ? String(s.path.dropFirst("categories/".count))
            : s.path
        return "https://raw.githubusercontent.com/komi-store/"
            + "komi-store-backend-data/main/cached-data/"
            + "\(rel).json"
    }

    /// Dedup by fullName (case-insensitive), first wins.
    static func merge(_ a: [StoreApp],
                      _ b: [StoreApp]) -> [StoreApp] {
        var seen = Set(a.map { $0.fullName.lowercased() })
        var out = a
        for app in b
        where seen.insert(app.fullName.lowercased()).inserted {
            out.append(app)
        }
        return out
    }

    func search(_ query: String) async -> [StoreApp] {
        let q = query.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? query
        // w71: search paginates (limit/offset honored here,
        // unlike sections); 3 pages max, deduped.
        var merged: [StoreApp] = []
        for offset in [0, 50, 100] {
            guard let apps = await fetchJSON(
                "https://api.github-store.org/v1/search?q=\(q)"
                + "&platform=android&limit=50&offset=\(offset)")
            else { break }
            merged = Self.merge(merged, apps)
            if apps.count < 50 { break }
        }
        if !merged.isEmpty {
            StoreLog.hit("search")
            return merged
        }
        // 本地缓存兜底搜索。
        var seen = Set<String>()
        var out: [StoreApp] = []
        for s in Self.sections {
            for app in cached(s.id + "-v2") ?? []
            where app.name.localizedCaseInsensitiveContains(query)
                || app.fullName.localizedCaseInsensitiveContains(query)
                || (app.description ?? "").localizedCaseInsensitiveContains(query) {
                if seen.insert(app.fullName).inserted { out.append(app) }
            }
        }
        StoreLog.hit("search")
        return out
    }

    // MARK: 来源选择（komi 默认 / hiwiki 内置备用 / custom:<url>）

    static var selectedSource: String {
        get {
            UserDefaults.standard.string(
                forKey: "androidcontainer.store.source")
                ?? "komi"
        }
        set {
            UserDefaults.standard.set(
                newValue,
                forKey: "androidcontainer.store.source")
            NSLog("store-source: selected=%@ src=0a894934",
                  newValue)
        }
    }

    /// HiWiki Android 目录（git.hiwiki.org 平台页 payload，
    /// Nuxt devalue 引用表）。失败返回 nil，不拿 Komi 数据
    /// 冒充；缓存只用 HiWiki 自己的。
    func loadHiWiki(force: Bool = false) async -> [StoreApp]? {
        let key = "hiwiki-v1"
        if !force, fresh(key, hours: 6), let c = cached(key),
           !c.isEmpty { return c }
        guard let url = URL(string:
            "https://git.hiwiki.org/zh-CN/platform/android/"
            + "_payload.json") else { return cached(key) }
        var req = URLRequest(url: url)
        req.setValue("AndroidContainer/1.0.1",
                     forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 25
        guard let (data, resp) = try? await URLSession.shared
            .data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let apps = Self.parseHiWikiCatalog(data),
              !apps.isEmpty
        else { return cached(key) }
        saveCache(key, apps)
        StoreLog.hit("catalog")
        NSLog("store-source: hiwiki count=%d src=0a894934",
              apps.count)
        return apps
    }

    func searchHiWiki(_ query: String) async -> [StoreApp] {
        guard let apps = await loadHiWiki() else { return [] }
        return apps.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.fullName
                    .localizedCaseInsensitiveContains(query)
                || ($0.description ?? "")
                    .localizedCaseInsensitiveContains(query)
        }
    }

    /// devalue: top array, containers hold indices into it,
    /// -1 = null. Resolve with depth cap + cycle guard.
    static func parseHiWikiCatalog(_ data: Data) -> [StoreApp]? {
        guard let top = try? JSONSerialization.jsonObject(
            with: data) as? [Any], top.count > 2 else {
            return nil
        }
        func resolve(_ idx: Int, _ depth: Int,
                     _ seen: Set<Int>) -> Any? {
            guard depth < 12, idx >= 0, idx < top.count,
                  !seen.contains(idx) else { return nil }
            let v = top[idx]
            var seen = seen
            seen.insert(idx)
            if let dict = v as? [String: Any] {
                var out: [String: Any] = [:]
                for (k, ref) in dict {
                    if let r = ref as? NSNumber {
                        out[k] = resolve(r.intValue,
                                         depth + 1, seen)
                    }
                }
                return out
            }
            if let arr = v as? [Any] {
                return arr.compactMap { el in
                    (el as? NSNumber).flatMap {
                        resolve($0.intValue, depth + 1, seen)
                    }
                }
            }
            return v
        }
        guard let root = resolve(0, 0, []) else { return nil }
        var rows: [[String: Any]] = []
        func findRows(_ obj: Any, _ depth: Int) {
            guard depth < 6, rows.isEmpty else { return }
            if let dict = obj as? [String: Any] {
                if let r = dict["rows"] as? [[String: Any]],
                   !r.isEmpty {
                    rows = r
                    return
                }
                for v in dict.values { findRows(v, depth + 1) }
            } else if let arr = obj as? [Any] {
                for v in arr { findRows(v, depth + 1) }
            }
        }
        findRows(root, 0)
        guard !rows.isEmpty else { return nil }
        return rows.compactMap { d in
            guard let owner = d["owner"] as? String,
                  let repo = d["repo"] as? String,
                  !owner.isEmpty, !repo.isEmpty else {
                return nil
            }
            let category = d["category"] as? String
            return StoreApp(
                name: repo,
                fullName: "\(owner)/\(repo)",
                owner: owner,
                avatarUrl: "https://github.com/\(owner).png"
                    + "?size=96",
                description: d["description"] as? String,
                language: d["language"] as? String,
                topics: category.map { [$0] } ?? [],
                stars: (d["starCount"] as? NSNumber)?
                    .intValue ?? 0,
                license: nil,
                htmlUrl: "https://github.com/\(owner)/\(repo)",
                latestReleaseTag: d["latestTag"] as? String,
                sourceHost: "github",
                downloadURL: nil)
        }
    }

    func loadCustom(_ source: CustomSource, force: Bool = false) async -> [StoreApp]? {
        let key = "custom-" + String(abs(source.url.hashValue))
        if !force, fresh(key, hours: 6), let c = cached(key) { return c }
        guard let apps = await fetchJSON(source.url) else { return cached(key) }
        saveCache(key, apps)
        StoreLog.hit("catalog")
        return apps
    }

    private func fetchJSON(_ urlString: String) async -> [StoreApp]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("AndroidContainer/1.0.1", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        return Self.parseApps(obj)
    }

    /// 兼容 Komi API / 静态 / 自定义源多种结构，能解析多少算多少。
    static func parseApps(_ obj: Any) -> [StoreApp]? {
        var list: [[String: Any]] = []
        if let arr = obj as? [[String: Any]] {
            list = arr
        } else if let dict = obj as? [String: Any] {
            for key in ["items", "repositories", "apps", "results", "data"] {
                if let arr = dict[key] as? [[String: Any]] {
                    list = arr
                    break
                }
            }
        }
        guard !list.isEmpty else { return nil }
        return list.compactMap { d in
            let full = (d["fullName"] as? String)
                ?? (d["full_name"] as? String)
                ?? (d["repo"] as? String) ?? ""
            let name = (d["name"] as? String)
                ?? full.split(separator: "/").last.map(String.init) ?? ""
            guard !name.isEmpty else { return nil }
            var owner = ""
            var avatar: String?
            if let o = d["owner"] as? [String: Any] {
                owner = o["login"] as? String ?? ""
                avatar = o["avatarUrl"] as? String ?? o["avatar_url"] as? String
            } else {
                owner = d["owner"] as? String
                    ?? full.split(separator: "/").first.map(String.init) ?? ""
                avatar = d["avatarUrl"] as? String ?? d["avatar_url"] as? String
                    ?? d["icon"] as? String ?? d["iconUrl"] as? String
            }
            return StoreApp(
                name: name,
                fullName: full.isEmpty ? name : full,
                owner: owner,
                avatarUrl: avatar,
                description: d["description"] as? String,
                language: d["language"] as? String,
                topics: d["topics"] as? [String] ?? [],
                stars: (d["stargazersCount"] as? Int)
                    ?? (d["stars"] as? Int) ?? 0,
                license: (d["license"] as? String)
                    ?? ((d["license"] as? [String: Any])?["name"] as? String),
                htmlUrl: d["htmlUrl"] as? String ?? d["html_url"] as? String,
                latestReleaseTag: d["latestReleaseTag"] as? String
                    ?? d["version"] as? String,
                sourceHost: d["source_host"] as? String
                    ?? d["sourceHost"] as? String,
                downloadURL: d["downloadURL"] as? String
                    ?? d["downloadUrl"] as? String
                    ?? d["apkUrl"] as? String)
        }
    }


    // MARK: GitHub releases

    // w71: releases cache persists to disk (GitHub anon
    // 60/hour; in-memory cache died with the process) and a
    // 403/429 backs off until the reset window instead of
    // hammering; stale cache is served meanwhile.
    private struct CachedRelease: Codable {
        var date: Double
        var assets: [StoreAsset]
    }
    private var releaseCache: [String: CachedRelease] = [:]
    private var releaseCacheLoaded = false
    private var releaseCacheURL: URL {
        dir.appendingPathComponent("releases-cache.json")
    }
    private func loadReleaseCache() {
        guard !releaseCacheLoaded else { return }
        releaseCacheLoaded = true
        if let data = try? Data(contentsOf: releaseCacheURL),
           let m = try? JSONDecoder().decode(
               [String: CachedRelease].self, from: data) {
            releaseCache = m
        }
    }
    private func saveReleaseCache() {
        if let data = try? JSONEncoder().encode(releaseCache) {
            try? data.write(to: releaseCacheURL, options: .atomic)
        }
    }

    enum AssetsResult {
        case ok([StoreAsset], source: String)
        case failed(reason: String)
    }

    /// Detail-page load with a specific failure reason.
    /// GitHub anon API is 60/hour per IP; when it is
    /// exhausted (403/429) or the network fails, fall back
    /// to the github.com releases pages (no API quota):
    /// /releases/latest redirects to the tag, and
    /// /releases/expanded_assets/<tag> lists asset links.
    func latestAssetsResult(repo: String,
                            force: Bool = false,
                            source: String = "komi")
        async -> AssetsResult {
        loadReleaseCache()
        // HiWiki selected: only HiWiki answers (its own
        // cache key, never Komi/GitHub data relabelled).
        // Not in its catalog -> honest hiwiki-missing, the
        // detail page offers switching back to Komi.
        if source == "hiwiki" {
            let key = repo + "#hiwiki"
            if !force, let c = releaseCache[key],
               Date().timeIntervalSince1970 - c.date < 3600,
               !c.assets.isEmpty {
                logDetail(repo, "ok", "hiwiki")
                return .ok(c.assets, source: "hiwiki")
            }
            if let list = await hiwikiAssets(repo: repo),
               !list.isEmpty {
                releaseCache[key] = CachedRelease(
                    date: Date().timeIntervalSince1970,
                    assets: list)
                saveReleaseCache()
                logDetail(repo, "ok", "hiwiki")
                return .ok(list, source: "hiwiki")
            }
            logDetail(repo, "hiwiki-missing", "hiwiki")
            return .failed(reason: "hiwiki-missing")
        }
        let stale = releaseCache[repo]?.assets
        if !force, let c = releaseCache[repo],
           Date().timeIntervalSince1970 - c.date < 3600,
           !c.assets.isEmpty {
            logDetail(repo, "ok", "cache")
            return .ok(c.assets, source: "cache")
        }
        let limitedUntil = UserDefaults.standard.double(
            forKey: "androidcontainer.store.rateLimitedUntil")
        var apiReason: String? = nil
        if Date().timeIntervalSince1970 < limitedUntil {
            apiReason = "rate-limited"
        } else if let url = URL(string:
            "https://api.github.com/repos/\(repo)/releases/latest") {
            var req = URLRequest(url: url)
            req.setValue("AndroidContainer/1.0.1",
                         forHTTPHeaderField: "User-Agent")
            req.setValue("application/vnd.github+json",
                         forHTTPHeaderField: "Accept")
            req.timeoutInterval = 20
            if let (data, resp) = try? await URLSession.shared
                .data(for: req) {
                let http = resp as? HTTPURLResponse
                let code = http?.statusCode ?? 0
                if code == 403 || code == 429 {
                    let reset = (http?.value(forHTTPHeaderField:
                        "X-RateLimit-Reset")).flatMap(Double.init)
                    UserDefaults.standard.set(
                        reset ?? Date().timeIntervalSince1970 + 900,
                        forKey:
                        "androidcontainer.store.rateLimitedUntil")
                    StoreLog.hit("rateLimit")
                    apiReason = "rate-limited"
                } else if code == 200,
                          let obj = try? JSONSerialization
                            .jsonObject(with: data)
                            as? [String: Any],
                          let assets = obj["assets"]
                            as? [[String: Any]] {
                    var out: [StoreAsset] = assets.compactMap { a in
                        guard let name = a["name"] as? String,
                              let dl = a["browser_download_url"]
                                as? String,
                              Self.isPackageName(name)
                        else { return nil }
                        return StoreAsset(
                            name: name,
                            size: (a["size"] as? NSNumber)?
                                .int64Value ?? 0,
                            url: dl,
                            digest: a["digest"] as? String)
                    }
                    out.sort { score($0.name) > score($1.name) }
                    if !out.isEmpty {
                        releaseCache[repo] = CachedRelease(
                            date: Date().timeIntervalSince1970,
                            assets: out)
                        saveReleaseCache()
                        StoreLog.hit("releases")
                        logDetail(repo, "ok", "api")
                        return .ok(out, source: "api")
                    }
                    apiReason = "no-apk"
                } else {
                    apiReason = "http-\(code)"
                }
            } else {
                apiReason = "network"
            }
        } else {
            apiReason = "bad-repo"
        }
        // Static fallback (no API quota).
        if let list = await staticAssets(repo: repo),
           !list.isEmpty {
            releaseCache[repo] = CachedRelease(
                date: Date().timeIntervalSince1970, assets: list)
            saveReleaseCache()
            logDetail(repo, "ok", "static")
            return .ok(list, source: "static")
        }
        // HiWiki backup (git.hiwiki.org, Moss 2026-12-22):
        // catalog detail payload carries release assets with
        // sha256; download via its gh-proxy mirror because
        // this path runs when github.com itself failed.
        // Repos outside its catalog 404 -> nil, no fake data.
        if let list = await hiwikiAssets(repo: repo),
           !list.isEmpty {
            releaseCache[repo] = CachedRelease(
                date: Date().timeIntervalSince1970, assets: list)
            saveReleaseCache()
            logDetail(repo, "ok", "hiwiki")
            return .ok(list, source: "hiwiki")
        }
        if let stale, !stale.isEmpty {
            logDetail(repo, "ok", "stale-cache")
            return .ok(stale, source: "stale-cache")
        }
        let reason = apiReason ?? "network"
        logDetail(repo, reason, "none")
        return .failed(reason: reason)
    }

    private func logDetail(_ repo: String, _ result: String,
                           _ source: String) {
        NSLog("store-detail: repo=%@ result=%@ source=%@ src=0a894934",
              repo, result, source)
    }

    private static func isPackageName(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasSuffix(".apk") || n.hasSuffix(".apks")
            || n.hasSuffix(".xapk") || n.hasSuffix(".apkm")
    }

    /// github.com release pages, no API quota. Sizes are
    /// unknown here (0); the download still verifies by
    /// digest when the API path provided one earlier.
    private func staticAssets(repo: String) async -> [StoreAsset]? {
        guard let latest = URL(string:
            "https://github.com/\(repo)/releases/latest")
        else { return nil }
        var req = URLRequest(url: latest)
        req.setValue("AndroidContainer/1.0.1",
                     forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        guard let (_, resp) = try? await URLSession.shared
            .data(for: req),
              let final = resp.url,
              final.path.contains("/releases/tag/")
        else { return nil }
        let tag = final.lastPathComponent
        guard let page = URL(string:
            "https://github.com/\(repo)/releases/expanded_assets/\(tag)")
        else { return nil }
        var req2 = URLRequest(url: page)
        req2.setValue("AndroidContainer/1.0.1",
                      forHTTPHeaderField: "User-Agent")
        req2.timeoutInterval = 20
        guard let (data, resp2) = try? await URLSession.shared
            .data(for: req2),
              (resp2 as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8)
        else { return nil }
        var seen = Set<String>()
        var out: [StoreAsset] = []
        let marker = "/\(repo)/releases/download/"
        for part in html.components(separatedBy: "href=\"") {
            guard part.hasPrefix(marker) else { continue }
            let path = String(part.prefix(
                while: { $0 != "\"" && $0 != "?" }))
            let name = (path as NSString).lastPathComponent
                .removingPercentEncoding ?? path
            guard Self.isPackageName(name),
                  seen.insert(path).inserted else { continue }
            out.append(StoreAsset(
                name: name, size: 0,
                url: "https://github.com" + path, digest: nil))
        }
        out.sort { score($0.name) > score($1.name) }
        return out.isEmpty ? nil : out
    }

    /// HiWiki (git.hiwiki.org) repo detail payload:
    /// /zh-CN/repo/<owner>/<repo>/_payload.json (Nuxt devalue;
    /// asset rows appear as fileName,sizeMb,sha256,count,
    /// originUrl string sequence). Latest release only.
    private func hiwikiAssets(repo: String) async -> [StoreAsset]? {
        guard let url = URL(string:
            "https://git.hiwiki.org/zh-CN/repo/\(repo)/_payload.json")
        else { return nil }
        var req = URLRequest(url: url)
        req.setValue("AndroidContainer/1.0.1",
                     forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared
            .data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let raw = String(data: data, encoding: .utf8)
        else { return nil }
        let text = raw.replacingOccurrences(of: "\\u002F",
                                            with: "/")
        let pattern = "\"([^\"]+\\.(?:apk|apks|xapk|apkm))\","
            + "([0-9.]+),\"([0-9a-f]{64})\",[0-9]+,"
            + "\"(https://github\\.com/[^\"]+/releases/"
            + "download/[^\"]+)\""
        guard let re = try? NSRegularExpression(pattern: pattern)
        else { return nil }
        let ns = text as NSString
        var out: [StoreAsset] = []
        var firstTag: String? = nil
        for m in re.matches(in: text, range:
                NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            let sizeMb = Double(ns.substring(with: m.range(at: 2)))
                ?? 0
            let sha = ns.substring(with: m.range(at: 3))
            let origin = ns.substring(with: m.range(at: 4))
            // .../releases/download/<tag>/<file>
            let parts = origin.split(separator: "/")
            guard parts.count >= 2 else { continue }
            let tag = String(parts[parts.count - 2])
            if firstTag == nil { firstTag = tag }
            guard tag == firstTag else { continue }
            out.append(StoreAsset(
                name: name,
                size: Int64(sizeMb * 1_000_000),
                url: "https://gh-proxy.com/" + origin,
                digest: "sha256:" + sha))
        }
        out.sort { score($0.name) > score($1.name) }
        return out.isEmpty ? nil : out
    }

    func latestAssets(repo: String) async -> [StoreAsset]? {
        loadReleaseCache()
        let stale = releaseCache[repo]?.assets
        if let c = releaseCache[repo],
           Date().timeIntervalSince1970 - c.date < 3600 {
            return c.assets
        }
        let limitedUntil = UserDefaults.standard.double(
            forKey: "androidcontainer.store.rateLimitedUntil")
        if Date().timeIntervalSince1970 < limitedUntil {
            StoreLog.hit("rateLimit")
            return stale
        }
        guard let url = URL(string:
            "https://api.github.com/repos/\(repo)/releases/latest")
        else { return stale }
        var req = URLRequest(url: url)
        req.setValue("AndroidContainer/1.0.1", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json",
                     forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req)
        else { return stale }
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 403 || code == 429 {
            let reset = (http?.value(forHTTPHeaderField:
                "X-RateLimit-Reset")).flatMap(Double.init)
            UserDefaults.standard.set(
                reset ?? Date().timeIntervalSince1970 + 900,
                forKey: "androidcontainer.store.rateLimitedUntil")
            StoreLog.hit("rateLimit")
            return stale
        }
        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let assets = obj["assets"] as? [[String: Any]]
        else { return stale }
        var out: [StoreAsset] = assets.compactMap { a in
            guard let name = a["name"] as? String,
                  let dl = a["browser_download_url"] as? String,
                  name.lowercased().hasSuffix(".apk")
                    || name.lowercased().hasSuffix(".apks")
                    || name.lowercased().hasSuffix(".xapk")
                    || name.lowercased().hasSuffix(".apkm")
            else { return nil }
            return StoreAsset(name: name,
                              size: (a["size"] as? NSNumber)?.int64Value ?? 0,
                              url: dl,
                              digest: a["digest"] as? String)
        }
        // arm64/universal 优先排前，多包仍让用户选。
        out.sort { score($0.name) > score($1.name) }
        releaseCache[repo] = CachedRelease(
            date: Date().timeIntervalSince1970, assets: out)
        saveReleaseCache()
        StoreLog.hit("releases")
        return out
    }

    private func score(_ name: String) -> Int {
        let n = name.lowercased()
        var s = 0
        if n.contains("arm64") { s += 3 }
        if n.contains("universal") { s += 2 }
        if n.contains("armeabi") || n.contains("x86") { s -= 3 }
        return s
    }

    // MARK: repo -> 包名映射 / 自定义源 / 链接历史

    private var mapURL: URL { dir.appendingPathComponent("repo-map.json") }
    func repoMap() -> [String: String] {
        guard let data = try? Data(contentsOf: mapURL),
              let m = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return m
    }
    func recordInstalled(repo: String, packageName: String) {
        var m = repoMap()
        m[repo] = packageName
        if let data = try? JSONEncoder().encode(m) {
            try? data.write(to: mapURL, options: .atomic)
        }
    }

    private var sourcesURL: URL { dir.appendingPathComponent("sources.json") }
    func customSources() -> [CustomSource] {
        guard let data = try? Data(contentsOf: sourcesURL),
              let s = try? JSONDecoder().decode([CustomSource].self, from: data)
        else { return [] }
        return s
    }
    func saveCustomSources(_ sources: [CustomSource]) {
        if let data = try? JSONEncoder().encode(sources) {
            try? data.write(to: sourcesURL, options: .atomic)
        }
    }

    private var historyURL: URL { dir.appendingPathComponent("link-history.json") }
    func linkHistory() -> [String] {
        guard let data = try? Data(contentsOf: historyURL),
              let h = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return h
    }
    func addHistory(_ link: String) {
        var h = linkHistory().filter { $0 != link }
        h.insert(link, at: 0)
        h = Array(h.prefix(30))
        if let data = try? JSONEncoder().encode(h) {
            try? data.write(to: historyURL, options: .atomic)
        }
    }
    func removeHistory(_ link: String) {
        let h = linkHistory().filter { $0 != link }
        if let data = try? JSONEncoder().encode(h) {
            try? data.write(to: historyURL, options: .atomic)
        }
    }

    static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 下载管理

struct DownloadItem: Identifiable {
    var id: String
    var title: String
    var url: String
    var fileName: String
    var digest: String?
    var repo: String?
    var fromLink: Bool = false
    var progress: Double = 0
    /// Install stage line (阶段 + 百分比) while installing.
    var stage: String?
    var state: State = .downloading
    var error: String?
    var localURL: URL?
    /// w71: 已过应用锁验证的目标包名（覆盖被锁应用时才有）。
    var verifiedPackage: String?
    /// w71: 下载完待验证时保留的安装材料，验证过直接装。
    var preparedBase: URL?
    var preparedSplits: [URL] = []
    var preparedWarnings: [String] = []
    var preparedPackage: String?
    enum State: Equatable {
        case downloading, paused, installing, awaitingVerify,
             done, failed
    }
}

final class DownloadManager: NSObject, ObservableObject,
    URLSessionDownloadDelegate {
    static let shared = DownloadManager()
    override init() {
        super.init()
        loadResumeData()
    }
    @Published var items: [DownloadItem] = []
    /// w71: 待弹应用锁验证的下载项（商店页呈现验证页）。
    @Published var pendingVerifyID: String?
    private var tasks: [String: URLSessionDownloadTask] = [:]
    /* w71: resumeData 落盘（插件数据区），杀 Gnoix 后暂停的
     * 下载还能续；旧版只存内存，重启即从头下。 */
    private var resumeData: [String: Data] = [:] {
        didSet { persistResumeData() }
    }
    private var resumeFileURL: URL {
        PluginHome.directory.appendingPathComponent("resume-data.json")
    }
    private func persistResumeData() {
        let dict = resumeData.mapValues { $0.base64EncodedString() }
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: resumeFileURL, options: .atomic)
        }
    }
    private func loadResumeData() {
        guard let data = try? Data(contentsOf: resumeFileURL),
              let dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: String] else { return }
        resumeData = dict.compactMapValues {
            Data(base64Encoded: $0)
        }
    }
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        return URLSession(configuration: cfg, delegate: self,
                          delegateQueue: .main)
    }()
    var onInstalled: ((DownloadItem, InstalledApp) -> Void)?
    /// w71: post-download compat warnings, surfaced to the
    /// user (was NSLog-only). Install still proceeds.
    var onWarnings: ((String) -> Void)?
    var registry: AppRegistry?

    var activeCount: Int {
        items.filter { $0.state == .downloading
            || $0.state == .installing
            || $0.state == .awaitingVerify }.count
    }

    @discardableResult
    func start(title: String, url: String, fileName: String,
               digest: String? = nil, repo: String? = nil,
               fromLink: Bool = false,
               verifiedPackage: String? = nil) -> String {
        let id = url
        if let i = items.firstIndex(where: { $0.id == id }) {
            if let verifiedPackage {
                items[i].verifiedPackage = verifiedPackage
            }
            if items[i].state == .paused { resume(id) }
            if items[i].state == .awaitingVerify,
               verifiedPackage != nil {
                confirmVerify(id)
            }
            return id
        }
        items.insert(DownloadItem(id: id, title: title, url: url,
                                  fileName: fileName, digest: digest,
                                  repo: repo, fromLink: fromLink,
                                  verifiedPackage: verifiedPackage),
                     at: 0)
        begin(id)
        StoreLog.hit("download")
        return id
    }

    private func begin(_ id: String) {
        guard let item = items.first(where: { $0.id == id }),
              let url = URL(string: item.url) else { return }
        var req = URLRequest(url: url)
        req.setValue("AndroidContainer/1.0.1", forHTTPHeaderField: "User-Agent")
        let task: URLSessionDownloadTask
        if let data = resumeData[id] {
            task = session.downloadTask(withResumeData: data)
            resumeData[id] = nil
        } else {
            task = session.downloadTask(with: req)
        }
        task.taskDescription = id
        tasks[id] = task
        task.resume()
        setState(id, .downloading)
    }

    func pause(_ id: String) {
        tasks[id]?.cancel(byProducingResumeData: { [weak self] data in
            DispatchQueue.main.async {
                self?.resumeData[id] = data
                self?.setState(id, .paused)
            }
        })
        tasks[id] = nil
    }

    func resume(_ id: String) { begin(id) }

    func cancel(_ id: String) {
        tasks[id]?.cancel()
        tasks[id] = nil
        resumeData[id] = nil
        if pendingVerifyID == id { pendingVerifyID = nil }
        items.removeAll { $0.id == id }
    }

    /// w71: 待验证项重新弹验证页（取消过验证后从下载页点）。
    func requestVerify(_ id: String) {
        guard items.first(where: { $0.id == id })?.state
            == .awaitingVerify else { return }
        pendingVerifyID = id
    }

    /// w71: 验证页被取消：不安装，下载项保留待验证状态。
    func dismissVerifyPrompt() {
        pendingVerifyID = nil
    }

    /// w71: 应用锁验证通过，继续落盘安装待验证项。
    func confirmVerify(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }),
              items[i].state == .awaitingVerify,
              let base = items[i].preparedBase,
              let pkg = items[i].preparedPackage else { return }
        items[i].verifiedPackage = pkg
        if pendingVerifyID == id { pendingVerifyID = nil }
        setState(id, .installing)
        performInstall(id, base: base,
                       splits: items[i].preparedSplits,
                       warnings: items[i].preparedWarnings,
                       packageName: pkg)
    }

    func retry(_ id: String) {
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].error = nil
            items[i].progress = 0
        }
        begin(id)
    }

    private func setState(_ id: String, _ state: DownloadItem.State,
                          error: String? = nil) {
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].state = state
            if let error { items[i].error = error }
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription,
              totalBytesExpectedToWrite > 0,
              let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].progress = Double(totalBytesWritten)
            / Double(totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription,
              let i = items.firstIndex(where: { $0.id == id }) else { return }
        let ext = (items[i].fileName as NSString).pathExtension
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext.isEmpty ? "apk" : ext)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
        } catch {
            setState(id, .failed,
                         error: ErrorZh.map(error, fallback: T("下载失败，请重试")))
            return
        }
        items[i].localURL = dest
        items[i].progress = 1
        install(id)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        setState(id, .failed,
                         error: ErrorZh.map(error, fallback: T("下载失败，请重试")))
    }

    /// 校验 + 警告判定后走现有安装链（分包解包同管理页）。
    private func install(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }),
              let file = items[i].localURL else { return }
        if let digest = items[i].digest,
           digest.hasPrefix("sha256:") {
            let want = String(digest.dropFirst("sha256:".count)).lowercased()
            let got = StoreService.sha256(of: file) ?? ""
            StoreLog.hit("verify")
            if got != want {
                setState(id, .failed, error: T("校验失败"))
                return
            }
        }
        setState(id, .installing)
        Task {
            do {
                let (base, splits, warnings, pkg) =
                    try Self.prepare(file)
                await MainActor.run {
                    guard let j = self.items.firstIndex(
                        where: { $0.id == id }) else { return }
                    self.items[j].preparedBase = base
                    self.items[j].preparedSplits = splits
                    self.items[j].preparedWarnings = warnings
                    self.items[j].preparedPackage = pkg
                    // w71: 落盘前按真实包名重读 locked——
                    // 下载期间新上的锁、添加链接未知包名、
                    // 商店登记对不上的都在这里拦；已验证过
                    // 同一包名的不重复弹，新装/未锁直装。
                    if self.registry?.record(for: pkg)?.locked
                        == true,
                       self.items[j].verifiedPackage != pkg {
                        self.setState(id, .awaitingVerify)
                        self.pendingVerifyID = id
                        NSLog("apkcontainer store: install awaiting verify %@ src=0a894934", pkg)
                        return
                    }
                    self.performInstall(
                        id, base: base, splits: splits,
                        warnings: warnings, packageName: pkg)
                }
            } catch {
                await MainActor.run {
                    self.setState(id, .failed,
                                  error: ErrorZh.map(error, fallback: T("安装失败，请重试")))
                }
            }
        }
    }

    /// 真正落盘安装（已过应用锁门或目标未锁）。
    private func performInstall(_ id: String, base: URL,
                                splits: [URL],
                                warnings: [String],
                                packageName pkg: String) {
        guard let i = items.firstIndex(where: { $0.id == id })
        else { return }
        let item = items[i]
        Task {
            do {
                if !warnings.isEmpty {
                    NSLog("apkcontainer store: warnings=%@",
                          warnings.joined(separator: ";"))
                    let text = warnings.joined(separator: "；")
                    await MainActor.run {
                        self.onWarnings?(
                            T("可能打不开：") + text)
                    }
                }
                guard let registry else {
                    throw NSError(domain: "store", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: T("未就绪")])
                }
                let record = try await ApkInstaller.install(
                    apkURL: base, splitURLs: splits,
                    registry: registry,
                    allowLockedOverwrite:
                        item.verifiedPackage == pkg) { value, text in
                    Task { @MainActor in
                        if let i = self.items.firstIndex(
                            where: { $0.id == id }) {
                            self.items[i].progress = value
                            self.items[i].stage = text
                        }
                    }
                }
                if let repo = item.repo {
                    StoreService.shared.recordInstalled(
                        repo: repo, packageName: record.packageName)
                }
                StoreLog.hit("install")
                await MainActor.run {
                    self.setState(id, .done)
                    self.onInstalled?(item, record)
                }
            } catch ApkInstallError.lockedNeedsVerify {
                // w71: 门后到落盘之间新上的锁：停回待验证，
                // 不失败、不覆盖，验证过再装。
                await MainActor.run {
                    self.setState(id, .awaitingVerify)
                    self.pendingVerifyID = id
                    NSLog("apkcontainer store: install awaiting verify %@ src=0a894934", pkg)
                }
            } catch {
                await MainActor.run {
                    self.setState(id, .failed,
                                  error: ErrorZh.map(error, fallback: T("安装失败，请重试")))
                }
            }
        }
    }

    static func prepare(_ file: URL) throws
        -> (URL, [URL], [String], String) {
        let ext = file.pathExtension.lowercased()
        if ext == "apk" {
            let info = try ApkParser.apkInfo(apkURL: file)
            if info.isSplit {
                throw NSError(domain: "store", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: T("只有分包，缺主包")])
            }
            return (file, [], info.compatWarnings,
                    info.packageName)
        }
        let entries = ApkParser.bundleApkEntries(bundleURL: file)
        guard !entries.isEmpty else {
            throw NSError(domain: "store", code: 3,
                userInfo: [NSLocalizedDescriptionKey: T("不是有效的 APK")])
        }
        var urls: [URL] = []
        for entry in entries {
            guard let data = ApkParser.readEntry(
                apkURL: file, name: entry, limit: 1 << 30) else { continue }
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("apk")
            try data.write(to: tmp)
            urls.append(tmp)
        }
        let infos = try urls.map { try ApkParser.apkInfo(apkURL: $0) }
        guard let base = infos.first(where: { !$0.isSplit }) else {
            throw NSError(domain: "store", code: 2,
                userInfo: [NSLocalizedDescriptionKey: T("只有分包，缺主包")])
        }
        let splits = ApkParser.selectSplits(
            infos.filter { $0.isSplit }).map(\.apkURL)
        return (base.apkURL, splits, base.compatWarnings,
                base.packageName)
    }
}
