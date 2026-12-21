#if ANDROID_GEEK
import Foundation
import Security

// AdbClient — w71 容器作 adb 客户端连其他安卓设备（Moss
// 2026-12-18「加上连其他设备」）。真 adb 协议：CNXN /
// AUTH（RSA 签名）/ OPEN shell: / sync:。同 WiFi 填
// IP:端口（5555 经典明文，或无线调试连接端口走
// CNXN→STLS→TLS 客户端证书）。配对码 pairing 见
// AdbPairing.swift。只连用户
// 自己填的设备，不扫描局域网。密钥本机生成存容器数据区
// 0600，不外传、不写日志。

enum AdbClientError: Error {
    case unreachable(String)
    case unauthorized
    case proto(String)
    var text: String {
        switch self {
        case .unreachable(let m): return "连不上：\(m)"
        case .unauthorized:
            return "未授权：看设备弹窗点允许后重连"
        case .proto(let m): return "协议错误：\(m)"
        }
    }
}

private let ADB_CNXN: UInt32 = 0x4e584e43
private let ADB_AUTH: UInt32 = 0x48545541
private let ADB_OPEN: UInt32 = 0x4e45504f
private let ADB_OKAY: UInt32 = 0x59414b4f
private let ADB_CLSE: UInt32 = 0x45534c43
private let ADB_WRTE: UInt32 = 0x45545257
private let ADB_STLS: UInt32 = 0x534c5453

final class AdbSocket {
    private var fd: Int32 = -1
    func connect(host: String, port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AdbClientError.unreachable("socket")
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(fd); fd = -1
            throw AdbClientError.unreachable("IP 格式不对")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else {
                let e = errno; Darwin.close(fd); fd = -1
                throw AdbClientError.unreachable("errno \(e)")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT),
                             revents: 0)
            let pr = poll(&pfd, 1, 8000)
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            guard pr > 0, err == 0 else {
                Darwin.close(fd); fd = -1
                throw AdbClientError.unreachable(
                    pr == 0 ? "超时（同 WiFi？端口对？）"
                            : "errno \(err)")
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var tv = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
    }
    func writeAll(_ data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            while sent < data.count {
                let n = Darwin.write(
                    fd, buf.baseAddress!.advanced(by: sent),
                    data.count - sent)
                guard n > 0 else {
                    throw AdbClientError.proto("write errno \(errno)")
                }
                sent += n
            }
        }
    }
    func readExact(_ count: Int) throws -> Data {
        var out = Data()
        var tmp = [UInt8](repeating: 0, count: 65536)
        while out.count < count {
            let want = min(tmp.count, count - out.count)
            let n = Darwin.read(fd, &tmp, want)
            guard n > 0 else {
                throw AdbClientError.proto(
                    n == 0 ? "连接被关" : "read errno \(errno)")
            }
            out.append(contentsOf: tmp[0..<n])
        }
        return out
    }
    func setTimeout(seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
    }
    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}

private struct AdbMsg {
    var cmd: UInt32
    var arg0: UInt32
    var arg1: UInt32
    var data: Data
}

enum AdbKey {
    static var dir: URL { PluginHome.directory }
    static var privURL: URL {
        dir.appendingPathComponent("adbkey")
    }
    static var pubURL: URL {
        dir.appendingPathComponent("adbkey.pub")
    }

    static func loadOrCreate() throws -> SecKey {
        if let data = try? Data(contentsOf: privURL),
           let key = SecKeyCreateWithData(
            data as CFData,
            [kSecAttrKeyType: kSecAttrKeyTypeRSA,
             kSecAttrKeyClass: kSecAttrKeyClassPrivate]
                as CFDictionary, nil) {
            return key
        }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(
            attrs as CFDictionary, &err) else {
            throw AdbClientError.proto("密钥生成失败")
        }
        guard let data = SecKeyCopyExternalRepresentation(
            key, &err) as Data? else {
            throw AdbClientError.proto("密钥导出失败")
        }
        try data.write(to: privURL, options: .atomic)
        chmod(privURL.path, 0o600)
        if let pub = try? publicKeyString(key) {
            try? pub.write(to: pubURL, atomically: true,
                           encoding: .utf8)
            chmod(pubURL.path, 0o600)
        }
        return key
    }

