import Compression
import CryptoKit
import Foundation

// ContainerBackup — w71 whole-container backup: installed
// apps (app.apk + splits), guest data, registry, icons and
// settings in one zip; import validates every entry CRC
// and the manifest in a staging area first, confirms
// overwrite in the UI, installs missing apps, then swaps
// data directories with rollback. A failed validation
// changes nothing. Locked apps are gated by callers.
// Template runtime/AOT are not backed up (rebuilt by
// install/template update on restore).
enum ContainerBackup {
    struct Manifest: Codable {
        var version: Int
        var created: String
        var stamp: String
        var apps: [AppEntry]
        /// w72: true = selective backup (only listed apps
        /// + settings); nil = old whole-container backup.
        /// Old importers ignore the extra key; this importer
        /// treats both the same (merge listed apps only).
        var selected: Bool? = nil
        struct AppEntry: Codable {
            var id: String
            var packageName: String
            var label: String
            var locked: Bool
        }
    }

    enum BackupError: Error, LocalizedError {
        case bad(String)
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .bad(let why):
                return T("备份包不对：") + why
            case .tooLarge:
                return T("备份太大（超过 4 GB）")
            }
        }
    }

    // MARK: export (streaming store-only zip)

    /// Backup size of one app (apk + splits + data, tmp
    /// excluded) for the selection picker.
    static func appSize(_ app: InstalledApp) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        func add(_ url: URL) {
            total += Int64((try? fm.attributesOfItem(
                atPath: url.path))?[.size] as? Int64 ?? 0)
        }
        let container = AppRegistry.applicationsDirectory
            .appendingPathComponent(app.folderName,
                                    isDirectory: true)
        add(container.appendingPathComponent("app.apk"))
        let splits = container.appendingPathComponent(
            "splits", isDirectory: true)
        for name in (try? fm.contentsOfDirectory(
            atPath: splits.path)) ?? []
        where name.hasSuffix(".apk") {
            add(splits.appendingPathComponent(name))
        }
        let dataRoot = AppExtras.dataDirectory(for: app)
        if let en = fm.enumerator(
            at: dataRoot,
            includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in en {
                let isFile = (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]))?
                    .isRegularFile ?? false
                guard isFile else { continue }
                let rel = String(url.path.dropFirst(
                    dataRoot.path.count + 1))
                if rel.hasPrefix("tmp/") { continue }
                add(url)
            }
        }
        return total
    }

    static func exportAll(registry: AppRegistry) throws -> URL {
        try export(registry: registry, selectedIDs: nil)
    }

    /// w72: selectedIDs nil = all apps; otherwise only the
    /// listed apps + settings. The staged registry file
    /// carries only selected records so manifest/records
    /// validation holds on import either way.
    static func export(registry: AppRegistry,
                       selectedIDs: Set<String>?)
        throws -> URL {
        let chosen = selectedIDs.map { ids in
            registry.apps.filter { ids.contains($0.id) }
        } ?? registry.apps
        // Never mint a backup whose ids/icon names would
        // fail import validation (e.g. a record poisoned
        // before BackupValidation existed).
        let refs = chosen.map {
            BackupValidation.AppRef(
                id: $0.id, packageName: $0.packageName,
                iconFile: $0.iconFile)
        }
        guard BackupValidation.validate(
            manifestApps: refs, records: refs)
        else { throw BackupError.bad("registry") }
        let fm = FileManager.default
        var entries: [(name: String, url: URL)] = []
        // Registry snapshot with only the chosen records.
        let registryTmp = fm.temporaryDirectory
            .appendingPathComponent(
                "installed-apps-\(UUID().uuidString).json")
        try JSONEncoder().encode(chosen).write(to: registryTmp)
        entries.append(("registry/installed-apps.json",
                        registryTmp))
        for app in chosen {
            guard let icon = app.iconFile else { continue }
            let url = registry.registryDirectory
                .appendingPathComponent(icon)
            if fm.fileExists(atPath: url.path) {
                entries.append(("registry/\(icon)", url))
            }
        }
        let settings = PluginHome.directory
            .appendingPathComponent("settings.json")
        if fm.fileExists(atPath: settings.path) {
            entries.append(("settings/settings.json", settings))
        }
        for app in chosen {
            let container = AppRegistry.applicationsDirectory
                .appendingPathComponent(app.folderName,
                                        isDirectory: true)
            let apk = container.appendingPathComponent("app.apk")
            if fm.fileExists(atPath: apk.path) {
                entries.append(("apps/\(app.id)/app.apk", apk))
            }
            let splits = container.appendingPathComponent(
                "splits", isDirectory: true)
            for name in (try? fm.contentsOfDirectory(
                atPath: splits.path)) ?? []
            where name.hasSuffix(".apk") {
                entries.append((
                    "apps/\(app.id)/splits/\(name)",
                    splits.appendingPathComponent(name)))
            }
            let dataRoot = AppExtras.dataDirectory(for: app)
            if let en = fm.enumerator(
                at: dataRoot,
                includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let url as URL in en {
                    let isFile = (try? url.resourceValues(
                        forKeys: [.isRegularFileKey]))?
                        .isRegularFile ?? false
                    guard isFile else { continue }
                    let rel = String(url.path.dropFirst(
                        dataRoot.path.count + 1))
                    if rel.hasPrefix("tmp/") { continue }
                    entries.append((
                        "apps/\(app.id)/data/\(rel)", url))
                }
            }
        }
        let manifest = Manifest(
            version: 1,
            created: ISO8601DateFormatter().string(from: Date()),
            stamp: ApkInstaller.currentTemplateStamp,
            apps: chosen.map {
                .init(id: $0.id, packageName: $0.packageName,
                      label: $0.label,
                      locked: $0.locked == true)
            },
            selected: selectedIDs != nil ? true : nil)
        let manifestData = try JSONEncoder().encode(manifest)
        let out = fm.temporaryDirectory.appendingPathComponent(
            "安卓容器备份.zip")
        try? fm.removeItem(at: out)
        fm.createFile(atPath: out.path, contents: nil)
        let handle = try FileHandle(forWritingTo: out)
        defer { try? handle.close() }
        var central = Data()
        var offset: UInt64 = 0
        func appendEntry(name: String, url: URL?) throws {
            let nameData = Data(name.utf8)
            var crc: UInt32 = 0
            var size: UInt64 = 0
            if let url {
                (crc, size) = try crcAndSize(of: url)
            } else {
                crc = AppExtras.crc32(manifestData)
                size = UInt64(manifestData.count)
            }
            guard size <= UInt32.max,
                  offset <= UInt32.max else {
                throw BackupError.tooLarge
            }
            var header = Data()
            header.appendLE(UInt32(0x04034b50))
            header.appendLE(UInt16(20))
            header.appendLE(UInt16(0x0800))
            header.appendLE(UInt16(0))
            header.appendLE(UInt16(0)); header.appendLE(UInt16(0))
            header.appendLE(crc)
            header.appendLE(UInt32(size))
            header.appendLE(UInt32(size))
            header.appendLE(UInt16(nameData.count))
            header.appendLE(UInt16(0))
            header.append(nameData)
            try handle.write(contentsOf: header)
            if let url {
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                while true {
                    let chunk = try input.read(
                        upToCount: 1 << 20) ?? Data()
                    if chunk.isEmpty { break }
                    try handle.write(contentsOf: chunk)
                }
            } else {
                try handle.write(contentsOf: manifestData)
            }
            var cen = Data()
            cen.appendLE(UInt32(0x02014b50))
            cen.appendLE(UInt16(20)); cen.appendLE(UInt16(20))
            cen.appendLE(UInt16(0x0800)); cen.appendLE(UInt16(0))
            cen.appendLE(UInt16(0)); cen.appendLE(UInt16(0))
            cen.appendLE(crc)
            cen.appendLE(UInt32(size)); cen.appendLE(UInt32(size))
            cen.appendLE(UInt16(nameData.count))
            cen.appendLE(UInt16(0)); cen.appendLE(UInt16(0))
            cen.appendLE(UInt16(0)); cen.appendLE(UInt16(0))
            cen.appendLE(UInt32(0))
            cen.appendLE(UInt32(offset))
            cen.append(nameData)
            central.append(cen)
            offset += UInt64(header.count) + size
            guard offset <= UInt32.max else {
                throw BackupError.tooLarge
            }
        }
        try appendEntry(name: "container-backup.json", url: nil)
        for entry in entries {
            try appendEntry(name: entry.name, url: entry.url)
        }
        let count = entries.count + 1
        var end = Data()
        end.appendLE(UInt32(0x06054b50))
        end.appendLE(UInt16(0)); end.appendLE(UInt16(0))
        end.appendLE(UInt16(min(count, 0xffff)))
        end.appendLE(UInt16(min(count, 0xffff)))
        end.appendLE(UInt32(central.count))
        end.appendLE(UInt32(offset))
        end.appendLE(UInt16(0))
        try handle.write(contentsOf: central)
        try handle.write(contentsOf: end)
        try? fm.removeItem(at: registryTmp)
        NSLog("apkcontainer backup: export apps=%d files=%d selected=%d src=0e04bc77",
              manifest.apps.count, count,
              selectedIDs != nil ? 1 : 0)
        return out
    }

    private static func crcAndSize(
        of url: URL) throws -> (UInt32, UInt64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var crc: UInt32 = 0xFFFFFFFF
        var size: UInt64 = 0
        while true {
            let chunk = try handle.read(upToCount: 1 << 20)
                ?? Data()
            if chunk.isEmpty { break }
            size += UInt64(chunk.count)
            for byte in chunk {
                crc = AppExtras.crcTable[
                    Int((crc ^ UInt32(byte)) & 0xff)]
                    ^ (crc >> 8)
            }
        }
        return (crc ^ 0xFFFFFFFF, size)
    }

    // MARK: import (validate in staging, then apply)

    struct Staged {
        let dir: URL
        let manifest: Manifest
        let records: [InstalledApp]
    }

    static func validateAndStage(zipURL: URL) throws -> Staged {
        let fm = FileManager.default
        let scoped = zipURL
            .startAccessingSecurityScopedResource()
        defer {
            if scoped {
                zipURL.stopAccessingSecurityScopedResource()
            }
        }
        let staging = PluginHome.directory
            .appendingPathComponent(
                "RestoreStaging-\(UUID().uuidString)",
                isDirectory: true)
        do {
            try fm.createDirectory(
                at: staging, withIntermediateDirectories: true)
            let count = try unzipVerified(zipURL, to: staging)
            let manifestURL = staging.appendingPathComponent(
                "container-backup.json")
            guard let manifestData = try? Data(
                    contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(
                    Manifest.self, from: manifestData),
                  manifest.version == 1
            else { throw BackupError.bad("manifest") }
            var records: [InstalledApp] = []
            let registryURL = staging.appendingPathComponent(
                "registry/installed-apps.json")
            if let data = try? Data(contentsOf: registryURL) {
                guard let decoded = try? JSONDecoder().decode(
                    [InstalledApp].self, from: data)
                else { throw BackupError.bad("registry") }
                records = decoded
            }
            let settingsURL = staging.appendingPathComponent(
                "settings/settings.json")
            if let data = try? Data(contentsOf: settingsURL),
               (try? JSONSerialization.jsonObject(
                   with: data)) == nil {
                throw BackupError.bad("settings")
            }
            // Field-level traversal gate (independent-verify
            // BLOCKED fix): manifest id / record id /
            // packageName / iconFile are whitelisted and the
            // manifest and records must describe exactly the
            // same apps, before any of them is joined onto a
            // path below or in apply(). Any mismatch rejects
            // the whole pack; staging is removed by catch.
            guard BackupValidation.validate(
                manifestApps: manifest.apps.map {
                    .init(id: $0.id,
                          packageName: $0.packageName)
                },
                records: records.map {
                    .init(id: $0.id,
                          packageName: $0.packageName,
                          iconFile: $0.iconFile)
                })
            else { throw BackupError.bad("manifest") }
            for app in manifest.apps {
                let base = staging.appendingPathComponent(
                    "apps/\(app.id)", isDirectory: true)
                let hasApk = fm.fileExists(
                    atPath: base.appendingPathComponent(
                        "app.apk").path)
                let hasData = fm.fileExists(
                    atPath: base.appendingPathComponent(
                        "data").path)
                guard hasApk || hasData else {
                    throw BackupError.bad(app.packageName)
                }
            }
            NSLog("apkcontainer backup: staged apps=%d files=%d src=0e04bc77",
                  manifest.apps.count, count)
            return Staged(dir: staging, manifest: manifest,
                          records: records)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// Apply a validated staging area. Missing apps install
    /// first (existing data untouched on failure), data
    /// directories swap with rollback, settings/registry
    /// merge last.
    static func apply(_ staged: Staged,
                      registry: AppRegistry) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: staged.dir) }
        // Defense in depth: re-run the field gate here so
        // apply() never joins an unvalidated id/iconFile
        // onto a path, however the Staged value was built.
        guard BackupValidation.validate(
            manifestApps: staged.manifest.apps.map {
                .init(id: $0.id, packageName: $0.packageName)
            },
            records: staged.records.map {
                .init(id: $0.id,
                      packageName: $0.packageName,
                      iconFile: $0.iconFile)
            })
        else { throw BackupError.bad("manifest") }
        var targets: [String: InstalledApp] = [:]
        for entry in staged.manifest.apps {
            if let existing = registry.apps.first(
                where: { $0.id == entry.id }) {
                targets[entry.id] = existing
                continue
            }
            let base = staged.dir.appendingPathComponent(
                "apps/\(entry.id)", isDirectory: true)
            let apk = base.appendingPathComponent("app.apk")
            guard fm.fileExists(atPath: apk.path) else {
                throw BackupError.bad(entry.packageName)
            }
            let splitsDir = base.appendingPathComponent(
                "splits", isDirectory: true)
            let splits = ((try? fm.contentsOfDirectory(
                at: splitsDir, includingPropertiesForKeys: nil))
                ?? []).filter {
                    $0.pathExtension.lowercased() == "apk"
                }
            let installed = try await ApkInstaller.install(
                apkURL: apk, splitURLs: splits,
                registry: registry,
                allowLockedOverwrite: true) { _, _ in }
            targets[entry.id] = installed
        }
        // Swap data directories with rollback.
        var swapped: [(dest: URL, rollback: URL)] = []
        do {
            for entry in staged.manifest.apps {
                guard let target = targets[entry.id] else {
                    continue
                }
                let stagedData = staged.dir
                    .appendingPathComponent(
                        "apps/\(entry.id)/data",
                        isDirectory: true)
                guard fm.fileExists(atPath: stagedData.path)
                else { continue }
                let dest = AppExtras.dataDirectory(for: target)
                let rollback = dest.deletingLastPathComponent()
                    .appendingPathComponent(
                        "\(target.dataUUID).rollback-"
                        + UUID().uuidString,
                        isDirectory: true)
                var movedOld = false
                if fm.fileExists(atPath: dest.path) {
                    try fm.moveItem(at: dest, to: rollback)
                    movedOld = true
                }
                do {
                    try fm.moveItem(at: stagedData, to: dest)
                } catch {
                    if movedOld {
                        try? fm.moveItem(at: rollback, to: dest)
                    }
                    throw error
                }
                if movedOld {
                    swapped.append((dest, rollback))
                }
            }
        } catch {
            for item in swapped.reversed() {
                try? fm.removeItem(at: item.dest)
                try? fm.moveItem(at: item.rollback,
                                 to: item.dest)
            }
            throw error
        }
        for item in swapped {
            try? fm.removeItem(at: item.rollback)
        }
        // Settings + registry merge (backup record fields,
        // current folder/dataUUID kept).
        let stagedSettings = staged.dir.appendingPathComponent(
            "settings/settings.json")
        if fm.fileExists(atPath: stagedSettings.path) {
            let dest = PluginHome.directory
                .appendingPathComponent("settings.json")
            try? fm.removeItem(at: dest)
            try? fm.copyItem(at: stagedSettings, to: dest)
        }
        for name in (try? fm.contentsOfDirectory(
            atPath: staged.dir.appendingPathComponent(
                "registry").path)) ?? []
        where name.hasSuffix(".icon") {
            let dest = registry.registryDirectory
                .appendingPathComponent(name)
            try? fm.removeItem(at: dest)
            try? fm.copyItem(
                at: staged.dir.appendingPathComponent(
                    "registry/\(name)"), to: dest)
        }
        for record in staged.records {
            guard let target = targets[record.id] else {
                continue
            }
            var merged = InstalledApp(
                recordID: record.recordID,
                packageName: record.packageName,
                label: record.label,
                versionName: record.versionName,
                versionCode: record.versionCode,
                folderName: target.folderName,
                dataUUID: target.dataUUID,
                installedAt: record.installedAt,
                iconFile: record.iconFile,
                jitOverride: record.jitOverride,
                multitaskOverride: record.multitaskOverride,
                networkOverride: record.networkOverride,
                storageOverride: record.storageOverride,
                clipboardOverride: record.clipboardOverride,
                locationOverride: record.locationOverride,
                cameraOverride: record.cameraOverride,
                microphoneOverride: record.microphoneOverride,
                notificationsOverride:
                    record.notificationsOverride,
                photosOverride: record.photosOverride,
                bluetoothOverride: record.bluetoothOverride,
                contactsOverride: record.contactsOverride,
                calendarOverride: record.calendarOverride,
                cloneOf: record.cloneOf, folder: record.folder,
                hidden: record.hidden, locked: record.locked,
                signerFingerprint: record.signerFingerprint,
                appCategory: record.appCategory)
            merged.renderScale = record.renderScale
            merged.fpsCap = record.fpsCap
            merged.lastLaunchedAt = record.lastLaunchedAt
            merged.disabled = record.disabled
            registry.upsert(merged)
        }
        NSLog("apkcontainer backup: import ok apps=%d src=0e04bc77",
              staged.manifest.apps.count)
    }

    /// Zip reader verifying CRC32 of every entry; path
    /// traversal rejected. Returns entry count.
    private static func unzipVerified(_ zipURL: URL,
                                      to root: URL) throws -> Int {
        let data = try Data(contentsOf: zipURL)
        let fm = FileManager.default
        var pos = 0
        var count = 0
        while pos + 30 <= data.count {
            let sig = data.runtimeLE32(pos)
            if sig == 0x02014b50 || sig == 0x06054b50 { break }
            guard sig == 0x04034b50 else {
                throw BackupError.bad("zip")
            }
            let flags = data.runtimeLE16(pos + 6)
            let method = data.runtimeLE16(pos + 8)
            let crc = data.runtimeLE32(pos + 14)
            let compSize = Int(data.runtimeLE32(pos + 18))
            let nameLen = Int(data.runtimeLE16(pos + 26))
            let extraLen = Int(data.runtimeLE16(pos + 28))
            let nameStart = pos + 30
            guard flags & 0x0008 == 0, compSize >= 0,
                  nameStart + nameLen + extraLen + compSize
                    <= data.count
            else { throw BackupError.bad("zip") }
            let name = String(
                data: data[nameStart..<(nameStart + nameLen)],
                encoding: .utf8) ?? ""
            let bodyStart = nameStart + nameLen + extraLen
            let body = data[bodyStart..<(bodyStart + compSize)]
            pos = bodyStart + compSize
            if name.hasSuffix("/") { continue }
            guard !name.isEmpty, !name.hasPrefix("/"),
                  !name.split(separator: "/").contains("..")
            else { throw BackupError.bad(name) }
            let plain: Data?
            if method == 0 {
                plain = Data(body)
            } else if method == 8 {
                plain = inflate(Data(body))
            } else {
                plain = nil
            }
            guard let plain,
                  AppExtras.crc32(plain) == crc else {
                throw BackupError.bad(name)
            }
            let dest = root.appendingPathComponent(name)
            try fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try plain.write(to: dest, options: .atomic)
            count += 1
        }
        guard count > 0 else { throw BackupError.bad("zip") }
        return count
    }

    private static func inflate(_ data: Data) -> Data? {
        var out = Data()
        let chunk = 1 << 20
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>
                .allocate(capacity: chunk),
            dst_size: chunk,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0, state: nil)
        defer { stream.dst_ptr.deallocate() }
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
                stream.dst_size = chunk
                let status = compression_stream_process(
                    &stream,
                    Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.dst_size
                out.append(stream.dst_ptr, count: produced)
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
