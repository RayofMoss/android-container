import Foundation
import SwiftUI

// EditionPack — single-body edition selection. One plugin
// body (id androidcontainer, the old geek id, so existing
// geek data continues) ships without java-runtime and
// without the geek template binary. First open the user
// picks an edition and downloads/imports its packs:
//   clean: shared runtime pack only; the body template is
//          the clean template, geek UI is gated off.
//   geek:  shared runtime pack + geek pack (the geek
//          ContainerTemplate binary with modifier etc).
// The runtime pack is shared by both editions and cached
// once. Switching edition only flips the gate and the
// template stamp, so installed apps template-update in
// place and guest data is preserved; both editions share
// one registry and one app list (no data isolation).
// Legacy clean data (Documents/AndroidContainerClean) is
// merged into the body folder on first open: registry
// entries union by folderName, icons/categories/settings
// copied when missing, the clean folder itself untouched.
enum Edition: String, Codable {
    case geek
    case clean

    var title: String {
        self == .geek ? T("极客版") : T("纯净版")
    }
}

/// Guide proof log: every guide step appends one line to
/// Logs/guide.log (and NSLog), so a crash on the guide
/// page leaves its last step on disk. Judged by
/// check-log.py guide_verdict.
enum GuideLog {
    static func write(step: String, result: String,
                      reason: String = "none") {
        let store = EditionStore.shared
        let line = "apkcontainer guide: "
            + "edition=\(store.edition?.rawValue ?? "none") "
            + "runpack=\(RuntimePack.isReady ? 1 : 0) "
            + "geekpack=\(GeekPack.isReady ? 1 : 0) "
            + "step=\(step) result=\(result) "
            + "reason=\(reason) src=0a894934"
        NSLog("%@", line)
        let url = PluginHome.logsDirectory
            .appendingPathComponent("guide.log")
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
}

final class EditionStore: ObservableObject {
    static let shared = EditionStore()

    @Published private(set) var edition: Edition?

    var isGeek: Bool { edition == .geek }

    /// Nonisolated edition read for install/update paths
    /// (UserDefaults mirror written by choose()).
    nonisolated static var isGeekSelected: Bool {
        UserDefaults.standard.string(
            forKey: "androidcontainer.edition") == "geek"
    }
    var isChosen: Bool { edition != nil }

    /// Current edition is usable: runtime ready, and the
    /// geek pack too when geek is selected.
    var isReady: Bool {
        guard let edition, RuntimePack.isReady else {
            return false
        }
        return edition == .clean || GeekPack.isReady
    }

    /// Geek entries (modifier/ADB/root/Shizuku/Magisk/
    /// time/location/IP) show only when geek is selected
    /// AND the geek pack is imported and verified. Clean
    /// never shows them; geek without its pack shows only
    /// the download/import guide.
    var geekFeaturesVisible: Bool {
        isGeek && GeekPack.isReady
    }

    /// Guide step this state is on, for the guide log.
    var guideStep: String {
        if edition == nil { return "choose" }
        if !RuntimePack.isReady { return "runpack" }
        if isGeek && !GeekPack.isReady { return "geekpack" }
        return "ready"
    }

    private static var fileURL: URL {
        PluginHome.directory
            .appendingPathComponent("edition.json")
    }
    private static let defaultsKey = "androidcontainer.edition"

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let obj = try? JSONSerialization
               .jsonObject(with: data) as? [String: Any],
           let raw = obj["edition"] as? String {
            edition = Edition(rawValue: raw)
        } else if let raw = UserDefaults.standard
            .string(forKey: Self.defaultsKey) {
            edition = Edition(rawValue: raw)
        }
    }

    func choose(_ next: Edition) {
        edition = next
        UserDefaults.standard.set(next.rawValue,
                                  forKey: Self.defaultsKey)
        let obj: [String: Any] = [
            "edition": next.rawValue,
            "version": PluginVersion.current,
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: obj, options: [.sortedKeys]) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
        NSLog("apkcontainer edition: choose=%@ src=0a894934",
              next.rawValue)
        GuideLog.write(step: guideStep, result: "choose")
    }

