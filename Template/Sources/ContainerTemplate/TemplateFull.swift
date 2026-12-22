import AVFoundation
import CoreBluetooth
import EventKit
import Foundation
import GameController
import LocalAuthentication
import MediaPlayer
import Network
import Photos
import Speech
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import HuskEngine

// TemplateFull — guest full-feature bridge (internal w71).
// One JSON op channel (husk.Full -> apkcontainer_full_call).
// Counters count delivered results only; proof line src=0a894934.
enum TemplateFull {
    static var calRows = 0, calWrites = 0
    static var speechResults = 0, speechErrors = 0
    static var bioOk = 0, bioFail = 0
    static var mediaRows = 0, mediaExports = 0
    static var camFrames = 0, camPhotos = 0
    static var recDone = 0, videoDone = 0
    static var shareDone = 0, docPicked = 0, docCreated = 0
    static var clipSets = 0, clipGets = 0, clipChanged = 0
    static var notifActCount = 0, notifActPosted = 0
    static var btSrvEvents = 0, advDropped = 0
    static var inputEvents = 0, statusReports = 0
    static var localNetStatus: Int32 = 0  // 0 unknown 1 ok 2 denied
    private static let lock = NSLock()
    private static var events: [[String: Any]] = []

    static func bump(_ kp: ReferenceWritableKeyPath<TemplateFull.Type, Int>) {
        lock.lock(); TemplateFull.self[keyPath: kp] += 1; lock.unlock()
    }
    static func add(_ kp: ReferenceWritableKeyPath<TemplateFull.Type, Int>, _ n: Int) {
        lock.lock(); TemplateFull.self[keyPath: kp] += n; lock.unlock()
    }
    static func noteInput() { bump(\.inputEvents) }
    private static var lastClipCount = -1
    static func enqueue(_ e: [String: Any]) {
        lock.lock(); if events.count < 512 { events.append(e) }; lock.unlock()
    }
    static func drainEvents() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        let out = events; events = []; return out
    }
    static func logProof() {
        TemplateBootLog.write(String(
            format: "full: calRows=%d calWrites=%d speech=%d speechErr=%d "
                + "bioOk=%d bioFail=%d mediaRows=%d mediaExp=%d "
                + "camFrames=%d camPhoto=%d rec=%d video=%d share=%d "
                + "docPick=%d docCreate=%d clipSet=%d clipGet=%d "
                + "clipChanged=%d notifAct=%d notifActPosted=%d "
                + "btSrv=%d advDropped=%d input=%d status=%d "
                + "localNet=%d tracking=%d src=0a894934",
            calRows, calWrites, speechResults, speechErrors,
            bioOk, bioFail, mediaRows, mediaExports,
            camFrames, camPhotos, recDone, videoDone, shareDone,
            docPicked, docCreated, clipSets, clipGets,
            clipChanged, notifActCount, notifActPosted,
            btSrvEvents, advDropped, inputEvents, statusReports,
            localNetStatus, TemplatePermissions.status(kind: 13)))
    }

    static func topVC() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }
            .first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
        var vc = window?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }
    static func docsDir() -> URL {
        FileManager.default.urls(for: .documentDirectory,
                                 in: .userDomainMask).first!
    }
    static func json(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return "{\"ok\":0}" }
        return s
    }
    static func parse(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8)))
            as? [String: Any] ?? [:]
    }
    static func str(_ a: [String: Any], _ k: String) -> String {
        a[k] as? String ?? ""
    }
    static func num(_ a: [String: Any], _ k: String) -> Double {
        (a[k] as? NSNumber)?.doubleValue ?? 0
    }
    static func int(_ a: [String: Any], _ k: String) -> Int {
        (a[k] as? NSNumber)?.intValue ?? 0
    }
    static func bool(_ a: [String: Any], _ k: String) -> Bool {
        (a[k] as? NSNumber)?.boolValue ?? false
    }

    // MARK: dispatch
    static func call(op: String, arg: String) -> String {
        let a = parse(arg)
        switch op {
        case "proof": logProof(); return json(["ok": 1])
        case "poll":
            let cc = UIPasteboard.general.changeCount
            if lastClipCount >= 0 && cc != lastClipCount {
                add(\.clipChanged, abs(cc - lastClipCount))
            }
            lastClipCount = cc
            return json(["ok": 1, "events": drainEvents()])
        case "status":
            bump(\.statusReports)
            let kind = Int32(int(a, "kind"))
            let st = TemplatePermissions.status(kind: kind)
            logProof()
            return json(["ok": 1, "kind": Int(kind), "status": Int(st),
                         "localNet": Int(localNetStatus),
                         "tracking": Int(TemplatePermissions.status(kind: 13))])
        case "request":
            bump(\.statusReports)
            let kind = Int32(int(a, "kind"))
            let st = TemplatePermissions.request(kind: kind)
            logProof()
            return json(["ok": 1, "kind": Int(kind), "status": Int(st)])
        case "localNetProbe":
            let sem = DispatchSemaphore(value: 0)
            probeLocalNet { sem.signal() }
            _ = sem.wait(timeout: .now() + 4)
            bump(\.statusReports); logProof()
            return json(["ok": 1, "status": Int(localNetStatus)])
        case "calendarFetch": return CalendarHub.shared.fetch(a)
        case "calendarSave": return CalendarHub.shared.save(a)
        case "calendarDelete": return CalendarHub.shared.delete(a)
        case "speechStart": return SpeechHub.shared.start(a)
        case "speechStop": SpeechHub.shared.stop(final: true)
            return json(["ok": 1])
        case "speechCancel": SpeechHub.shared.stop(final: false)
            return json(["ok": 1])
        case "ttsSpeak": return TtsHub.shared.speak(a)
        case "ttsStop": TtsHub.shared.stop()
            return json(["ok": 1])
        case "biometric": return biometric(a)
        case "mediaFetch": return MediaHub.shared.fetch(a)
        case "mediaExport": return MediaHub.shared.export(a)
        case "camStart": return CameraHub.shared.start(a)
        case "camStop": CameraHub.shared.stop(); return json(["ok": 1])
        case "camFrame": return CameraHub.shared.frame(a)
        case "camPhoto": return CameraHub.shared.photo(a)
        case "recordStart": return CameraHub.shared.recordStart(a)
        case "recordStop": return CameraHub.shared.recordStop()
        case "videoCapture": return VideoCaptureHub.shared.capture(a)
        case "createDoc": return DocHub.shared.create(a)
        case "share": return ShareHub.shared.share(a)
        case "clipboardCount":
            return json(["ok": 1,
                         "count": UIPasteboard.general.changeCount,
                         "hasText": UIPasteboard.general.hasStrings ? 1 : 0,
                         "hasImage": UIPasteboard.general.hasImages ? 1 : 0])
        case "clipboardGetImage": return clipboardGetImage(a)
        case "clipboardSetImage": return clipboardSetImage(a)
        case "notifyActions": return notifyActions(a)
        case "btServerStart": return BtServerHub.shared.start(a)
        case "btServerStop": BtServerHub.shared.stop()
            return json(["ok": 1])
        case "btServerSetValue": return BtServerHub.shared.setValue(a)
        case "btServerNotify": return BtServerHub.shared.notify(a)
        case "advDropped":
            add(\.advDropped, max(int(a, "count"), 1))
            TemplateBootLog.write(
                "bt: advertise manufacturer/service data dropped by iOS advDropped=\(advDropped) src=0a894934")
            logProof()
            return json(["ok": 1, "dropped": advDropped])
        case "gamepadStatus":
            return json(["ok": 1,
                         "controllers": GCController.controllers().count,
                         "keyboard": GCKeyboard.coalesced != nil ? 1 : 0,
                         "mouse": GCMouse.current != nil ? 1 : 0])
        default:
            return json(["ok": 0, "error": "unknown-op"])
        }
    }

    // MARK: Face ID / passcode
    static func biometric(_ a: [String: Any]) -> String {
        let title = str(a, "title")
        let allowPasscode = bool(a, "allowPasscode")
        let ctx = LAContext()
        ctx.localizedFallbackTitle = allowPasscode ? "使用密码" : ""
        let policy: LAPolicy = allowPasscode
            ? .deviceOwnerAuthentication
            : .deviceOwnerAuthenticationWithBiometrics
        var err: NSError?
        guard ctx.canEvaluatePolicy(policy, error: &err) else {
            bump(\.bioFail); logProof()
            return json(["ok": 0, "error": err?.code ?? -1,
                         "msg": err?.localizedDescription ?? "unavailable"])
        }
        let sem = DispatchSemaphore(value: 0)
        var ok = false; var code = 0
        ctx.evaluatePolicy(policy,
                           localizedReason: title.isEmpty ? "验证身份" : title) {
            success, error in
            ok = success
            code = (error as NSError?)?.code ?? 0
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 180)
        bump(ok ? \.bioOk : \.bioFail); logProof()
        return json(["ok": ok ? 1 : 0, "error": code,
                     "biometry": ctx.biometryType.rawValue])
    }

    // MARK: clipboard image
    static func clipboardGetImage(_ a: [String: Any]) -> String {
        var path = str(a, "path")
        if path.isEmpty {
            path = docsDir().appendingPathComponent(
                "apkcontainer-clip-\(Int(Date().timeIntervalSince1970)).jpg").path
        }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        DispatchQueue.main.async {
            if let img = UIPasteboard.general.image,
               let jpg = img.jpegData(compressionQuality: 0.9) {
                ok = (try? jpg.write(to: URL(fileURLWithPath: path))) != nil
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        if ok { bump(\.clipGets) }
        logProof()
        return json(["ok": ok ? 1 : 0, "path": ok ? path : ""])
    }
    static func clipboardSetImage(_ a: [String: Any]) -> String {
        let path = str(a, "path")
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        DispatchQueue.main.async {
            if let img = UIImage(contentsOfFile: path) {
                UIPasteboard.general.image = img; ok = true
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        if ok { bump(\.clipSets) }
        logProof()
        return json(["ok": ok ? 1 : 0,
                     "count": UIPasteboard.general.changeCount])
    }

    // MARK: notification actions
    static func notifyActions(_ a: [String: Any]) -> String {
        if TemplatePermissions.status(kind: 3) == 0 {
            _ = TemplatePermissions.request(kind: 3)
        }
        let ident = str(a, "ident")
        let actions = a["actions"] as? [[String: Any]] ?? []
        var unActions: [UNNotificationAction] = []
        for act in actions.prefix(4) {
            let id = str(act, "id"); let title = str(act, "title")
            if id.isEmpty || title.isEmpty { continue }
            if bool(act, "reply") {
                unActions.append(UNTextInputNotificationAction(
                    identifier: id, title: title, options: [],
                    textInputButtonTitle: "发送",
                    textInputPlaceholder: "回复"))
            } else {
                unActions.append(UNNotificationAction(
                    identifier: id, title: title,
                    options: bool(act, "foreground") ? [.foreground] : []))
            }
        }
        let catId = "apkcontainer." + ident
        let center = UNUserNotificationCenter.current()
        let sem = DispatchSemaphore(value: 0)
        center.getNotificationCategories { existing in
            var cats = existing.filter { $0.identifier != catId }
            cats.insert(UNNotificationCategory(
                identifier: catId, actions: unActions,
                intentIdentifiers: [], options: []))
            center.setNotificationCategories(cats)
            let content = UNMutableNotificationContent()
            content.title = str(a, "title")
            content.body = str(a, "body")
            content.sound = .default
            content.categoryIdentifier = catId
            center.add(UNNotificationRequest(
                identifier: ident, content: content, trigger: nil)) { _ in
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 10)
        bump(\.notifActPosted); logProof()
        return json(["ok": 1, "actions": unActions.count])
    }

    // MARK: local network probe (NWBrowser triggers the prompt)
    private static var browser: NWBrowser?
    static func probeLocalNet(done: @escaping () -> Void) {
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_http._tcp", domain: nil),
                          using: params)
        browser = b
        var finished = false
        b.stateUpdateHandler = { state in
            switch state {
            case .ready:
                localNetStatus = 1
            case .failed(let e):
                // Denied local-network access surfaces as DNS/policy error.
                localNetStatus = 2
                TemplateBootLog.write(
                    "full: localNet probe failed \(e) status=2 src=0a894934")
            default: break
            }
            if !finished, localNetStatus != 0 {
                finished = true; b.cancel(); done()
            }
        }
        b.browseResultsChangedHandler = { _, _ in
            localNetStatus = 1
            if !finished { finished = true; b.cancel(); done() }
        }
        b.start(queue: .global())
        DispatchQueue.global().asyncAfter(deadline: .now() + 3.5) {
            if !finished { finished = true; b.cancel(); done() }
        }
    }
}

// MARK: - Calendar / reminders (EventKit)
final class CalendarHub {
    static let shared = CalendarHub()
    private let store = EKEventStore()
    private func ensure(kind: EKEntityType) -> Bool {
        let st = EKEventStore.authorizationStatus(for: kind)
        if st.rawValue == 3 || st.rawValue == 4 { return true }
        if st != .notDetermined { return false }
        let sem = DispatchSemaphore(value: 0)
        if #available(iOS 17.0, *) {
            if kind == .event {
                store.requestFullAccessToEvents { _, _ in sem.signal() }
            } else {
                store.requestFullAccessToReminders { _, _ in sem.signal() }
            }
        } else {
            store.requestAccess(to: kind) { _, _ in sem.signal() }
        }
        _ = sem.wait(timeout: .now() + 180)
        let after = EKEventStore.authorizationStatus(for: kind)
        return after.rawValue == 3 || after.rawValue == 4
    }
    func fetch(_ a: [String: Any]) -> String {
        let now = Date()
        let from = TemplateFull.num(a, "fromMs") > 0
            ? Date(timeIntervalSince1970: TemplateFull.num(a, "fromMs") / 1000)
            : now.addingTimeInterval(-86400 * 30)
        let to = TemplateFull.num(a, "toMs") > 0
            ? Date(timeIntervalSince1970: TemplateFull.num(a, "toMs") / 1000)
            : now.addingTimeInterval(86400 * 365)
        var events: [[String: Any]] = []
        var calendars: [[String: Any]] = []
        var reminders: [[String: Any]] = []
        if ensure(kind: .event) {
            for (i, cal) in store.calendars(for: .event).enumerated() {
                calendars.append(["id": i + 1, "title": cal.title,
                                  "name": cal.title,
                                  "account": cal.source.title,
                                  "color": 0, "visible": 1,
                                  "syncEvents": 1])
            }
            let pred = store.predicateForEvents(withStart: from, end: to,
                                                calendars: nil)
            for ev in store.events(matching: pred).prefix(2000) {
                events.append([
                    "id": ev.eventIdentifier ?? "",
                    "title": ev.title ?? "",
                    "description": ev.notes ?? "",
                    "location": ev.location ?? "",
                    "dtstart": Int(ev.startDate.timeIntervalSince1970 * 1000),
                    "dtend": Int(ev.endDate.timeIntervalSince1970 * 1000),
                    "allDay": ev.isAllDay ? 1 : 0,
                    "calendar": ev.calendar.title,
                    "timezone": ev.timeZone?.identifier ?? "",
                    "rrule": ev.recurrenceRules?.first?
                        .recurrenceEnd?.endDate != nil ? "FREQ=DAILY" : "",
                ])
            }
        }
        if ensure(kind: .reminder) {
            let sem = DispatchSemaphore(value: 0)
            let pred = store.predicateForReminders(in: nil)
            store.fetchReminders(matching: pred) { list in
                for r in (list ?? []).prefix(2000) {
                    let due = r.dueDateComponents.flatMap {
                        Calendar.current.date(from: $0)
                    }
                    reminders.append([
                        "id": r.calendarItemIdentifier,
                        "title": r.title ?? "",
                        "description": r.notes ?? "",
                        "dtstart": Int((due ?? now).timeIntervalSince1970 * 1000),
                        "dtend": Int((due ?? now).timeIntervalSince1970 * 1000),
                        "completed": r.isCompleted ? 1 : 0,
                        "priority": r.priority,
                        "calendar": r.calendar.title,
                    ])
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 30)
        }
        TemplateFull.add(\.calRows, events.count + reminders.count)
        TemplateFull.logProof()
        return TemplateFull.json(["ok": 1, "events": events,
                                  "calendars": calendars,
                                  "reminders": reminders])
    }
    func save(_ a: [String: Any]) -> String {
        let isReminder = TemplateFull.bool(a, "reminder")
        guard ensure(kind: isReminder ? .reminder : .event) else {
            return TemplateFull.json(["ok": 0, "error": "denied"])
        }
        do {
            if isReminder {
                let id = TemplateFull.str(a, "id")
                let r = (!id.isEmpty
                    ? store.calendarItem(withIdentifier: id) as? EKReminder
                    : nil) ?? EKReminder(eventStore: store)
                r.title = TemplateFull.str(a, "title")
                r.notes = TemplateFull.str(a, "description")
                r.calendar = store.defaultCalendarForNewReminders()
                let due = Date(timeIntervalSince1970:
                    TemplateFull.num(a, "dtstart") / 1000)
                r.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due)
                r.isCompleted = TemplateFull.bool(a, "completed")
                try store.save(r, commit: true)
                TemplateFull.bump(\.calWrites); TemplateFull.logProof()
                return TemplateFull.json(
                    ["ok": 1, "id": r.calendarItemIdentifier])
            }
            let id = TemplateFull.str(a, "id")
            let ev = (!id.isEmpty ? store.event(withIdentifier: id) : nil)
                ?? EKEvent(eventStore: store)
            ev.title = TemplateFull.str(a, "title")
            ev.notes = TemplateFull.str(a, "description")
            ev.location = TemplateFull.str(a, "location")
            ev.startDate = Date(timeIntervalSince1970:
                TemplateFull.num(a, "dtstart") / 1000)
            let endMs = TemplateFull.num(a, "dtend")
            ev.endDate = endMs > 0
                ? Date(timeIntervalSince1970: endMs / 1000)
                : ev.startDate.addingTimeInterval(3600)
            ev.isAllDay = TemplateFull.bool(a, "allDay")
            if ev.calendar == nil {
                ev.calendar = store.defaultCalendarForNewEvents
            }
            try store.save(ev, span: .thisEvent, commit: true)
            TemplateFull.bump(\.calWrites); TemplateFull.logProof()
            return TemplateFull.json(["ok": 1, "id": ev.eventIdentifier ?? ""])
        } catch {
            return TemplateFull.json(
                ["ok": 0, "error": error.localizedDescription])
        }
    }
    func delete(_ a: [String: Any]) -> String {
        let id = TemplateFull.str(a, "id")
        do {
            if let ev = store.event(withIdentifier: id) {
                try store.remove(ev, span: .thisEvent, commit: true)
            } else if let r = store.calendarItem(withIdentifier: id)
                        as? EKReminder {
                try store.remove(r, commit: true)
            } else {
                return TemplateFull.json(["ok": 0, "error": "not-found"])
            }
            TemplateFull.bump(\.calWrites); TemplateFull.logProof()
            return TemplateFull.json(["ok": 1])
        } catch {
            return TemplateFull.json(
                ["ok": 0, "error": error.localizedDescription])
        }
    }
}

// MARK: - Speech recognition
final class SpeechHub {
    static let shared = SpeechHub()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private let engine = AVAudioEngine()
    private var running = false
    func start(_ a: [String: Any]) -> String {
        if TemplatePermissions.status(kind: 10) == 0 {
            _ = TemplatePermissions.request(kind: 10)
        }
        if TemplatePermissions.status(kind: 1) == 0 {
            _ = TemplatePermissions.request(kind: 1)
        }
        guard TemplatePermissions.status(kind: 10) == 1 else {
            TemplateFull.bump(\.speechErrors); TemplateFull.logProof()
            return TemplateFull.json(["ok": 0, "error": 9])
        }
        stop(final: false)
        let localeId = TemplateFull.str(a, "locale")
        let locale = localeId.isEmpty ? Locale.current
            : Locale(identifier: localeId.replacingOccurrences(
                of: "_", with: "-"))
        recognizer = SFSpeechRecognizer(locale: locale)
            ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            TemplateFull.bump(\.speechErrors); TemplateFull.logProof()
            return TemplateFull.json(["ok": 0, "error": 13])
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement,
                                    options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            return TemplateFull.json(["ok": 0, "error": 3])
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = TemplateFull.bool(a, "onDevice")
        }
        request = req
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            buffer, _ in req.append(buffer)
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            return TemplateFull.json(["ok": 0, "error": 3])
        }
        running = true
        TemplateFull.enqueue(["type": "speech", "event": "ready"])
        TemplateFull.enqueue(["type": "speech", "event": "begin"])
        task = recognizer.recognitionTask(with: req) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                let alts = result.transcriptions.map { $0.formattedString }
                TemplateFull.enqueue([
                    "type": "speech",
                    "event": result.isFinal ? "results" : "partial",
                    "text": text, "alts": alts])
                if result.isFinal {
                    TemplateFull.bump(\.speechResults)
                    TemplateFull.logProof()
                    self.stop(final: true)
                }
            }
            if error != nil {
                TemplateFull.enqueue(["type": "speech", "event": "error",
                                      "error": 7])
                TemplateFull.bump(\.speechErrors)
                TemplateFull.logProof()
                self.stop(final: false)
            }
        }
        return TemplateFull.json(["ok": 1])
    }
    func stop(final: Bool) {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        request?.endAudio()
        if final { task?.finish() } else { task?.cancel() }
        task = nil; request = nil
        TemplateFull.enqueue(["type": "speech", "event": "end"])
    }
}