    /// adb 公钥格式：len/n0inv/modulus/rr/exponent 结构体
    /// base64 + " 名字\0"。
    static func publicKeyString(_ priv: SecKey) throws -> String {
        guard let pub = SecKeyCopyPublicKey(priv) else {
            throw AdbClientError.proto("公钥失败")
        }
        var err: Unmanaged<CFError>?
        guard let der = SecKeyCopyExternalRepresentation(
            pub, &err) as Data? else {
            throw AdbClientError.proto("公钥导出失败")
        }
        let (modulus, exponent) = try parseRSAPublicDER(der)
        // modulus: 256 字节大端（可能带前导 0 已去掉）
        var mod = [UInt8](modulus)
        if mod.count < 256 {
            mod = [UInt8](repeating: 0, count: 256 - mod.count)
                + mod
        }
        let words: [UInt32] = (0..<64).map { i in
            let b = Array(mod[(255 - i * 4 - 3)...(255 - i * 4)])
            return UInt32(b[3]) | UInt32(b[2]) << 8
                | UInt32(b[1]) << 16 | UInt32(b[0]) << 24
        }
        // n0inv = -(n0^-1) mod 2^32（牛顿迭代）
        var inv: UInt32 = 1
        for _ in 0..<5 {
            inv = inv &* (2 &- words[0] &* inv)
        }
        let n0inv = 0 &- inv
        // rr = 2^4096 mod n（反复倍增取模）
        var rr = [UInt32](repeating: 0, count: 65)
        rr[0] = 1
        for _ in 0..<4096 {
            var carry: UInt32 = 0
            for i in 0..<65 {
                let v = (UInt64(rr[i]) << 1) | UInt64(carry)
                rr[i] = UInt32(v & 0xffff_ffff)
                carry = UInt32(v >> 32)
            }
            if geq(rr, words) { sub(&rr, words) }
        }
        var structData = Data()
        func put32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { structData.append(
                contentsOf: $0) }
        }
        put32(64); put32(n0inv)
        words.forEach(put32)
        (0..<64).forEach { put32(rr[$0]) }
        put32(exponent)
        return structData.base64EncodedString()
            + " androidcontainer@ios\0"
    }

    private static func geq(_ a: [UInt32],
                            _ n: [UInt32]) -> Bool {
        if a[64] != 0 { return true }
        for i in stride(from: 63, through: 0, by: -1) {
            if a[i] != n[i] { return a[i] > n[i] }
        }
        return true
    }
    private static func sub(_ a: inout [UInt32],
                            _ n: [UInt32]) {
        var borrow: Int64 = 0
        for i in 0..<64 {
            let v = Int64(a[i]) - Int64(n[i]) - borrow
            if v < 0 {
                a[i] = UInt32(v + (1 << 32)); borrow = 1
            } else {
                a[i] = UInt32(v); borrow = 0
            }
        }
        a[64] = UInt32(Int64(a[64]) - borrow)
    }

    private static func parseRSAPublicDER(_ der: Data) throws
        -> (Data, UInt32) {
        let b = [UInt8](der)
        var i = 0
        func readLen() throws -> Int {
            guard i < b.count else {
                throw AdbClientError.proto("公钥格式")
            }
            let first = b[i]; i += 1
            if first < 0x80 { return Int(first) }
            let n = Int(first & 0x7f)
            var len = 0
            for _ in 0..<n {
                guard i < b.count else {
                    throw AdbClientError.proto("公钥格式")
                }
                len = (len << 8) | Int(b[i]); i += 1
            }
            return len
        }
        func readInt() throws -> [UInt8] {
            guard i < b.count, b[i] == 0x02 else {
                throw AdbClientError.proto("公钥格式")
            }
            i += 1
            let len = try readLen()
            guard i + len <= b.count else {
                throw AdbClientError.proto("公钥格式")
            }
            var v = Array(b[i..<(i + len)]); i += len
            while v.count > 1, v[0] == 0 { v.removeFirst() }
            return v
        }
        guard i < b.count, b[i] == 0x30 else {
            throw AdbClientError.proto("公钥格式")
        }
        i += 1
        _ = try readLen()
        let modulus = try readInt()
        let expBytes = try readInt()
        var exponent: UInt32 = 0
        for x in expBytes { exponent = (exponent << 8) | UInt32(x) }
        return (Data(modulus), exponent)
    }

    static func sign(_ priv: SecKey, token: Data) throws -> Data {
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(
            priv, .rsaSignatureDigestPKCS1v15SHA1,
            token as CFData, &err) as Data? else {
            throw AdbClientError.proto("签名失败")
        }
        return sig
    }
}

