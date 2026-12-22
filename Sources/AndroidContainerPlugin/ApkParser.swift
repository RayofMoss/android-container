import Foundation
import CryptoKit
import HuskEngine

// ApkParser — 4.0.0 新写：APK 解析薄层。
//
// 上游 Husk 里没有 apk_info / apk_version / apk_icon 这三个符号（它们只在
// 旧插件树的自带引擎里出现）；这里按任务要求以同名语义新写三个入口，
// 底下调的是上游真正的引擎：
//   - husk_tl_scan（APK 总览：verdict/ABI/dex/arm64 库）
//   - husk_tl_read_entry（取 AndroidManifest.xml / resources.arsc / 图标）
//   - ApkMetadata（上游 Swift：AXML + resources.arsc 解析，见同目录文件）
// 不读、不抄旧版的解析代码。

/// 一个 APK 解析后的全部信息。
struct ApkInfo {
    let packageName: String
    let versionCode: Int?
    let versionName: String?
    let label: String
    /// 图标位图字节（PNG/WebP/JPG），无图标为 nil。
    let iconData: Data?
    /// 图标在 APK 内的路径（调试用）。
    let iconEntry: String?
    /// arm64 .so 文件名（AOT 转换对象）。
    let arm64Libs: [String]
    let abis: [String]
    let dexCount: Int
    let verdict: String
    let summary: String
    let apkURL: URL
    /// W43 compat: split package / GMS / minSdk (framework is 34).
    let isSplit: Bool
    let hasGms: Bool
    let minSdk: Int?
    /// w71: targetSdk + signing-cert fingerprint (nil = unreadable).
    let targetSdk: Int?
    let signerFingerprint: String?
    /// android:appCategory (nil = undefined/unreadable).
    let appCategory: Int?
    /// One-line compat warnings (empty = none known). Install
    /// still allowed except a lone split, handled by caller.
    var compatWarnings: [String] {
        var out: [String] = []
        if isSplit { out.append(T("这是分包，要和主包一起选")) }
        if !abis.isEmpty && arm64Libs.isEmpty {
            out.append(T("没有 arm64 原生库（只有 ")
                + "\(abis.joined(separator: "、"))" + T("），可能打不开"))
        }
        if dexCount == 0 && !isSplit {
            out.append(T("没有代码（dex），可能打不开"))
        }
        // w71: shim+AOT integrated; engine apps are 部分 (render
        // shims incomplete), never promised to run. Mono/Xamarin
        // stays unsupported.
        switch engineKind {
        case "unity-il2cpp":
            out.append(T("Unity 应用，部分兼容，画面可能不全"))
        case "unity-mono", "xamarin":
            out.append(T("Mono/Xamarin 应用，不支持"))
        case "flutter":
            out.append(T("Flutter 应用，部分兼容，画面可能不全"))
        case "godot":
            out.append(T("Godot 应用，部分兼容，画面可能不全"))
        case "cocos":
            out.append(T("cocos 应用，部分兼容，画面可能不全"))
        case "react-native":
            out.append(T("React Native 应用，部分兼容"))
        case "unreal":
            out.append(T("Unreal 应用，部分兼容，画面可能不全"))
        default:
            break
        }
        if hasGms { out.append(T("含谷歌服务，相关功能可能用不了")) }
        if let minSdk, minSdk > 34 { out.append(T("需要安卓 ") + "\(minSdk)" + T("，这里是 34")) }
        if let targetSdk, targetSdk > 37 {
            out.append(T("面向安卓 ") + "\(targetSdk)" + T("，这里是 37，新功能可能用不了"))
        }
        if let targetSdk, targetSdk < 23 {
            out.append(T("很旧的应用，可能打不开"))
        }
        return out
    }

