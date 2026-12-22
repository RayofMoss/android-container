import AVFoundation
import AppTrackingTransparency
import Contacts
import CoreBluetooth
import CoreLocation
import CoreMotion
import EventKit
import LocalAuthentication
import MediaPlayer
import Photos
import PhotosUI
import Speech
import UIKit
import UserNotifications

// TemplatePermissions — W51：客进程 iOS 权限与真数据通路。
//
// 引擎 husk.Permissions native 经弱符号调这里（apkcontainer_perm.h）。
// 状态码：0 未定 1 已授权 2 已拒绝 3 受限 4 有限/临时（算授权）。
// 已拒绝不再弹（iOS 本来也不再弹），直接回拒绝并记日志。
// 计数只数交付给客/用户的结果：定位修复、通知已排、录音帧、
// 拍照/选图已交付文件、授权请求结果。
enum TemplatePermissions {
    static var reqCount = 0
    static var grantCount = 0
    static var denyCount = 0
    static var locFixCount = 0
    static var notifPostedCount = 0
    static var micSampleCount: Int64 = 0
    static var photoCount = 0
    static var pickCount = 0
    static var btFoundCount = 0
    static var btConnectCount = 0
    static var btGattCount = 0
    static var ctQueryCount = 0
    static var ctRowCount = 0
    static var ctWriteCount = 0
    private static let lock = NSLock()

    static func bump(_ keyPath: ReferenceWritableKeyPath<TemplatePermissions.Type, Int>) {
        lock.lock(); TemplatePermissions.self[keyPath: keyPath] += 1; lock.unlock()
    }

    // MARK: 状态

    static func status(kind: Int32) -> Int32 {
        switch kind {
        case 0: return map(AVCaptureDevice.authorizationStatus(for: .video))
        case 1: return map(AVCaptureDevice.authorizationStatus(for: .audio))
        case 2:
            switch LocationHub.shared.manager.authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse: return 1
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 3: return NotifHub.shared.cachedStatus
        case 4:
            switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
            case .authorized: return 1
            case .limited: return 4
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 5:
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized: return 1
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 6: return mapEvent(EKEventStore.authorizationStatus(for: .event))
        case 7: return mapEvent(EKEventStore.authorizationStatus(for: .reminder))
        case 8:
            switch CMMotionActivityManager.authorizationStatus() {
            case .authorized: return 1
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 9:
            switch CBManager.authorization {
            case .allowedAlways: return 1
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 10:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return 1
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 11:
            let ctx = LAContext()
            var err: NSError?
            return ctx.canEvaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics, error: &err) ? 1 : 3
        case 12:
            switch MPMediaLibrary.authorizationStatus() {
            case .authorized: return 1
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 13:
            switch ATTrackingManager.trackingAuthorizationStatus {
            case .authorized: return 1
            case .denied: return 2
            case .restricted: return 3
            default: return 0
            }
        case 14: return TemplateFull.localNetStatus
        default: return 1
        }
    }

    private static func map(_ s: AVAuthorizationStatus) -> Int32 {
        switch s {
        case .authorized: return 1
        case .denied: return 2
        case .restricted: return 3
        default: return 0
        }
    }

    private static func mapEvent(_ s: EKAuthorizationStatus) -> Int32 {
        switch s {
        case .fullAccess, .authorized: return 1
        case .writeOnly: return 4
        case .denied: return 2
        case .restricted: return 3
        default: return 0
        }
    }

    // MARK: 请求（阻塞客线程等系统弹窗）

    static func request(kind: Int32) -> Int32 {
        let before = status(kind: kind)
        bump(\.reqCount)
        if before == 1 || before == 4 {
            bump(\.grantCount); logProof(); return before
        }
        if before != 0 {
            bump(\.denyCount)
            TemplateBootLog.write(
                "perm: kind=\(kind) ios-status=\(before) 已拒绝不再弹")
            logProof(); return before
        }
        let sem = DispatchSemaphore(value: 0)
        switch kind {
        case 0:
            AVCaptureDevice.requestAccess(for: .video) { _ in sem.signal() }
        case 1:
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
        case 2:
            LocationHub.shared.requestAuth { sem.signal() }
        case 3:
            NotifHub.shared.request { sem.signal() }
        case 4:
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
                sem.signal()
            }
        case 5:
            CNContactStore().requestAccess(for: .contacts) { _, _ in
                sem.signal()
            }
        case 6, 7:
            let store = EKEventStore()
            if #available(iOS 17.0, *) {
                if kind == 6 {
                    store.requestFullAccessToEvents { _, _ in sem.signal() }
                } else {
                    store.requestFullAccessToReminders { _, _ in sem.signal() }
                }
            } else {
                store.requestAccess(to: kind == 6 ? .event : .reminder) { _, _ in
                    sem.signal()
                }
            }
        case 8:
            let mgr = CMMotionActivityManager()
            mgr.queryActivityStarting(
                from: Date().addingTimeInterval(-3600), to: Date(),
                to: .main) { _, _ in sem.signal() }
        case 9:
            BluetoothHub.shared.request { sem.signal() }
        case 10:
            SFSpeechRecognizer.requestAuthorization { _ in sem.signal() }
        case 11:
            LAContext().evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "应用需要验证身份") { _, _ in sem.signal() }
        case 12:
            MPMediaLibrary.requestAuthorization { _ in sem.signal() }
        case 14:
            TemplateFull.probeLocalNet { sem.signal() }
        case 13:
            DispatchQueue.main.async {
                ATTrackingManager.requestTrackingAuthorization { _ in
                    sem.signal()
                }
            }
        default:
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 180)
        if kind == 3 { NotifHub.shared.refresh() }
        let after = status(kind: kind)
        if after == 1 || after == 4 { bump(\.grantCount) } else { bump(\.denyCount) }
        TemplateBootLog.write(
            "perm: kind=\(kind) 请求结果 ios-status=\(after)")
        logProof()
        return after
    }

    // MARK: proof

    static func currentMask() -> Int32 {
        guard let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first,
            let data = try? Data(contentsOf: docs.appendingPathComponent(
                "androidcontainer-permissions.json")),
            let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Bool] else { return 1535 }
        var mask: Int32 = 0
        let bits: [(String, Int32)] = [
            ("network", 1), ("storage", 2), ("clipboard", 4),
            ("location", 8), ("camera", 16), ("microphone", 32),
            ("notifications", 64), ("photos", 128), ("bluetooth", 256),
            ("contacts", 512), ("calendar", 1024),
        ]
        for (key, bit) in bits
        where json[key] ?? (key != "contacts") { mask |= bit }
        return mask
    }

    static func logProof() {
        NotifHub.shared.refresh()
        TemplateBootLog.write(String(
            format: "perm: mask=%d cam=%d mic=%d loc=%d notif=%d "
                + "photos=%d contacts=%d calendar=%d motion=%d "
                + "bluetooth=%d req=%d grant=%d deny=%d locFix=%d "
                + "notifPosted=%d micSamples=%lld photo=%d pick=%d "
                + "btState=%d btFound=%d btConn=%d btGatt=%d "
                + "ctQuery=%d ctRows=%d ctWrite=%d calendarBit=%d src=0a894934",
            currentMask(), status(kind: 0), status(kind: 1),
            status(kind: 2), status(kind: 3), status(kind: 4),
            status(kind: 5), status(kind: 6), status(kind: 8),
            status(kind: 9), reqCount, grantCount, denyCount,
            locFixCount, notifPostedCount, micSampleCount,
            photoCount, pickCount, BluetoothHub.shared.stateCode(),
            btFoundCount, btConnectCount, btGattCount,
            ctQueryCount, ctRowCount, ctWriteCount,
            (currentMask() & 1024) != 0 ? 1 : 0))
    }
}