final class AdbRemote {
    private var sock: AdbTransport = AdbSocket()
    private var nextLocal: UInt32 = 1
    private(set) var banner = ""
    private let lock = NSLock()

    func connect(host: String, port: UInt16) throws {
        let plain = AdbSocket()
        try plain.connect(host: host, port: port)
        sock = plain
        let key = try AdbKey.loadOrCreate()
        try send(cmd: ADB_CNXN, arg0: 0x0100_0000,
                 arg1: 262144, data: Data("host::\0".utf8))
        var sentSignature = false
        var sentPubkey = false
        for _ in 0..<6 {
            let msg = try recv()
            switch msg.cmd {
            case ADB_CNXN:
                banner = String(data: msg.data,
                                encoding: .utf8) ?? ""
                return
            case ADB_AUTH where msg.arg0 == 1:
                if !sentSignature {
                    let sig = try AdbKey.sign(key, token: msg.data)
                    try send(cmd: ADB_AUTH, arg0: 2, arg1: 0,
                             data: sig)
                    sentSignature = true
                } else if !sentPubkey {
                    let pub = try AdbKey.publicKeyString(key)
                    try send(cmd: ADB_AUTH, arg0: 3, arg1: 0,
                             data: Data(pub.utf8))
                    sentPubkey = true
                } else {
                    throw AdbClientError.unauthorized
                }
            case ADB_STLS:
                // 无线调试连接端口：回 STLS 后升级 TLS
                // 客户端证书，再等设备 CNXN（5555 明文
                // 路径不变）。
                try send(cmd: ADB_STLS, arg0: 0x0100_0000,
                         arg1: 0, data: Data())
                guard let plain = sock as? AdbSocket else {
                    throw AdbClientError.proto("STLS 重复")
                }
                let cert = try AdbCert.make(key: key)
                let tls = Tls13Client(
                    sock: plain, certDER: cert,
                    sign: AdbCert.signer(key: key))
                do {
                    try tls.handshake()
                } catch let e as AdbPairError {
                    throw AdbClientError.proto(e.text)
                }
                sock = tls
            case ADB_CLSE:
                throw AdbClientError.unauthorized
            default:
                throw AdbClientError.proto(
                    "握手收到 \(String(msg.cmd, radix: 16))")
            }
        }
        throw AdbClientError.unauthorized
    }

    func disconnect() { sock.closeTransport() }

    private func send(cmd: UInt32, arg0: UInt32, arg1: UInt32,
                      data: Data) throws {
        var header = Data()
        let checksum = data.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        for v in [cmd, arg0, arg1, UInt32(data.count),
                  checksum, cmd ^ 0xffff_ffff] {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { header.append(
                contentsOf: $0) }
        }
        try sock.writeAll(header)
        if !data.isEmpty { try sock.writeAll(data) }
    }