// MARK: - Text to speech (AVSpeechSynthesizer)
final class TtsHub: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = TtsHub()
    private let synth = AVSpeechSynthesizer()
    private var ids: [ObjectIdentifier: String] = [:]
    private var speakCount = 0, doneCount = 0
    override init() {
        super.init()
        synth.delegate = self
    }
    func speak(_ a: [String: Any]) -> String {
        let text = TemplateFull.str(a, "text")
        guard !text.isEmpty else {
            return TemplateFull.json(["ok": 0, "error": -8])
        }
        if TemplateFull.bool(a, "flush") {
            synth.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        let lang = TemplateFull.str(a, "lang")
        utterance.voice = AVSpeechSynthesisVoice(
            language: lang.isEmpty ? "zh-CN" : lang)
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        let rate = (a["rate"] as? NSNumber)?.floatValue ?? 1
        utterance.rate = min(max(
            AVSpeechUtteranceDefaultSpeechRate * rate,
            AVSpeechUtteranceMinimumSpeechRate),
            AVSpeechUtteranceMaximumSpeechRate)
        let pitch = (a["pitch"] as? NSNumber)?.floatValue ?? 1
        utterance.pitchMultiplier = min(max(pitch, 0.5), 2.0)
        ids[ObjectIdentifier(utterance)] =
            TemplateFull.str(a, "utteranceId")
        speakCount += 1
        TemplateBootLog.write(
            "tts: speak count=\(speakCount) done=\(doneCount) "
            + "result=ok src=0a894934")
        DispatchQueue.main.async { self.synth.speak(utterance) }
        return TemplateFull.json(["ok": 1])
    }
    func stop() {
        synth.stopSpeaking(at: .immediate)
    }
    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance) {
        doneCount += 1
        let id = ids.removeValue(
            forKey: ObjectIdentifier(utterance)) ?? ""
        TemplateBootLog.write(
            "tts: done count=\(doneCount) speak=\(speakCount) "
            + "src=0a894934")
        TemplateFull.enqueue(
            ["type": "tts", "utteranceId": id, "error": 0])
    }
    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance) {
        let id = ids.removeValue(
            forKey: ObjectIdentifier(utterance)) ?? ""
        TemplateFull.enqueue(
            ["type": "tts", "utteranceId": id, "error": 0])
    }
}

