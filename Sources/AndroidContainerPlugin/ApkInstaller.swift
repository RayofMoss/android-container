import CryptoKit
import Foundation
import HuskEngine
import UIKit

// ApkInstaller — 4.0.0 新写：一键安装。
//
// 流程：解析 APK → 读宿主证书（仅内存）→ 拷模板骨架 → AOT 转 .so →
// 签名（可执行文件 + dylib）→ 写 Info.plist / LCAppInfo.plist →
// 建数据目录 → 登记。
//
// 证书红线：p12 与密码只从宿主 UserDefaults 读进内存，传给 Husk 签名函数；
// 不记日志（连“有/无密码”之外的任何内容都不记）、不写任何文件，
// 不落盘到插件目录内外任何地方。签完即释放。
// 签名身份：宿主 bundle ID + 当前证书团队号（dyld 要求与宿主同
// Team ID 才能加载；团队号不写死，见 loadSigningCredentials）。

enum ApkInstallError: Error, LocalizedError {
    case noCertificate
    case wrongTeam(String, String)
    case certUnreadable
    case certExpired
    case noTemplate
    case aotFailed(String)
    case signatureMismatch
    case lockedNeedsVerify
    case signFailed(String)
    case writeFailed(String)
    case runtimeMissing

    var errorDescription: String? {
        switch self {
        case .noCertificate:
            return T("没读到证书：请先在 Gnoix 容器页导入你自己的证书，再回来安装")
        case .wrongTeam(let team, let host):
            return T("证书团队号不对：") + "\(team)"
                + T("（宿主 ") + "\(host)" + T("）")
        case .certUnreadable:
            return T("证书读不出团队号：请在 Gnoix 里重新导入证书")
        case .certExpired:
            return T("证书已过期：请在 Gnoix 里换新证书")
        case .noTemplate: return T("插件包里没有 Template.app")
        case .aotFailed(let why): return T("AOT 转换失败：") + "\(why)"
        case .signatureMismatch:
            return T("签名和已装版本不一致，不能覆盖更新。先克隆旧版再删原版，或直接删旧版再装")
        case .lockedNeedsVerify:
            return T("应用已锁定，先验证")
        case .signFailed(let why): return T("签名失败：") + "\(why)"
        case .writeFailed(let why): return T("写容器失败：") + "\(why)"
        case .runtimeMissing: return T("先下载运行包")
        }
    }
}

enum ApkInstaller {
    /// Signing identity base. The team suffix is NOT
    /// hardcoded: it comes from the host's current
    /// certificate (see loadSigningCredentials). The old
    /// hardcoded team rejected every install after the
    /// host was re-signed with a different certificate,
    /// even though signing with the host's own current
    /// cert is exactly what dyld requires.
    static let hostBundleBase = "cn.oily.gnoix"
    /// W25：当前模板版本/戳。安装与自动模板更新共用，容器
    /// Info.plist 的 HuskBuildCommit 与此不一致即视为旧模板。
    static let geekTemplateStamp =
        "android-container-1.0.1-52259de0"
    static let cleanTemplateStamp =
        "android-container-1.0.1-52259de0-clean"
    #if ANDROID_GEEK
    /// Single body: stamp follows the selected edition, so
    /// switching edition template-updates installed apps
    /// in place (data preserved).
    static var currentTemplateStamp: String {
        EditionStore.isGeekSelected
            ? geekTemplateStamp : cleanTemplateStamp
    }
    static var currentTemplateVersion: String {
        EditionStore.isGeekSelected
            ? "1.0.1-52259de0" : "1.0.1-52259de0-clean"
    }
    #else
    static let currentTemplateVersion = "1.0.1-52259de0-clean"
    static let currentTemplateStamp =
        "android-container-1.0.1-52259de0-clean"
    #endif
    static let currentTemplateBuildDate = "2026-12-21"

    /// 签名材料（只在内存，绝不落盘/记日志）。安装与自动模板
    /// 更新共用同一条加载路径，避免两处碰证书。
    struct SigningCredentials {
        let p12: Data
        let password: String
        /// Team ID read from the certificate subject OU
        /// (in memory only; never logged in full with
        /// any other credential material).
        let teamID: String
        /// Codesign ident: host bundle base + team.
        let ident: String
        /// Names the certificate (hash prefix of the p12
        /// bytes) for the AOT cache signer tag. Stable across
        /// template/build updates, so cached signed dylibs
        /// survive them; changes only with the certificate.
        /// Never logged.
        let certTag: String
    }

    /// One prepare run's accounting for the install: log line.
    struct AOTOutcome {
        let count: Int
        let cacheHit: Int
        let cacheMiss: Int
        let parallel: Int
        let libs: Int
        let aotMs: Int
        let convertMs: Int
        let signMs: Int
    }