// MARK: - 位置

final class LocationHub: NSObject, CLLocationManagerDelegate {
    static let shared = LocationHub()
    let manager = CLLocationManager()
    private var authWaiters: [() -> Void] = []
    private(set) var lastFix: CLLocation?
    /// w71 极客虚拟定位（nil=真实定位）。
    var virtual: (lat: Double, lng: Double)?
    private var virtualCount = 0

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    func requestAuth(done: @escaping () -> Void) {
        DispatchQueue.main.async {
            if self.manager.authorizationStatus != .notDetermined {
                done(); return
            }
            self.authWaiters.append(done)
            self.manager.requestWhenInUseAuthorization()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse
            || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
        let waiters = authWaiters; authWaiters = []
        waiters.forEach { $0() }
    }

    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        lastFix = locations.last
    }

    /// 有修复返回 7 元组；未定先请求授权，再等首个修复（有界）。
    func fix() -> [Double]? {
        let st = TemplatePermissions.status(kind: 2)
        if st == 0 {
            _ = TemplatePermissions.request(kind: 2)
        }
        guard TemplatePermissions.status(kind: 2) == 1 else { return nil }
        #if ANDROID_GEEK
        if let v = virtual {
            virtualCount += 1
            TemplatePermissions.bump(\.locFixCount)
            TemplateBootLog.write(
                "loc: lat=\(v.lat) lng=\(v.lng) "
                + "count=\(virtualCount) src=0a894934")
            return [v.lat, v.lng, 5, 0, 0, 0,
                    Date().timeIntervalSince1970 * 1000]
        }
        #endif
        DispatchQueue.main.async { self.manager.startUpdatingLocation() }
        let deadline = Date().addingTimeInterval(lastFix == nil ? 5 : 0.2)
        while lastFix == nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard let loc = lastFix else { return nil }
        TemplatePermissions.bump(\.locFixCount)
        return [loc.coordinate.latitude, loc.coordinate.longitude,
                max(loc.horizontalAccuracy, 0), loc.altitude,
                max(loc.speed, 0), max(loc.course, 0),
                loc.timestamp.timeIntervalSince1970 * 1000]
    }
}

// MARK: - 通知

final class NotifHub: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotifHub()
    private(set) var cachedStatus: Int32 = 0
    private var placeholderCount = 0

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        refresh()
    }

    func refresh() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            switch s.authorizationStatus {
            case .authorized: self.cachedStatus = 1
            case .provisional, .ephemeral: self.cachedStatus = 4
            case .denied: self.cachedStatus = 2
            default: self.cachedStatus = 0
            }
        }
    }

    func request(done: @escaping () -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound, .badge]) { granted, _ in
            self.cachedStatus = granted ? 1 : 2
            done()
        }
    }

    func post(ident: String, title: String, body: String) -> Bool {
        let content = UNMutableNotificationContent()
        if title.isEmpty && body.isEmpty {
            placeholderCount += 1
            content.title = Bundle.main.object(
                forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "通知"
            content.body = "新通知"
            TemplateBootLog.write(
                "perm: 通知标题正文提取不到，发占位 placeholder=\(placeholderCount)")
        } else {
            content.title = title
            content.body = body
        }
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: ident, content: content, trigger: nil)
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        UNUserNotificationCenter.current().add(req) { err in
            ok = err == nil
            if let err {
                TemplateBootLog.write("perm: 通知排队失败 \(err.localizedDescription)")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        if ok { TemplatePermissions.bump(\.notifPostedCount) }
        TemplatePermissions.logProof()
        return ok
    }

    func cancel(ident: String, all: Bool) {
        let center = UNUserNotificationCenter.current()
        if all {
            center.removeAllPendingNotificationRequests()
            center.removeAllDeliveredNotifications()
        } else {
            center.removePendingNotificationRequests(withIdentifiers: [ident])
            center.removeDeliveredNotifications(withIdentifiers: [ident])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void) {
        let ident = response.notification.request.identifier
        var reply = ""
        if let text = response as? UNTextInputNotificationResponse {
            reply = text.userText
        }
        TemplateFull.enqueue([
            "type": "notifAction", "ident": ident,
            "action": response.actionIdentifier, "reply": reply])
        TemplateFull.bump(\.notifActCount)
        TemplateFull.logProof()
        completionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .badge])
    }
}

