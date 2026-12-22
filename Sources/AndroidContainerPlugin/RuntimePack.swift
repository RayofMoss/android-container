import Compression
import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// RuntimePack — single-body split download. The body ships
// without java-runtime and without template assets
// (libANGLE/cacert/shizuku); the shared runtime pack
// carries both for either edition. Download URL defaults
// to the GitHub Release asset (UpdateSource) and stays
// configurable, resumable download, sha256
// verification against the hash embedded below, per-file
// SHA256SUMS verification after unzip, cache reuse across
// installs/template updates/edition switches, and local
// pack import as the offline fallback. A pack that fails
// verification is never installed.
enum RuntimePack {
    static let packVersion = "1.0.1"
    static let packFileName =
        "AndroidContainerRunPack-1.0.1.acpack"
    // sha256 of the solid-LZMA pack built by
    // make-packs.py (manifest + xz stream, per-file
    // sha256 in the manifest). The zip build of the same
    // content is accepted as a fallback.
    static let expectedSHA256 =
        "59356e3d5c261f0e7abff9c1ad2da4e3ed2710b79499c9d80269048e961c3cc1"
    static let expectedBytes = 60679457
    static let fallbackZipSHA256 =
        "befdeaada1b5f44f50ac18db53e50a47295934a008f74bf411c69a02fa9a79fb"
    static let fallbackZipBytes = 77825031

