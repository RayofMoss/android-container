import Foundation

// BackupValidation — w71 fix for the independent-verify
// BLOCKED item: backup import built paths straight from
// manifest/record fields (apps/<id>, registry/<iconFile>)
// with no whitelist, so a crafted shared backup could
// point outside the staging area (../ in id or iconFile)
// and apply would install/move/delete outside it.
// Pure Foundation on purpose: test-backup-validation-w71.py
// compiles this file on the build host and feeds it
// malicious fixtures that must be rejected.
//
// Legit shapes this app itself creates, and only these:
//   packageName = Android package ([A-Za-z0-9._-], no
//                 leading/trailing/consecutive dots)
//   id          = packageName, or packageName#clone<N>
//                 for clones (AppExtras.clone)
//   iconFile    = "<id>.icon" (ApkInstaller / clone), or nil
enum BackupValidation {
    struct AppRef {
        var id: String
        var packageName: String
        var iconFile: String? = nil
    }

    static func isSafePackageName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 255,
              !name.hasPrefix("."), !name.hasSuffix("."),
              !name.contains("..")
        else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_"
                || scalar == "-"
        }
    }

    /// id is used as one path component under apps/, so it
    /// must be exactly the package name or its clone form:
    /// no "/", no "..", no absolute path, nothing else.
    static func isSafeAppID(_ id: String,
                            packageName: String) -> Bool {
        guard isSafePackageName(packageName) else {
            return false
        }
        if id == packageName { return true }
        let prefix = packageName + "#clone"
        guard id.hasPrefix(prefix) else { return false }
        let digits = id.dropFirst(prefix.count)
        return !digits.isEmpty && digits.unicodeScalars
            .allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    /// iconFile is joined onto the registry directory for
    /// reading and for deletion on uninstall, so it must
    /// be exactly this app's own icon basename.
    static func isSafeIconFile(_ iconFile: String?,
                               appID: String) -> Bool {
        guard let iconFile else { return true }
        return iconFile == appID + ".icon"
            && isSafeIconFileName(iconFile)
    }

    /// Basename-only icon name (defense for records already
    /// in the registry, e.g. poisoned before this fix).
    static func isSafeIconFileName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 255,
              name.hasSuffix(".icon"),
              !name.contains("/"), !name.contains("\\"),
              !name.contains(".."),
              (name as NSString).lastPathComponent == name
        else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_"
                || scalar == "-" || scalar == "#"
        }
    }

    /// Whole-backup gate: every manifest entry and every
    /// registry record must be individually safe, ids must
    /// be unique on both sides, and the two sides must
    /// describe exactly the same apps (same id and same
    /// packageName). Any mismatch rejects the whole pack.
    static func validate(manifestApps: [AppRef],
                         records: [AppRef]) -> Bool {
        var manifestByID: [String: String] = [:]
        for app in manifestApps {
            guard isSafeAppID(app.id,
                              packageName: app.packageName),
                  manifestByID[app.id] == nil
            else { return false }
            manifestByID[app.id] = app.packageName
        }
        var recordByID: [String: String] = [:]
        for record in records {
            guard isSafeAppID(record.id,
                              packageName: record.packageName),
                  isSafeIconFile(record.iconFile,
                                 appID: record.id),
                  recordByID[record.id] == nil
            else { return false }
            recordByID[record.id] = record.packageName
        }
        return manifestByID == recordByID
    }
}