// MARK: - 蓝牙（W53：CoreBluetooth BLE 中央 + 广播）
//
// iOS 无经典蓝牙公开 API：SPP/RFCOMM/A2DP/HFP 等不做（客侧影子
// 返回失败/空并记日志）。BLE 走 CBCentralManager：扫描、连接、
// 服务发现、特征/描述符读写、通知、RSSI；广播走
// CBPeripheralManager（本地名 + 服务 UUID，iOS 广播字典不支持
// 厂商/服务数据）。事件进队列，客 Java 线程轮询交付回调，
// 不从 CB 线程直调 DVM。
// 地址：iOS 不给 MAC。用外设 identifier 派生稳定伪 MAC 对外，
// 伪 MAC→identifier 映射存客 UserDefaults，重启后 getRemoteDevice
// 仍可 retrievePeripherals 连接。真 MAC 硬编码的应用连不上（诚实）。
final class BluetoothHub: NSObject, CBCentralManagerDelegate,
                          CBPeripheralDelegate, CBPeripheralManagerDelegate {
    static let shared = BluetoothHub()
    private let queue = DispatchQueue(label: "apkcontainer-bt")
    private var central: CBCentralManager?
    private var peripheralMgr: CBPeripheralManager?
    private var waiter: (() -> Void)?
    private var events: [String] = []
    private let lock = NSLock()
    private var peripherals: [String: CBPeripheral] = [:]  // 伪MAC -> 外设
    private var names: [String: String] = [:]
    private var pendingScan: (services: [CBUUID]?, dup: Bool)?
    private var pendingConnect: Set<String> = []
    private var discoverPending: [String: Int] = [:]  // 伪MAC -> 待完成数
    private var pendingAdvertise: (name: String, services: [CBUUID])?
    private var foundAddrs: Set<String> = []

    // MARK: 工具

    static func expand(_ uuid: String) -> String {
        let u = uuid.lowercased()
        if u.count == 4 { return "0000\(u)-0000-1000-8000-00805f9b34fb" }
        if u.count == 8 { return "\(u)-0000-1000-8000-00805f9b34fb" }
        return u
    }

    private static func pseudoMAC(_ id: UUID) -> String {
        let b = Array(id.uuidString.replacingOccurrences(
            of: "-", with: "").utf8)
        func hexPair(_ i: Int) -> String {
            String(bytes: [b[i], b[i + 1]], encoding: .utf8) ?? "00"
        }
        // 首字节置本地管理位，与真 MAC 区分。
        let first = (Int(hexPair(0), radix: 16) ?? 0) | 0x02
        return ([String(format: "%02X", first)]
            + (1..<6).map { hexPair($0 * 2).uppercased() })
            .joined(separator: ":")
    }

    private func remember(_ peripheral: CBPeripheral) -> String {
        let addr = Self.pseudoMAC(peripheral.identifier)
        lock.lock()
        peripherals[addr] = peripheral
        if let n = peripheral.name, !n.isEmpty { names[addr] = n }
        lock.unlock()
        var map = UserDefaults.standard.dictionary(
            forKey: "apkcontainer.bt.addrMap") as? [String: String] ?? [:]
        if map[addr] != peripheral.identifier.uuidString {
            map[addr] = peripheral.identifier.uuidString
            UserDefaults.standard.set(map, forKey: "apkcontainer.bt.addrMap")
        }
        return addr
    }

    private func lookup(_ addr: String) -> CBPeripheral? {
        let key = addr.uppercased()
        lock.lock(); let hit = peripherals[key]; lock.unlock()
        if let hit { return hit }
        // UUID 形式地址或重启后的伪 MAC：retrieve。
        var id: UUID?
        if let u = UUID(uuidString: addr) { id = u }
        if id == nil {
            let map = UserDefaults.standard.dictionary(
                forKey: "apkcontainer.bt.addrMap") as? [String: String] ?? [:]
            if let s = map[key] { id = UUID(uuidString: s) }
        }
        guard let id, let central else { return nil }
        let found = central.retrievePeripherals(withIdentifiers: [id])
        if let p = found.first { _ = remember(p); return p }
        return nil
    }

    private func emit(_ event: String) {
        lock.lock()
        if events.count < 512 { events.append(event) }
        lock.unlock()
    }

    func poll() -> String {
        lock.lock(); defer { lock.unlock() }
        return events.isEmpty ? "" : events.removeFirst()
    }

    private static func b64(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
    }

    private static func hex(_ data: Data?) -> String {
        (data ?? Data()).map { String(format: "%02x", $0) }.joined()
    }

    private static func data(hex: String) -> Data {
        var out = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex)
                ?? hex.endIndex
            if let v = UInt8(hex[i..<j], radix: 16) { out.append(v) }
            i = j
        }
        return out
    }

    // MARK: 状态 / 授权

    /// CBManagerState 原始值；6 = 中央未创建（还没触发授权）。
    func stateCode() -> Int32 {
        guard let central else { return 6 }
        return Int32(central.state.rawValue)
    }

    func ensure() -> Int32 {
        queue.async {
            if self.central == nil {
                self.central = CBCentralManager(
                    delegate: self, queue: self.queue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }
        }
        return stateCode()
    }

    func request(done: @escaping () -> Void) {
        queue.async {
            self.waiter = done
            if self.central == nil {
                self.central = CBCentralManager(
                    delegate: self, queue: self.queue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false])
            } else if self.central?.state != .unknown {
                self.finishWaiter()
            }
            self.queue.asyncAfter(deadline: .now() + 10) {
                self.finishWaiter()
            }
        }
    }

    private func finishWaiter() {
        let w = waiter; waiter = nil; w?()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        emit("state|\(central.state.rawValue)")
        TemplateBootLog.write(
            "bt: state=\(central.state.rawValue) auth=\(CBManager.authorization.rawValue) src=0a894934")
        if central.state != .unknown { finishWaiter() }
        if central.state == .poweredOn {
            if let scan = pendingScan {
                pendingScan = nil
                startScanNow(services: scan.services, dup: scan.dup)
            }
            for addr in pendingConnect {
                if let p = lookup(addr) {
                    p.delegate = self
                    central.connect(p)
                }
            }
            pendingConnect = []
        } else if central.state == .unauthorized
                    || central.state == .unsupported {
            pendingScan = nil
            emit("scanFailed|2")
        }
        TemplatePermissions.logProof()
    }

    // MARK: 扫描

    func startScan(serviceCsv: String, allowDuplicates: Bool) -> Int32 {
        let services: [CBUUID]? = serviceCsv.isEmpty ? nil
            : serviceCsv.split(separator: ",").map {
                CBUUID(string: Self.expand(String($0)))
            }
        _ = ensure()
        queue.async {
            guard let central = self.central else { return }
            if central.state == .poweredOn {
                self.startScanNow(services: services, dup: allowDuplicates)
            } else if central.state == .unknown
                        || central.state == .resetting {
                self.pendingScan = (services, allowDuplicates)
            } else {
                self.emit("scanFailed|2")
                TemplateBootLog.write(
                    "bt: scan 失败 state=\(central.state.rawValue) src=0a894934")
            }
        }
        return 1
    }

    private func startScanNow(services: [CBUUID]?, dup: Bool) {
        central?.scanForPeripherals(
            withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: dup])
        TemplateBootLog.write("bt: scan 开始 src=0a894934")
    }

    func stopScan() -> Int32 {
        queue.async {
            self.pendingScan = nil
            self.central?.stopScan()
        }
        return 1
    }

    private static func advBytes(_ adv: [String: Any],
                                 name: String) -> Data {
        var out = Data()
        func field(_ type: UInt8, _ payload: Data) {
            guard !payload.isEmpty, payload.count < 255 else { return }
            out.append(UInt8(payload.count + 1))
            out.append(type)
            out.append(payload)
        }
        field(0x01, Data([0x06]))  // flags: LE general discoverable
        if let uuids = adv[CBAdvertisementDataServiceUUIDsKey]
            as? [CBUUID] {
            var short = Data(), long = Data()
            for u in uuids {
                let d = u.data
                if d.count == 2 { short.append(contentsOf: Array(d.reversed())) }
                else if d.count == 16 { long.append(contentsOf: Array(d.reversed())) }
            }
            field(0x03, short)
            field(0x07, long)
        }
        if let mfr = adv[CBAdvertisementDataManufacturerDataKey] as? Data {
            field(0xFF, mfr)
        }
        if let svcData = adv[CBAdvertisementDataServiceDataKey]
            as? [CBUUID: Data] {
            for (u, d) in svcData {
                var payload = Data(u.data.reversed())
                payload.append(d)
                field(u.data.count == 2 ? 0x16 : 0x21, payload)
            }
        }
        if let tx = adv[CBAdvertisementDataTxPowerLevelKey] as? NSNumber {
            field(0x0A, Data([UInt8(bitPattern: Int8(truncating: tx))]))
        }
        if !name.isEmpty { field(0x09, Data(name.utf8)) }
        return out
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let addr = remember(peripheral)
        let localName = advertisementData[
            CBAdvertisementDataLocalNameKey] as? String
        let name = localName ?? peripheral.name ?? ""
        if !name.isEmpty {
            lock.lock(); names[addr] = name; lock.unlock()
        }
        let connectable = (advertisementData[
            CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
            ?? true
        let svcCsv = ((advertisementData[
            CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])
            .map { Self.expand($0.uuidString) }.joined(separator: ",")
        lock.lock()
        let isNew = !foundAddrs.contains(addr)
        foundAddrs.insert(addr)
        lock.unlock()
        if isNew {
            TemplatePermissions.bump(\.btFoundCount)
            TemplateBootLog.write(
                "bt: found addr=\(addr) name=\(name) rssi=\(RSSI.intValue) "
                    + "found=\(TemplatePermissions.btFoundCount) src=0a894934")
        }
        emit("scan|\(addr)|\(RSSI.intValue)|\(Self.b64(name))|"
            + "\(Self.hex(Self.advBytes(advertisementData, name: name)))|"
            + "\(connectable ? 1 : 0)|\(svcCsv)")
    }

    // MARK: 连接

    func connect(addr: String, auto: Bool) -> Int32 {
        _ = ensure()
        queue.async {
            guard let central = self.central else { return }
            if central.state != .poweredOn {
                if auto || central.state == .unknown {
                    self.pendingConnect.insert(addr.uppercased())
                } else {
                    self.emit("conn|\(addr.uppercased())|0|257")
                }
                return
            }
            guard let p = self.lookup(addr) else {
                self.emit("conn|\(addr.uppercased())|0|257")
                TemplateBootLog.write(
                    "bt: connect 找不到设备 addr=\(addr) src=0a894934")
                return
            }
            p.delegate = self
            central.connect(p)
            self.emit("conn|\(addr.uppercased())|1|0")
        }
        return 1
    }

    func disconnect(addr: String) -> Int32 {
        queue.async {
            if let p = self.lookup(addr) {
                self.central?.cancelPeripheralConnection(p)
            }
        }
        return 1
    }

    func centralManager(_ central: CBCentralManager,
                        didConnect peripheral: CBPeripheral) {
        let addr = remember(peripheral)
        TemplatePermissions.bump(\.btConnectCount)
        TemplateBootLog.write(
            "bt: connected addr=\(addr) conn=\(TemplatePermissions.btConnectCount) src=0a894934")
        emit("conn|\(addr)|2|0")
        TemplatePermissions.logProof()
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        let addr = remember(peripheral)
        TemplateBootLog.write(
            "bt: connect 失败 addr=\(addr) \(error?.localizedDescription ?? "") src=0a894934")
        emit("conn|\(addr)|0|257")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        let addr = remember(peripheral)
        TemplateBootLog.write("bt: disconnected addr=\(addr) src=0a894934")
        emit("conn|\(addr)|0|\(error == nil ? 0 : 257)")
        TemplatePermissions.logProof()
    }

    func bondedCsv() -> String {
        lock.lock(); defer { lock.unlock() }
        return peripherals
            .filter { $0.value.state == .connected }
            .map { "\($0.key)\t\(Self.b64(names[$0.key] ?? $0.value.name ?? ""))" }
            .joined(separator: "\n")
    }

    func isConnected(addr: String) -> Int32 {
        lookup(addr)?.state == .connected ? 1 : 0
    }

    // MARK: GATT

    private func findChar(_ addr: String, _ svc: String,
                          _ chr: String) -> (CBPeripheral, CBCharacteristic)? {
        guard let p = lookup(addr) else { return nil }
        for s in p.services ?? []
        where Self.expand(s.uuid.uuidString) == Self.expand(svc) {
            for c in s.characteristics ?? []
            where Self.expand(c.uuid.uuidString) == Self.expand(chr) {
                return (p, c)
            }
        }
        return nil
    }

    func discover(addr: String) -> Int32 {
        queue.async {
            guard let p = self.lookup(addr), p.state == .connected else {
                self.emit("services|\(addr.uppercased())|257|")
                return
            }
            p.delegate = self
            self.discoverPending[addr.uppercased()] = 1
            p.discoverServices(nil)
        }
        return 1
    }

    private func discoverStepDone(_ peripheral: CBPeripheral) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        lock.lock()
        let left = (discoverPending[addr] ?? 1) - 1
        discoverPending[addr] = left
        lock.unlock()
        guard left <= 0 else { return }
        var entries: [String] = []
        for s in peripheral.services ?? [] {
            for c in s.characteristics ?? [] {
                let descs = (c.descriptors ?? [])
                    .map { Self.expand($0.uuid.uuidString) }
                    .joined(separator: "+")
                entries.append(
                    "\(Self.expand(s.uuid.uuidString)),"
                    + "\(Self.expand(c.uuid.uuidString)),"
                    + "\(c.properties.rawValue),\(descs)")
            }
        }
        TemplatePermissions.bump(\.btGattCount)
        TemplateBootLog.write(
            "bt: services addr=\(addr) chars=\(entries.count) "
                + "gatt=\(TemplatePermissions.btGattCount) src=0a894934")
        emit("services|\(addr)|0|\(entries.joined(separator: ";"))")
        TemplatePermissions.logProof()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        if error != nil {
            lock.lock(); discoverPending[addr] = 0; lock.unlock()
            emit("services|\(addr)|257|")
            return
        }
        let services = peripheral.services ?? []
        if services.isEmpty { discoverStepDone(peripheral); return }
        lock.lock()
        discoverPending[addr] = (discoverPending[addr] ?? 1) + services.count
        lock.unlock()
        for s in services { peripheral.discoverCharacteristics(nil, for: s) }
        discoverStepDone(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        let chars = service.characteristics ?? []
        if chars.isEmpty { discoverStepDone(peripheral); return }
        let addr = Self.pseudoMAC(peripheral.identifier)
        lock.lock()
        discoverPending[addr] = (discoverPending[addr] ?? 1) + chars.count
        lock.unlock()
        for c in chars { peripheral.discoverDescriptors(for: c) }
        discoverStepDone(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverDescriptorsFor characteristic: CBCharacteristic,
                    error: Error?) {
        discoverStepDone(peripheral)
    }

    func readChar(addr: String, svc: String, chr: String) -> Int32 {
        queue.async {
            guard let (p, c) = self.findChar(addr, svc, chr) else {
                self.emit("charRead|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|257|")
                return
            }
            p.readValue(for: c)
        }
        return 1
    }

    func writeChar(addr: String, svc: String, chr: String,
                   hex: String, writeType: Int32) -> Int32 {
        queue.async {
            guard let (p, c) = self.findChar(addr, svc, chr) else {
                self.emit("charWrite|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|257")
                return
            }
            let type: CBCharacteristicWriteType =
                writeType == 1 ? .withoutResponse : .withResponse
            p.writeValue(Self.data(hex: hex), for: c, type: type)
            if type == .withoutResponse {
                // 无回调：写出即报成功（与 Android 语义一致）。
                TemplatePermissions.bump(\.btGattCount)
                self.emit("charWrite|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|0")
            }
        }
        return 1
    }

    func setNotify(addr: String, svc: String, chr: String,
                   enable: Bool) -> Int32 {
        queue.async {
            guard let (p, c) = self.findChar(addr, svc, chr) else {
                self.emit("notify|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|257|0")
                return
            }
            p.setNotifyValue(enable, for: c)
        }
        return 1
    }

    private func findDesc(_ addr: String, _ svc: String, _ chr: String,
                          _ desc: String)
        -> (CBPeripheral, CBCharacteristic, CBDescriptor)? {
        guard let (p, c) = findChar(addr, svc, chr) else { return nil }
        for d in c.descriptors ?? []
        where Self.expand(d.uuid.uuidString) == Self.expand(desc) {
            return (p, c, d)
        }
        return nil
    }

    func readDesc(addr: String, svc: String, chr: String,
                  desc: String) -> Int32 {
        queue.async {
            guard let (p, _, d) = self.findDesc(addr, svc, chr, desc) else {
                self.emit("descRead|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|\(Self.expand(desc))|257|")
                return
            }
            p.readValue(for: d)
        }
        return 1
    }

    func writeDesc(addr: String, svc: String, chr: String,
                   desc: String, hex: String) -> Int32 {
        queue.async {
            // CCCD：iOS 不许直写，映射 setNotifyValue。
            if Self.expand(desc) == Self.expand("2902") {
                guard let (p, c) = self.findChar(addr, svc, chr) else {
                    self.emit("descWrite|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|\(Self.expand(desc))|257")
                    return
                }
                let v = Self.data(hex: hex)
                p.setNotifyValue(!v.isEmpty && v[0] != 0, for: c)
                TemplatePermissions.bump(\.btGattCount)
                self.emit("descWrite|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|\(Self.expand(desc))|0")
                return
            }
            guard let (p, _, d) = self.findDesc(addr, svc, chr, desc) else {
                self.emit("descWrite|\(addr.uppercased())|\(Self.expand(svc))|\(Self.expand(chr))|\(Self.expand(desc))|257")
                return
            }
            p.writeValue(Self.data(hex: hex), for: d)
        }
        return 1
    }

    func readRssi(addr: String) -> Int32 {
        queue.async {
            guard let p = self.lookup(addr), p.state == .connected else {
                self.emit("rssi|\(addr.uppercased())|257|0")
                return
            }
            p.readRSSI()
        }
        return 1
    }

    /// iOS 无 MTU 请求 API：回最大写长 +3（ATT 头）近似 MTU。
    func mtu(addr: String) -> Int32 {
        guard let p = lookup(addr), p.state == .connected else { return 0 }
        return Int32(p.maximumWriteValueLength(for: .withResponse)) + 3
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        let svc = Self.expand(characteristic.service?.uuid.uuidString ?? "")
        let chr = Self.expand(characteristic.uuid.uuidString)
        if error != nil {
            emit("charRead|\(addr)|\(svc)|\(chr)|257|")
            return
        }
        TemplatePermissions.bump(\.btGattCount)
        let hex = Self.hex(characteristic.value)
        // 读与通知共用此回调：通知开启时按 changed 交付，
        // 否则按 read 交付（客侧两者都更新特征值）。
        if characteristic.isNotifying {
            emit("charChanged|\(addr)|\(svc)|\(chr)|\(hex)")
        } else {
            emit("charRead|\(addr)|\(svc)|\(chr)|0|\(hex)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        let svc = Self.expand(characteristic.service?.uuid.uuidString ?? "")
        let chr = Self.expand(characteristic.uuid.uuidString)
        if error == nil { TemplatePermissions.bump(\.btGattCount) }
        emit("charWrite|\(addr)|\(svc)|\(chr)|\(error == nil ? 0 : 257)")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        let svc = Self.expand(characteristic.service?.uuid.uuidString ?? "")
        let chr = Self.expand(characteristic.uuid.uuidString)
        if error == nil { TemplatePermissions.bump(\.btGattCount) }
        emit("notify|\(addr)|\(svc)|\(chr)|\(error == nil ? 0 : 257)|"
            + "\(characteristic.isNotifying ? 1 : 0)")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor descriptor: CBDescriptor,
                    error: Error?) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        let chr = descriptor.characteristic
        let svc = Self.expand(chr?.service?.uuid.uuidString ?? "")
        let chrUuid = Self.expand(chr?.uuid.uuidString ?? "")
        let desc = Self.expand(descriptor.uuid.uuidString)
        var hex = ""
        if let d = descriptor.value as? Data { hex = Self.hex(d) }
        else if let n = descriptor.value as? NSNumber {
            hex = Self.hex(Data([UInt8(truncating: n), 0]))
        }
        if error == nil { TemplatePermissions.bump(\.btGattCount) }
        emit("descRead|\(addr)|\(svc)|\(chrUuid)|\(desc)|"
            + "\(error == nil ? 0 : 257)|\(hex)")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor descriptor: CBDescriptor,
                    error: Error?) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        let chr = descriptor.characteristic
        let svc = Self.expand(chr?.service?.uuid.uuidString ?? "")
        let chrUuid = Self.expand(chr?.uuid.uuidString ?? "")
        let desc = Self.expand(descriptor.uuid.uuidString)
        if error == nil { TemplatePermissions.bump(\.btGattCount) }
        emit("descWrite|\(addr)|\(svc)|\(chrUuid)|\(desc)|"
            + "\(error == nil ? 0 : 257)")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didReadRSSI RSSI: NSNumber, error: Error?) {
        let addr = Self.pseudoMAC(peripheral.identifier)
        emit("rssi|\(addr)|\(error == nil ? 0 : 257)|\(RSSI.intValue)")
    }

    // MARK: 广播

    func advertise(name: String, serviceCsv: String) -> Int32 {
        let services = serviceCsv.isEmpty ? []
            : serviceCsv.split(separator: ",").map {
                CBUUID(string: Self.expand(String($0)))
            }
        queue.async {
            self.pendingAdvertise = (name, services)
            if self.peripheralMgr == nil {
                self.peripheralMgr = CBPeripheralManager(
                    delegate: self, queue: self.queue)
            } else if self.peripheralMgr?.state == .poweredOn {
                self.startAdvertiseNow()
            } else {
                self.emit("adv|4")
            }
        }
        return 1
    }

    private func startAdvertiseNow() {
        guard let pending = pendingAdvertise else { return }
        var dict: [String: Any] = [:]
        if !pending.name.isEmpty {
            dict[CBAdvertisementDataLocalNameKey] = pending.name
        }
        if !pending.services.isEmpty {
            dict[CBAdvertisementDataServiceUUIDsKey] = pending.services
        }
        peripheralMgr?.startAdvertising(dict)
    }

    func stopAdvertise() -> Int32 {
        queue.async {
            self.pendingAdvertise = nil
            self.peripheralMgr?.stopAdvertising()
        }
        return 1
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn, pendingAdvertise != nil {
            startAdvertiseNow()
        } else if peripheral.state == .unauthorized
                    || peripheral.state == .unsupported {
            emit("adv|5")
        }
    }

    func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager, error: Error?) {
        TemplateBootLog.write(
            "bt: advertise \(error == nil ? "开始" : "失败") src=0a894934")
        emit("adv|\(error == nil ? 0 : 4)")
    }
}

// MARK: - 通讯录（W53：Contacts 框架，开关默认关）
//
// 开关关时引擎桥直接拦，根本不调到这里、不触发授权弹窗。
// 开关开 + 应用请求 READ_CONTACTS 后才 requestAccess。
// 读：统一联系人全字段 JSON 给客 Java 组 ContactsContract 行。
// 写：新建/更新/删除（姓名/电话/邮箱/组织）。备注需
// com.apple.developer.contacts.notes entitlement，不读不写。
final class ContactsHub {
    static let shared = ContactsHub()
    private let store = CNContactStore()

    private func numericId(for identifier: String) -> Int {
        var map = UserDefaults.standard.dictionary(
            forKey: "apkcontainer.contacts.idMap") as? [String: Int] ?? [:]
        if let id = map[identifier] { return id }
        let id = (map.values.max() ?? 0) + 1
        map[identifier] = id
        UserDefaults.standard.set(map, forKey: "apkcontainer.contacts.idMap")
        return id
    }

    private func identifier(forNumeric id: Int) -> String? {
        let map = UserDefaults.standard.dictionary(
            forKey: "apkcontainer.contacts.idMap") as? [String: Int] ?? [:]
        return map.first(where: { $0.value == id })?.key
    }

    private func ensureAccess() -> Bool {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: return true
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            store.requestAccess(for: .contacts) { ok, _ in
                granted = ok; sem.signal()
            }
            _ = sem.wait(timeout: .now() + 180)
            return granted
        default: return false
        }
    }

    private static func phoneType(_ label: String?) -> Int {
        switch label {
        case CNLabelPhoneNumberMobile, CNLabelPhoneNumberiPhone: return 2
        case CNLabelHome: return 1
        case CNLabelWork: return 3
        case CNLabelPhoneNumberWorkFax: return 4
        case CNLabelPhoneNumberHomeFax: return 5
        case CNLabelPhoneNumberPager: return 6
        case CNLabelPhoneNumberMain: return 12
        default: return 7
        }
    }

    private static func emailType(_ label: String?) -> Int {
        switch label {
        case CNLabelHome: return 1
        case CNLabelWork: return 2
        case CNLabelEmailiCloud: return 3
        default: return 3
        }
    }

    private static func postalType(_ label: String?) -> Int {
        switch label {
        case CNLabelHome: return 1
        case CNLabelWork: return 2
        default: return 3
        }
    }

    /// 全联系人 JSON；拒绝授权返回 nil（客侧空游标）。
    func fetchJSON() -> String? {
        guard ensureAccess() else {
            TemplateBootLog.write("contacts: 授权拒绝，返回空 src=0a894934")
            TemplatePermissions.logProof()
            return nil
        }
        var keys: [CNKeyDescriptor] = ([
            CNContactIdentifierKey, CNContactGivenNameKey,
            CNContactMiddleNameKey, CNContactFamilyNameKey,
            CNContactNamePrefixKey, CNContactNameSuffixKey,
            CNContactNicknameKey, CNContactOrganizationNameKey,
            CNContactJobTitleKey, CNContactDepartmentNameKey,
            CNContactPhoneNumbersKey, CNContactEmailAddressesKey,
            CNContactPostalAddressesKey, CNContactUrlAddressesKey,
            CNContactBirthdayKey,
        ] as [String]).map { $0 as NSString }
        keys.append(
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName))
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = true
        var rows: [[String: Any]] = []
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                var row: [String: Any] = [:]
                row["id"] = self.numericId(for: contact.identifier)
                row["lookup"] = contact.identifier
                row["name"] = CNContactFormatter.string(
                    from: contact, style: .fullName) ?? ""
                row["given"] = contact.givenName
                row["middle"] = contact.middleName
                row["family"] = contact.familyName
                row["prefix"] = contact.namePrefix
                row["suffix"] = contact.nameSuffix
                row["nickname"] = contact.nickname
                row["org"] = contact.organizationName
                row["title"] = contact.jobTitle
                row["dept"] = contact.departmentName
                row["phones"] = contact.phoneNumbers.map {
                    ["v": $0.value.stringValue,
                     "type": Self.phoneType($0.label),
                     "label": CNLabeledValue<CNPhoneNumber>.localizedString(
                        forLabel: $0.label ?? "")]
                }
                row["emails"] = contact.emailAddresses.map {
                    ["v": $0.value as String,
                     "type": Self.emailType($0.label),
                     "label": CNLabeledValue<NSString>.localizedString(
                        forLabel: $0.label ?? "")]
                }
                row["addrs"] = contact.postalAddresses.map { entry in
                    let a = entry.value
                    return ["formatted": CNPostalAddressFormatter.string(
                                from: a, style: .mailingAddress),
                            "street": a.street, "city": a.city,
                            "state": a.state, "postal": a.postalCode,
                            "country": a.country,
                            "type": Self.postalType(entry.label),
                            "label": CNLabeledValue<CNPostalAddress>
                                .localizedString(forLabel: entry.label ?? "")]
                }
                row["urls"] = contact.urlAddresses.map { $0.value as String }
                if let b = contact.birthday,
                   let y = b.year, let m = b.month, let d = b.day {
                    row["birthday"] = String(
                        format: "%04d-%02d-%02d", y, m, d)
                }
                rows.append(row)
            }
        } catch {
            TemplateBootLog.write(
                "contacts: 读取失败 \(error.localizedDescription) src=0a894934")
            return nil
        }
        TemplatePermissions.bump(\.ctQueryCount)
        TemplatePermissions.ctRowCount += rows.count
        TemplateBootLog.write(
            "contacts: query rows=\(rows.count) "
                + "ctQuery=\(TemplatePermissions.ctQueryCount) "
                + "ctRows=\(TemplatePermissions.ctRowCount) src=0a894934")
        TemplatePermissions.logProof()
        guard let data = try? JSONSerialization.data(withJSONObject: rows)
        else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    func groupsJSON() -> String {
        guard ensureAccess() else { return "[]" }
        let groups = (try? store.groups(matching: nil)) ?? []
        let rows: [[String: Any]] = groups.map {
            ["id": numericId(for: "group:" + $0.identifier),
             "title": $0.name]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows)
        else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    /// 新建/更新：JSON {id?,name,given,family,org,title,phones[],emails[]}
    /// 返回数字 id，失败 -1。
    func saveJSON(_ json: String) -> Int32 {
        guard ensureAccess(),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return -1 }
        let request = CNSaveRequest()
        let contact: CNMutableContact
        var numeric = -1
        if let idNum = obj["id"] as? Int, idNum > 0,
           let identifier = identifier(forNumeric: idNum),
           let existing = try? store.unifiedContact(
               withIdentifier: identifier,
               keysToFetch: ([CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey, CNContactJobTitleKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [String]).map { $0 as NSString }),
           let mutable = existing.mutableCopy() as? CNMutableContact {
            contact = mutable
            numeric = idNum
            request.update(contact)
        } else {
            contact = CNMutableContact()
            request.add(contact, toContainerWithIdentifier: nil)
        }
        if let given = obj["given"] as? String, !given.isEmpty {
            contact.givenName = given
        }
        if let family = obj["family"] as? String, !family.isEmpty {
            contact.familyName = family
        }
        if contact.givenName.isEmpty && contact.familyName.isEmpty,
           let name = obj["name"] as? String, !name.isEmpty {
            // 中文名整串放 givenName，西文按空格拆名/姓。
            if name.contains(" ") {
                let parts = name.split(separator: " ", maxSplits: 1)
                contact.givenName = String(parts[0])
                if parts.count > 1 { contact.familyName = String(parts[1]) }
            } else {
                contact.givenName = name
            }
        }
        if let org = obj["org"] as? String { contact.organizationName = org }
        if let title = obj["title"] as? String { contact.jobTitle = title }
        if let phones = obj["phones"] as? [String] {
            // Data-row inserts append; merge instead of replacing.
            let existing = Set(contact.phoneNumbers.map {
                $0.value.stringValue
            })
            contact.phoneNumbers += phones
                .filter { !existing.contains($0) }
                .map {
                    CNLabeledValue(label: CNLabelPhoneNumberMobile,
                                   value: CNPhoneNumber(stringValue: $0))
                }
        }
        if let emails = obj["emails"] as? [String] {
            let existing = Set(contact.emailAddresses.map {
                $0.value as String
            })
            contact.emailAddresses += emails
                .filter { !existing.contains($0) }
                .map {
                    CNLabeledValue(label: CNLabelHome, value: $0 as NSString)
                }
        }
        do {
            try store.execute(request)
        } catch {
            TemplateBootLog.write(
                "contacts: 写入失败 \(error.localizedDescription) src=0a894934")
            return -1
        }
        if numeric < 0 { numeric = numericId(for: contact.identifier) }
        TemplatePermissions.bump(\.ctWriteCount)
        TemplateBootLog.write(
            "contacts: save id=\(numeric) "
                + "ctWrite=\(TemplatePermissions.ctWriteCount) src=0a894934")
        TemplatePermissions.logProof()
        return Int32(numeric)
    }

    func delete(numericId id: Int) -> Int32 {
        guard ensureAccess(),
              let identifier = identifier(forNumeric: id),
              let existing = try? store.unifiedContact(
                  withIdentifier: identifier,
                  keysToFetch: [CNContactIdentifierKey as NSString]),
              let mutable = existing.mutableCopy() as? CNMutableContact
        else { return 0 }
        let request = CNSaveRequest()
        request.delete(mutable)
        do {
            try store.execute(request)
        } catch {
            TemplateBootLog.write(
                "contacts: 删除失败 \(error.localizedDescription) src=0a894934")
            return 0
        }
        TemplatePermissions.bump(\.ctWriteCount)
        TemplateBootLog.write(
            "contacts: delete id=\(id) "
                + "ctWrite=\(TemplatePermissions.ctWriteCount) src=0a894934")
        TemplatePermissions.logProof()
        return 1
    }
}