    /// First-open legacy migration + edition inference.
    /// Runs before the registry loads. Existing geek apps
    /// infer geek, existing clean-only apps infer clean,
    /// no apps leaves the choice to the user.
    static func migrateLegacyIfNeeded() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory,
                           in: .userDomainMask)[0]
        let body = PluginHome.directory
        let cleanDir = docs.appendingPathComponent(
            "AndroidContainerClean", isDirectory: true)
        func registryApps(_ dir: URL) -> [[String: Any]] {
            let url = dir.appendingPathComponent(
                "installed-apps.json")
            guard let data = try? Data(contentsOf: url),
                  let list = try? JSONSerialization
                      .jsonObject(with: data)
                      as? [[String: Any]]
            else { return [] }
            return list
        }
        let bodyApps = registryApps(body)
        let cleanApps = registryApps(cleanDir)
        if !cleanApps.isEmpty {
            // Union by folderName; a body entry wins an id
            // collision, the clean container/data stay on
            // disk untouched either way.
            var seenFolders = Set(bodyApps.compactMap {
                $0["folderName"] as? String
            })
            var seenIDs = Set(bodyApps.compactMap {
                $0["id"] as? String
            })
            var merged = bodyApps
            for app in cleanApps {
                guard let folder = app["folderName"]
                        as? String,
                      !seenFolders.contains(folder)
                else { continue }
                if let id = app["id"] as? String,
                   seenIDs.contains(id) { continue }
                merged.append(app)
                seenFolders.insert(folder)
                if let id = app["id"] as? String {
                    seenIDs.insert(id)
                }
            }
            if merged.count != bodyApps.count,
               let data = try? JSONSerialization.data(
                   withJSONObject: merged) {
                try? data.write(
                    to: body.appendingPathComponent(
                        "installed-apps.json"),
                    options: .atomic)
                NSLog("apkcontainer edition: "
                      + "migrate-clean apps=%d src=0a894934",
                      merged.count - bodyApps.count)
            }
            for name in ["categories.json", "settings.json",
                         "wallpaper.jpg"] {
                let src = cleanDir.appendingPathComponent(name)
                let dst = body.appendingPathComponent(name)
                if fm.fileExists(atPath: src.path),
                   !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
            if let names = try? fm.contentsOfDirectory(
                atPath: cleanDir.path) {
                for name in names where name.hasSuffix(".icon") {
                    let dst = body.appendingPathComponent(name)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(
                            at: cleanDir
                                .appendingPathComponent(name),
                            to: dst)
                    }
                }
            }
            // Reuse a verified clean runtime cache when the
            // body has none (hash check still gates use).
            let cleanRuntime = cleanDir
                .appendingPathComponent("Runtime",
                                        isDirectory: true)
            let bodyRuntime = body.appendingPathComponent(
                "Runtime", isDirectory: true)
            if fm.fileExists(atPath: cleanRuntime.path),
               !fm.fileExists(atPath: bodyRuntime.path) {
                try? fm.copyItem(at: cleanRuntime,
                                 to: bodyRuntime)
            }
        }
        // Infer only when the user has not chosen yet.
        let store = EditionStore.shared
        if store.edition == nil {
            if !bodyApps.isEmpty {
                store.choose(.geek)
            } else if !cleanApps.isEmpty {
                store.choose(.clean)
            }
        }
    }
}

/// Geek feature pack: the geek ContainerTemplate binary.
/// Downloaded/imported like the runtime pack, verified by
/// the embedded sha256, cached under PluginHome/GeekPack.
enum GeekPack {
    static let packFileName =
        "AndroidContainerGeek-1.0.1.acpack"
    static let expectedSHA256 =
        "ebd994766d75a80abbed5661b070533ea80a9fe5d248b8d34ec8f24966ff0aa2"
    static let expectedBytes = 1689103
    static let fallbackZipSHA256 =
        "0b607f8177811e8b69708217dc7a3fb69930abf4e80a21994f9718f980fc2820"
    static let fallbackZipBytes = 2381750

