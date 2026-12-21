import Foundation
import SwiftUI
import UIKit
import CryptoKit
import LocalAuthentication

// AppLock — w71 应用锁密码：更改 / 忘记（面容 ID/设备密码）/ 删除。
// Moss 2026-12-18 决定删掉旧的备用码功能：入口/文案全删，
// 已存哈希迁移时清除；忘记密码只剩面容 ID/设备密码重设。
//
// 存储（宿主 UserDefaults，与旧版同一处，不进用户可见的
// settings.json，免得在文件 App 里改哈希绕过）：
//   androidcontainer.lockRecord   v2 记录 "v2:<迭代>:<盐hex>:<哈希hex>"
//   androidcontainer.lockHash     旧版无盐 SHA256 hex（只读兼容）
//   androidcontainer.lockFails / lockUntil  错误计数与锁定截止
// 旧密码验证成功即自动升级为 v2（盐+迭代）并删旧键，不丢密码。
// 防爆破：连续错 5 次起锁定 30 秒并逐次翻倍（上限 15 分钟），
// 成功清零；锁定期间不验、不计数。
// 无后门：没有密码记录时改/删/重设都要面容 ID 通过；
// 面容/设备密码不可用则无法重设（界面明说，不留死入口）。
// w71 修复：关锁/克隆/备份/恢复/删除/重装先过 AppLockVerifyView
// （旧密码或面容，防爆破共用计数）；首次设置成功前不落盘 locked、
// 流程页禁下滑取消；无密码记录的孤儿 locked 标记自动清理不锁死。

enum AppLock {
    private static let recordKey = "androidcontainer.lockRecord"
    /// 旧备用码哈希键（功能已删）：迁移时清除，不再读写。
    private static let legacyRecoveryKey =
        "androidcontainer.lockRecovery"
    private static let legacyKey = "androidcontainer.lockHash"
    private static let failsKey = "androidcontainer.lockFails"
    private static let untilKey = "androidcontainer.lockUntil"
    static let iterations = 100_000
    static let minLength = 4

    private static var defaults: UserDefaults { .standard }

    static var hasPassword: Bool {
        purgeLegacyRecovery()
        return record != nil || legacyHash != nil
    }

    /// 迁移清除旧备用码哈希（只删，不读、不验）。
    static func purgeLegacyRecovery() {
        if defaults.object(forKey: legacyRecoveryKey) != nil {
            defaults.removeObject(forKey: legacyRecoveryKey)
            proof("lock legacy field purged")
        }
    }
    static var isLegacy: Bool { record == nil && legacyHash != nil }

    private static var record: String? {
        defaults.string(forKey: recordKey).flatMap {
            $0.isEmpty ? nil : $0
        }
    }
    private static var legacyHash: String? {
        defaults.string(forKey: legacyKey).flatMap {
            $0.isEmpty ? nil : $0
        }
    }

    enum VerifyResult: Equatable {
        case ok
        case wrong
        case lockedOut(seconds: Int)
        case unavailable
    }

    /// 锁定剩余秒数（0 = 没锁）。
    static var lockoutRemaining: Int {
        let until = defaults.double(forKey: untilKey)
        let left = until - Date().timeIntervalSince1970
        return left > 0 ? Int(left.rounded(.up)) : 0
    }

    // MARK: 哈希（盐 + 迭代 SHA256，常量时间比较）

    private static func derive(_ secret: String, salt: Data,
                               iterations: Int) -> Data {
        var h = Data(SHA256.hash(data: salt + Data(secret.utf8)))
        var i = 1
        while i < iterations {
            h = Data(SHA256.hash(data: h + salt))
            i += 1
        }
        return h
    }