// MARK: - 麦克风

final class MicHub {
    static let shared = MicHub()
    private let engine = AVAudioEngine()
    private var ring = Data()
    private let ringLock = NSLock()
    private var frameBytes = 2
    private(set) var running = false

    func start(sampleRate: Int32, channels: Int32) -> Bool {
        stop()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            TemplateBootLog.write("perm: 录音会话失败 \(error.localizedDescription)")
            return false
        }
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0,
              let outFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Double(max(sampleRate, 8000)),
                channels: AVAudioChannelCount(max(channels, 1)),
                interleaved: true),
              let converter = AVAudioConverter(from: inFormat, to: outFormat)
        else { return false }
        frameBytes = Int(max(channels, 1)) * 2
        ringLock.lock(); ring = Data(); ringLock.unlock()
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) {
            [weak self] buffer, _ in
            guard let self else { return }
            let ratio = outFormat.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(
                Double(buffer.frameLength) * ratio) + 1024
            guard let out = AVAudioPCMBuffer(
                pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var fed = false
            var err: NSError?
            converter.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            guard err == nil, out.frameLength > 0,
                  let data = out.int16ChannelData else { return }
            let bytes = Int(out.frameLength) * self.frameBytes
            self.ringLock.lock()
            self.ring.append(Data(bytes: data[0], count: bytes))
            let cap = Int(outFormat.sampleRate) * self.frameBytes * 2
            if self.ring.count > cap {
                self.ring.removeFirst(self.ring.count - cap)
            }
            self.ringLock.unlock()
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            TemplateBootLog.write("perm: 录音引擎失败 \(error.localizedDescription)")
            return false
        }
        running = true
        return true
    }

    func read(into buf: UnsafeMutablePointer<UInt8>, bytes: Int) -> Int {
        let deadline = Date().addingTimeInterval(0.12)
        while Date() < deadline {
            ringLock.lock()
            let got = min(bytes, ring.count)
            if got > 0 {
                ring.copyBytes(to: buf, count: got)
                ring.removeFirst(got)
                ringLock.unlock()
                TemplatePermissions.micSampleCount += Int64(got / max(frameBytes, 1))
                return got
            }
            ringLock.unlock()
            if !running { return 0 }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return 0
    }

    func stop() {
        if running {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            running = false
            TemplatePermissions.logProof()
        }
    }
}