    // Pack update acceptance: update check compares the
    // remote manifest hash against the installed pack and,
    // when the user taps download, records the remote
    // hash here so the newer pack verifies against the
    // manifest (cross-checked with the Release asset
    // digest) instead of only this body's embedded hash.
    private static let acceptedSHAKey =
        "androidcontainer.runtimeAcceptedSHA"
    private static let acceptedBytesKey =
        "androidcontainer.runtimeAcceptedBytes"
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
    /// Hash of the installed pack (zip fallback counts as
    /// the embedded pack), nil when none installed.
    static var installedSHA256: String? {
        guard let data = try? Data(contentsOf: markerURL),
              let obj = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any],
              let sha = obj["sha256"] as? String
        else { return nil }
        return sha == fallbackZipSHA256 ? expectedSHA256 : sha
    }
    /// Packs shipped by earlier bodies stay usable:
    /// updating only the body never invalidates an
    /// installed runtime pack (incremental update).
    static let legacyAcceptedSHA256: Set<String> = [
        "d3234620747a433ec5363b2c2e940d2f38889601561dcda366b3126503291e06",
    ]
    static func acceptsDigest(_ digest: String) -> Bool {
        digest == expectedSHA256
            || digest == fallbackZipSHA256
            || digest == acceptedSHA256
            || legacyAcceptedSHA256.contains(digest)
    }

    static var root: URL {
        PluginHome.directory
            .appendingPathComponent("Runtime", isDirectory: true)
    }
    static var cachedRuntime: URL {
        root.appendingPathComponent("java-runtime",
                                    isDirectory: true)
    }
    private static var markerURL: URL {
        root.appendingPathComponent("runtime.json")
    }
    static var resumeDataURL: URL {
        root.appendingPathComponent("download.resume")
    }
    static var partialURL: URL {
        root.appendingPathComponent(packFileName + ".part")
    }

    /// True when the bundled template already carries the
    /// runtime (geek edition).
    static var isBundled: Bool {
        guard let tpl = try? ApkInstaller.templateURL() else {
            return false
        }
        return FileManager.default.fileExists(
            atPath: tpl.appendingPathComponent(
                "java-runtime/back-guard-overlay.dex").path)
    }

    /// Cached runtime is usable only with a matching marker
    /// hash and the required overlay files present.
    static var isReady: Bool {
        if isBundled { return true }
        guard let data = try? Data(contentsOf: markerURL),
              let obj = try? JSONSerialization
                .jsonObject(with: data) as? [String: Any],
              let markerSHA = obj["sha256"] as? String,
              acceptsDigest(markerSHA)
        else { return false }
        let fm = FileManager.default
        return [
            "back-guard-overlay.dex",
            "gpu-count-overlay.dex",
            "husk-framework-core.dex",
            "SHA256SUMS.txt",
        ].allSatisfy {
            fm.fileExists(atPath: cachedRuntime
                .appendingPathComponent($0).path)
        }
    }

    /// java-runtime source for install/template update:
    /// bundled (geek) or verified cache (clean), else nil.
    static func runtimeSource() -> URL? {
        if let tpl = try? ApkInstaller.templateURL() {
            let bundled = tpl.appendingPathComponent(
                "java-runtime", isDirectory: true)
            if FileManager.default.fileExists(
                atPath: bundled.appendingPathComponent(
                    "back-guard-overlay.dex").path) {
                return bundled
            }
        }
        return isReady ? cachedRuntime : nil
    }

    /// Template asset (libANGLE/cacert/cacerts/shizuku):
    /// runtime-pack cache first, body template fallback
    /// (older bundled builds).
    static func assetSource(_ name: String) -> URL? {
        let cached = root.appendingPathComponent(
            "template-assets", isDirectory: true)
            .appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }
        if let tpl = try? ApkInstaller.templateURL() {
            let bundled = tpl.appendingPathComponent(name)
            if FileManager.default.fileExists(
                atPath: bundled.path) {
                return bundled
            }
        }
        return nil
    }

    /// Guest template binary for the selected edition:
    /// geek pack cache for geek, body (clean) template
    /// otherwise. Nil geek pack = not downloaded yet.
    static func templateBinarySource() -> URL? {
        if EditionStore.isGeekSelected {
            return GeekPack.isReady
                ? GeekPack.cachedTemplate : nil
        }
        guard let tpl = try? ApkInstaller.templateURL()
        else { return nil }
        let bin = tpl.appendingPathComponent(
            "ContainerTemplate")
        return FileManager.default.fileExists(
            atPath: bin.path) ? bin : nil
    }

    // Configurable download source; unset/empty means the
    // GitHub Release default so first-open can download
    // directly. A user-saved link always wins.
    private static let urlKey = "androidcontainer.runtimeURL"
    private static let resumeSourceKey =
        "androidcontainer.runtimeResumeSource"
    static var downloadURLText: String {
        get {
            let saved = UserDefaults.standard
                .string(forKey: urlKey) ?? ""
            return saved.isEmpty
                ? UpdateSource.defaultRuntimeURL : saved
        }
        set {
            let trimmed = newValue.trimmingCharacters(
                in: .whitespacesAndNewlines)
            // Changing the source invalidates resume data
            // from the old source: resuming it would keep
            // downloading from the old URL and ignore the
            // newly entered one.
            if trimmed != downloadURLText {
                clearResume()
            }
            UserDefaults.standard.set(trimmed, forKey: urlKey)
        }
    }

    /// Drop resume data and its recorded source together.
    static func clearResume() {
        try? FileManager.default.removeItem(
            at: resumeDataURL)
        UserDefaults.standard.removeObject(
            forKey: resumeSourceKey)
    }

    /// Record which URL the saved resume data belongs to.
    static func noteResumeSource(_ url: URL?) {
        guard let url else { return }
        UserDefaults.standard.set(
            url.absoluteString, forKey: resumeSourceKey)
    }

    /// Resume data is only usable for the source it was
    /// recorded from. Legacy resume data with no recorded
    /// source adopts the current source (the setter above
    /// clears it on any later source change).
    static func resumeData(for url: URL) -> Data? {
        guard let data = try? Data(
                contentsOf: resumeDataURL),
              !data.isEmpty
        else { return nil }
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

    enum PackError: Error, LocalizedError {
        case hashMismatch
        case badPack(String)
        case noSource

        var errorDescription: String? {
            switch self {
            case .hashMismatch:
                return T("运行包校验失败，未安装")
            case .badPack(let why):
                return T("运行包不对：") + why
            case .noSource:
                return T("未设置下载源，可填链接或导入运行包")
            }
        }
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20)
                ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Verify + unzip + per-file hash check + cache swap.
    /// Any failure leaves the previous cache untouched.
    static func installPack(at packURL: URL) throws {
        let fm = FileManager.default
        let digest = try sha256Hex(of: packURL)
        guard acceptsDigest(digest) else {
            throw PackError.hashMismatch
        }
        let staging = root.appendingPathComponent(
            "staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging,
                               withIntermediateDirectories: true)
        let count = try extractPack(
            packURL, to: staging,
            allowedPrefixes: ["java-runtime/",
                              "template-assets/"],
            allowedNames: ["runtime-manifest.json"])
        let stagedRuntime = staging.appendingPathComponent(
            "java-runtime", isDirectory: true)
        guard count > 0,
              fm.fileExists(atPath: stagedRuntime
                .appendingPathComponent("SHA256SUMS.txt").path)
        else {
            throw PackError.badPack(T("缺 java-runtime"))
        }
        try verifySums(in: stagedRuntime)
        let stagedAssets = staging.appendingPathComponent(
            "template-assets", isDirectory: true)
        guard fm.fileExists(atPath: stagedAssets
                .appendingPathComponent(
                    "libANGLE-shared.dylib").path)
        else {
            throw PackError.badPack(T("缺模板资产"))
        }
        try fm.createDirectory(at: root,
                               withIntermediateDirectories: true)
        let old = root.appendingPathComponent(
            "old-\(UUID().uuidString)", isDirectory: true)
        var movedOld = false
        if fm.fileExists(atPath: cachedRuntime.path) {
            try fm.moveItem(at: cachedRuntime, to: old)
            movedOld = true
        }
        do {
            try fm.moveItem(at: stagedRuntime,
                            to: cachedRuntime)
        } catch {
            if movedOld {
                try? fm.moveItem(at: old, to: cachedRuntime)
            }
            throw error
        }
        if movedOld { try? fm.removeItem(at: old) }
        // Template assets swap alongside the runtime.
        let assetsDest = root.appendingPathComponent(
            "template-assets", isDirectory: true)
        let assetsOld = root.appendingPathComponent(
            "assets-old-\(UUID().uuidString)",
            isDirectory: true)
        var movedAssets = false
        if fm.fileExists(atPath: assetsDest.path) {
            try? fm.moveItem(at: assetsDest, to: assetsOld)
            movedAssets = true
        }
        do {
            try fm.moveItem(at: stagedAssets, to: assetsDest)
        } catch {
            if movedAssets {
                try? fm.moveItem(at: assetsOld,
                                 to: assetsDest)
            }
            throw error
        }
        if movedAssets { try? fm.removeItem(at: assetsOld) }
        let marker: [String: Any] = [
            "version": packVersion,
            "sha256": digest,
            "stamp": ApkInstaller.currentTemplateStamp,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: marker, options: [.sortedKeys])
        try data.write(to: markerURL, options: .atomic)
        clearResume()
        NSLog("apkcontainer runtime: ready=1 files=%d src=0a894934",
              count)
    }

    private static func verifySums(in runtime: URL) throws {
        let sumsURL = runtime
            .appendingPathComponent("SHA256SUMS.txt")
        let text = try String(contentsOf: sumsURL,
                              encoding: .utf8)
        var checked = 0
        for line in text.split(separator: "\n") {
            let parts = line.split(
                separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            var rel = String(parts[1])
            if rel.hasPrefix("./") {
                rel = String(rel.dropFirst(2))
            }
            guard !rel.contains("..") else {
                throw PackError.badPack(rel)
            }
            let file = runtime.appendingPathComponent(rel)
            guard FileManager.default
                .fileExists(atPath: file.path),
                  try sha256Hex(of: file) == String(parts[0])
            else {
                throw PackError.badPack(rel)
            }
            checked += 1
        }
        guard checked >= 50 else {
            throw PackError.badPack("SHA256SUMS \(checked)")
        }
    }

    /// Pack extraction: solid-LZMA .acpack (magic
    /// ACPACK1 + JSON manifest + xz stream of concatenated
    /// file contents, per-file sha256 verified while
    /// streaming) or the zip fallback build.
    static func extractPack(_ packURL: URL, to root: URL,
                            allowedPrefixes: [String],
                            allowedNames: [String])
        throws -> Int {
        let handle = try FileHandle(forReadingFrom: packURL)
        let magic = handle.readData(ofLength: 8)
        try? handle.close()
        if magic == Data("ACPACK1\n".utf8) {
            return try extractACPack(
                packURL, to: root,
                allowedPrefixes: allowedPrefixes,
                allowedNames: allowedNames)
        }
        return try unzip(packURL, to: root,
                         allowedPrefixes: allowedPrefixes,
                         allowedNames: allowedNames)
    }

    private static func extractACPack(
        _ packURL: URL, to root: URL,
        allowedPrefixes: [String],
        allowedNames: [String]) throws -> Int {
        let fm = FileManager.default
        let handle = try FileHandle(forReadingFrom: packURL)
        defer { try? handle.close() }
        let header = handle.readData(ofLength: 12)
        guard header.count == 12,
              header.prefix(8) == Data("ACPACK1\n".utf8)
        else { throw PackError.badPack("magic") }
        let manifestLen = header[8..<12].reduce(0) {
            ($0 << 8) | Int($1)
        }
        guard manifestLen > 0, manifestLen < 4_000_000
        else { throw PackError.badPack("manifest") }
        let manifestData = handle.readData(
            ofLength: manifestLen)
        guard manifestData.count == manifestLen,
              let obj = try? JSONSerialization.jsonObject(
                  with: manifestData) as? [String: Any],
              let files = obj["files"] as? [[String: Any]],
              !files.isEmpty
        else { throw PackError.badPack("manifest") }
        struct Entry { let path: String; let size: Int
                       let sha: String }
        var entries: [Entry] = []
        for f in files {
            guard let path = f["path"] as? String,
                  let size = (f["size"] as? NSNumber)?.intValue,
                  let sha = f["sha256"] as? String,
                  size >= 0,
                  allowedNames.contains(path)
                    || allowedPrefixes.contains(where: {
                        path.hasPrefix($0)
                    }),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/").contains("..")
            else { throw PackError.badPack("manifest") }
            entries.append(Entry(path: path, size: size,
                                 sha: sha))
        }
        // Stream-decode the xz payload, splitting output
        // into manifest files and verifying each sha256.
        var dummy: UInt8 = 0
        var stream = compression_stream(
            dst_ptr: &dummy, dst_size: 0,
            src_ptr: UnsafePointer(&dummy),
            src_size: 0, state: nil)
        let initStatus = compression_stream_init(
            &stream, COMPRESSION_STREAM_DECODE,
            COMPRESSION_LZMA)
        guard initStatus == COMPRESSION_STATUS_OK else {
            throw PackError.badPack("lzma-init")
        }
        defer { compression_stream_destroy(&stream) }
        let srcChunk = 1 << 20
        let dstChunk = 1 << 20
        var dstBuffer = [UInt8](repeating: 0, count: dstChunk)
        var entryIndex = 0
        var remaining = entries[0].size
        var outHandle: FileHandle?
        var hasher = SHA256()
        func openEntry() throws {
            let entry = entries[entryIndex]
            let dest = root.appendingPathComponent(entry.path)
            try fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            fm.createFile(atPath: dest.path, contents: nil)
            outHandle = try FileHandle(forWritingTo: dest)
            remaining = entry.size
            hasher = SHA256()
        }
        func closeEntry() throws {
            try? outHandle?.close()
            outHandle = nil
            let digest = hasher.finalize()
                .map { String(format: "%02x", $0) }.joined()
            guard digest == entries[entryIndex].sha else {
                throw PackError.badPack(
                    entries[entryIndex].path)
            }
            entryIndex += 1
        }
        try openEntry()
        var srcData = handle.readData(ofLength: srcChunk)
        var finished = false
        while !finished {
            if stream.src_size == 0 {
                if srcData.isEmpty {
                    srcData = handle.readData(
                        ofLength: srcChunk)
                }
                if srcData.isEmpty {
                    break
                }
            }
            var status = COMPRESSION_STATUS_OK
            srcData.withUnsafeBytes { srcRaw in
                dstBuffer.withUnsafeMutableBytes { dstRaw in
                    stream.src_ptr = srcRaw.baseAddress!
                        .assumingMemoryBound(to: UInt8.self)
                    stream.src_size = srcData.count
                    stream.dst_ptr = dstRaw.baseAddress!
                        .assumingMemoryBound(to: UInt8.self)
                    stream.dst_size = dstChunk
                    status = compression_stream_process(
                        &stream, 0)
                }
            }
            let produced = dstChunk - stream.dst_size
            let consumed = srcData.count - stream.src_size
            srcData = consumed >= srcData.count
                ? Data() : srcData.dropFirst(consumed)
            var offset = 0
            while offset < produced {
                if entryIndex >= entries.count {
                    throw PackError.badPack("overflow")
                }
                if remaining == 0 {
                    try closeEntry()
                    if entryIndex < entries.count {
                        try openEntry()
                    }
                    continue
                }
                let take = min(remaining, produced - offset)
                let slice = Data(
                    dstBuffer[offset..<(offset + take)])
                outHandle?.write(slice)
                hasher.update(data: slice)
                remaining -= take
                offset += take
            }
            if status == COMPRESSION_STATUS_END {
                finished = true
            } else if status != COMPRESSION_STATUS_OK {
                throw PackError.badPack("lzma")
            } else if produced == 0 && consumed == 0 {
                break
            }
        }
        while entryIndex < entries.count {
            if remaining != 0 {
                throw PackError.badPack(
                    entries[entryIndex].path)
            }
            try closeEntry()
            if entryIndex < entries.count {
                try openEntry()
            }
        }
        NSLog("apkcontainer pack: extract=lzma files=%d "
              + "src=0a894934", entries.count)
        return entries.count
    }

    /// Local-header zip reader (store/deflate), path
    /// traversal rejected; only allow-listed entries are
    /// accepted.
    static func unzip(_ zipURL: URL, to root: URL,
                      allowedPrefixes: [String],
                      allowedNames: [String]) throws -> Int {
        let data = try Data(contentsOf: zipURL)
        let fm = FileManager.default
        var pos = 0
        var count = 0
        while pos + 30 <= data.count {
            let sig = data.runtimeLE32(pos)
            if sig == 0x02014b50 || sig == 0x06054b50 { break }
            guard sig == 0x04034b50 else {
                throw PackError.badPack("zip")
            }
            let method = data.runtimeLE16(pos + 8)
            let compSize = Int(data.runtimeLE32(pos + 18))
            let nameLen = Int(data.runtimeLE16(pos + 26))
            let extraLen = Int(data.runtimeLE16(pos + 28))
            let nameStart = pos + 30
            guard compSize >= 0,
                  nameStart + nameLen + extraLen + compSize
                    <= data.count
            else { throw PackError.badPack("zip") }
            let name = String(
                data: data[nameStart..<(nameStart + nameLen)],
                encoding: .utf8) ?? ""
            let bodyStart = nameStart + nameLen + extraLen
            let body = data[bodyStart..<(bodyStart + compSize)]
            pos = bodyStart + compSize
            if name.hasSuffix("/") { continue }
            guard allowedNames.contains(name)
                    || allowedPrefixes.contains(where: {
                        name.hasPrefix($0)
                    }),
                  !name.hasPrefix("/"),
                  !name.split(separator: "/").contains("..")
            else { throw PackError.badPack(name) }
            let plain: Data?
            if method == 0 {
                plain = Data(body)
            } else if method == 8 {
                plain = inflate(Data(body))
            } else {
                plain = nil
            }
            guard let plain else {
                throw PackError.badPack(name)
            }
            let dest = root.appendingPathComponent(name)
            try fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try plain.write(to: dest, options: .atomic)
            count += 1
        }
        return count
    }

    private static func inflate(_ data: Data) -> Data? {
        var out = Data()
        let chunk = 1 << 20
        let dstBase = UnsafeMutablePointer<UInt8>
            .allocate(capacity: chunk)
        var stream = compression_stream(
            dst_ptr: dstBase,
            dst_size: chunk,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0, state: nil)
        defer { dstBase.deallocate() }
        guard compression_stream_init(
            &stream, COMPRESSION_STREAM_DECODE,
            COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { return nil }
        defer { compression_stream_destroy(&stream) }
        return data.withUnsafeBytes {
            (raw: UnsafeRawBufferPointer) -> Data? in
            guard let base = raw.baseAddress else { return nil }
            stream.src_ptr = base
                .assumingMemoryBound(to: UInt8.self)
            stream.src_size = data.count
            while true {
                // process() advances dst_ptr; always reset
                // it to the buffer base and append from the
                // base, never from the advanced pointer.
                stream.dst_ptr = dstBase
                stream.dst_size = chunk
                let status = compression_stream_process(
                    &stream,
                    Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.dst_size
                out.append(dstBase, count: produced)
                if status == COMPRESSION_STATUS_END {
                    return out
                }
                if status != COMPRESSION_STATUS_OK { return nil }
                if produced == 0 && stream.src_size == 0 {
                    return nil
                }
            }
        }
    }
}

extension Data {
    func runtimeLE16(_ at: Int) -> UInt16 {
        UInt16(self[at]) | (UInt16(self[at + 1]) << 8)
    }
    func runtimeLE32(_ at: Int) -> UInt32 {
        UInt32(self[at]) | (UInt32(self[at + 1]) << 8)
            | (UInt32(self[at + 2]) << 16)
            | (UInt32(self[at + 3]) << 24)
    }
}

/// Resumable downloader with progress, one instance per
/// pack (shared runtime / geek feature pack). Pause/error
/// keeps resume data; completion verifies before
/// installing. Default link is the GitHub Release asset,
/// user-configurable, local import is the offline fallback.
@MainActor
final class RuntimePackManager: NSObject, ObservableObject,
    URLSessionDownloadDelegate {
    enum Kind { case runtime, geek }
    static let shared = RuntimePackManager(kind: .runtime)
    static let geek = RuntimePackManager(kind: .geek)

    nonisolated let kind: Kind
    init(kind: Kind) { self.kind = kind }

    enum State: Equatable {
        case idle
        case downloading(Double)
        case verifying
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .idle {
        didSet {
            if case .failed = state {
                GuideLog.write(
                    step: kind == .runtime
                        ? "runpack" : "geekpack",
                    result: "fail", reason: "pack")
            }
        }
    }
    private var task: URLSessionDownloadTask?
    private lazy var session: URLSession = {
        URLSession(configuration: .default, delegate: self,
                   delegateQueue: nil)
    }()

    var packReady: Bool {
        kind == .runtime ? RuntimePack.isReady
                         : GeekPack.isReady
    }
    private var downloadURL: URL? {
        kind == .runtime ? RuntimePack.downloadURL
                         : GeekPack.downloadURL
    }
    private nonisolated var expectedBytes: Int {
        kind == .runtime
            ? RuntimePack.effectiveExpectedBytes
            : GeekPack.effectiveExpectedBytes
    }
    private nonisolated var partialURL: URL {
        kind == .runtime ? RuntimePack.partialURL
                         : GeekPack.partialURL
    }
    private nonisolated var resumeDataURL: URL {
        kind == .runtime ? RuntimePack.resumeDataURL
                         : GeekPack.resumeDataURL
    }
    private func resumeData(for url: URL) -> Data? {
        kind == .runtime ? RuntimePack.resumeData(for: url)
                         : GeekPack.resumeData(for: url)
    }
    private nonisolated func noteResumeSource(_ url: URL?) {
        if kind == .runtime {
            RuntimePack.noteResumeSource(url)
        } else {
            GeekPack.noteResumeSource(url)
        }
    }
    private nonisolated func clearResume() {
        if kind == .runtime {
            RuntimePack.clearResume()
        } else {
            GeekPack.clearResume()
        }
    }
    private nonisolated func installPack(at url: URL) throws {
        if kind == .runtime {
            try RuntimePack.installPack(at: url)
        } else {
            try GeekPack.installPack(at: url)
        }
    }

    func refresh() {
        if packReady { state = .ready }
    }

    /// forceUpdate: download a newer pack even though the
    /// installed one is ready (update check pack update).
    func start(forceUpdate: Bool = false) {
        if packReady, !forceUpdate {
            state = .ready
            return
        }
        if case .downloading = state { return }
        guard let url = downloadURL else {
            state = .failed(
                RuntimePack.PackError.noSource
                    .errorDescription ?? "")
            return
        }
        try? FileManager.default.createDirectory(
            at: partialURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        state = .downloading(0)
        if let resume = resumeData(for: url) {
            task = session.downloadTask(withResumeData: resume)
        } else {
            task = session.downloadTask(with: url)
        }
        task?.resume()
        NSLog("apkcontainer pack: download=start kind=%@ "
              + "src=0a894934",
              kind == .runtime ? "runtime" : "geek")
        GuideLog.write(
            step: kind == .runtime ? "runpack" : "geekpack",
            result: "download")
    }

    func pause() {
        let source = task?.originalRequest?.url
        task?.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            if let data {
                try? data.write(to: self.resumeDataURL,
                                options: .atomic)
                self.noteResumeSource(source)
            }
            Task { @MainActor in
                self.state = .idle
                self.task = nil
            }
        })
    }

    func importPack(at url: URL) {
        GuideLog.write(
            step: kind == .runtime ? "runpack" : "geekpack",
            result: "import")
        state = .verifying
        Task.detached(priority: .userInitiated) {
            do {
                let scoped = url
                    .startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                try self.installPack(at: url)
                await MainActor.run {
                    self.state = .ready
                    GuideLog.write(
                        step: EditionStore.shared.guideStep,
                        result: EditionStore.shared.isReady
                            ? "ready" : "pack-ready")
                }
            } catch {
                await MainActor.run {
                    self.state = .failed(ErrorZh.map(
                        error,
                        fallback: T("运行包校验失败，未安装")))
                }
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : Int64(expectedBytes)
        let progress = min(
            1, Double(totalBytesWritten) / Double(max(1, total)))
        Task { @MainActor in
            if case .downloading = self.state {
                self.state = .downloading(progress)
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(
            at: partialURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? fm.removeItem(at: partialURL)
        do {
            try fm.moveItem(at: location, to: partialURL)
        } catch {
            Task { @MainActor in
                self.state = .failed(
                    T("下载失败，可重试（断点续传）"))
                self.task = nil
            }
            return
        }
        Task { @MainActor in
            self.state = .verifying
            self.task = nil
        }
        Task.detached(priority: .userInitiated) {
            do {
                try self.installPack(at: self.partialURL)
                try? FileManager.default.removeItem(
                    at: self.partialURL)
                await MainActor.run {
                    self.state = .ready
                    GuideLog.write(
                        step: EditionStore.shared.guideStep,
                        result: EditionStore.shared.isReady
                            ? "ready" : "pack-ready")
                }
            } catch {
                try? FileManager.default.removeItem(
                    at: self.partialURL)
                self.clearResume()
                await MainActor.run {
                    self.state = .failed(ErrorZh.map(
                        error,
                        fallback: T("运行包校验失败，未安装")))
                }
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?) {
        guard let error else { return }
        let ns = error as NSError
        if let resume = ns.userInfo[
            NSURLSessionDownloadTaskResumeData] as? Data {
            try? FileManager.default.createDirectory(
                at: resumeDataURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? resume.write(to: resumeDataURL,
                              options: .atomic)
            noteResumeSource(task.originalRequest?.url)
        }
        let offline = ns.code == NSURLErrorNotConnectedToInternet
            || ns.code == NSURLErrorNetworkConnectionLost
            || ns.code == NSURLErrorTimedOut
        Task { @MainActor in
            if ns.code == NSURLErrorCancelled {
                if case .downloading = self.state {
                    self.state = .idle
                }
            } else {
                self.state = .failed(offline
                    ? T("没网，联网后可继续下载（断点续传）")
                    : T("下载失败，可重试（断点续传）"))
            }
            self.task = nil
        }
    }
}

/// One pack download/import section (runtime or geek).
struct PackSectionView: View {
    @ObservedObject var manager: RuntimePackManager
    let title: String
    let sizeText: String
    @State private var urlText: String
    @State private var showImporter = false
    private let saveURL: (String) -> Void
    private let fileName: String

    init(manager: RuntimePackManager, title: String,
         sizeText: String, fileName: String,
         initialURL: String,
         saveURL: @escaping (String) -> Void) {
        self.manager = manager
        self.title = title
        self.sizeText = sizeText
        self.fileName = fileName
        self.saveURL = saveURL
        _urlText = State(initialValue: initialURL)
    }

    var body: some View {
        Section(title) {
            switch manager.state {
            case .ready:
                Label(T("已就绪"),
                      systemImage: "checkmark.circle")
            case .downloading(let progress):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress)
                    Text(T("正在下载 ") + sizeText
                         + " \(Int(progress * 100))%")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button(T("暂停")) { manager.pause() }
            case .verifying:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(T("正在校验…"))
                }
            case .failed(let message):
                Text(message).foregroundStyle(.red)
            case .idle:
                Text(sizeText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            TextField("https://…/\(fileName)", text: $urlText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button(T("保存并下载")) {
                saveURL(urlText)
                manager.start()
            }
            .disabled(urlText.isEmpty)
            Button(T("导入包文件")) { showImporter = true }
        }
        .onAppear { manager.refresh() }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [UTType(filenameExtension: "acpack") ?? .data, .zip]) { result in
            if case .success(let url) = result {
                manager.importPack(at: url)
            }
        }
    }
}

/// First-open edition choice + switch entry. Clean needs
/// the shared runtime only; geek adds the geek pack.
/// Switching keeps apps and data (template updates in
/// place). Default links point at the GitHub Release;
/// a custom link or local import also works.
struct EditionPackView: View {
    /// Embedded = the guide surface itself (not a sheet):
    /// no dismiss button, features appear behind it only
    /// once packs verify ready.
    var embedded = false
    @ObservedObject private var store = EditionStore.shared
    @ObservedObject private var runtimeManager =
        RuntimePackManager.shared
    @ObservedObject private var geekManager =
        RuntimePackManager.geek
    @Environment(\.dismiss) private var dismiss

    private var runtimeSize: String {
        let mb = Double(RuntimePack.expectedBytes)
            / 1_000_000
        return String(format: T("约 %.0f MB"), mb)
    }
    private var geekSize: String {
        let mb = Double(GeekPack.expectedBytes) / 1_000_000
        return String(format: T("约 %.1f MB"), mb)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(T("选择版本")) {
                    Button {
                        store.choose(.clean)
                        if embedded && !RuntimePack.isReady {
                            runtimeManager.start()
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading,
                                   spacing: 2) {
                                Text(T("纯净版"))
                                Text(T("下载运行包 ")
                                     + runtimeSize)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if store.edition == .clean {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Button {
                        store.choose(.geek)
                        if embedded {
                            if !RuntimePack.isReady {
                                runtimeManager.start()
                            }
                            if !GeekPack.isReady {
                                geekManager.start()
                            }
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading,
                                   spacing: 2) {
                                Text(T("极客版"))
                                Text(T("运行包 + 修改器/ADB ")
                                     + geekSize)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if store.edition == .geek {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Text(T("切换保应用和数据"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if embedded {
                        Text(T("已装应用和数据保留，导入后恢复"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if store.isChosen {
                    PackSectionView(
                        manager: .shared,
                        title: T("运行包"),
                        sizeText: runtimeSize,
                        fileName: RuntimePack.packFileName,
                        initialURL:
                            RuntimePack.downloadURLText) {
                        RuntimePack.downloadURLText = $0
                    }
                    if store.isGeek {
                        PackSectionView(
                            manager: .geek,
                            title: T("极客包"),
                            sizeText: geekSize,
                            fileName: GeekPack.packFileName,
                            initialURL:
                                GeekPack.downloadURLText) {
                            GeekPack.downloadURLText = $0
                        }
                    }
                    if store.isReady {
                        Section {
                            Label(T("已就绪"),
                                  systemImage:
                                    "checkmark.circle")
                        }
                    }
                }
            }
            .navigationTitle(T("版本"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(
                        placement: .confirmationAction) {
                        Button(T("好")) { dismiss() }
                    }
                }
            }
        }
    }
}
