import Foundation
import SwiftUI

// UpdateCheck — 设置「检查更新」。默认源是 GitHub 仓库
// RayofMoss/android-container 的 Release（releases/latest
// API 形状，与宿主 manifest updateURL 同一地址）；源可在
// 设置里改，存 settings.json（PluginSettings.updateSource）。
// 外部版本 1.0.1，宿主按 SemVer 变大提示更新；同版新包
// 靠这里比对：远端 update-manifest.json 的 build 标识与
// 本地 PluginVersion.buildID、运行包/极客包 sha256 与本
// 体内嵌哈希。无新版明说已是最新；源未配置/网络失败明说
// 原因，绝不假装成功。每查一次打一行 update-check 日志
// （NSLog + Logs/update-check.log），判据见 check-log.py。
enum UpdateSource {
    static let defaultAPI =
        "https://api.github.com/repos/RayofMoss/"
        + "android-container/releases/latest"
    static let releaseBase =
        "https://github.com/RayofMoss/android-container"
        + "/releases/download/v1.0.1/"
    static let bodyAsset = "AndroidContainer-1.0.1.gnoixplugin"
    static let manifestAsset = "update-manifest.json"
    static var defaultBodyURL: String {
        releaseBase + bodyAsset
    }
    static var defaultRuntimeURL: String {
        releaseBase + RuntimePack.packFileName
    }
    static var defaultGeekURL: String {
        releaseBase + GeekPack.packFileName
    }
}