// MARK: - 拍照 / 选图

final class CaptureHub: NSObject, UIImagePickerControllerDelegate,
                        UINavigationControllerDelegate,
                        PHPickerViewControllerDelegate {
    static let shared = CaptureHub()
    private var sem: DispatchSemaphore?
    private var picked: UIImage?

    /// kind 0 拍照 1 选图；阻塞等用户，成功写 JPEG 返回路径。
    func capture(kind: Int32, outPath: String) -> String? {
        picked = nil
        sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let presenter = Self.topViewController() else {
                TemplateBootLog.write("perm: 拍照无 presenter")
                self.sem?.signal(); return
            }
            if kind == 0 {
                guard UIImagePickerController.isSourceTypeAvailable(.camera)
                else {
                    TemplateBootLog.write("perm: 摄像头不可用")
                    self.sem?.signal(); return
                }
                let picker = UIImagePickerController()
                picker.sourceType = .camera
                picker.delegate = self
                presenter.present(picker, animated: true)
            } else {
                var config = PHPickerConfiguration(photoLibrary: .shared())
                config.filter = .images
                config.selectionLimit = 1
                let picker = PHPickerViewController(configuration: config)
                picker.delegate = self
                presenter.present(picker, animated: true)
            }
        }
        _ = sem?.wait(timeout: .now() + 600)
        guard let image = picked,
              let jpeg = image.jpegData(compressionQuality: 0.9)
        else { return nil }
        let path = outPath.isEmpty ? Self.defaultPath() : outPath
        do {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try jpeg.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            TemplateBootLog.write("perm: 照片写文件失败 \(error.localizedDescription)")
            return nil
        }
        if kind == 0 {
            TemplatePermissions.bump(\.photoCount)
        } else {
            TemplatePermissions.bump(\.pickCount)
        }
        TemplatePermissions.logProof()
        return path
    }

    private static func defaultPath() -> String {
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent(
            "apkcontainer-capture-\(Int(Date().timeIntervalSince1970)).jpg").path
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }
            .first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picked = info[.originalImage] as? UIImage
        picker.dismiss(animated: true) { self.sem?.signal() }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true) { self.sem?.signal() }
    }

    func picker(_ picker: PHPickerViewController,
                didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else {
            sem?.signal(); return
        }
        provider.loadObject(ofClass: UIImage.self) { object, _ in
            self.picked = object as? UIImage
            self.sem?.signal()
        }
    }
}