    private static func makeRecord(_ secret: String) -> String {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes {
            Data($0)
        }
        let hash = derive(secret, salt: salt, iterations: iterations)
        return "v2:\(iterations):\(hex(salt)):\(hex(hash))"
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func unhex(_ s: String) -> Data? {
        guard s.count % 2 == 0 else { return nil }
        var out = Data()
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let b = UInt8(s[idx..<next], radix: 16)
            else { return nil }
            out.append(b)
            idx = next
        }
        return out
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private static func check(_ secret: String,
                              against stored: String) -> Bool {
        let parts = stored.split(separator: ":").map(String.init)
        guard parts.count == 4, parts[0] == "v2",
              let iter = Int(parts[1]), iter > 0, iter <= 10_000_000,
              let salt = unhex(parts[2]),
              let want = unhex(parts[3]) else { return false }
        return constantTimeEqual(
            derive(secret, salt: salt, iterations: iter), want)
    }

    // MARK: 错误计数 / 锁定

    private static func registerFailure() {
        let fails = defaults.integer(forKey: failsKey) + 1
        defaults.set(fails, forKey: failsKey)
        if fails >= 5 {
            let over = min(fails - 5, 5)
            let delay = min(30.0 * pow(2.0, Double(over)), 900.0)
            defaults.set(Date().timeIntervalSince1970 + delay,
                         forKey: untilKey)
            proof("lock lockout fails=\(fails) delay=\(Int(delay))")
        } else {
            proof("lock wrong fails=\(fails)")
        }
    }

    /// 面容解锁成功（设备主人）清错误计数。
    static func noteFaceUnlockSuccess() { resetFailures() }

    private static func resetFailures() {
        defaults.removeObject(forKey: failsKey)
        defaults.removeObject(forKey: untilKey)
    }

    // MARK: 验证

    static func verifyPassword(_ password: String) -> VerifyResult {
        let left = lockoutRemaining
        if left > 0 { return .lockedOut(seconds: left) }
        if let record {
            if check(password, against: record) {
                resetFailures()
                proof("lock verify ok v2")
                return .ok
            }
            registerFailure()
            return .wrong
        }
        if let legacyHash {
            // 旧版无盐 SHA256：验中即升级 v2 并删旧键。
            let digest = Data(SHA256.hash(data: Data(password.utf8)))
            if let want = unhex(legacyHash),
               constantTimeEqual(digest, want) {
                defaults.set(makeRecord(password), forKey: recordKey)
                defaults.removeObject(forKey: legacyKey)
                resetFailures()
                proof("lock verify ok legacy migrated=v2")
                return .ok
            }
            registerFailure()
            return .wrong
        }
        return .unavailable
    }


    // MARK: 设置 / 删除

    /// 设新密码（调用方已完成旧密码/面容验证，或首次设置）。
    static func setPassword(_ password: String) {
        defaults.set(makeRecord(password), forKey: recordKey)
        defaults.removeObject(forKey: legacyKey)
        purgeLegacyRecovery()
        resetFailures()
        proof("lock password set")
    }

    /// 删除密码：密码、旧键、错误计数全清。
    /// 被锁应用的 locked 标记由调用方逐个清（登记表在调用方手里）。
    static func deletePassword() {
        for key in [recordKey, legacyRecoveryKey, legacyKey,
                    failsKey, untilKey] {
            defaults.removeObject(forKey: key)
        }
        proof("lock password deleted")
    }

    // MARK: 面容 ID（系统认证，含设备密码兜底）

    /// 宿主缺用途串时 canEvaluate 失败：authAvailable=false，
    /// 界面明说无此路。policy 含设备密码：能过即设备主人。
    /// 面容 ID/设备密码这条路现在能不能走。
    static var authAvailable: Bool {
        var err: NSError?
        return LAContext().canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &err)
    }

    static func authenticate(reason: String,
                             completion: @escaping (Bool) -> Void) {
        let ctx = LAContext()
        var err: NSError?
        let policy: LAPolicy = .deviceOwnerAuthentication
        guard ctx.canEvaluatePolicy(policy, error: &err) else {
            proof("lock auth unavailable")
            completion(false)
            return
        }
        ctx.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async {
                proof("lock auth ok=\(ok ? 1 : 0)")
                completion(ok)
            }
        }
    }

    /// 孤儿锁清理：完全没有密码记录（v2 与旧键都没有）时，
    /// locked 标记只剩面容门、没有密码可验（旧版首次设置
    /// 取消/杀进程留下的半锁）。自动清掉这些标记，不锁死；
    /// 有密码记录时绝不动（正常被锁应用不受影响）。
    static func clearOrphanLocks(registry: AppRegistry) {
        guard !hasPassword else { return }
        let orphans = registry.apps.filter { $0.locked == true }
        guard !orphans.isEmpty else { return }
        for app in orphans {
            var a = app
            a.locked = false
            registry.update(a)
        }
        proof("lock orphan cleared n=\(orphans.count)")
    }

    static func proof(_ line: String) {
        NSLog("apkcontainer extras: %@ src=0e04bc77", line)
    }
}

// MARK: - 界面

/// 应用锁流程页：设置 / 更改 / 删除 / 忘记密码。
/// onFinished(true) = 已完成（设好/改好/删掉/已重设），
/// false = 取消。文案极简。
struct AppLockFlowView: View {
    enum Mode {
        case set       // 首次设置（无旧密码）
        case change    // 验旧（密码或面容）→ 新密码两次
        case delete    // 验旧（密码或面容）→ 删除
        case forgot    // 面容/设备密码 → 新密码两次
    }