// MARK: - Media library (music + photos metadata)
final class MediaHub {
    static let shared = MediaHub()
    func fetch(_ a: [String: Any]) -> String {
        let type = TemplateFull.str(a, "type")
        var rows: [[String: Any]] = []
        if type == "audio" {
            if TemplatePermissions.status(kind: 12) == 0 {
                _ = TemplatePermissions.request(kind: 12)
            }
            if TemplatePermissions.status(kind: 12) == 1 {
                let query = MPMediaQuery.songs()
                for (i, item) in (query.items ?? []).prefix(2000).enumerated() {
                    rows.append([
                        "id": i + 1,
                        "persistentId": String(item.persistentID),
                        "title": item.title ?? "",
                        "artist": item.artist ?? "",
                        "album": item.albumTitle ?? "",
                        "duration": Int(item.playbackDuration * 1000),
                        "track": item.albumTrackNumber,
                        "year": 0,
                        "mime": "audio/mpeg",
                        "size": 0,
                        "dateAdded": Int(item.dateAdded
                            .timeIntervalSince1970),
                        "path": item.assetURL?.path ?? "",
                    ])
                }
            }
        } else {
            if TemplatePermissions.status(kind: 4) == 0 {
                _ = TemplatePermissions.request(kind: 4)
            }
            let st = TemplatePermissions.status(kind: 4)
            if st == 1 || st == 4 {
                let opts = PHFetchOptions()
                opts.sortDescriptors = [NSSortDescriptor(
                    key: "creationDate", ascending: false)]
                opts.fetchLimit = 2000
                let mediaType: PHAssetMediaType =
                    type == "video" ? .video : .image
                let assets = PHAsset.fetchAssets(with: mediaType,
                                                 options: opts)
                assets.enumerateObjects { asset, i, _ in
                    rows.append([
                        "id": i + 1,
                        "persistentId": asset.localIdentifier,
                        "title": "IMG_\(i + 1)",
                        "artist": "", "album": "",
                        "duration": Int(asset.duration * 1000),
                        "width": asset.pixelWidth,
                        "height": asset.pixelHeight,
                        "mime": type == "video" ? "video/mp4" : "image/jpeg",
                        "size": 0,
                        "dateAdded": Int((asset.creationDate ?? Date())
                            .timeIntervalSince1970),
                        "path": "",
                    ])
                }
            }
        }
        TemplateFull.add(\.mediaRows, rows.count)
        TemplateFull.logProof()
        return TemplateFull.json(["ok": 1, "rows": rows])
    }
    func export(_ a: [String: Any]) -> String {
        let pid = TemplateFull.str(a, "persistentId")
        let type = TemplateFull.str(a, "type")
        var out = TemplateFull.str(a, "path")
        if out.isEmpty {
            out = TemplateFull.docsDir().appendingPathComponent(
                "apkcontainer-media-\(Int(Date().timeIntervalSince1970))."
                + (type == "video" ? "mp4" : type == "audio" ? "m4a" : "jpg")
            ).path
        }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        if type == "audio" {
            if let id = UInt64(pid) {
                let pred = MPMediaPropertyPredicate(
                    value: NSNumber(value: id),
                    forProperty: MPMediaItemPropertyPersistentID)
                let q = MPMediaQuery()
                q.addFilterPredicate(pred)
                if let url = q.items?.first?.assetURL {
                    ok = (try? FileManager.default.copyItem(
                        at: url, to: URL(fileURLWithPath: out))) != nil
                }
            }
            sem.signal()
        } else if let asset = PHAsset.fetchAssets(
                    withLocalIdentifiers: [pid], options: nil).firstObject {
            if type == "video" {
                PHImageManager.default().requestAVAsset(
                    forVideo: asset, options: nil) { avAsset, _, _ in
                    if let urlAsset = avAsset as? AVURLAsset {
                        ok = (try? FileManager.default.copyItem(
                            at: urlAsset.url,
                            to: URL(fileURLWithPath: out))) != nil
                    }
                    sem.signal()
                }
            } else {
                let opts = PHImageRequestOptions()
                opts.isSynchronous = false
                opts.deliveryMode = .highQualityFormat
                PHImageManager.default().requestImageDataAndOrientation(
                    for: asset, options: opts) { data, _, _, _ in
                    if let data {
                        ok = (try? data.write(
                            to: URL(fileURLWithPath: out))) != nil
                    }
                    sem.signal()
                }
            }
        } else { sem.signal() }
        _ = sem.wait(timeout: .now() + 60)
        if ok { TemplateFull.bump(\.mediaExports) }
        TemplateFull.logProof()
        return TemplateFull.json(["ok": ok ? 1 : 0,
                                  "path": ok ? out : ""])
    }
}

