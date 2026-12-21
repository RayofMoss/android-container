import Foundation
import Compression

// AppExtras — 克隆 / 应用锁 / 数据备份恢复。
// 克隆：复制容器 .app（新目录名/新 bundle id/新 dataUUID），
// 数据目录全新，APK 内包名不变；登记 recordID 带 #cloneN。
// 锁：见 AppLock.swift（w71 盐+迭代哈希、改/忘/删）。备份：store-only ZIP 写出、store/deflate 读入，
// 路径穿越校验。

enum AppExtras {
    static func proof(_ line: String) {
        NSLog("apkcontainer extras: %@", line)
    }

    // MARK: 克隆

    static func clone(_ app: InstalledApp, registry: AppRegistry) throws -> InstalledApp {
        let fm = FileManager.default
        let appsDir = AppRegistry.applicationsDirectory
        var n = 2
        while registry.apps.contains(where: {
            $0.id == "\(app.packageName)#clone\(n)" }) { n += 1 }
        let recordID = "\(app.packageName)#clone\(n)"
        let folderName = "\(app.packageName).clone\(n).app"
        let src = appsDir.appendingPathComponent(app.folderName, isDirectory: true)
        let dest = appsDir.appendingPathComponent(folderName, isDirectory: true)
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.copyItem(at: src, to: dest)
        let dataUUID = UUID().uuidString
        let label = "\(app.label) \(n)"
        let bundleID = "com.husk.guest.\(app.packageName).clone\(n)"
        // Info.plist：新 bundle id + 显示名。
        let infoURL = dest.appendingPathComponent("Info.plist")
        if let dict = NSDictionary(contentsOf: infoURL)?.mutableCopy()
            as? NSMutableDictionary {
            dict["CFBundleIdentifier"] = bundleID
            dict["CFBundleDisplayName"] = label
            dict["CFBundleName"] = label
            dict.write(to: infoURL, atomically: true)
        }
        // LCAppInfo：新 dataUUID / bundlePath / containers。
        let lcURL = dest.appendingPathComponent("LCAppInfo.plist")
        if let dict = NSDictionary(contentsOf: lcURL)?.mutableCopy()
            as? NSMutableDictionary {
            dict["LCOrignalBundleIdentifier"] = bundleID
            dict["LCDataUUID"] = dataUUID
            dict["bundlePath"] = folderName
            dict["LCContainers"] = [["folderName": dataUUID, "name": "Default"]]
            dict.write(to: lcURL, atomically: true)
        }
        // 数据目录集（与安装器一致）。
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appDataDir = docs.appendingPathComponent(
            "Data/Application", isDirectory: true)
            .appendingPathComponent(dataUUID, isDirectory: true)
        for sub in ["Documents", "Documents/Inbox", "Library/Preferences",
                    "Library/Caches", "Library/Application Support",
                    "Library/Cookies", "Library/WebKit", "SystemData", "tmp"] {
            try? fm.createDirectory(
                at: appDataDir.appendingPathComponent(sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        let containerInfo = ["bundleId": bundleID]
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: containerInfo, format: .xml, options: 0) {
            try? data.write(to: appDataDir.appendingPathComponent(
                "LCContainerInfo.plist"), options: .atomic)
        }
        GpuSettingsFile.write(to: appDataDir.appendingPathComponent(
            "Documents", isDirectory: true))
        var iconFile: String?
        if let old = app.iconFile,
           BackupValidation.isSafeIconFileName(old) {
            iconFile = "\(recordID).icon"
            try? fm.copyItem(
                at: registry.registryDirectory.appendingPathComponent(old),
                to: registry.registryDirectory.appendingPathComponent(iconFile!))
        }
        var record = app
        record.recordID = recordID
        record = InstalledApp(
            recordID: recordID, packageName: app.packageName, label: label,
            versionName: app.versionName, versionCode: app.versionCode,
            folderName: folderName, dataUUID: dataUUID,
            installedAt: Date(), iconFile: iconFile,
            jitOverride: app.jitOverride,
            multitaskOverride: app.multitaskOverride,
            networkOverride: app.networkOverride,
            storageOverride: app.storageOverride,
            clipboardOverride: app.clipboardOverride,
            locationOverride: app.locationOverride,
            cameraOverride: app.cameraOverride,
            microphoneOverride: app.microphoneOverride,
            notificationsOverride: app.notificationsOverride,
            photosOverride: app.photosOverride,
            bluetoothOverride: app.bluetoothOverride,
            contactsOverride: app.contactsOverride,
            calendarOverride: app.calendarOverride,
            cloneOf: app.packageName, folder: app.folder,
            hidden: app.hidden, locked: app.locked,
            signerFingerprint: app.signerFingerprint,
            appCategory: app.appCategory)
        registry.upsert(record)
        proof("clone ok id=\(recordID)")
        return record
    }

    // MARK: 应用锁（实现见 AppLock.swift）

    /// Face ID / 设备密码（系统认证），解锁启动用。
    static func authenticate(completion: @escaping (Bool) -> Void) {
        AppLock.authenticate(reason: T("解锁应用")) { ok in
            if ok { AppLock.noteFaceUnlockSuccess() }
            completion(ok)
        }
    }

    // MARK: 备份 / 恢复（ZIP）

    static func dataDirectory(for app: InstalledApp) -> URL {
        FileManager.default.urls(for: .documentDirectory,
                                 in: .userDomainMask)[0]
            .appendingPathComponent("Data/Application", isDirectory: true)
            .appendingPathComponent(app.dataUUID, isDirectory: true)
    }

    /// 打包应用数据为 zip（store-only），返回临时文件。
    static func exportBackup(_ app: InstalledApp) throws -> URL {
        let root = dataDirectory(for: app)
        let fm = FileManager.default
        var entries: [(name: String, url: URL)] = []
        if let en = fm.enumerator(at: root,
                                  includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in en {
                let isFile = (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                guard isFile else { continue }
                let rel = String(url.path.dropFirst(root.path.count + 1))
                if rel.hasPrefix("tmp/") { continue }
                entries.append((rel, url))
            }
        }
        let meta: [String: Any] = ["packageName": app.packageName,
                                   "label": app.label,
                                   "versionName": app.versionName ?? ""]
        let metaData = try JSONSerialization.data(withJSONObject: meta)
        let out = fm.temporaryDirectory.appendingPathComponent(
            "\(app.label)-backup.zip")
        var zip = Data()
        var central = Data()
        func appendEntry(name: String, data: Data) {
            let nameData = Data(name.utf8)
            let crc = crc32(data)
            let offset = zip.count
            zip.appendLE(UInt32(0x04034b50)); zip.appendLE(UInt16(20))
            zip.appendLE(UInt16(0x0800)); zip.appendLE(UInt16(0))
            zip.appendLE(UInt16(0)); zip.appendLE(UInt16(0))
            zip.appendLE(crc); zip.appendLE(UInt32(data.count))
            zip.appendLE(UInt32(data.count))
            zip.appendLE(UInt16(nameData.count)); zip.appendLE(UInt16(0))
            zip.append(nameData); zip.append(data)
            central.appendLE(UInt32(0x02014b50)); central.appendLE(UInt16(20))
            central.appendLE(UInt16(20)); central.appendLE(UInt16(0x0800))
            central.appendLE(UInt16(0)); central.appendLE(UInt16(0))
            central.appendLE(UInt16(0)); central.appendLE(crc)
            central.appendLE(UInt32(data.count))
            central.appendLE(UInt32(data.count))
            central.appendLE(UInt16(nameData.count))
            central.appendLE(UInt16(0)); central.appendLE(UInt16(0))
            central.appendLE(UInt16(0)); central.appendLE(UInt16(0))
            central.appendLE(UInt32(0)); central.appendLE(UInt32(offset))
            central.append(nameData)
        }
        appendEntry(name: "androidcontainer-backup.json", data: metaData)
        for e in entries {
            if let data = try? Data(contentsOf: e.url) {
                appendEntry(name: e.name, data: data)
            }
        }
        let centralOffset = zip.count
        zip.append(central)
        zip.appendLE(UInt32(0x06054b50)); zip.appendLE(UInt16(0))
        zip.appendLE(UInt16(0))
        zip.appendLE(UInt16(entries.count + 1))
        zip.appendLE(UInt16(entries.count + 1))
        zip.appendLE(UInt32(central.count))
        zip.appendLE(UInt32(centralOffset)); zip.appendLE(UInt16(0))
        try zip.write(to: out, options: .atomic)
        proof("backup export files=\(entries.count) bytes=\(zip.count)")
        return out
    }

    /// 恢复 zip 到应用数据目录（覆盖同名文件）。返回文件数。
    static func importBackup(_ app: InstalledApp, zipURL: URL) throws -> Int {
        let data = try Data(contentsOf: zipURL)
        let root = dataDirectory(for: app)
        let fm = FileManager.default
        var count = 0
        var pos = 0
        while pos + 30 <= data.count {
            let sig = data.le32(pos)
            if sig == 0x02014b50 || sig == 0x06054b50 { break }
            guard sig == 0x04034b50 else { break }
            let method = data.le16(pos + 8)
            let compSize = Int(data.le32(pos + 18))
            let nameLen = Int(data.le16(pos + 26))
            let extraLen = Int(data.le16(pos + 28))
            let nameStart = pos + 30
            guard nameStart + nameLen + extraLen + compSize <= data.count
            else { break }
            let name = String(data: data[nameStart..<(nameStart + nameLen)],
                              encoding: .utf8) ?? ""
            let bodyStart = nameStart + nameLen + extraLen
            let body = data[bodyStart..<(bodyStart + compSize)]
            pos = bodyStart + compSize
            // 路径穿越校验。
            if name.isEmpty || name.hasPrefix("/")
                || name.split(separator: "/").contains("..") { continue }
            if name == "androidcontainer-backup.json" { continue }
            if name.hasSuffix("/") { continue }
            let plain: Data?
            if method == 0 {
                plain = Data(body)
            } else if method == 8 {
                plain = inflate(Data(body))
            } else {
                plain = nil
            }
            guard let plain else { continue }
            let dest = root.appendingPathComponent(name)
            try? fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try plain.write(to: dest, options: .atomic)
            count += 1
        }
        proof("backup import files=\(count)")
        return count
    }

    private static func inflate(_ data: Data) -> Data? {
        // raw deflate via Compression (zlib windowBits -15 equivalent:
        // COMPRESSION_ZLIB expects raw deflate stream).
        var out = Data()
        let chunk = 1 << 20
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: chunk),
            dst_size: chunk, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0, state: nil)
        defer { stream.dst_ptr.deallocate() }
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE,
                                      COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { return nil }
        defer { compression_stream_destroy(&stream) }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data? in
            guard let base = raw.baseAddress else { return nil }
            stream.src_ptr = base.assumingMemoryBound(to: UInt8.self)
            stream.src_size = data.count
            while true {
                stream.dst_size = chunk
                let status = compression_stream_process(
                    &stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.dst_size
                out.append(stream.dst_ptr, count: produced)
                if status == COMPRESSION_STATUS_END { return out }
                if status != COMPRESSION_STATUS_OK { return nil }
                if produced == 0 && stream.src_size == 0 { return nil }
            }
        }
    }

    static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1
        }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for b in data {
            crc = crcTable[Int((crc ^ UInt32(b)) & 0xff)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }
}

extension Data {
    mutating func appendLE(_ v: UInt16) {
        append(UInt8(v & 0xff)); append(UInt8(v >> 8))
    }
    mutating func appendLE(_ v: UInt32) {
        append(UInt8(v & 0xff)); append(UInt8((v >> 8) & 0xff))
        append(UInt8((v >> 16) & 0xff)); append(UInt8(v >> 24))
    }
    func le16(_ at: Int) -> UInt16 {
        UInt16(self[at]) | (UInt16(self[at + 1]) << 8)
    }
    func le32(_ at: Int) -> UInt32 {
        UInt32(self[at]) | (UInt32(self[at + 1]) << 8)
            | (UInt32(self[at + 2]) << 16) | (UInt32(self[at + 3]) << 24)
    }
}