// MARK: - C 入口（引擎弱符号）

@_cdecl("apkcontainer_perm_status")
func apkcontainerPermStatus(_ kind: Int32) -> Int32 {
    TemplatePermissions.status(kind: kind)
}

@_cdecl("apkcontainer_perm_request")
func apkcontainerPermRequest(_ kind: Int32) -> Int32 {
    TemplatePermissions.request(kind: kind)
}

@_cdecl("apkcontainer_perm_location")
func apkcontainerPermLocation(
    _ out: UnsafeMutablePointer<Double>) -> Int32 {
    guard let fix = LocationHub.shared.fix() else {
        TemplatePermissions.logProof()
        return 0
    }
    for i in 0..<7 { out[i] = fix[i] }
    TemplatePermissions.logProof()
    return 1
}

@_cdecl("apkcontainer_perm_notify")
func apkcontainerPermNotify(_ ident: UnsafePointer<CChar>,
                            _ title: UnsafePointer<CChar>,
                            _ body: UnsafePointer<CChar>) -> Int32 {
    NotifHub.shared.post(ident: String(cString: ident),
                         title: String(cString: title),
                         body: String(cString: body)) ? 1 : 0
}

@_cdecl("apkcontainer_perm_cancel")
func apkcontainerPermCancel(_ ident: UnsafePointer<CChar>,
                            _ all: Int32) {
    NotifHub.shared.cancel(ident: String(cString: ident), all: all != 0)
}