// MARK: - Camera session (preview frames / photo / record)
final class CameraHub: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                       AVCaptureFileOutputRecordingDelegate {
    static let shared = CameraHub()
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "apkcontainer-cam")
    private var videoOut: AVCaptureVideoDataOutput?
    private var movieOut: AVCaptureMovieFileOutput?
    private var photoOut: AVCapturePhotoOutput?
    private var latest: Data?
    private var latestW = 0, latestH = 0
    private let frameLock = NSLock()
    private var configured = false
    private var recordSem: DispatchSemaphore?
    private var recordPath = ""
    private var recordStartAt = Date()

    func start(_ a: [String: Any]) -> String {
        if TemplatePermissions.status(kind: 0) == 0 {
            _ = TemplatePermissions.request(kind: 0)
        }
        guard TemplatePermissions.status(kind: 0) == 1 else {
            return TemplateFull.json(["ok": 0, "error": "denied"])
        }
        let facing = TemplateFull.str(a, "facing")
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        queue.async {
            ok = self.configure(front: facing == "front")
            if ok && !self.session.isRunning { self.session.startRunning() }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15)
        return TemplateFull.json(["ok": ok ? 1 : 0,
                                  "width": latestW, "height": latestH])
    }
    private func configure(front: Bool) -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for input in session.inputs { session.removeInput(input) }
        let pos: AVCaptureDevice.Position = front ? .front : .back
        guard let device = AVCaptureDevice.default(
                .builtInWideAngleCamera, for: .video, position: pos)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return false }
        session.addInput(input)
        if let mic = AVCaptureDevice.default(for: .audio),
           let micIn = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micIn) {
            session.addInput(micIn)
        }
        if videoOut == nil {
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(out) {
                session.addOutput(out); videoOut = out
            }
        }
        if photoOut == nil {
            let out = AVCapturePhotoOutput()
            if session.canAddOutput(out) {
                session.addOutput(out); photoOut = out
            }
        }
        if movieOut == nil {
            let out = AVCaptureMovieFileOutput()
            if session.canAddOutput(out) {
                session.addOutput(out); movieOut = out
            }
        }
        session.sessionPreset = .high
        configured = true
        return true
    }
    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let px = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: px)
        let ctx = CIContext(options: [.useSoftwareRenderer: false])
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return }
        let img = UIImage(cgImage: cg)
        guard let jpg = img.jpegData(compressionQuality: 0.72) else { return }
        frameLock.lock()
        latest = jpg; latestW = cg.width; latestH = cg.height
        frameLock.unlock()
    }
    func frame(_ a: [String: Any]) -> String {
        var path = TemplateFull.str(a, "path")
        if path.isEmpty {
            path = TemplateFull.docsDir()
                .appendingPathComponent("apkcontainer-camframe.jpg").path
        }
        frameLock.lock(); let data = latest
        let w = latestW, h = latestH; frameLock.unlock()
        guard let data,
              (try? data.write(to: URL(fileURLWithPath: path),
                               options: .atomic)) != nil else {
            return TemplateFull.json(["ok": 0, "frames": TemplateFull.camFrames])
        }
        TemplateFull.bump(\.camFrames)
        if TemplateFull.camFrames % 30 == 1 { TemplateFull.logProof() }
        return TemplateFull.json(["ok": 1, "path": path, "width": w,
                                  "height": h,
                                  "frames": TemplateFull.camFrames])
    }
    func photo(_ a: [String: Any]) -> String {
        // Latest preview frame as the still (session already running);
        // falls back to starting the session first.
        if latest == nil { _ = start(a) }
        let deadline = Date().addingTimeInterval(5)
        while latest == nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        var path = TemplateFull.str(a, "path")
        if path.isEmpty {
            path = TemplateFull.docsDir().appendingPathComponent(
                "apkcontainer-photo-\(Int(Date().timeIntervalSince1970)).jpg").path
        }
        frameLock.lock(); let data = latest; frameLock.unlock()
        guard let data,
              (try? data.write(to: URL(fileURLWithPath: path),
                               options: .atomic)) != nil else {
            return TemplateFull.json(["ok": 0])
        }
        TemplateFull.bump(\.camPhotos); TemplateFull.logProof()
        return TemplateFull.json(["ok": 1, "path": path])
    }
    func recordStart(_ a: [String: Any]) -> String {
        if TemplatePermissions.status(kind: 1) == 0 {
            _ = TemplatePermissions.request(kind: 1)
        }
        _ = start(a)
        var path = TemplateFull.str(a, "path")
        if path.isEmpty {
            path = TemplateFull.docsDir().appendingPathComponent(
                "apkcontainer-rec-\(Int(Date().timeIntervalSince1970)).mp4").path
        }
        if !path.hasSuffix(".mp4") && !path.hasSuffix(".mov") {
            path += ".mp4"
        }
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: path)
        recordPath = path
        recordStartAt = Date()
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            if let out = self.movieOut, !out.isRecording {
                out.startRecording(to: URL(fileURLWithPath: path),
                                   recordingDelegate: self)
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        return TemplateFull.json(["ok": 1, "path": path])
    }
    func recordStop() -> String {
        recordSem = DispatchSemaphore(value: 0)
        queue.async {
            if let out = self.movieOut, out.isRecording {
                out.stopRecording()
            } else { self.recordSem?.signal() }
        }
        _ = recordSem?.wait(timeout: .now() + 30)
        let exists = FileManager.default.fileExists(atPath: recordPath)
        let dur = Int(Date().timeIntervalSince(recordStartAt) * 1000)
        if exists { TemplateFull.bump(\.recDone) }
        TemplateFull.logProof()
        return TemplateFull.json(["ok": exists ? 1 : 0,
                                  "path": exists ? recordPath : "",
                                  "durationMs": dur])
    }
    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection],
                    error: Error?) {
        recordSem?.signal()
    }
}