    /// Shared cross-app AOT cache (signed dylibs by content
    /// hash): survives reinstall and template update, reused
    /// by every app shipping the same library.
    static var aotCacheDirectory: URL {
        let dir = PluginHome.directory
            .appendingPathComponent("AOTCache", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Cap the shared cache: oldest entries go first.
    static func pruneAOTCache(limitBytes: Int64 = 512 << 20) {
        let fm = FileManager.default
        let dir = aotCacheDirectory
        guard let names = try? fm.contentsOfDirectory(
            atPath: dir.path) else { return }
        var entries: [(url: URL, size: Int64, mtime: Date)] = []
        var total: Int64 = 0
        for name in names where name.hasSuffix(".dylib") {
            let url = dir.appendingPathComponent(name)
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = attrs?[.modificationDate] as? Date
                ?? .distantPast
            entries.append((url, size, mtime))
            total += size
        }
        guard total > limitBytes else { return }
        for entry in entries.sorted(by: { $0.mtime < $1.mtime }) {
            if total <= limitBytes { break }
            try? fm.removeItem(at: entry.url)
            try? fm.removeItem(atPath: entry.url.path + ".signer")
            try? fm.removeItem(atPath: entry.url.path + ".sha")
            total -= entry.size
        }
    }

    static func isTeamID(_ value: String) -> Bool {
        value.count == 10 && value.allSatisfy {
            $0.isUppercase || $0.isNumber
        }
    }

    /// Host's current team, from host-owned records
    /// only: the team the host stored when the cert was
    /// saved, the bundle-id team suffix, or the embedded
    /// provisioning profile. nil = unknown; then the
    /// certificate's own team is accepted as-is instead
    /// of comparing against a hardcoded value.
    static func hostTeamID() -> (team: String,
                                 source: String)? {
        if let stored = UserDefaults.standard.string(
            forKey: "LCCertificateTeamID"),
           isTeamID(stored) {
            return (stored, "stored")
        }
        if let bundleID = Bundle.main.bundleIdentifier,
           let last = bundleID.split(separator: ".").last,
           isTeamID(String(last)) {
            return (String(last), "bundle")
        }
        if let url = Bundle.main.url(
            forResource: "embedded",
            withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let text = String(data: data,
                             encoding: .isoLatin1),
           let range = text.range(
               of: "<key>TeamIdentifier</key>") {
            let tail = text[range.upperBound...]
            if let open = tail.range(of: "<string>"),
               let close = tail.range(
                   of: "</string>",
                   range: open.upperBound..<tail.endIndex) {
                let team = String(
                    tail[open.upperBound..<close.lowerBound])
                if isTeamID(team) {
                    return (team, "profile")
                }
            }
        }
        return nil
    }

    /// 证书多路回退读取。宿主证书有多份留存：UD 主槽
    /// LCCertificateData、Documents/cert.p12+pass.txt
    /// (LC 标准文件)、UD .prev 备份槽。只读 UD 主槽
    /// 时，主槽被清/未同步就误报「宿主里没有证书」
    /// (真机装 com.app.market 形态)，而文件里明明有。
    /// 依次试每路数据 × 候选密码，首个能解出团队号、
    /// 未过期、与宿主团队一致的胜出；全落空才报无证书。
    /// 凭据只在进程内：不落盘、不进日志（只记来源）。
    static func loadSigningCredentials() throws -> SigningCredentials {
        let defaults = UserDefaults.standard
        let docs = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask).first
        func validP12(_ data: Data?) -> Data? {
            guard let data, data.count >= 500,
                  data.first == 0x30 else { return nil }
            return data
        }
        var sources: [(name: String, data: Data)] = []
        if let data = validP12(defaults.data(
            forKey: "LCCertificateData")) {
            sources.append(("ud", data))
        } else if let b64 = defaults.string(
            forKey: "LCCertificateData"),
                  let data = validP12(Data(
                      base64Encoded: b64)) {
            sources.append(("ud-base64", data))
        }
        if let docs,
           let data = validP12(try? Data(contentsOf:
               docs.appendingPathComponent("cert.p12"))) {
            sources.append(("file", data))
        }
        if let data = validP12(defaults.data(
            forKey: "LCCertificateData.prev")) {
            sources.append(("prev", data))
        }
        guard !sources.isEmpty else {
            NSLog("apkcontainer cert: result=missing sources=0 src=0a894934")
            throw ApkInstallError.noCertificate
        }
        var passwords: [String] = []
        func addPassword(_ value: String?) {
            guard let value, !passwords.contains(value)
            else { return }
            passwords.append(value)
        }
        addPassword(defaults.string(
            forKey: "LCCertificatePassword"))
        if let docs {
            addPassword((try? String(
                contentsOf: docs.appendingPathComponent(
                    "pass.txt"), encoding: .utf8))?
                .trimmingCharacters(
                    in: .whitespacesAndNewlines))
        }
        addPassword(defaults.string(
            forKey: "LCCertificatePassword.prev"))
        addPassword("")
        addPassword("password")

        let host = hostTeamID()
        var sawMismatch: (team: String, host: String)?
        var sawExpired = false
        var sawUnreadable = false
        for source in sources {
            for password in passwords {
                var notAfter: Double = 0
                var team = ""
                let ok = source.data.withUnsafeBytes {
                    (raw: UnsafeRawBufferPointer) -> Bool in
                    var teamBuf = [CChar](
                        repeating: 0, count: 32)
                    var errBuf = [CChar](
                        repeating: 0, count: 256)
                    let ok = password.withCString { cPass in
                        husk_p12_info(
                            raw.baseAddress?
                                .assumingMemoryBound(
                                    to: UInt8.self),
                            source.data.count, cPass,
                            &teamBuf, teamBuf.count,
                            &notAfter,
                            &errBuf, errBuf.count)
                    }
                    if ok {
                        team = String(cString: teamBuf)
                    }
                    return ok
                }
                guard ok, isTeamID(team) else {
                    if ok { sawUnreadable = true }
                    continue
                }
                if notAfter > 0,
                   notAfter
                       < Date().timeIntervalSince1970 {
                    sawExpired = true
                    continue
                }
                if let host, host.team != team {
                    sawMismatch = (team, host.team)
                    continue
                }
                NSLog("apkcontainer cert: result=ok source=%@ host=%@ src=0a894934",
                      source.name, host?.source ?? "cert-only")
                if let hostExec = Bundle.main.executablePath {
                    _ = husk_codesign_chain_from_executable(
                        hostExec)
                }
                // Cache signer fingerprint: different
                // people's certificates never share
                // signed AOT cache entries.
                let tag = "cert-" + SHA256.hash(
                    data: source.data).prefix(16)
                    .map { String(format: "%02x", $0) }
                    .joined()
                var base = Bundle.main.bundleIdentifier
                    ?? hostBundleBase
                if let last = base.split(
                    separator: ".").last,
                   isTeamID(String(last)) {
                    base = String(
                        base.dropLast(last.count + 1))
                }
                return SigningCredentials(
                    p12: source.data, password: password,
                    teamID: team,
                    ident: base + "." + team,
                    certTag: tag)
            }
        }
        if let sawMismatch {
            NSLog("apkcontainer cert: result=team-mismatch sources=%d src=0a894934",
                  sources.count)
            throw ApkInstallError.wrongTeam(
                sawMismatch.team, sawMismatch.host)
        }
        if sawExpired {
            NSLog("apkcontainer cert: result=expired sources=%d src=0a894934",
                  sources.count)
            throw ApkInstallError.certExpired
        }
        NSLog("apkcontainer cert: result=unreadable sources=%d src=0a894934",
              sources.count)
        _ = sawUnreadable
        throw ApkInstallError.certUnreadable
    }

    /// 插件 framework 内的 Template.app（新模板骨架）。
    static func templateURL() throws -> URL {
        guard let url = Bundle(for: AndroidContainerModule.self)
            .url(forResource: "Template", withExtension: "app") else {
            throw ApkInstallError.noTemplate
        }
        return url
    }

    /// AOT 转换 + 校验 + 签名（安装与自动模板更新共用）。
    /// containerURL 须已含 java-runtime/ 与模板可执行文件；
    /// Frameworks/ 在这里重建。APK 内每个 arm64 .so 与三个核心
    /// 运行包库都必须转成 dylib，缺一个抛错点名；模板主可执行
    /// 文件、libANGLE 与全部 AOT dylib 逐个签名，失败即停。
    /// 返回 AOT 转换的库数。
    @discardableResult
    static func prepareAOTAndSign(containerURL: URL, apkURL: URL,
                                  info: ApkInfo,
                                  credentials: SigningCredentials,
                                  aotProgress: ((Int, Int) -> Void)? = nil) throws -> AOTOutcome {
        let fm = FileManager.default
        let cacheDir = containerURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        var aotInputs: [String] = [apkURL.path]
        // W43: split APKs in the container contribute arm64 libs
        // too (install copies them to splits/ before AOT; template
        // update preserves splits/ and re-runs this same path).
        var splitLibs: [String] = []
        let splitsDir = containerURL.appendingPathComponent(
            "splits", isDirectory: true)
        for split in ((try? fm.contentsOfDirectory(
            at: splitsDir, includingPropertiesForKeys: nil)) ?? [])
            .filter({ $0.pathExtension.lowercased() == "apk" }) {
            aotInputs.append(split.path)
            splitLibs += ApkParser.zipArm64Libs(apkURL: split)
        }
        if let enumerator = fm.enumerator(
            at: containerURL.appendingPathComponent("java-runtime", isDirectory: true),
            includingPropertiesForKeys: nil) {
            while let file = enumerator.nextObject() as? URL {
                if file.pathExtension == "so" {
                    aotInputs.append(file.path)
                }
            }
        }
        let p12 = credentials.p12
        let password = credentials.password
        // Progress box: the C callback fires on worker threads
        // as each library finishes (done/total).
        final class ProgressBox {
            let handler: ((Int, Int) -> Void)?
            init(_ handler: ((Int, Int) -> Void)?) {
                self.handler = handler
            }
        }
        let box = ProgressBox(aotProgress)
        let boxPtr = Unmanaged.passRetained(box).toOpaque()
        defer { Unmanaged<ProgressBox>.fromOpaque(boxPtr).release() }
        let callback: @convention(c) (UnsafeMutableRawPointer?,
                                      Int32, Int32,
                                      UnsafePointer<CChar>?) -> Void = {
            user, done, total, _ in
            guard let user else { return }
            let box = Unmanaged<ProgressBox>.fromOpaque(user)
                .takeUnretainedValue()
            box.handler?(Int(done), Int(total))
        }
        var stats = tl_aot_stats()
        let aotStarted = Date()
        let aotCount = try p12.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            var errBuf = [CChar](repeating: 0, count: 512)
            let count = password.withCString { cPass in
                aotInputs.withCStringArray { cInputs in
                    husk_aot_prepare2(cInputs, Int32(aotInputs.count),
                                      cacheDir.path,
                                      aotCacheDirectory.path,
                                      raw.baseAddress?.assumingMemoryBound(to: UInt8.self), p12.count,
                                      cPass, credentials.certTag,
                                      credentials.ident, callback, boxPtr,
                                      &stats,
                                      &errBuf, errBuf.count)
                }
            }
            guard count >= 0 else {
                NSLog("apkcontainer aot err: %s", String(cString: errBuf))
                throw ApkInstallError.aotFailed(T("这个应用可能打不开"))
            }
            return Int(count)
        }
        let aotMs = Int(Date().timeIntervalSince(aotStarted) * 1000)
        // AOT 校验：APK 内每个 arm64 .so 与核心运行包库
        // （libjavacore/libopenjdk/libicu_jni，tl_dvm_load_natives
        // 直接加载）都必须有对应 dylib，只按文件名后缀匹配；
        // husk_aot_prepare 单个库转失败只记日志继续，这里兜底点名，
        // 不装/不更新出注定首帧前结束的容器。
        let dylibNames = ((try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "dylib" }
            .map { $0.lastPathComponent }
        for lib in info.arm64Libs + splitLibs + ["libjavacore.so", "libopenjdk.so", "libicu_jni.so"] {
            guard dylibNames.contains(where: { $0.hasSuffix("\(lib).dylib") }) else {
                throw ApkInstallError.aotFailed("\(lib)" + T(" 未转成 dylib"))
            }
        }
        // w71: engine classification + shim table into the AOT
        // proof file the template echoes into the guest log.
        // Grade is capped at 部分 (render shims incomplete);
        // Mono/Xamarin is 不支持, never presented as runnable.
        let proofURL = cacheDir.appendingPathComponent("aot-proof.txt")
        let engineLine = "engine: kind=\(info.engineKind) "
            + "grade=\(info.engineGrade) render=partial src=0a894934\n"
            + "shim: table=459 real=275 degraded=184 "
            + "system=434 src=0a894934\n"
        if let handle = try? FileHandle(forWritingTo: proofURL) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(engineLine.utf8))
            try? handle.close()
        } else {
            try? Data(engineLine.utf8).write(to: proofURL)
        }
        NSLog("apkcontainer engine: kind=%@ grade=%@ src=0a894934",
              info.engineKind, info.engineGrade)
        // 签名：模板主可执行文件 + libANGLE。AOT dylib 在
        // 转换时已签名（缓存命中也是已签名件），不再逐个重签
        // ——旧路径每库签两遍，是安装慢的一半。
        let signStarted = Date()
        let signTargets: [URL] = [containerURL.appendingPathComponent("ContainerTemplate"),
                                  containerURL.appendingPathComponent("libANGLE-shared.dylib")]
        for target in signTargets where fm.fileExists(atPath: target.path) {
            try signFile(target, p12: p12, password: password,
                         ident: credentials.ident)
        }
        let signMs = Int(stats.sign_ms)
            + Int(Date().timeIntervalSince(signStarted) * 1000)
        pruneAOTCache()
        return AOTOutcome(count: aotCount,
                          cacheHit: Int(stats.cache_hit),
                          cacheMiss: Int(stats.cache_miss),
                          parallel: Int(stats.parallel),
                          libs: Int(stats.tried),
                          aotMs: aotMs,
                          convertMs: Int(stats.convert_ms),
                          signMs: signMs)
    }