    private func recv() throws -> AdbMsg {
        let h = try sock.readExact(24)
        func u32(_ off: Int) -> UInt32 {
            h.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(
                    fromByteOffset: off, as: UInt32.self))
            }
        }
        let cmd = u32(0)
        guard u32(20) == cmd ^ 0xffff_ffff else {
            throw AdbClientError.proto("magic 不对")
        }
        let len = Int(u32(12))
        guard len >= 0, len <= 4 * 1024 * 1024 else {
            throw AdbClientError.proto("长度异常 \(len)")
        }
        let data = len > 0 ? try sock.readExact(len) : Data()
        return AdbMsg(cmd: cmd, arg0: u32(4), arg1: u32(8),
                      data: data)
    }

    /// OPEN 一条流，返回 (local, remote)。
    private func open(_ dest: String) throws -> (UInt32, UInt32) {
        let local = nextLocal; nextLocal += 1
        try send(cmd: ADB_OPEN, arg0: local, arg1: 0,
                 data: Data((dest + "\0").utf8))
        for _ in 0..<8 {
            let msg = try recv()
            if msg.cmd == ADB_OKAY, msg.arg1 == local {
                return (local, msg.arg0)
            }
            if msg.cmd == ADB_CLSE, msg.arg1 == local {
                throw AdbClientError.proto("设备拒绝 \(dest)")
            }
            // 其他流的残包忽略（本实现单流串行）
        }
        throw AdbClientError.proto("OPEN 无响应")
    }

    func shell(_ command: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        let (local, remote) = try open("shell:\(command)")
        var out = Data()
        while true {
            let msg = try recv()
            if msg.cmd == ADB_WRTE, msg.arg1 == local {
                out.append(msg.data)
                try send(cmd: ADB_OKAY, arg0: local,
                         arg1: remote, data: Data())
            } else if msg.cmd == ADB_CLSE, msg.arg1 == local {
                try? send(cmd: ADB_CLSE, arg0: local,
                          arg1: remote, data: Data())
                break
            }
        }
        return String(data: out, encoding: .utf8)
            ?? String(decoding: out, as: UTF8.self)
    }

    // MARK: sync

    private final class SyncStream {
        let remote: AdbRemote
        let local: UInt32
        let remoteId: UInt32
        var buffer = Data()
        init(_ r: AdbRemote, _ l: UInt32, _ rid: UInt32) {
            remote = r; local = l; remoteId = rid
        }
        func write(_ data: Data) throws {
            try remote.send(cmd: ADB_WRTE, arg0: local,
                            arg1: remoteId, data: data)
            // 等 OKAY（流控）
            while true {
                let msg = try remote.recv()
                if msg.cmd == ADB_OKAY, msg.arg1 == local {
                    return
                }
                if msg.cmd == ADB_WRTE, msg.arg1 == local {
                    buffer.append(msg.data)
                    try remote.send(cmd: ADB_OKAY, arg0: local,
                                    arg1: remoteId, data: Data())
                }
                if msg.cmd == ADB_CLSE {
                    throw AdbClientError.proto("sync 被关")
                }
            }
        }
        func readExact(_ n: Int) throws -> Data {
            while buffer.count < n {
                let msg = try remote.recv()
                if msg.cmd == ADB_WRTE, msg.arg1 == local {
                    buffer.append(msg.data)
                    try remote.send(cmd: ADB_OKAY, arg0: local,
                                    arg1: remoteId, data: Data())
                } else if msg.cmd == ADB_CLSE {
                    throw AdbClientError.proto("sync 被关")
                }
            }
            let out = buffer.prefix(n)
            buffer.removeFirst(n)
            return Data(out)
        }
        func request(_ id: String, _ payload: Data) throws {
            var d = Data(id.utf8)
            var len = UInt32(payload.count).littleEndian
            withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
            d.append(payload)
            try write(d)
        }
        func readIdLen() throws -> (String, Int) {
            let h = try readExact(8)
            let id = String(data: h.prefix(4), encoding: .ascii)
                ?? ""
            let len = h.withUnsafeBytes {
                Int(UInt32(littleEndian: $0.loadUnaligned(
                    fromByteOffset: 4, as: UInt32.self)))
            }
            return (id, len)
        }
        func quit() {
            try? request("QUIT", Data())
            try? remote.send(cmd: ADB_CLSE, arg0: local,
                             arg1: remoteId, data: Data())
        }
    }

    private func syncStream() throws -> SyncStream {
        let (local, remote) = try open("sync:")
        return SyncStream(self, local, remote)
    }

    func push(localURL: URL, remotePath: String) throws {
        lock.lock(); defer { lock.unlock() }
        let data = try Data(contentsOf: localURL)
        let s = try syncStream()
        defer { s.quit() }
        try s.request("SEND",
                      Data("\(remotePath),33188".utf8))
        var offset = 0
        while offset < data.count {
            let chunk = data[offset..<min(offset + 65536,
                                           data.count)]
            try s.request("DATA", Data(chunk))
            offset += chunk.count
        }
        var done = Data("DONE".utf8)
        var mtime = UInt32(Date().timeIntervalSince1970)
            .littleEndian
        withUnsafeBytes(of: &mtime) { done.append(contentsOf: $0) }
        try s.write(done)
        let (id, len) = try s.readIdLen()
        if id == "FAIL" {
            let msg = try s.readExact(len)
            throw AdbClientError.proto(
                String(data: msg, encoding: .utf8) ?? "push 失败")
        }
        guard id == "OKAY" else {
            throw AdbClientError.proto("push 回 \(id)")
        }
    }

    func pull(remotePath: String, localURL: URL) throws {
        lock.lock(); defer { lock.unlock() }
        let s = try syncStream()
        defer { s.quit() }
        try s.request("RECV", Data(remotePath.utf8))
        var out = Data()
        while true {
            let (id, len) = try s.readIdLen()
            if id == "DATA" {
                out.append(try s.readExact(len))
            } else if id == "DONE" {
                break
            } else if id == "FAIL" {
                let msg = try s.readExact(len)
                throw AdbClientError.proto(
                    String(data: msg, encoding: .utf8)
                        ?? "pull 失败")
            } else {
                throw AdbClientError.proto("pull 回 \(id)")
            }
        }
        try out.write(to: localURL, options: .atomic)
    }
}