// MARK: - VIDEO_CAPTURE picker
final class VideoCaptureHub: NSObject, UIImagePickerControllerDelegate,
                             UINavigationControllerDelegate {
    static let shared = VideoCaptureHub()
    private var sem: DispatchSemaphore?
    private var pickedPath: String?
    func capture(_ a: [String: Any]) -> String {
        pickedPath = nil
        sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let presenter = TemplateFull.topVC(),
                  UIImagePickerController.isSourceTypeAvailable(.camera)
            else { self.sem?.signal(); return }
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = ["public.movie"]
            picker.videoQuality = .typeHigh
            picker.delegate = self
            presenter.present(picker, animated: true)
        }
        _ = sem?.wait(timeout: .now() + 900)
        guard let src = pickedPath else {
            return TemplateFull.json(["ok": 0])
        }
        var out = TemplateFull.str(a, "path")
        if out.isEmpty {
            out = TemplateFull.docsDir().appendingPathComponent(
                "apkcontainer-video-\(Int(Date().timeIntervalSince1970)).mp4").path
        }
        let ok = (try? FileManager.default.copyItem(
            atPath: src, toPath: out)) != nil
            || (try? FileManager.default.moveItem(
                atPath: src, toPath: out)) != nil
        if ok { TemplateFull.bump(\.videoDone) }
        TemplateFull.logProof()
        return TemplateFull.json(["ok": ok ? 1 : 0,
                                  "path": ok ? out : ""])
    }
    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        pickedPath = (info[.mediaURL] as? URL)?.path
        picker.dismiss(animated: true) { self.sem?.signal() }
    }
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true) { self.sem?.signal() }
    }
}