    /// install: 耗时分布行，写进容器 aot-proof.txt（模板启动
    /// 时回显进客日志）并 NSLog 一份。
    static func appendInstallLine(containerURL: URL, pkg: String,
                                  totalMs: Int, unpackMs: Int,
                                  outcome: AOTOutcome,
                                  registerMs: Int) {
        let line = "install: pkg=\(pkg) totalMs=\(totalMs) "
            + "unpackMs=\(unpackMs) aotMs=\(outcome.aotMs) "
            + "convertMs=\(outcome.convertMs) "
            + "signMs=\(outcome.signMs) "
            + "registerMs=\(registerMs) "
            + "cacheHit=\(outcome.cacheHit) "
            + "cacheMiss=\(outcome.cacheMiss) "
            + "parallel=\(outcome.parallel) "
            + "libs=\(outcome.libs) progress=100 src=0a894934\n"
        NSLog("apkcontainer %@", line)
        let proofURL = containerURL
            .appendingPathComponent("Frameworks/aot-proof.txt")
        if let handle = try? FileHandle(forWritingTo: proofURL) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        }
    }

    /// 一键安装。progress 0…1。返回登记记录。
    /// 覆盖被锁应用默认拒绝（w71 B1 残留：商店/管理页旁路）：
    /// 调用方须先过 AppLockVerifyView 才传
    /// allowLockedOverwrite=true；新装/未锁不受影响。
    static func install(apkURL: URL, splitURLs: [URL] = [], registry: AppRegistry, allowLockedOverwrite: Bool = false, progress: @escaping (Double, String) -> Void) async throws -> InstalledApp {
        let installStarted = Date()
        func stage(_ value: Double, _ text: String) {
            progress(value, "\(text) · \(Int(value * 100))%")
        }
        let info = try ApkParser.apkInfo(apkURL: apkURL)
        stage(0.05, T("已解析 ") + "\(info.label)")

        // 证书：只读内存（共享加载路径，见 loadSigningCredentials）。
        let credentials = try loadSigningCredentials()
        stage(0.1, T("证书就绪"))
        let unpackStarted = Date()

        let fm = FileManager.default
        let appsDir = AppRegistry.applicationsDirectory
        let dataDir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            // 宿主约定：容器数据根是 Documents/Data/Application/<dataUUID>
            //（GnoixContainerManager.dataDirectory），不是 Data/<uuid>。
            .appendingPathComponent("Data/Application", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let folderName = "\(info.packageName).app"
        let dest = appsDir.appendingPathComponent(folderName, isDirectory: true)
        let oldRecord = registry.record(for: info.packageName)
        // w71: 覆盖被锁应用须先验证（入口已设防，这里兜底，
        // 任一调用点漏设防都不能无验证替换被锁应用代码）。
        if oldRecord?.locked == true && !allowLockedOverwrite {
            NSLog("apkcontainer install: locked overwrite blocked %@ src=0a894934",
                  info.packageName)
            throw ApkInstallError.lockedNeedsVerify
        }
        // w71: signature-mismatch update intercept (Android
        // refuses these too). Only when both fingerprints are
        // known; unreadable signatures never block an update.
        if let old = oldRecord?.signerFingerprint,
           let new = info.signerFingerprint, old != new {
            NSLog("apkcontainer install: signature mismatch %@",
                  info.packageName)
            throw ApkInstallError.signatureMismatch
        }
        // 重装沿用原数据 UUID（保数据）；全新安装分配新的。
        // w71: 本版登记表没有记录、但容器目录已存在时（另一
        // 版双包先装过同一应用：登记表分开、容器目录与客
        // bundle id 共用），沿用容器 LCAppInfo 的 UUID，
        // 不铸新 UUID 把已有数据孤儿化、也不让另一版登记
        // 变陈旧。所有权三证齐全才沿用：双 bundle id 对上、
        // 容器内 app.apk 包名对上、UUID 合法且未被本版其它
        // 记录占用；任一不符按全新安装铸新 UUID。
        var adoptedUUID: String?
        if oldRecord == nil,
           fm.fileExists(atPath: dest.path) {
            let lc = NSDictionary(contentsOf: dest.appendingPathComponent(
                "LCAppInfo.plist")) as? [String: Any]
            let guestInfo = NSDictionary(contentsOf: dest.appendingPathComponent(
                "Info.plist")) as? [String: Any]
            let expectedBundle = "com.husk.guest.\(info.packageName)"
            let diskUUID = lc?["LCDataUUID"] as? String
            let existingApk = dest.appendingPathComponent("app.apk")
            let existingPackage = (try? ApkParser.apkInfo(
                apkURL: existingApk))?.packageName
            if let diskUUID, UUID(uuidString: diskUUID) != nil,
               guestInfo?["CFBundleIdentifier"] as? String
                   == expectedBundle,
               lc?["LCOrignalBundleIdentifier"] as? String
                   == expectedBundle,
               existingPackage == info.packageName,
               !registry.apps.contains(where: {
                   $0.dataUUID.uppercased()
                       == diskUUID.uppercased()
               }) {
                adoptedUUID = diskUUID
                NSLog("apkcontainer install: uuid-adopted %@ src=0a894934",
                      info.packageName)
            }
        }
        let dataUUID = oldRecord?.dataUUID ?? adoptedUUID
            ?? UUID().uuidString
        // W7：生效 JIT——重装沿用该应用的按应用覆盖，否则全局开关；
        // 全新安装无覆盖，用全局开关。默认开。
        let jitEnabled = oldRecord?.jitOverride ?? PluginSettings.jitEnabled

        // 模板骨架：插件 framework 内的 Template.app。
        let templateURL = try templateURL()
        // w71 clean split: runtime must be ready before the
        // old container is touched.
        guard let runtimeSource = RuntimePack.runtimeSource()
        else { throw ApkInstallError.runtimeMissing }
        // w71: 删容器前重读 locked——解析/读证书期间新上的锁
        // 同样不能无验证覆盖（已验证的 allowLockedOverwrite 除外）。
        if registry.record(for: info.packageName)?.locked == true
            && !allowLockedOverwrite {
            NSLog("apkcontainer install: locked overwrite blocked %@ src=0a894934",
                  info.packageName)
            throw ApkInstallError.lockedNeedsVerify
        }
        // 目标已存在先整个删掉再装（避免旧文件残留）；数据目录不动。
        // 重装运行中的应用：先终止它的多任务会话再删文件（删运行中
        // 的应用同款顺序，见 AppRegistry.uninstall 的说明）。
        if fm.fileExists(atPath: dest.path) {
            if let old = oldRecord,
               await MainActor.run(resultType: Bool.self, body: { MultitaskLauncher.isRunning(dataUUID: old.dataUUID) }) {
                await MainActor.run { MultitaskLauncher.terminate(dataUUID: old.dataUUID) }
                stage(0.12, T("已关闭旧会话"))
            }
            try fm.removeItem(at: dest)
        }
        do {
            try fm.copyItem(at: templateURL, to: dest)
        } catch {
            throw ApkInstallError.writeFailed(ErrorZh.map(error, fallback: T("写容器失败，请重试")))
        }
        // Body template has no java-runtime; copy the
        // verified cached runtime in.
        let destRuntime = dest.appendingPathComponent(
            "java-runtime", isDirectory: true)
        if !fm.fileExists(atPath: destRuntime.path) {
            do {
                try fm.copyItem(at: runtimeSource,
                                to: destRuntime)
            } catch {
                throw ApkInstallError.writeFailed(
                    ErrorZh.map(error,
                                fallback: T("写容器失败，请重试")))
            }
        }
        // Single-body edition assets: template binary for
        // the selected edition (geek pack / body clean)
        // plus runtime-pack template assets (ANGLE etc)
        // overlay the body template skeleton.
        guard let templateBinary =
                RuntimePack.templateBinarySource()
        else { throw ApkInstallError.runtimeMissing }
        do {
            let destBinary = dest.appendingPathComponent(
                "ContainerTemplate")
            if templateBinary.path != destBinary.path {
                try? fm.removeItem(at: destBinary)
                try fm.copyItem(at: templateBinary,
                                to: destBinary)
                try fm.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: destBinary.path)
            }
            for name in ["libANGLE-shared.dylib",
                         "shizuku-compat.dex", "cacert.pem",
                         "cacerts", "SKIA-LICENSE.txt"] {
                let dst = dest.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) {
                    continue
                }
                guard let src = RuntimePack.assetSource(name)
                else {
                    throw ApkInstallError.runtimeMissing
                }
                try fm.copyItem(at: src, to: dst)
            }
        } catch let error as ApkInstallError {
            throw error
        } catch {
            throw ApkInstallError.writeFailed(
                ErrorZh.map(error,
                            fallback: T("写容器失败，请重试")))
        }
        stage(0.15, T("解包"))

        // W2：把 APK 写进容器（app.apk），模板启动时从这里读 DEX。
        // APK 不是 Mach-O，签名只针对可执行文件与 dylib，不受影响。
        do {
            try fm.copyItem(at: apkURL, to: dest.appendingPathComponent("app.apk"))
            // W43: splits beside the base; template queues them
            // at launch, template update preserves the folder.
            if !splitURLs.isEmpty {
                let splitsDir = dest.appendingPathComponent(
                    "splits", isDirectory: true)
                try fm.createDirectory(at: splitsDir,
                                       withIntermediateDirectories: true)
                for (i, split) in splitURLs.enumerated() {
                    try fm.copyItem(
                        at: split,
                        to: splitsDir.appendingPathComponent(
                            "split\(i).apk"))
                }
            }
        } catch {
            throw ApkInstallError.writeFailed(ErrorZh.map(error, fallback: T("写容器失败，请重试")))
        }

        let unpackMs = Int(Date().timeIntervalSince(unpackStarted) * 1000)
        // AOT + 校验 + 签名（与自动模板更新共用同一条路径）。
        // 进度按库数走：AOT x/N 占 20%…80%。
        let outcome = try prepareAOTAndSign(
            containerURL: dest, apkURL: apkURL,
            info: info, credentials: credentials) { done, total in
            let frac = total > 0 ? Double(done) / Double(total) : 1
            stage(0.2 + 0.6 * frac, "AOT \(done)/\(total) " + T("库"))
        }
        _ = outcome.count
        stage(0.85, T("签名完成"))
        let registerStarted = Date()

        // W18：宿主容器页图标。宿主 LCMachOHelper 六阶段提取里，
        // 阶段 1/2（LiveContainer 生成 / IconServices）只要返回
        // 非空图就直接返回——容器无图标声明时系统给的通用占位图
        // 也算非空，所以只往 .app 丢 PNG 会被占位图挡住、根本
        // 走不到散落 PNG 兜底；只写声明没文件则各阶段全落空。
        // 文件 + CFBundleIcons 声明缺一不可（RESEARCH-W18）。
        // 图标抽不到/转码失败/写失败都保留占位，绝不挡安装。
        let wroteGuestIcon = writeGuestIcon(iconData: info.iconData, to: dest)

        // 客 Info.plist（按 APK 填包名、名、版本）。
        let guestBundleID = "com.husk.guest.\(info.packageName)"
        var guestInfo: [String: Any] = [
            "CFBundleDevelopmentRegion": "zh-Hans",
            "CFBundleDisplayName": info.label,
            "CFBundleExecutable": "ContainerTemplate",
            "CFBundleIdentifier": guestBundleID,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": info.label,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": info.versionName ?? "1.0",
            "CFBundleVersion": info.versionCode.map(String.init) ?? "1",
            "HuskBuildCommit": currentTemplateStamp,
            "HuskBuildDate": currentTemplateBuildDate,
            "MinimumOSVersion": "16.0",
            // w71: 明确 iPhone+iPad 双设备族（此前缺失靠系统默认）。
            "UIDeviceFamily": [1, 2],
            "UIRequiredDeviceCapabilities": ["arm64"],
            "UIRequiresFullScreen": true,
            // W39: allow >60fps present on ProMotion iPhones
            // (120 experiment, default off; harmless at 60).
            "CADisableMinimumFrameDurationOnPhone": true,
            "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait",
                                                 "UIInterfaceOrientationLandscapeLeft",
                                                 "UIInterfaceOrientationLandscapeRight"],
            "UISupportedInterfaceOrientations~ipad": ["UIInterfaceOrientationPortrait",
                                                      "UIInterfaceOrientationLandscapeLeft",
                                                      "UIInterfaceOrientationLandscapeRight"],
        ]
        // W51：iOS 用途串（无此串系统弹窗不出/杀进程）。
        for (key, value) in GuestPermissions.dictionary(appName: info.label) {
            guestInfo[key] = value
        }
        // W18：仅图标文件写成功时才加声明，不留指向不存在文件的
        // 声明。这一份同时喂宿主阶段 1/2 的标准图标生成与
        // 阶段 3-5 的声明名 + @3x/@2x 后缀找文件。
        if wroteGuestIcon {
            guestInfo["CFBundleIcons"] = [
                "CFBundlePrimaryIcon": [
                    "CFBundleIconFiles": ["AppIcon60x60"],
                    "CFBundleIconName": "AppIcon60x60",
                ]
            ]
        }
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: guestInfo, format: .xml, options: 0)
            try data.write(to: dest.appendingPathComponent("Info.plist"), options: .atomic)
        } catch {
            throw ApkInstallError.writeFailed(ErrorZh.map(error, fallback: T("写容器失败，请重试")))
        }

        // LCAppInfo.plist：键名与宿主安装路径一致（GnoixContainerManager），
        // JIT 开关按该应用的生效值写（W7：按应用覆盖优先，否则全局开关），
        // 从一开始就写对，不事后补。
        let lcAppInfo: [String: Any] = [
            "LCOrignalBundleIdentifier": guestBundleID,
            "LCDataUUID": dataUUID,
            "LCPatchRevision": 7,
            "bundlePath": folderName,
            "isSharedApp": false,
            "doUseLCBundleId": false,
            "dontInjectTweakLoader": true,
            "dontLoadTweakLoader": false,
            "fixFilePicker": true,
            "fixFilePickerNew": true,
            "doSymlinkInbox": true,
            "isJITEnabled": jitEnabled,
            "isJITNeeded": jitEnabled,
            "LCContainers": [["folderName": dataUUID, "name": "Default"]],
        ]
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: lcAppInfo, format: .xml, options: 0)
            try data.write(to: dest.appendingPathComponent("LCAppInfo.plist"), options: .atomic)
        } catch {
            throw ApkInstallError.writeFailed(ErrorZh.map(error, fallback: T("写容器失败，请重试")))
        }

        // 数据目录：与宿主 createContainerDataDirectory 的目录集一致。
        let appDataDir = dataDir.appendingPathComponent(dataUUID, isDirectory: true)
        for sub in ["Documents", "Documents/Inbox", "Library/Preferences", "Library/Caches",
                    "Library/Application Support", "Library/Cookies", "Library/WebKit",
                    "SystemData", "tmp"] {
            try? fm.createDirectory(at: appDataDir.appendingPathComponent(sub, isDirectory: true),
                                    withIntermediateDirectories: true)
        }
        let containerInfo = ["bundleId": guestBundleID]
        if let data = try? PropertyListSerialization.data(fromPropertyList: containerInfo, format: .xml, options: 0) {
            try? data.write(to: appDataDir.appendingPathComponent("LCContainerInfo.plist"), options: .atomic)
        }
        // W21：GPU 开关交接文件（当前值；设置页改开关时同步全部已装）。
        GpuSettingsFile.write(to: appDataDir.appendingPathComponent("Documents", isDirectory: true))
        stage(0.95, T("正在登记"))

        // 登记（含图标文件，不含证书）。
        var iconFile: String?
        if let iconData = info.iconData,
           IconRepair.isValidIcon(iconData) {
            iconFile = "\(info.packageName).icon"
            try? iconData.write(to: registry.registryDirectory.appendingPathComponent(iconFile!))
        }
        // w71: 落盘前重读登记表——后台安装期间新上的锁（及
        // 其它按应用设置）不能被安装开始时的旧记录覆盖回去。
        let base = registry.record(for: info.packageName) ?? oldRecord
        let record = InstalledApp(
            packageName: info.packageName, label: info.label,
            versionName: info.versionName, versionCode: info.versionCode,
            folderName: folderName, dataUUID: dataUUID,
            installedAt: Date(), iconFile: iconFile,
            // W14：重装不丢该应用的按应用覆盖（以前新建记录全是 nil，
            // 之前设的 JIT/多任务/权限覆盖一重装就回跟随全局）。
            jitOverride: base?.jitOverride,
            multitaskOverride: base?.multitaskOverride,
            networkOverride: base?.networkOverride,
            storageOverride: base?.storageOverride,
            clipboardOverride: base?.clipboardOverride,
            locationOverride: base?.locationOverride,
            cameraOverride: base?.cameraOverride,
            microphoneOverride: base?.microphoneOverride,
            notificationsOverride: base?.notificationsOverride,
            photosOverride: base?.photosOverride,
            bluetoothOverride: base?.bluetoothOverride,
            contactsOverride: base?.contactsOverride,
            calendarOverride: base?.calendarOverride,
            folder: base?.folder,
            hidden: base?.hidden,
            locked: base?.locked,
            renderScale: base?.renderScale,
            fpsCap: base?.fpsCap,
            lastLaunchedAt: base?.lastLaunchedAt,
            signerFingerprint: info.signerFingerprint
                ?? base?.signerFingerprint,
            appCategory: info.appCategory ?? base?.appCategory,
            disabled: base?.disabled)
        registry.upsert(record)
        appendInstallLine(
            containerURL: dest, pkg: info.packageName,
            totalMs: Int(Date().timeIntervalSince(installStarted) * 1000),
            unpackMs: unpackMs, outcome: outcome,
            registerMs: Int(Date().timeIntervalSince(registerStarted) * 1000))
        stage(1.0, T("安装完成"))
        // Fresh container folder: the host installed-apps
        // list does not know it yet and a bridge launch
        // would silently no-op. Mark it fresh (first
        // launch re-triggers + verifies) and ask the
        // host to rescan now, so tapping the icon right
        // after install works without leaving the plugin.
        await MainActor.run {
            FreshInstallTracker.mark(record.packageName)
            MultitaskLauncher.requestHostRescan(
                reason: "install-complete")
        }
        return record
    }

    // MARK: - W7：开关改已装容器的 LCAppInfo

    /// W17：ensureJITKeys 的详细结果。W14 的 Bool 把“盘上本来就对”
    /// 与“读/写失败”都压成 false，日志里分不清；这里把状态与补写前
    /// 盘上两键原值一起带出来，写进启动交接与日志。
    struct JITKeysResult {
        /// alreadyCorrect / rewritten / readFailed / writeFailed。
        let state: String
        let rewritten: Bool
        /// 补写前盘上 isJITEnabled / isJITNeeded（读不到为 nil）。
        let diskEnabled: Bool?
        let diskNeeded: Bool?
    }

    /// W14：启动前补写 LCAppInfo 的 JIT 开关（搬回 3.1.13
    /// ContainerStore.ensureJITKeys 的逻辑，但写**生效 JIT 值**而非恒
    /// true——要尊重开关，关了就是关）。只改 isJITEnabled/isJITNeeded
    /// 这两个键，其余键原样保留。启动前磁盘值是场景控制器挂 JIT 的
    /// 依据（LCMultitaskSceneViewController.m:1242 读磁盘），安装时写
    /// 的值可能已过期，只靠安装时写一次不够。
    /// W17：返回详细结果（见 JITKeysResult），不再用一个 Bool 糊弄。
    static func ensureJITKeysDetailed(effectiveJIT: Bool,
                                      folderName: String) -> JITKeysResult {
        let url = AppRegistry.applicationsDirectory
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("LCAppInfo.plist")
        guard let dict = NSDictionary(contentsOf: url)?.mutableCopy()
                as? NSMutableDictionary
        else {
            return JITKeysResult(state: "readFailed", rewritten: false,
                                 diskEnabled: nil, diskNeeded: nil)
        }
        func boolValue(_ key: String) -> Bool? {
            if let b = dict[key] as? Bool { return b }
            if let n = dict[key] as? NSNumber { return n.boolValue }
            return nil
        }
        let diskEnabled = boolValue("isJITEnabled")
        let diskNeeded = boolValue("isJITNeeded")
        guard diskEnabled != effectiveJIT || diskNeeded != effectiveJIT else {
            return JITKeysResult(state: "alreadyCorrect", rewritten: false,
                                 diskEnabled: diskEnabled, diskNeeded: diskNeeded)
        }
        dict["isJITEnabled"] = effectiveJIT
        dict["isJITNeeded"] = effectiveJIT
        let ok = dict.write(to: url, atomically: true)
        return JITKeysResult(state: ok ? "rewritten" : "writeFailed",
                             rewritten: ok,
                             diskEnabled: diskEnabled, diskNeeded: diskNeeded)
    }

    @discardableResult
    static func ensureJITKeys(effectiveJIT: Bool, folderName: String) -> Bool {
        ensureJITKeysDetailed(effectiveJIT: effectiveJIT,
                              folderName: folderName).rewritten
    }

    /// 把某容器的 LCAppInfo 两键重写为给定值（开关切换后下次启动生效）。
    /// 只改这两个键，其余键原样保留；plist 不存在或写不回即抛错。
    static func setJITEnabled(_ enabled: Bool, folderName: String) throws {
        let url = AppRegistry.applicationsDirectory
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("LCAppInfo.plist")
        guard let dict = NSDictionary(contentsOf: url)?.mutableCopy()
                as? NSMutableDictionary
        else {
            throw ApkInstallError.writeFailed(T("LCAppInfo.plist 不存在：") + "\(folderName)")
        }
        dict["isJITEnabled"] = enabled
        dict["isJITNeeded"] = enabled
        guard dict.write(to: url, atomically: true) else {
            throw ApkInstallError.writeFailed(T("写 LCAppInfo.plist 失败：") + "\(folderName)")
        }
    }

    /// 全局 JIT 开关切换后，把每个已装应用的 LCAppInfo 写成它的生效值
    ///（按应用覆盖优先，否则新全局值）。返回（成功数，失败的包名）。
    static func applyJITEnabled(to apps: [InstalledApp]) -> (applied: Int, failed: [String]) {
        var applied = 0
        var failed: [String] = []
        for app in apps {
            do {
                try setJITEnabled(PluginSettings.effectiveJIT(for: app),
                                  folderName: app.folderName)
                applied += 1
            } catch {
                failed.append(app.packageName)
            }
        }
        return (applied, failed)
    }

    // MARK: - 私有

    /// W18：把抽到的 APK 图标转码成真 PNG 写进容器 .app 根目录
    ///（AppIcon60x60@3x.png 180×180 + AppIcon60x60@2x.png
    /// 120×120，iOS 标准名/尺寸）。iconData 可能是 WebP/JPG
    ///（ApkParser 注释），宿主散落 PNG 兜底只认 .png、阶段 1/2
    /// 按标准图标文件读，所以必须经 UIImage 真转码，不能改名。
    /// 源图非方形时等比居中、透明边补齐，不拉伸；透明通道保留
    ///（与插件网格显示的 adaptive 前景层一致，不合成背景层）。
    /// 两份都写成功才返回 true（调用方据此加 CFBundleIcons
    /// 声明）；抽不到/解不出/写不进返回 false 并清掉半成品，
    /// 安装照常、宿主继续占位。
    static func writeGuestIcon(iconData: Data?, to dest: URL) -> Bool {
        guard let iconData, let source = UIImage(data: iconData),
              source.size.width > 0, source.size.height > 0 else {
            return false
        }
        let targets: [(name: String, pixels: CGFloat)] = [
            ("AppIcon60x60@3x.png", 180),
            ("AppIcon60x60@2x.png", 120),
        ]
        var written: [URL] = []
        for target in targets {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: target.pixels, height: target.pixels),
                format: format)
            let rendered = renderer.image { _ in
                let scale = min(target.pixels / source.size.width,
                                target.pixels / source.size.height)
                let drawSize = CGSize(width: source.size.width * scale,
                                      height: source.size.height * scale)
                source.draw(in: CGRect(
                    x: (target.pixels - drawSize.width) / 2,
                    y: (target.pixels - drawSize.height) / 2,
                    width: drawSize.width, height: drawSize.height))
            }
            let url = dest.appendingPathComponent(target.name)
            guard let png = rendered.pngData(),
                  (try? png.write(to: url, options: .atomic)) != nil else {
                for done in written { try? FileManager.default.removeItem(at: done) }
                return false
            }
            written.append(url)
        }
        return true
    }

    /// 用 Husk 上游签名器签一个 Mach-O（可执行文件或 dylib），p12/密码只在内存。
    private static func signFile(_ url: URL, p12: Data, password: String,
                                 ident: String) throws {
        try p12.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var errBuf = [CChar](repeating: 0, count: 512)
            let ok = password.withCString { cPass in
                url.path.withCString { cPath in
                    husk_codesign_dylib(cPath,
                                        raw.baseAddress?.assumingMemoryBound(to: UInt8.self), p12.count,
                                        cPass, ident, &errBuf, errBuf.count)
                }
            }
            guard ok else {
                NSLog("apkcontainer sign err: %@", String(cString: errBuf))
                throw ApkInstallError.signFailed(T("请重试"))
            }
        }
    }
}

private extension Array where Element == String {
    /// [String] → C 的 const char **（临时指针数组，只在闭包内有效）。
    func withCStringArray<T>(_ body: (UnsafePointer<UnsafePointer<CChar>?>?) throws -> T) rethrows -> T {
        var cStrings: [UnsafePointer<CChar>?] = []
        cStrings.reserveCapacity(count)
        for s in self {
            cStrings.append((s as NSString).utf8String)
        }
        return try cStrings.withUnsafeBufferPointer { buf in
            try body(buf.baseAddress)
        }
    }
}