    // Pack update acceptance, same contract as
    // RuntimePack: the remote manifest hash recorded by
    // update check verifies a newer geek pack.
    private static let acceptedSHAKey =
        "androidcontainer.geekAcceptedSHA"
    private static let acceptedBytesKey =
        "androidcontainer.geekAcceptedBytes"
    static var acceptedSHA256: String? {
        UserDefaults.standard.string(forKey: acceptedSHAKey)
    }
    static var effectiveExpectedBytes: Int {
        let accepted = UserDefaults.standard
            .integer(forKey: acceptedBytesKey)
        return accepted > 0 ? accepted : expectedBytes
    }
    static func acceptUpdate(sha256: String, bytes: Int?) {
        UserDefaults.standard.set(
            sha256.lowercased(), forKey: acceptedSHAKey)
        if let bytes, bytes > 0 {
            UserDefaults.standard.set(
                bytes, forKey: acceptedBytesKey)
        }
        clearResume()
    }
    static var installedSHA256: String? {
        guard let data = try? Data(contentsOf: markerURL),
              let obj = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any],
              let sha = obj["sha256"] as? String
        else { return nil }
        return sha == fallbackZipSHA256 ? expectedSHA256 : sha
    }
    /// Earlier geek packs stay usable after a body-only
    /// update; only a changed geek pack needs re-import.
    static let legacyAcceptedSHA256: Set<String> = [
        "d2cb114687dc1335f37298387a0423f487ee019ef35cf673e2fb5a6469c9ea03",
    ]
    static func acceptsDigest(_ digest: String) -> Bool {
        digest == expectedSHA256
            || digest == fallbackZipSHA256
            || digest == acceptedSHA256
            || legacyAcceptedSHA256.contains(digest)
    }

    static var root: URL {
        PluginHome.directory
            .appendingPathComponent("GeekPack",
                                    isDirectory: true)
    }
    static var cachedTemplate: URL {
        root.appendingPathComponent("ContainerTemplate")
    }
    private static var markerURL: URL {
        root.appendingPathComponent("geek.json")
    }
    static var resumeDataURL: URL {
        root.appendingPathComponent("download.resume")
    }
    static var partialURL: URL {
        root.appendingPathComponent(packFileName + ".part")
    }

    static var isReady: Bool {
        guard let data = try? Data(contentsOf: markerURL),
              let obj = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any],
              let markerSHA = obj["sha256"] as? String,
              acceptsDigest(markerSHA)
        else { return false }
        let size = (try? FileManager.default
            .attributesOfItem(atPath: cachedTemplate.path))?[
                .size] as? NSNumber
        return (size?.intValue ?? 0) > 1_000_000
    }

    private static let urlKey = "androidcontainer.geekPackURL"
    private static let resumeSourceKey =
        "androidcontainer.geekResumeSource"
    static var downloadURLText: String {
        get {
            let saved = UserDefaults.standard
                .string(forKey: urlKey) ?? ""
            return saved.isEmpty
                ? UpdateSource.defaultGeekURL : saved
        }
        set {
            let trimmed = newValue.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if trimmed != downloadURLText { clearResume() }
            UserDefaults.standard.set(trimmed, forKey: urlKey)
        }
    }
    static func clearResume() {
        try? FileManager.default.removeItem(at: resumeDataURL)
        UserDefaults.standard.removeObject(
            forKey: resumeSourceKey)
    }
    static func noteResumeSource(_ url: URL?) {
        guard let url else { return }
        UserDefaults.standard.set(url.absoluteString,
                                  forKey: resumeSourceKey)
    }
    static func resumeData(for url: URL) -> Data? {
        guard let data = try? Data(contentsOf: resumeDataURL),
              !data.isEmpty else { return nil }
        let recorded = UserDefaults.standard.string(
            forKey: resumeSourceKey)
        if let recorded, recorded != url.absoluteString {
            clearResume()
            return nil
        }
        if recorded == nil { noteResumeSource(url) }
        return data
    }
    static var downloadURL: URL? {
        let text = downloadURLText
        guard let url = URL(string: text),
              url.scheme == "https" || url.scheme == "http"
        else { return nil }
        return url
    }

    static func installPack(at packURL: URL) throws {
        let fm = FileManager.default
        let digest = try RuntimePack.sha256Hex(of: packURL)
        guard acceptsDigest(digest) else {
            throw RuntimePack.PackError.hashMismatch
        }
        let staging = root.appendingPathComponent(
            "staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging,
                               withIntermediateDirectories: true)
        let count = try RuntimePack.extractPack(
            packURL, to: staging,
            allowedPrefixes: ["geek/"],
            allowedNames: ["geek-manifest.json"])
        let staged = staging.appendingPathComponent(
            "geek/ContainerTemplate")
        guard count > 0, fm.fileExists(atPath: staged.path)
        else {
            throw RuntimePack.PackError.badPack(
                T("缺极客模板"))
        }
        try fm.createDirectory(at: root,
                               withIntermediateDirectories: true)
        let old = root.appendingPathComponent(
            "old-\(UUID().uuidString)")
        var movedOld = false
        if fm.fileExists(atPath: cachedTemplate.path) {
            try fm.moveItem(at: cachedTemplate, to: old)
            movedOld = true
        }
        do {
            try fm.moveItem(at: staged, to: cachedTemplate)
            try fm.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: cachedTemplate.path)
        } catch {
            if movedOld {
                try? fm.moveItem(at: old, to: cachedTemplate)
            }
            throw error
        }
        if movedOld { try? fm.removeItem(at: old) }
        let marker: [String: Any] = [
            "version": PluginVersion.current,
            "sha256": digest,
            "stamp": ApkInstaller.geekTemplateStamp,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: marker, options: [.sortedKeys])
        try data.write(to: markerURL, options: .atomic)
        clearResume()
        NSLog("apkcontainer geekpack: ready=1 files=%d "
              + "src=0a894934", count)
    }
}