// MARK: - Document create (export picker, security-scoped write)
final class DocHub: NSObject, UIDocumentPickerDelegate {
    static let shared = DocHub()
    private var sem: DispatchSemaphore?
    private var picked: URL?
    private var scoped: URL?
    func create(_ a: [String: Any]) -> String {
        var name = TemplateFull.str(a, "name")
        if name.isEmpty { name = "文件.txt" }
        let tmp = TemplateFull.docsDir().appendingPathComponent(name)
        try? Data().write(to: tmp)
        picked = nil
        sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let presenter = TemplateFull.topVC() else {
                self.sem?.signal(); return
            }
            let picker = UIDocumentPickerViewController(
                forExporting: [tmp], asCopy: false)
            picker.delegate = self
            presenter.present(picker, animated: true)
        }
        _ = sem?.wait(timeout: .now() + 900)
        guard let url = picked else {
            return TemplateFull.json(["ok": 0])
        }
        _ = url.startAccessingSecurityScopedResource()
        scoped = url
        TemplateFull.bump(\.docCreated); TemplateFull.logProof()
        return TemplateFull.json(["ok": 1, "path": url.path,
                                  "name": url.lastPathComponent])
    }
    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        picked = urls.first; sem?.signal()
    }
    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        sem?.signal()
    }
}