    /// w71 engine classification from arm64 library names
    /// (probe口径). IL2CPP wins over Mono when both ship.
    var engineKind: String {
        let libs = Set(arm64Libs)
        if libs.contains("libil2cpp.so") { return "unity-il2cpp" }
        if libs.contains("libmonodroid.so")
            || libs.contains(where: { $0.hasPrefix("libxamarin") }) {
            return "xamarin"
        }
        if libs.contains("libmono.so")
            || libs.contains("libmonobdwgc-2.0.so") {
            return "unity-mono"
        }
        if libs.contains("libflutter.so") { return "flutter" }
        if libs.contains("libgodot_android.so") { return "godot" }
        if libs.contains("libcocos2dcpp.so")
            || libs.contains("libcocos2djs.so") { return "cocos" }
        if libs.contains("libUE4.so") || libs.contains("libUnreal.so") {
            return "unreal"
        }
        if libs.contains("libhermes.so")
            || libs.contains("libreactnativejni.so") {
            return "react-native"
        }
        if libs.contains("libunity.so") { return "unity-il2cpp" }
        return arm64Libs.isEmpty ? "java" : "native"
    }

    /// 部分封顶：渲染垫片未补全前不判能跑；Mono/Xamarin 不行。
    var engineGrade: String {
        switch engineKind {
        case "unity-mono", "xamarin": return "不支持"
        case "java": return hasGms ? "部分" : "基线"
        case "native": return "部分"
        default: return "部分"
        }
    }
}

enum ApkParserError: Error, LocalizedError {
    case notAnApk(String)
    case noManifest
    case noPackageName
    case unreadableEntry(String)

    var errorDescription: String? {
        switch self {
        case .notAnApk(let name): return T("不是有效的 APK：") + "\(name)"
        case .noManifest: return T("APK 里没有 AndroidManifest.xml")
        case .noPackageName: return T("读不到 APK 的包名")
        case .unreadableEntry(let name): return T("读不到 APK 内的文件：") + "\(name)"
        }
    }
}

enum ApkParser {
    /// apk_info：APK 全部信息（包名、版本、名、图标、ABI、库）。
    static func apkInfo(apkURL: URL) throws -> ApkInfo {
        guard apkURL.pathExtension.lowercased() == "apk" else {
            throw ApkParserError.notAnApk(apkURL.lastPathComponent)
        }
        guard let manifest = readEntry(apkURL: apkURL, name: "AndroidManifest.xml", limit: 16 << 20) else {
            throw ApkParserError.noManifest
        }
        let resources = readEntry(apkURL: apkURL, name: "resources.arsc", limit: 64 << 20) ?? Data()
        guard let package = ApkMetadata.packageName(manifest) else {
            throw ApkParserError.noPackageName
        }
        let meta = ApkMetadata.read(manifest: manifest, resources: resources)
        let label = meta.label ?? package
        // 图标：round 与普通两个候选依次试，adaptive XML
        // 合成前/背景、vector 渲染、webp/png 位图都走
        // IconExtract，产出可解码图片；清单路径全失败时
        // 再扫 zip 里的 launcher 图标兜底。绝不把 XML
        // 字节当图标（Mihon 前景 vector 时旧路径正是如此，
        // 主页只剩机器人占位）。
        var iconData: Data?
        var iconEntry: String?
        let readIcon: (String) -> Data? = { name in
            readEntry(apkURL: apkURL, name: name,
                      limit: 8 << 20)
        }
        for entry in meta.iconEntries where iconData == nil {
            iconData = IconExtract.resolve(
                entry: entry, apkURL: apkURL,
                resources: resources, read: readIcon)
            if iconData != nil { iconEntry = entry }
        }
        if iconData == nil {
            for entry in zipIconCandidates(apkURL: apkURL)
            where iconData == nil {
                iconData = IconExtract.resolve(
                    entry: entry, apkURL: apkURL,
                    resources: resources, read: readIcon)
                if iconData != nil { iconEntry = entry }
            }
        }
        if iconData != nil {
            NSLog("apkcontainer icon: entry=%@ bytes=%d "
                  + "src=0a894934",
                  iconEntry ?? "none", iconData!.count)
        } else {
            NSLog("apkcontainer icon: entry=none bytes=0 "
                  + "src=0a894934")
        }

        let scan = scanJson(apkURL: apkURL)
        // W6：arm64 库清单直接读 APK 中央目录（lib/arm64-v8a/ 与
        // lib/arm64/，与 husk_aot_prepare 的两条前缀一致）；scan 的 ABI
        // 表只有 arm64-v8a，没有 lib/arm64/，只作读 zip 失败时的后备。
        var libs = zipArm64Libs(apkURL: apkURL)
        if libs.isEmpty {
            libs = (scan["libraries"] as? [[String: Any]] ?? [])
                .filter { ($0["abi"] as? String) == "arm64-v8a" }
                .compactMap { $0["name"] as? String }
        }
        return ApkInfo(
            packageName: package,
            versionCode: ApkMetadata.versionCode(manifest),
            versionName: ApkMetadata.versionName(manifest),
            label: label,
            iconData: iconData,
            iconEntry: iconEntry,
            arm64Libs: libs,
            abis: scan["abis"] as? [String] ?? [],
            dexCount: scan["dexCount"] as? Int ?? 0,
            verdict: scan["verdict"] as? String ?? "",
            summary: scan["summary"] as? String ?? "",
            apkURL: apkURL,
            isSplit: ApkMetadata.isSplit(manifest) ?? false,
            hasGms: ApkMetadata.hasMetaData(
                manifest, name: "com.google.android.gms.version"),
            minSdk: ApkMetadata.minSdkVersion(manifest),
            targetSdk: ApkMetadata.targetSdkVersion(manifest),
            signerFingerprint: signingFingerprint(apkURL: apkURL),
            appCategory: ApkMetadata.appCategory(manifest)
        )
    }