    let mode: Mode
    /// 删除时清被锁标记、判断无密码时是否已有被锁应用。
    let registry: AppRegistry
    var onFinished: (Bool) -> Void
    /// 内嵌换页（解锁页忘记密码）时不 dismiss 整页。
    var embedded = false

    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.dismiss) private var dismiss

    private enum Step: Equatable {
        case verifyOld   // 输旧密码 / 面容
        case forgotPick  // 面容/设备密码重设
        case newPassword // 新密码两次
        case confirmDelete
    }

    @State private var step: Step
    @State private var oldPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var errorText: String?
    @State private var busy = false
    @FocusState private var fieldFocused: Bool

    init(mode: Mode, registry: AppRegistry,
         onFinished: @escaping (Bool) -> Void,
         embedded: Bool = false) {
        self.mode = mode
        self.registry = registry
        self.onFinished = onFinished
        self.embedded = embedded
        switch mode {
        case .set:
            // 防御：已有密码/被锁应用时设置也要先验证，不许直设覆盖。
            _step = State(initialValue:
                (AppLock.hasPassword
                 || registry.apps.contains { $0.locked == true })
                ? .verifyOld : .newPassword)
        case .forgot: _step = State(initialValue: .forgotPick)
        case .change, .delete:
            _step = State(initialValue: .verifyOld)
        }
    }

    private var title: String {
        switch mode {
        case .set: return T("设置密码")
        case .change: return T("更改密码")
        case .delete: return T("删除密码")
        case .forgot: return T("忘记密码")
        }
    }

    /// 无密码记录但已有被锁应用（旧版取消设置/记录丢失）：
    /// 改/删/重设必须面容通过，不许直接放行。
    private var needsFaceOnly: Bool {
        !AppLock.hasPassword
            && registry.apps.contains { $0.locked == true }
    }

    var body: some View {
        NavigationStack {
            List {
                switch step {
                case .verifyOld: verifyOldSection
                case .forgotPick: forgotSection
                case .newPassword: newPasswordSection
                case .confirmDelete: confirmDeleteSection
                }
                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(T("取消")) { finish(false) }
                        .disabled(busy)
                }
            }
        }
        // 禁下滑取消：取消只能点「取消」走 onFinished(false)
        // 清理，下滑关掉不留半锁状态。
        .interactiveDismissDisabled(true)
        .onAppear {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.45) { fieldFocused = true }
        }
        .onChange(of: step) { _ in
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.3) { fieldFocused = true }
        }
    }

    private func finish(_ ok: Bool) {
        if embedded {
            onFinished(ok)
            return
        }
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            onFinished(ok)
        }
    }

    // MARK: 验旧密码

    @ViewBuilder private var verifyOldSection: some View {
        Section {
            if needsFaceOnly {
                Text(T("先用面容 ID 验证"))
                    .foregroundStyle(.secondary)
            } else {
                SecureField(T("旧密码"), text: $oldPassword)
                    .textContentType(.password)
                    .focused($fieldFocused)
            }
            if !needsFaceOnly {
                Button {
                    verifyOldByPassword()
                } label: {
                    Label(T("验证"), systemImage: "lock.fill")
                }
                .disabled(busy || oldPassword.isEmpty)
            }
            Button {
                verifyByFace { proceedAfterVerify() }
            } label: {
                Label(T("面容 ID 验证"), systemImage: "faceid")
            }
            .disabled(busy)
        } footer: {
            if mode == .delete {
                Text(T("删除后应用锁关闭"))
            }
        }
    }

    private func verifyOldByPassword() {
        if needsFaceOnly {
            verifyByFace { proceedAfterVerify() }
            return
        }
        busy = true
        // 迭代哈希放后台，免卡界面。
        let pw = oldPassword
        Task.detached(priority: .userInitiated) {
            let result = AppLock.verifyPassword(pw)
            await MainActor.run {
                busy = false
                oldPassword = ""
                switch result {
                case .ok: proceedAfterVerify()
                case .wrong: errorText = T("密码不对")
                case .lockedOut(let s): errorText = lockoutText(s)
                case .unavailable: errorText = T("解锁失败")
                }
            }
        }
    }

    private func verifyByFace(_ then: @escaping () -> Void) {
        busy = true
        errorText = nil
        AppLock.authenticate(reason: title) { ok in
            busy = false
            if ok {
                AppLock.noteFaceUnlockSuccess()
                then()
            } else {
                errorText = T("面容 ID 验证失败")
            }
        }
    }

    private func proceedAfterVerify() {
        errorText = nil
        switch mode {
        case .change, .set, .forgot:
            step = .newPassword
        case .delete:
            step = .confirmDelete
        }
    }

    // MARK: 忘记密码

    @ViewBuilder private var forgotSection: some View {
        Section {
            if AppLock.authAvailable {
                Button {
                    verifyByFace { proceedAfterVerify() }
                } label: {
                    Label(T("面容 ID 验证后重设"),
                          systemImage: "faceid")
                }
                .disabled(busy)
            } else {
                Text(T("面容 ID 不可用，无法重设"))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 新密码

    @ViewBuilder private var newPasswordSection: some View {
        Section {
            SecureField(T("新密码"), text: $newPassword)
                .textContentType(.newPassword)
                .focused($fieldFocused)
            SecureField(T("再输一次"), text: $confirmPassword)
                .textContentType(.newPassword)
            Button {
                saveNewPassword()
            } label: {
                Label(T("保存"), systemImage: "checkmark")
            }
            .disabled(busy || newPassword.isEmpty
                      || confirmPassword.isEmpty)
        } footer: {
            Text(T("至少 4 位。面容 ID 失败时用密码解锁"))
        }
    }

    private func saveNewPassword() {
        guard newPassword.count >= AppLock.minLength else {
            errorText = T("至少 4 位")
            return
        }
        guard newPassword == confirmPassword else {
            errorText = T("两次密码不一致")
            return
        }
        busy = true
        let pw = newPassword
        Task.detached(priority: .userInitiated) {
            AppLock.setPassword(pw)
            await MainActor.run {
                busy = false
                newPassword = ""
                confirmPassword = ""
                errorText = nil
                finish(true)
            }
        }
    }

    // MARK: 删除

    @ViewBuilder private var confirmDeleteSection: some View {
        Section {
            Button(role: .destructive) {
                AppLock.deletePassword()
                // 被锁应用全部恢复正常打开。
                for app in registry.apps where app.locked == true {
                    var a = app
                    a.locked = false
                    registry.update(a)
                }
                finish(true)
            } label: {
                Label(T("删除密码"), systemImage: "trash")
            }
        } footer: {
            Text(T("删除后应用锁关闭"))
        }
    }

    private func lockoutText(_ seconds: Int) -> String {
        T("错太多次，") + "\(seconds)" + T(" 秒后再试")
    }
}

/// 敏感操作验证页：关锁、克隆、备份导出/恢复、删除、重装
/// 被锁应用前先验旧密码或面容（与删除密码同级，防爆破共用
/// 计数）。验证通过才回调 onVerified；取消/失败不回调，
/// 应用保持锁定。无密码记录但有被锁应用时只给面容。
struct AppLockVerifyView: View {
    let registry: AppRegistry
    var onVerified: () -> Void

    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorText: String?
    @State private var busy = false
    @FocusState private var fieldFocused: Bool

    private var needsFaceOnly: Bool {
        !AppLock.hasPassword
            && registry.apps.contains { $0.locked == true }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if needsFaceOnly {
                        Text(T("先用面容 ID 验证"))
                            .foregroundStyle(.secondary)
                    } else {
                        SecureField(T("密码"), text: $password)
                            .textContentType(.password)
                            .focused($fieldFocused)
                        Button {
                            verifyByPassword()
                        } label: {
                            Label(T("验证"), systemImage: "lock.fill")
                        }
                        .disabled(busy || password.isEmpty)
                    }
                    Button {
                        verifyByFace()
                    } label: {
                        Label(T("面容 ID 验证"), systemImage: "faceid")
                    }
                    .disabled(busy)
                }
                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("输入密码"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(T("取消")) { dismiss() }
                        .disabled(busy)
                }
            }
            .onAppear {
                let left = AppLock.lockoutRemaining
                if left > 0 {
                    errorText = T("错太多次，") + "\(left)"
                        + T(" 秒后再试")
                }
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.45) {
                    fieldFocused = true
                }
            }
        }
    }

    private func succeed() {
        dismiss()
        // 等验证页收起再执行（删除确认/文件选择等呈现
        // 不能与 sheet 收起同时发生）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            onVerified()
        }
    }

    private func verifyByPassword() {
        busy = true
        let pw = password
        Task.detached(priority: .userInitiated) {
            let result = AppLock.verifyPassword(pw)
            await MainActor.run {
                busy = false
                password = ""
                switch result {
                case .ok:
                    AppLock.proof("lock sensitive verify ok password")
                    succeed()
                case .wrong: errorText = T("密码不对")
                case .lockedOut(let s):
                    errorText = T("错太多次，") + "\(s)"
                        + T(" 秒后再试")
                case .unavailable: errorText = T("解锁失败")
                }
            }
        }
    }

    private func verifyByFace() {
        busy = true
        errorText = nil
        AppLock.authenticate(reason: T("输入密码")) { ok in
            busy = false
            if ok {
                AppLock.noteFaceUnlockSuccess()
                AppLock.proof("lock sensitive verify ok face")
                succeed()
            } else {
                errorText = T("面容 ID 验证失败")
            }
        }
    }
}