// MARK: - Share sheet
final class ShareHub {
    static let shared = ShareHub()
    func share(_ a: [String: Any]) -> String {
        var items: [Any] = []
        let text = TemplateFull.str(a, "text")
        if !text.isEmpty { items.append(text) }
        for p in (a["paths"] as? [String] ?? []) where !p.isEmpty {
            items.append(URL(fileURLWithPath: p))
        }
        if items.isEmpty { return TemplateFull.json(["ok": 0]) }
        let sem = DispatchSemaphore(value: 0)
        var completed = false
        DispatchQueue.main.async {
            guard let presenter = TemplateFull.topVC() else {
                sem.signal(); return
            }
            let vc = UIActivityViewController(activityItems: items,
                                              applicationActivities: nil)
            vc.completionWithItemsHandler = { _, done, _, _ in
                completed = done; sem.signal()
            }
            if let pop = vc.popoverPresentationController {
                pop.sourceView = presenter.view
                pop.sourceRect = CGRect(
                    x: presenter.view.bounds.midX,
                    y: presenter.view.bounds.midY, width: 1, height: 1)
            }
            presenter.present(vc, animated: true)
        }
        _ = sem.wait(timeout: .now() + 900)
        if completed { TemplateFull.bump(\.shareDone) }
        TemplateFull.logProof()
        return TemplateFull.json(["ok": 1, "completed": completed ? 1 : 0])
    }
}

// MARK: - BLE GATT server
final class BtServerHub: NSObject, CBPeripheralManagerDelegate {
    static let shared = BtServerHub()
    private var mgr: CBPeripheralManager?
    private var chars: [String: CBMutableCharacteristic] = [:]
    private var pending: [[String: Any]] = []
    private let queue = DispatchQueue(label: "apkcontainer-btsrv")
    func start(_ a: [String: Any]) -> String {
        pending = a["services"] as? [[String: Any]] ?? []
        queue.async {
            if self.mgr == nil {
                self.mgr = CBPeripheralManager(delegate: self,
                                               queue: self.queue)
            } else if self.mgr?.state == .poweredOn {
                self.addServices()
            }
        }
        return TemplateFull.json(["ok": 1, "services": pending.count])
    }
    private func addServices() {
        guard let mgr else { return }
        mgr.removeAllServices()
        chars = [:]
        for svc in pending {
            let svcUuid = CBUUID(string: BluetoothHub.expand(
                TemplateFull.str(svc, "uuid")))
            let service = CBMutableService(type: svcUuid, primary: true)
            var list: [CBMutableCharacteristic] = []
            for c in (svc["chars"] as? [[String: Any]] ?? []) {
                let uuid = CBUUID(string: BluetoothHub.expand(
                    TemplateFull.str(c, "uuid")))
                var props: CBCharacteristicProperties = []
                let p = TemplateFull.int(c, "props")
                if p & 0x02 != 0 { props.insert(.read) }
                if p & 0x08 != 0 { props.insert(.write) }
                if p & 0x04 != 0 { props.insert(.writeWithoutResponse) }
                if p & 0x10 != 0 { props.insert(.notify) }
                if p & 0x20 != 0 { props.insert(.indicate) }
                var perms: CBAttributePermissions = []
                let perm = TemplateFull.int(c, "perms")
                if perm & 0x01 != 0 || props.contains(.read) {
                    perms.insert(.readable)
                }
                if perm & 0x10 != 0 || props.contains(.write)
                    || props.contains(.writeWithoutResponse) {
                    perms.insert(.writeable)
                }
                let value = Self.data(hex: TemplateFull.str(c, "valueHex"))
                // iOS: notify/indicate characteristics must have
                // nil static value; reads answer from chars dict.
                let ch = CBMutableCharacteristic(
                    type: uuid, properties: props, value: nil,
                    permissions: perms)
                ch.value = value
                chars[uuid.uuidString.lowercased()] = ch
                list.append(ch)
            }
            service.characteristics = list
            mgr.add(service)
        }
    }
    static func data(hex: String) -> Data {
        var out = Data(); var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex)
                ?? hex.endIndex
            if let v = UInt8(hex[i..<j], radix: 16) { out.append(v) }
            i = j
        }
        return out
    }
    static func hex(_ d: Data?) -> String {
        (d ?? Data()).map { String(format: "%02x", $0) }.joined()
    }
    func stop() {
        queue.async {
            self.mgr?.removeAllServices()
            self.mgr?.stopAdvertising()
        }
    }
    func setValue(_ a: [String: Any]) -> String {
        let key = BluetoothHub.expand(TemplateFull.str(a, "chr"))
        queue.async {
            self.chars[key]?.value = Self.data(
                hex: TemplateFull.str(a, "valueHex"))
        }
        return TemplateFull.json(["ok": 1])
    }
    func notify(_ a: [String: Any]) -> String {
        let key = BluetoothHub.expand(TemplateFull.str(a, "chr"))
        var sent = false
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            if let mgr = self.mgr, let ch = self.chars[key] {
                sent = mgr.updateValue(
                    Self.data(hex: TemplateFull.str(a, "valueHex")),
                    for: ch, onSubscribedCentrals: nil)
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        if sent { TemplateFull.bump(\.btSrvEvents); TemplateFull.logProof() }
        return TemplateFull.json(["ok": sent ? 1 : 0])
    }
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn { addServices() }
        TemplateFull.enqueue(["type": "btServer", "event": "state",
                              "state": peripheral.state.rawValue])
    }
    func peripheralManager(_ peripheral: CBPeripheralManager,
                           didAdd service: CBService, error: Error?) {
        TemplateFull.bump(\.btSrvEvents); TemplateFull.logProof()
        TemplateFull.enqueue(["type": "btServer", "event": "serviceAdded",
                              "uuid": service.uuid.uuidString.lowercased(),
                              "error": error == nil ? 0 : 1])
    }
    func peripheralManager(_ peripheral: CBPeripheralManager,
                           central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        TemplateFull.bump(\.btSrvEvents)
        TemplateFull.enqueue(["type": "btServer", "event": "subscribe",
                              "chr": characteristic.uuid.uuidString.lowercased(),
                              "central": central.identifier.uuidString])
    }
    func peripheralManager(_ peripheral: CBPeripheralManager,
                           central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        TemplateFull.enqueue(["type": "btServer", "event": "unsubscribe",
                              "chr": characteristic.uuid.uuidString.lowercased(),
                              "central": central.identifier.uuidString])
    }
    func peripheralManager(_ peripheral: CBPeripheralManager,
                           didReceiveRead request: CBATTRequest) {
        let key = request.characteristic.uuid.uuidString.lowercased()
        request.value = chars[key]?.value ?? Data()
        peripheral.respond(to: request, withResult: .success)
        TemplateFull.bump(\.btSrvEvents); TemplateFull.logProof()
        TemplateFull.enqueue(["type": "btServer", "event": "read",
                              "chr": key])
    }
    func peripheralManager(_ peripheral: CBPeripheralManager,
                           didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            let key = request.characteristic.uuid.uuidString.lowercased()
            chars[key]?.value = request.value
            TemplateFull.bump(\.btSrvEvents)
            TemplateFull.enqueue([
                "type": "btServer", "event": "write", "chr": key,
                "valueHex": Self.hex(request.value),
                "central": request.central.identifier.uuidString])
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
        TemplateFull.logProof()
    }
}