    /// W6：直接读 APK 中央目录，列出 lib/arm64-v8a/ 与 lib/arm64/ 下的
    /// .so 文件名（去重、排序；安装器 AOT 校验用）。
    /// 与 husk_aot_prepare 的取库规则一致：两条前缀、只要根目录的 .so、
    /// 不含子目录。读不出中央目录时返回空（调用方用 scan 后备）。
    static func zipArm64Libs(apkURL: URL) -> [String] {
        var z = tl_zip()
        var errBuf = [CChar](repeating: 0, count: 256)
        let ok = apkURL.path.withCString { cPath in
            tl_zip_open(&z, cPath, &errBuf, errBuf.count)
        }
        guard ok, let entries = z.entries else { return [] }
        defer { tl_zip_close(&z) }
        var names: [String] = []
        for i in 0..<Int(z.count) {
            guard let cName = entries.advanced(by: i).pointee.name else { continue }
            let parts = String(cString: cName).split(separator: "/")
            guard parts.count == 3, parts[0] == "lib",
                  parts[1] == "arm64-v8a" || parts[1] == "arm64",
                  parts[2].hasSuffix(".so") else { continue }
            names.append(String(parts[2]))
        }
        return Array(Set(names)).sorted()
    }

    /// 清单图标全失败时的兜底：zip 里 launcher 命名
    /// 的图标文件，高密度优先，adaptive XML 次之。
    static func zipIconCandidates(apkURL: URL) -> [String] {
        var z = tl_zip()
        var errBuf = [CChar](repeating: 0, count: 256)
        let ok = apkURL.path.withCString { cPath in
            tl_zip_open(&z, cPath, &errBuf, errBuf.count)
        }
        guard ok, let entries = z.entries else { return [] }
        defer { tl_zip_close(&z) }
        var scored: [(Int, String)] = []
        for i in 0..<Int(z.count) {
            guard let cName = entries.advanced(by: i)
                .pointee.name else { continue }
            let name = String(cString: cName)
            let lower = name.lowercased()
            guard lower.hasPrefix("res/") else { continue }
            let file = (lower as NSString).lastPathComponent
            let isLauncher = file.hasPrefix("ic_launcher")
                || file.hasPrefix("ic_app_icon")
                || file == "icon.png" || file == "icon.webp"
            guard isLauncher else { continue }
            var score = 0
            if lower.contains("xxxhdpi") { score += 50 }
            else if lower.contains("xxhdpi") { score += 40 }
            else if lower.contains("xhdpi") { score += 30 }
            else if lower.contains("hdpi") { score += 20 }
            else if lower.contains("anydpi") { score += 10 }
            if file.hasSuffix(".webp")
                || file.hasSuffix(".png") { score += 5 }
            if file.contains("foreground") { score -= 3 }
            if file.contains("background") { score -= 6 }
            if file.contains("monochrome") { score -= 9 }
            scored.append((score, name))
        }
        return scored.sorted { $0.0 > $1.0 }
            .prefix(12).map { $0.1 }
    }