/// 应用锁设置行：设置/更改/删除密码。
/// 用在按应用设置（锁开关下）与全局设置（应用锁一节）。
struct AppLockSettingsRows: View {
    @ObservedObject var registry: AppRegistry
    @ObservedObject private var language = LanguageStore.shared
    /// 呈现由父视图单一 sheet 状态统一管：行内再挂 sheet
    /// 会与父级多 sheet 冲突，真机一闪自消失退回主页。
    var onFlow: (AppLockFlowView.Mode) -> Void
    private var hasPassword: Bool { AppLock.hasPassword }

    var body: some View {
        Group {
            if hasPassword {
                Button {
                    onFlow(.change)
                } label: {
                    Label(T("更改密码"), systemImage: "lock.rotation")
                }
                Button(role: .destructive) {
                    onFlow(.delete)
                } label: {
                    Label(T("删除密码"), systemImage: "trash")
                }
            } else if registry.apps.contains(where: {
                $0.locked == true
            }) {
                // 有被锁应用但无密码记录：改/删走面容验证。
                Button {
                    onFlow(.change)
                } label: {
                    Label(T("更改密码"), systemImage: "lock.rotation")
                }
                Button(role: .destructive) {
                    onFlow(.delete)
                } label: {
                    Label(T("删除密码"), systemImage: "trash")
                }
            } else {
                Button {
                    onFlow(.set)
                } label: {
                    Label(T("设置密码"), systemImage: "lock.fill")
                }
            }
        }
    }
}