// MARK: - Host callbacks (open url / share / document pick)
final class HostPickHub: NSObject, UIDocumentPickerDelegate {
    static let shared = HostPickHub()
    private var picker: UIDocumentPickerViewController?
    func pick(mimeCsv: String, multiple: Bool) {
        DispatchQueue.main.async {
            guard let presenter = TemplateFull.topVC() else {
                self.deliver([])
                return
            }
            var types: [UTType] = []
            for mime in mimeCsv.split(separator: ",") {
                let m = String(mime).trimmingCharacters(in: .whitespaces)
                if m == "*/*" || m.isEmpty { types = [.item]; break }
                if m.hasSuffix("/*") {
                    switch String(m.dropLast(2)) {
                    case "image": types.append(.image)
                    case "video": types.append(.movie)
                    case "audio": types.append(.audio)
                    case "text": types.append(.text)
                    default: types.append(.data)
                    }
                } else if let t = UTType(mimeType: m) {
                    types.append(t)
                }
            }
            if types.isEmpty { types = [.item] }
            let vc = UIDocumentPickerViewController(
                forOpeningContentTypes: types, asCopy: true)
            vc.allowsMultipleSelection = multiple
            vc.delegate = self
            self.picker = vc
            presenter.present(vc, animated: true)
        }
    }
    private func deliver(_ paths: [String]) {
        TemplateFull.add(\.docPicked, paths.count)
        TemplateFull.logProof()
        var cpaths: [UnsafePointer<CChar>?] = paths.map {
            UnsafePointer(strdup($0))
        }
        cpaths.withUnsafeMutableBufferPointer { buf in
            tl_javaapp_documents_picked(buf.baseAddress, Int32(paths.count))
        }
        for p in cpaths { free(UnsafeMutablePointer(mutating: p)) }
    }
    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        // asCopy:true already copied into our sandbox; move to docs
        // with stable names so the guest provider can open them.
        var paths: [String] = []
        for url in urls {
            let dest = TemplateFull.docsDir().appendingPathComponent(
                "picked-\(Int(Date().timeIntervalSince1970 * 1000))-"
                + url.lastPathComponent)
            if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                paths.append(dest.path)
            } else {
                paths.append(url.path)
            }
        }
        deliver(paths)
    }
    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        deliver([])
    }
}

@_cdecl("apkcontainer_full_call")
func apkcontainerFullCall(_ op: UnsafePointer<CChar>,
                          _ arg: UnsafePointer<CChar>,
                          _ out: UnsafeMutablePointer<CChar>,
                          _ cap: Int32) -> Int32 {
    let result = TemplateFull.call(op: String(cString: op),
                                   arg: String(cString: arg))
    let bytes = Array(result.utf8CString)
    guard bytes.count <= Int(cap) else { return -1 }
    for i in 0..<bytes.count { out[i] = bytes[i] }
    return Int32(bytes.count - 1)
}

@_cdecl("apkcontainer_host_open_url")
func apkcontainerHostOpenUrl(_ url: UnsafePointer<CChar>) {
    let s = String(cString: url)
    // Triple stay-swipe exit signals from AppRunner.
    if s.hasPrefix("apkcontainer://back-hint") {
        let count = s.hasSuffix("count=2") ? 2 : 1
        DispatchQueue.main.async {
            if let view = TemplateMetalView.current {
                view.showBackHint(count: count)
            } else {
                TemplateBootLog.write(
                    "back: hint count=\(count) view=0 src=0a894934")
            }
        }
        return
    }
    if s == "apkcontainer://back-exit" {
        // w71: exit must not depend on the metal view being
        // alive; a nil current used to swallow the exit.
        // Triple-swipe switch off: stay + vibrate only.
        DispatchQueue.main.async {
            if TemplateMetalView.tripleExitEnabled {
                apkcontainerExitToGnoix()
            } else {
                TemplateBootLog.write(
                    "back: exit-suppressed tripleExit=0 "
                    + "src=0a894934")
            }
        }
        return
    }
    DispatchQueue.main.async {
        if let u = URL(string: s) { UIApplication.shared.open(u) }
    }
    TemplateBootLog.write("full: openUrl \(s.prefix(80)) src=0a894934")
}

@_cdecl("apkcontainer_host_share")
func apkcontainerHostShare(_ text: UnsafePointer<CChar>) {
    let s = String(cString: text)
    DispatchQueue.global().async {
        _ = ShareHub.shared.share(["text": s])
    }
}

@_cdecl("apkcontainer_host_pick_documents")
func apkcontainerHostPickDocuments(_ mime: UnsafePointer<CChar>,
                                   _ multiple: Int32) {
    HostPickHub.shared.pick(mimeCsv: String(cString: mime),
                            multiple: multiple != 0)
}