    /// apk_version：版本（code 与显示名）。
    static func apkVersion(apkURL: URL) throws -> (versionCode: Int?, versionName: String?) {
        guard let manifest = readEntry(apkURL: apkURL, name: "AndroidManifest.xml", limit: 16 << 20) else {
            throw ApkParserError.noManifest
        }
        return (ApkMetadata.versionCode(manifest), ApkMetadata.versionName(manifest))
    }

    /// apk_icon：图标位图字节，无图标为 nil。
    static func apkIcon(apkURL: URL) throws -> Data? {
        try apkInfo(apkURL: apkURL).iconData
    }

    /// w71: pick splits for this device — drop config splits
    /// that carry only other-ABI native libs (armeabi/x86/…);
    /// keep arm64, language, density and feature splits
    /// (no native libs). Installing every ABI split wastes
    /// space and AOT-verifies libs that can never load.
    static func selectSplits(_ splits: [ApkInfo]) -> [ApkInfo] {
        splits.filter { s in
            s.abis.isEmpty || !s.arm64Libs.isEmpty
                || s.abis.contains("arm64-v8a")
        }
    }

    /// w71: signing-cert fingerprint = SHA-256 of the first
    /// signer certificate (APK signing block v2/v3, else the
    /// v1 META-INF cert file). nil when unreadable — callers
    /// then skip the signature-mismatch intercept rather than
    /// blocking a legitimate update.
    static func signingFingerprint(apkURL: URL) -> String? {
        if let cert = signingBlockCert(apkURL: apkURL) {
            return SHA256.hash(data: cert)
                .map { String(format: "%02x", $0) }.joined()
        }
        var z = tl_zip()
        var errBuf = [CChar](repeating: 0, count: 256)
        let ok = apkURL.path.withCString { cPath in
            tl_zip_open(&z, cPath, &errBuf, errBuf.count)
        }
        guard ok, let entries = z.entries else { return nil }
        defer { tl_zip_close(&z) }
        for i in 0..<Int(z.count) {
            guard let cName = entries.advanced(by: i).pointee.name
            else { continue }
            let name = String(cString: cName)
            let up = name.uppercased()
            if up.hasPrefix("META-INF/")
                && (up.hasSuffix(".RSA") || up.hasSuffix(".DSA")
                    || up.hasSuffix(".EC")),
               let data = readEntry(apkURL: apkURL, name: name,
                                    limit: 1 << 20) {
                return SHA256.hash(data: data)
                    .map { String(format: "%02x", $0) }.joined()
            }
        }
        return nil
    }