struct UpdateInfo: Equatable {
    var remoteBuild: String
    var remoteVersion: String
    var bodyURL: URL?
    var runtimeURL: URL?
    var geekURL: URL?
    var bodyDiff: Bool
    var runtimeDiff: Bool
    var geekDiff: Bool
    var runtimeSHA: String?
    var geekSHA: String?
    var runtimeSize: Int?
    var geekSize: Int?
    var isNew: Bool { bodyDiff || runtimeDiff || geekDiff }
}

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case newVersion(UpdateInfo)
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    private init() {}

    private func log(configured: Bool, fetch: String,
                     remote: String, version: String,
                     runtime: String, geek: String,
                     result: String, reason: String) {
        let line = "apkcontainer update-check: "
            + "configured=\(configured ? 1 : 0) "
            + "fetch=\(fetch) "
            + "local=\(PluginVersion.buildID) "
            + "remote=\(remote) ver=\(version) "
            + "runtime=\(runtime) geek=\(geek) "
            + "result=\(result) reason=\(reason) "
            + "src=0a894934"
        NSLog("%@", line)
        let url = PluginHome.logsDirectory
            .appendingPathComponent("update-check.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(
                contentsOf: Data((line + "\n").utf8))
        } else {
            try? Data((line + "\n").utf8)
                .write(to: url, options: .atomic)
        }
    }

    private func fail(configured: Bool, fetch: String,
                      reason: String, message: String) {
        log(configured: configured, fetch: fetch,
            remote: "none", version: "none",
            runtime: "unknown", geek: "unknown",
            result: "error", reason: reason)
        state = .failed(message)
    }

    func check() {
        if case .checking = state { return }
        let source = PluginSettings.updateSource
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else {
            fail(configured: false, fetch: "skip",
                 reason: "no-source",
                 message: T("未配置更新源，先填源"))
            return
        }
        guard let url = URL(string: source),
              url.scheme == "https" else {
            fail(configured: true, fetch: "skip",
                 reason: "bad-source",
                 message: T("更新源不对，要 https 链接"))
            return
        }
        state = .checking
        Task { await run(url: url) }
    }

    private func fetchJSON(_ url: URL) async throws
        -> [String: Any] {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15)
        request.setValue("AndroidContainer/1.0.1",
                         forHTTPHeaderField: "User-Agent")
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json",
                             forHTTPHeaderField: "Accept")
        }
        let (data, response) = try await URLSession.shared
            .data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            throw NSError(domain: "update-check",
                          code: http.statusCode)
        }
        guard let obj = try? JSONSerialization
            .jsonObject(with: data) as? [String: Any]
        else {
            throw NSError(domain: "update-check", code: -2)
        }
        return obj
    }

    private func run(url: URL) async {
        let first: [String: Any]
        do {
            first = try await fetchJSON(url)
        } catch let error as NSError
            where error.domain == "update-check"
            && error.code > 0 {
            fail(configured: true, fetch: "fail",
                 reason: "http-\(error.code)",
                 message: T("检查失败：源返回 ")
                     + "\(error.code)")
            return
        } catch {
            fail(configured: true, fetch: "fail",
                 reason: "network",
                 message: T("检查失败：没网或源打不开"))
            return
        }
        // GitHub releases/latest 形状：tag_name + assets，
        // 清单在 update-manifest.json 资产里；自定义源也可
        // 直接指向清单 JSON 本身。
        var manifest = first
        var assets: [[String: Any]] = []
        if let list = first["assets"] as? [[String: Any]] {
            assets = list
            guard let entry = list.first(where: {
                ($0["name"] as? String)
                    == UpdateSource.manifestAsset
            }), let dl = entry["browser_download_url"]
                as? String, let dlURL = URL(string: dl),
                dlURL.scheme == "https" else {
                fail(configured: true, fetch: "ok",
                     reason: "no-manifest",
                     message: T("检查失败：源里没有更新清单"))
                return
            }
            do {
                manifest = try await fetchJSON(dlURL)
            } catch {
                fail(configured: true, fetch: "fail",
                     reason: "manifest-fetch",
                     message: T("检查失败：清单拉不下来"))
                return
            }
        }
        if let mid = manifest["id"] as? String,
           mid != "androidcontainer" {
            fail(configured: true, fetch: "ok",
                 reason: "wrong-id",
                 message: T("检查失败：清单不是安卓容器"))
            return
        }
        guard let remoteBuild = manifest["build"] as? String,
              !remoteBuild.isEmpty else {
            fail(configured: true, fetch: "ok",
                 reason: "no-build",
                 message: T("检查失败：清单缺版本标识"))
            return
        }
        let remoteVersion = (manifest["version"] as? String)
            ?? PluginVersion.current
        func pack(_ key: String)
            -> (sha: String?, url: URL?, size: Int?) {
            guard let entry = manifest[key]
                as? [String: Any] else {
                return (nil, nil, nil)
            }
            let raw = (entry["url"] as? String)
                ?? (entry["downloadURL"] as? String)
            let link = raw.flatMap { URL(string: $0) }
            return (entry["sha256"] as? String,
                    link?.scheme == "https" ? link : nil,
                    (entry["size"] as? NSNumber)?.intValue)
        }
        let body = pack("body")
        let runtime = pack("runtime")
        let geek = pack("geek")
        // 资产 digest/size 与清单对不上就不信这份清单。
        for (entry, item) in [
            (UpdateSource.bodyAsset, body),
            (RuntimePack.packFileName, runtime),
            (GeekPack.packFileName, geek),
        ] {
            guard let asset = assets.first(where: {
                ($0["name"] as? String) == entry
            }) else { continue }
            if let digest = asset["digest"] as? String,
               digest.hasPrefix("sha256:"),
               let sha = item.sha,
               String(digest.dropFirst(7)).lowercased()
                   != sha.lowercased() {
                fail(configured: true, fetch: "ok",
                     reason: "digest-mismatch",
                     message: T("检查失败：清单和资产对不上"))
                return
            }
            if let size = item.size,
               let assetSize = (asset["size"] as? NSNumber)?
                   .intValue, assetSize != size {
                fail(configured: true, fetch: "ok",
                     reason: "size-mismatch",
                     message: T("检查失败：清单和资产对不上"))
                return
            }
        }
        let versionNewer = Self.isVersionNewer(
            remoteVersion, than: PluginVersion.current)
        let info = UpdateInfo(
            remoteBuild: remoteBuild,
            remoteVersion: remoteVersion,
            bodyURL: body.url,
            runtimeURL: runtime.url,
            geekURL: geek.url,
            bodyDiff: versionNewer
                || remoteBuild != PluginVersion.buildID,
            // Pack diff is against the installed pack
            // hash (embedded hash when none installed),
            // so a pack-only update is detected even
            // when the body is current.
            runtimeDiff: runtime.sha != nil
                && runtime.sha!.lowercased()
                    != (RuntimePack.installedSHA256
                        ?? RuntimePack.expectedSHA256),
            geekDiff: geek.sha != nil
                && geek.sha!.lowercased()
                    != (GeekPack.installedSHA256
                        ?? GeekPack.expectedSHA256),
            runtimeSHA: runtime.sha,
            geekSHA: geek.sha,
            runtimeSize: runtime.size,
            geekSize: geek.size)
        let runtimeState = runtime.sha == nil ? "unknown"
            : (info.runtimeDiff ? "diff" : "match")
        let geekState = geek.sha == nil ? "unknown"
            : (info.geekDiff ? "diff" : "match")
        if info.isNew {
            var parts: [String] = []
            if info.bodyDiff { parts.append("body") }
            if info.runtimeDiff { parts.append("runtime") }
            if info.geekDiff { parts.append("geek") }
            log(configured: true, fetch: "ok",
                remote: remoteBuild, version: remoteVersion,
                runtime: runtimeState, geek: geekState,
                result: "new",
                reason: "diff-"
                    + parts.joined(separator: "-"))
            state = .newVersion(info)
        } else {
            log(configured: true, fetch: "ok",
                remote: remoteBuild, version: remoteVersion,
                runtime: runtimeState, geek: geekState,
                result: "up-to-date", reason: "none")
            state = .upToDate
        }
    }

    static func isVersionNewer(_ remote: String,
                               than local: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(
                    of: "^[vV]", with: "",
                    options: .regularExpression)
                .split(separator: "-").first
                .map(String.init)?
                .split(separator: ".")
                .map { Int($0) ?? 0 } ?? []
        }
        let r = parts(remote)
        let l = parts(local)
        for i in 0..<max(r.count, l.count) {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}

