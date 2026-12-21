import Foundation

// UUIDReconcile — w71: LCAppInfo data UUID vs registry.
//
// Root cause (device screenshot 2026-12-20, geek edition):
// template update died at validate() with "LCAppInfo 数据
// UUID 与登记不一致". The registry copy of dataUUID is only
// a cache; the host truth is LCAppInfo.plist on disk, and
// several writers legitimately change it without telling
// this plugin:
//   * the other edition (geek/clean keep separate registry
//     folders AndroidContainer/ vs AndroidContainerClean/
//     but share Applications/<package>.app and the same
//     guest bundle id; installing the same APK in the other
//     edition found no old record there, minted a fresh
//     UUID and overwrote LCAppInfo, leaving this edition's
//     registry stale);
//   * host data-profile switch / delete fallback
//     (ContainerDataProfileManager.setActiveProfile writes
//     LCDataUUID directly);
//   * host migration orphan relink (HostMigrationService
//     rewrites LCDataUUID to the recovered data container);
//   * host scan regenerating LCDataUUID when the stored
//     value is missing or not a valid UUID
//     (GnoixContainerManager scanInstalledApps).
// In every case the guest data lives under the disk UUID,
// so refusing to update (old behaviour) strands the app on
// the old template forever and launch handoff files go to
// the stale data directory. Healing = adopt the disk UUID
// into the registry, but only when container ownership is
// proven; anything unprovable still fails, once.
//
// Pure Foundation on purpose: test-uuid-reconcile-w71.py
// compiles this file on the build host and feeds it
// fixtures (heal / foreign / claimed / traversal / case).
enum UUIDReconcile {
    enum Decision: Equatable {
        /// Disk UUID already equals the registry copy.
        case match
        /// Adopt diskUUID into the registry. kind is
        /// "uuid" (different UUID) or "case" (same UUID,
        /// different letter case on disk).
        case heal(diskUUID: String, kind: String)
        /// Cannot prove ownership; reason is a stable log
        /// code: uuid-missing / uuid-invalid / uuid-foreign
        /// / uuid-claimed / uuid-unsafe.
        case fail(reason: String)
    }

    /// Expected guest bundle id for a record: clones carry
    /// the .clone<N> suffix in both folder and bundle id
    /// (AppExtras.clone); originals are plain.
    static func expectedBundleID(packageName: String,
                                 recordID: String) -> String {
        let base = "com.husk.guest." + packageName
        let prefix = packageName + "#clone"
        guard recordID.hasPrefix(prefix) else { return base }
        let digits = recordID.dropFirst(prefix.count)
        guard !digits.isEmpty,
              digits.unicodeScalars.allSatisfy({
                  $0 >= "0" && $0 <= "9"
              })
        else { return base }
        return base + ".clone" + String(digits)
    }

    /// Expected container folder name for a record.
    static func expectedFolderName(packageName: String,
                                   recordID: String) -> String {
        let prefix = packageName + "#clone"
        guard recordID.hasPrefix(prefix) else {
            return packageName + ".app"
        }
        let digits = recordID.dropFirst(prefix.count)
        guard !digits.isEmpty,
              digits.unicodeScalars.allSatisfy({
                  $0 >= "0" && $0 <= "9"
              })
        else { return packageName + ".app" }
        return packageName + ".clone" + String(digits) + ".app"
    }

    /// Decide from already-read disk values. The caller
    /// reads LCAppInfo.plist / Info.plist and verifies the
    /// container app.apk package name separately; this
    /// function never touches the filesystem.
    ///
    /// - diskUUID: LCAppInfo LCDataUUID, nil when the file
    ///   or key is missing/unreadable.
    /// - infoBundleID: Info.plist CFBundleIdentifier.
    /// - lcBundleID: LCAppInfo LCOrignalBundleIdentifier
    ///   (host spelling), nil when absent.
    /// - claimedByOther: another registry record already
    ///   owns diskUUID (adopting it would merge two apps'
    ///   data directories).
    static func decide(packageName: String,
                       recordID: String,
                       folderName: String,
                       registryUUID: String,
                       diskUUID: String?,
                       infoBundleID: String?,
                       lcBundleID: String?,
                       claimedByOther: Bool) -> Decision {
        // Path safety first: the record must point at
        // exactly its own container folder, one component,
        // no traversal, no absolute path. A poisoned or
        // foreign folder name never heals.
        guard BackupValidation.isSafePackageName(packageName),
              BackupValidation.isSafeAppID(recordID,
                                           packageName: packageName),
              folderName == expectedFolderName(
                  packageName: packageName, recordID: recordID)
        else { return .fail(reason: "uuid-unsafe") }

        guard let diskUUID, !diskUUID.isEmpty else {
            return .fail(reason: "uuid-missing")
        }
        guard UUID(uuidString: diskUUID) != nil else {
            return .fail(reason: "uuid-invalid")
        }
        if diskUUID == registryUUID {
            return .match
        }
        if claimedByOther {
            return .fail(reason: "uuid-claimed")
        }
        // Same UUID, different letter case: identity is
        // already proven by the UUID itself; adopt the
        // disk spelling so string comparisons against the
        // host (running sessions, scene VCs) line up.
        if diskUUID.uppercased() == registryUUID.uppercased() {
            return .heal(diskUUID: diskUUID, kind: "case")
        }
        // Ownership: both bundle-id witnesses must name
        // this record's guest bundle. Info.plist is
        // required; LCAppInfo's original-id key is written
        // by installer and host scan alike, so a missing or
        // contradicting value means this container is not
        // provably ours.
        let expected = expectedBundleID(
            packageName: packageName, recordID: recordID)
        guard infoBundleID == expected,
              lcBundleID == expected
        else { return .fail(reason: "uuid-foreign") }
        return .heal(diskUUID: diskUUID, kind: "uuid")
    }
}