    /// First signer cert DER from the APK signing block.
    private static func signingBlockCert(apkURL: URL) -> Data? {
        guard let fh = try? FileHandle(forReadingFrom: apkURL)
        else { return nil }
        defer { try? fh.close() }
        guard let fileSize = try? fh.seekToEnd(), fileSize > 22
        else { return nil }
        // EOCD: last <=64KiB+22, signature PK\x05\x06.
        let tailLen = min(fileSize, 65557)
        try? fh.seek(toOffset: fileSize - tailLen)
        guard let tail = try? fh.read(upToCount: Int(tailLen)),
              tail.count == Int(tailLen) else { return nil }
        var cdOffset: UInt64?
        var i = tail.count - 22
        while i >= 0 {
            if tail[i] == 0x50, tail[i + 1] == 0x4B,
               tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
                cdOffset = UInt64(tail.u32(at: i + 16))
                break
            }
            i -= 1
        }
        guard let cd = cdOffset, cd >= 32 else { return nil }
        // Footer: u64 block size + 16-byte magic.
        try? fh.seek(toOffset: cd - 24)
        guard let footer = try? fh.read(upToCount: 24),
              footer.count == 24,
              String(bytes: footer[8..<24], encoding: .ascii)
                == "APK Sig Block 42" else { return nil }
        let blockSize = footer.u64(at: 0)
        guard blockSize >= 24, blockSize <= 16 << 20,
              cd >= blockSize + 8 else { return nil }
        let start = cd - blockSize - 8
        try? fh.seek(toOffset: start)
        guard let block = try? fh.read(
            upToCount: Int(blockSize) + 8),
            block.count == Int(blockSize) + 8 else { return nil }
        // Pairs between the leading u64 size and the footer.
        var off = 8
        let end = block.count - 24
        while off + 12 <= end {
            let len = Int(block.u64(at: off))
            let id = block.u32(at: off + 8)
            guard len >= 4, off + 8 + len <= end else { return nil }
            if id == 0x7109871a || id == 0xf05368c0
                || id == 0x1b93ad61 {
                let v = block.subdata(
                    in: (off + 12)..<(off + 8 + len))
                if let cert = firstCert(v2Value: v) { return cert }
            }
            off += 8 + len
        }
        return nil
    }

    /// v2/v3 value: signers seq; signer: signed-data seq;
    /// signed-data: digests seq, certificates seq (DER each).
    private static func firstCert(v2Value v: Data) -> Data? {
        func seq(_ d: Data, _ at: Int) -> (Data, Int)? {
            guard at + 4 <= d.count else { return nil }
            let len = Int(d.u32(at: at))
            guard len >= 0, at + 4 + len <= d.count else { return nil }
            return (d.subdata(in: (at + 4)..<(at + 4 + len)),
                    at + 4 + len)
        }
        guard let (signer, _) = seq(v, 0),
              let (signed, _) = seq(signer, 0),
              let (_, afterDigests) = seq(signed, 0),
              let (certs, _) = seq(signed, afterDigests),
              let (cert, _) = seq(certs, 0), !cert.isEmpty
        else { return nil }
        return cert
    }

    /// W43: .apks/.xapk/.apkm bundle = zip of APKs. List its
    /// .apk entries (top level only, as stores ship them).
    static func bundleApkEntries(bundleURL: URL) -> [String] {
        var z = tl_zip()
        var errBuf = [CChar](repeating: 0, count: 256)
        let ok = bundleURL.path.withCString { cPath in
            tl_zip_open(&z, cPath, &errBuf, errBuf.count)
        }
        guard ok, let entries = z.entries else { return [] }
        defer { tl_zip_close(&z) }
        var names: [String] = []
        for i in 0..<Int(z.count) {
            guard let cName = entries.advanced(by: i).pointee.name
            else { continue }
            let name = String(cString: cName)
            if name.lowercased().hasSuffix(".apk")
                && !name.contains("/") {
                names.append(name)
            }
        }
        return names.sorted()
    }

    // MARK: - 引擎调用

    /// 上游 husk_tl_read_entry：取 APK 内一个文件（解压后），上限 limit 字节。
    static func readEntry(apkURL: URL, name: String, limit: Int) -> Data? {
        var outLen = 0
        guard let ptr = apkURL.path.withCString({ cPath in
            name.withCString { cName in
                husk_tl_read_entry(cPath, cName, limit, &outLen)
            }
        }) else { return nil }
        defer { husk_tl_free(ptr) }
        guard outLen > 0 else { return nil }
        return Data(bytes: ptr, count: outLen)
    }

    /// 上游 husk_tl_scan 的 JSON（verdict/ABI/dex/库清单）。
    static func scanJson(apkURL: URL) -> [String: Any] {
        var result: [String: Any] = [:]
        apkURL.path.withCString { cPath in
            var paths: [UnsafePointer<CChar>?] = [cPath]
            guard let jsonPtr = paths.withUnsafeMutableBufferPointer({ buf in
                husk_tl_scan(buf.baseAddress, 1)
            }) else { return }
            defer { husk_tl_free(jsonPtr) }
            let text = String(cString: jsonPtr)
            if let data = text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = obj
            }
        }
        return result
    }
}

private extension Data {
    func u32(at i: Int) -> UInt32 {
        UInt32(self[i]) | UInt32(self[i + 1]) << 8
            | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
    func u64(at i: Int) -> UInt64 {
        UInt64(u32(at: i)) | UInt64(u32(at: i + 4)) << 32
    }
}