@_cdecl("apkcontainer_perm_mic_start")
func apkcontainerPermMicStart(_ rate: Int32, _ channels: Int32) -> Int32 {
    MicHub.shared.start(sampleRate: rate, channels: channels) ? 1 : 0
}

@_cdecl("apkcontainer_perm_mic_read")
func apkcontainerPermMicRead(_ buf: UnsafeMutablePointer<UInt8>,
                             _ bytes: Int32) -> Int32 {
    Int32(MicHub.shared.read(into: buf, bytes: Int(bytes)))
}

@_cdecl("apkcontainer_perm_mic_stop")
func apkcontainerPermMicStop() {
    MicHub.shared.stop()
}

@_cdecl("apkcontainer_perm_mic_samples")
func apkcontainerPermMicSamples() -> Int64 {
    TemplatePermissions.micSampleCount
}

@_cdecl("apkcontainer_perm_capture")
func apkcontainerPermCapture(_ kind: Int32,
                             _ outPath: UnsafePointer<CChar>,
                             _ result: UnsafeMutablePointer<CChar>,
                             _ cap: Int32) -> Int32 {
    guard let path = CaptureHub.shared.capture(
        kind: kind, outPath: String(cString: outPath)) else { return 0 }
    let bytes = Array(path.utf8CString)
    let n = min(bytes.count, Int(cap))
    for i in 0..<n { result[i] = bytes[i] }
    if n == Int(cap) && cap > 0 { result[Int(cap) - 1] = 0 }
    return 1
}


// MARK: - 蓝牙 C 入口（引擎弱符号）

@_cdecl("apkcontainer_bt_state")
func apkcontainerBtState() -> Int32 { BluetoothHub.shared.stateCode() }

@_cdecl("apkcontainer_bt_ensure")
func apkcontainerBtEnsure() -> Int32 { BluetoothHub.shared.ensure() }