/// 远程目标状态（单例，UI 观察）。
final class AdbRemoteStore: ObservableObject {
    static let shared = AdbRemoteStore()
    @Published var connected = false
    @Published var status = ""
    @Published var host = UserDefaults.standard.string(
        forKey: "androidcontainer.adbHost") ?? ""
    @Published var port = UserDefaults.standard.string(
        forKey: "androidcontainer.adbPort") ?? "5555"
    var client: AdbRemote?
    @Published var pairPort = ""
    @Published var pairCode = ""
    @Published var pairing = false
    @Published var paired: [AdbPairedDevice] =
        AdbPairedStore.load()

    /// 配对码配对：成功保存已配对设备，之后填连接
    /// 端口一键连（免配对）。判据 adb: pair= result=。
    func pair() {
        let h = host.trimmingCharacters(in: .whitespaces)
        let p = UInt16(pairPort.trimmingCharacters(
            in: .whitespaces)) ?? 0
        let code = pairCode.trimmingCharacters(
            in: .whitespaces)
        guard !h.isEmpty, p > 0, code.count == 6 else {
            status = T("填 IP、配对端口和 6 位配对码")
            return
        }
        pairing = true
        status = T("配对中…")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let guid = try AdbPairing.pair(
                    host: h, port: p, code: code)
                DispatchQueue.main.async {
                    AdbPairedStore.save(host: h, guid: guid)
                    self.paired = AdbPairedStore.load()
                    self.pairing = false
                    self.pairCode = ""
                    self.status = T("配对成功，填连接端口点连接")
                    AdbLog.noteRaw(
                        "pair=\(h):\(p) result=ok")
                }
            } catch let e as AdbPairError {
                DispatchQueue.main.async {
                    self.pairing = false
                    self.status = e.text
                    AdbLog.noteRaw(
                        "pair=\(h):\(p) result=fail "
                        + "reason=\(e.reason)")
                }
            } catch {
                DispatchQueue.main.async {
                    self.pairing = false
                    self.status = "\(error)"
                    AdbLog.noteRaw(
                        "pair=\(h):\(p) result=fail "
                        + "reason=proto")
                }
            }
        }
    }

    func forgetPaired(_ device: AdbPairedDevice) {
        AdbPairedStore.remove(host: device.host)
        paired = AdbPairedStore.load()
    }

    func connect() {
        let h = host.trimmingCharacters(in: .whitespaces)
        let p = UInt16(port.trimmingCharacters(
            in: .whitespaces)) ?? 5555
        UserDefaults.standard.set(h,
            forKey: "androidcontainer.adbHost")
        UserDefaults.standard.set(String(p),
            forKey: "androidcontainer.adbPort")
        status = T("连接中…")
        DispatchQueue.global(qos: .userInitiated).async {
            let c = AdbRemote()
            do {
                try c.connect(host: h, port: p)
                DispatchQueue.main.async {
                    self.client = c
                    self.connected = true
                    self.status = T("已连接")
                    AdbLog.noteRaw(
                        "connect=\(h):\(p) result=ok")
                }
            } catch let e as AdbClientError {
                DispatchQueue.main.async {
                    self.connected = false
                    self.status = e.text
                    AdbLog.noteRaw(
                        "connect=\(h):\(p) result=fail")
                }
            } catch {
                DispatchQueue.main.async {
                    self.connected = false
                    self.status = "\(error)"
                    AdbLog.noteRaw(
                        "connect=\(h):\(p) result=fail")
                }
            }
        }
    }

    func disconnect() {
        client?.disconnect()
        client = nil
        connected = false
        status = ""
    }

    /// 后台执行远程闭包，主线程回结果。
    func run<T>(_ work: @escaping (AdbRemote) throws -> T,
                done: @escaping (Result<T, Error>) -> Void) {
        guard let client else {
            done(.failure(AdbClientError.unreachable("未连接")))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try work(client) }
            DispatchQueue.main.async { done(r) }
        }
    }
}

#endif