extension AppLockFlowView.Mode: Identifiable {
    var id: Int {
        switch self {
        case .set: return 1
        case .change: return 2
        case .delete: return 3
        case .forgot: return 5
        }
    }
}

/// 解锁页：输密码解锁，或忘记密码（面容/设备密码重设）。
/// onUnlocked = 密码对或已重设，调用方启动应用。
struct AppLockUnlockView: View {
    let app: InstalledApp
    let registry: AppRegistry
    var onUnlocked: () -> Void

    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorText: String?
    @State private var busy = false
    @State private var showForgot = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        if showForgot {
            // 同一 sheet 内换页，不再嵌套弹 sheet（真机冲突）。
            AppLockFlowView(mode: .forgot, registry: registry,
                            onFinished: { ok in
                showForgot = false
                if ok {
                    dismiss()
                    onUnlocked()
                }
                            }, embedded: true)
        } else {
            unlockBody
        }
    }

    private var unlockBody: some View {
        NavigationStack {
            List {
                Section {
                    SecureField(T("密码"), text: $password)
                        .textContentType(.password)
                        .focused($fieldFocused)
                    Button {
                        tryUnlock()
                    } label: {
                        Label(T("解锁"), systemImage: "lock.open.fill")
                    }
                    .disabled(busy || password.isEmpty)
                    Button {
                        showForgot = true
                    } label: {
                        Label(T("忘记密码"), systemImage: "questionmark.circle")
                    }
                    .disabled(busy)
                } header: {
                    Text(app.label)
                }
                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .acPage()
            .navigationTitle(T("输入密码"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(T("取消")) { dismiss() }
                        .disabled(busy)
                }
            }
            .onAppear {
                let left = AppLock.lockoutRemaining
                if left > 0 {
                    errorText = T("错太多次，") + "\(left)"
                        + T(" 秒后再试")
                }
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.45) {
                    fieldFocused = true
                }
            }
        }
    }

    private func tryUnlock() {
        busy = true
        let pw = password
        Task.detached(priority: .userInitiated) {
            let result = AppLock.verifyPassword(pw)
            await MainActor.run {
                busy = false
                password = ""
                switch result {
                case .ok:
                    dismiss()
                    onUnlocked()
                case .wrong:
                    errorText = T("密码不对")
                case .lockedOut(let s):
                    errorText = T("错太多次，") + "\(s)"
                        + T(" 秒后再试")
                case .unavailable:
                    errorText = T("解锁失败")
                }
            }
        }
    }
}