/// 设置「更新」区：一行状态 + 检查按钮 + 可改的源。
struct UpdateCheckSection: View {
    @ObservedObject private var checker = UpdateChecker.shared
    @Environment(\.openURL) private var openURL
    @State private var sourceText = PluginSettings.updateSource

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Text(statusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(checking ? T("检查中…")
                       : T("检查更新")) {
                    checker.check()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(checking)
            }
            if case .newVersion(let info) = checker.state {
                // Body, run pack and geek pack update
                // independently: each diff gets its own
                // download button, pack downloads verify
                // against the manifest hash.
                if info.bodyDiff, let url = info.bodyURL {
                    Button(T("下载新版本体")) { openURL(url) }
                }
                if info.runtimeDiff,
                   let url = info.runtimeURL {
                    Button(T("下载新版运行包")) {
                        if let sha = info.runtimeSHA {
                            RuntimePack.acceptUpdate(
                                sha256: sha,
                                bytes: info.runtimeSize)
                        }
                        RuntimePack.downloadURLText =
                            url.absoluteString
                        RuntimePackManager.shared
                            .start(forceUpdate: true)
                    }
                }
                if info.geekDiff, let url = info.geekURL {
                    Button(T("下载新版极客包")) {
                        if let sha = info.geekSHA {
                            GeekPack.acceptUpdate(
                                sha256: sha,
                                bytes: info.geekSize)
                        }
                        GeekPack.downloadURLText =
                            url.absoluteString
                        RuntimePackManager.geek
                            .start(forceUpdate: true)
                    }
                }
            }
            TextField(T("更新源"), text: $sourceText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.footnote)
            Button(T("保存更新源")) {
                PluginSettings.updateSource = sourceText
                sourceText = PluginSettings.updateSource
            }
        } header: {
            Text(T("更新"))
        }
    }

    private var checking: Bool {
        if case .checking = checker.state { return true }
        return false
    }

    private var statusText: String {
        switch checker.state {
        case .idle:
            return T("安卓容器 ") + PluginVersion.current
        case .checking:
            return T("检查中…")
        case .upToDate:
            return T("已是最新 ") + PluginVersion.current
        case .newVersion(let info):
            var parts: [String] = []
            if info.bodyDiff { parts.append(T("本体")) }
            if info.runtimeDiff { parts.append(T("运行包")) }
            if info.geekDiff { parts.append(T("极客包")) }
            return T("有新版本 ") + info.remoteVersion
                + (parts.isEmpty ? ""
                   : "（" + parts.joined(separator: "、")
                     + T("有更新）"))
        case .failed(let message):
            return message
        }
    }
}