@_cdecl("apkcontainer_bt_start_scan")
func apkcontainerBtStartScan(_ services: UnsafePointer<CChar>,
                             _ dup: Int32) -> Int32 {
    BluetoothHub.shared.startScan(
        serviceCsv: String(cString: services), allowDuplicates: dup != 0)
}

@_cdecl("apkcontainer_bt_stop_scan")
func apkcontainerBtStopScan() -> Int32 { BluetoothHub.shared.stopScan() }

@_cdecl("apkcontainer_bt_poll")
func apkcontainerBtPoll(_ result: UnsafeMutablePointer<CChar>,
                        _ cap: Int32) -> Int32 {
    let event = BluetoothHub.shared.poll()
    if event.isEmpty { return 0 }
    let bytes = Array(event.utf8CString)
    let n = min(bytes.count, Int(cap))
    for i in 0..<n { result[i] = bytes[i] }
    if n == Int(cap) && cap > 0 { result[Int(cap) - 1] = 0 }
    return 1
}

@_cdecl("apkcontainer_bt_connect")
func apkcontainerBtConnect(_ addr: UnsafePointer<CChar>,
                           _ auto: Int32) -> Int32 {
    BluetoothHub.shared.connect(addr: String(cString: addr), auto: auto != 0)
}

@_cdecl("apkcontainer_bt_disconnect")
func apkcontainerBtDisconnect(_ addr: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.disconnect(addr: String(cString: addr))
}

@_cdecl("apkcontainer_bt_discover")
func apkcontainerBtDiscover(_ addr: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.discover(addr: String(cString: addr))
}

@_cdecl("apkcontainer_bt_read_char")
func apkcontainerBtReadChar(_ addr: UnsafePointer<CChar>,
                            _ svc: UnsafePointer<CChar>,
                            _ chr: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.readChar(addr: String(cString: addr),
                                 svc: String(cString: svc),
                                 chr: String(cString: chr))
}

@_cdecl("apkcontainer_bt_write_char")
func apkcontainerBtWriteChar(_ addr: UnsafePointer<CChar>,
                             _ svc: UnsafePointer<CChar>,
                             _ chr: UnsafePointer<CChar>,
                             _ hex: UnsafePointer<CChar>,
                             _ writeType: Int32) -> Int32 {
    BluetoothHub.shared.writeChar(addr: String(cString: addr),
                                  svc: String(cString: svc),
                                  chr: String(cString: chr),
                                  hex: String(cString: hex),
                                  writeType: writeType)
}

@_cdecl("apkcontainer_bt_set_notify")
func apkcontainerBtSetNotify(_ addr: UnsafePointer<CChar>,
                             _ svc: UnsafePointer<CChar>,
                             _ chr: UnsafePointer<CChar>,
                             _ enable: Int32) -> Int32 {
    BluetoothHub.shared.setNotify(addr: String(cString: addr),
                                  svc: String(cString: svc),
                                  chr: String(cString: chr),
                                  enable: enable != 0)
}

@_cdecl("apkcontainer_bt_read_desc")
func apkcontainerBtReadDesc(_ addr: UnsafePointer<CChar>,
                            _ svc: UnsafePointer<CChar>,
                            _ chr: UnsafePointer<CChar>,
                            _ desc: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.readDesc(addr: String(cString: addr),
                                 svc: String(cString: svc),
                                 chr: String(cString: chr),
                                 desc: String(cString: desc))
}

@_cdecl("apkcontainer_bt_write_desc")
func apkcontainerBtWriteDesc(_ addr: UnsafePointer<CChar>,
                             _ svc: UnsafePointer<CChar>,
                             _ chr: UnsafePointer<CChar>,
                             _ desc: UnsafePointer<CChar>,
                             _ hex: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.writeDesc(addr: String(cString: addr),
                                  svc: String(cString: svc),
                                  chr: String(cString: chr),
                                  desc: String(cString: desc),
                                  hex: String(cString: hex))
}

@_cdecl("apkcontainer_bt_read_rssi")
func apkcontainerBtReadRssi(_ addr: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.readRssi(addr: String(cString: addr))
}

@_cdecl("apkcontainer_bt_mtu")
func apkcontainerBtMtu(_ addr: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.mtu(addr: String(cString: addr))
}

@_cdecl("apkcontainer_bt_connected")
func apkcontainerBtConnected(_ addr: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.isConnected(addr: String(cString: addr))
}

@_cdecl("apkcontainer_bt_bonded")
func apkcontainerBtBonded(_ result: UnsafeMutablePointer<CChar>,
                          _ cap: Int32) -> Int32 {
    let csv = BluetoothHub.shared.bondedCsv()
    let bytes = Array(csv.utf8CString)
    let n = min(bytes.count, Int(cap))
    for i in 0..<n { result[i] = bytes[i] }
    if n == Int(cap) && cap > 0 { result[Int(cap) - 1] = 0 }
    return csv.isEmpty ? 0 : 1
}

@_cdecl("apkcontainer_bt_adapter_name")
func apkcontainerBtAdapterName(_ result: UnsafeMutablePointer<CChar>,
                               _ cap: Int32) -> Int32 {
    let bytes = Array(UIDevice.current.name.utf8CString)
    let n = min(bytes.count, Int(cap))
    for i in 0..<n { result[i] = bytes[i] }
    if n == Int(cap) && cap > 0 { result[Int(cap) - 1] = 0 }
    return 1
}

@_cdecl("apkcontainer_bt_advertise")
func apkcontainerBtAdvertise(_ name: UnsafePointer<CChar>,
                             _ services: UnsafePointer<CChar>) -> Int32 {
    BluetoothHub.shared.advertise(name: String(cString: name),
                                  serviceCsv: String(cString: services))
}

@_cdecl("apkcontainer_bt_stop_advertise")
func apkcontainerBtStopAdvertise() -> Int32 {
    BluetoothHub.shared.stopAdvertise()
}


// MARK: - 通讯录 C 入口（引擎弱符号，开关关时引擎不调）

@_cdecl("apkcontainer_contacts_fetch")
func apkcontainerContactsFetch(_ result: UnsafeMutablePointer<CChar>,
                              _ cap: Int32) -> Int32 {
    guard let json = ContactsHub.shared.fetchJSON() else { return -1 }
    let bytes = Array(json.utf8CString)
    let n = min(bytes.count, Int(cap))
    for i in 0..<n { result[i] = bytes[i] }
    if n == Int(cap) && cap > 0 { result[Int(cap) - 1] = 0 }
    return Int32(json.utf8.count)
}

@_cdecl("apkcontainer_contacts_groups")
func apkcontainerContactsGroups(_ result: UnsafeMutablePointer<CChar>,
                               _ cap: Int32) -> Int32 {
    let json = ContactsHub.shared.groupsJSON()
    let bytes = Array(json.utf8CString)
    let n = min(bytes.count, Int(cap))
    for i in 0..<n { result[i] = bytes[i] }
    if n == Int(cap) && cap > 0 { result[Int(cap) - 1] = 0 }
    return Int32(json.utf8.count)
}

@_cdecl("apkcontainer_contacts_save")
func apkcontainerContactsSave(_ json: UnsafePointer<CChar>) -> Int32 {
    ContactsHub.shared.saveJSON(String(cString: json))
}

@_cdecl("apkcontainer_contacts_delete")
func apkcontainerContactsDelete(_ id: Int32) -> Int32 {
    ContactsHub.shared.delete(numericId: Int(id))
}

@_cdecl("apkcontainer_perm_log_proof")
func apkcontainerPermLogProof() {
    TemplatePermissions.logProof()
}
