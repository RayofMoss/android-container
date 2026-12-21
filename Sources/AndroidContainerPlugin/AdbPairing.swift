#if ANDROID_GEEK
import CryptoKit
import Foundation
import Security

// AdbPairing — w71 极客版 Android 11+ 无线调试配对码。
// 路线：手写 TLS 1.3 客户端（X25519 + AES-GCM，CryptoKit
// 原语）+ 自研 SPAKE2-edwards25519（BoringSSL 变体），
// 不内嵌 BoringSSL，体积增量最小；系统 TLS 不暴露
// exporter，走不通配对。配对后连接走 CNXN→STLS→TLS
// 客户端证书（自签证书，公钥即 adbkey）。真机未验，
// 不承诺配对必成；失败分不可达/配对码错/超时。
// 密钥沿用 AdbKey（容器数据区 0600），不外传不写日志；
// 配对码不写日志。

enum AdbPairError: Error {
    case unreachable(String)
    case wrongCode
    case timeout
    case proto(String)
    var text: String {
        switch self {
        case .unreachable(let m): return T("连不上：") + m
        case .wrongCode:
            return T("配对码错或已过期，重新打开配对页再试")
        case .timeout: return T("配对超时，确认同 WiFi 再试")
        case .proto(let m): return T("配对失败：") + m
        }
    }
    var reason: String {
        switch self {
        case .unreachable: return "unreachable"
        case .wrongCode: return "wrong-code"
        case .timeout: return "timeout"
        case .proto: return "proto"
        }
    }
}

// MARK: - Field25519 / Ed25519 point (SPAKE2)

private struct Fe: Equatable {
    // 4 limbs little-endian, always reduced mod p = 2^255-19.
    var l: [UInt64]
    static let p: [UInt64] = [0xffff_ffff_ffff_ffed,
                              0xffff_ffff_ffff_ffff,
                              0xffff_ffff_ffff_ffff,
                              0x7fff_ffff_ffff_ffff]
    static let zero = Fe(l: [0, 0, 0, 0])
    static let one = Fe(l: [1, 0, 0, 0])

    static func reduce(_ a: [UInt64]) -> Fe {
        var x = a
        while x.count < 4 { x.append(0) }
        // conditional subtract p until x < p (x < 2p here)
        while geq(x, p) { x = subRaw(x, p) }
        return Fe(l: Array(x[0..<4]))
    }
    static func geq(_ a: [UInt64], _ b: [UInt64]) -> Bool {
        for i in stride(from: 3, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] > b[i] }
        }
        return true
    }
    static func subRaw(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: 4)
        var borrow: UInt64 = 0
        for i in 0..<4 {
            let (d1, o1) = a[i].subtractingReportingOverflow(b[i])
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            out[i] = d2
            borrow = (o1 || o2) ? 1 : 0
        }
        return out
    }
    static func + (a: Fe, b: Fe) -> Fe {
        var out = [UInt64](repeating: 0, count: 4)
        var carry: UInt64 = 0
        for i in 0..<4 {
            let (s1, o1) = a.l[i].addingReportingOverflow(b.l[i])
            let (s2, o2) = s1.addingReportingOverflow(carry)
            out[i] = s2
            carry = (o1 || o2) ? 1 : 0
        }
        if carry == 1 {
            // 2^256 mod p = 38
            var v = out
            let (s, o) = v[0].addingReportingOverflow(38)
            v[0] = s
            var i = 1
            var c: UInt64 = o ? 1 : 0
            while c == 1, i < 4 {
                let (s2, o2) = v[i].addingReportingOverflow(1)
                v[i] = s2
                c = o2 ? 1 : 0
                i += 1
            }
            return reduce(v)
        }
        return reduce(out)
    }
    static func - (a: Fe, b: Fe) -> Fe {
        if geq(a.l, b.l) { return Fe(l: subRaw(a.l, b.l)) }
        // a + p - b
        var sum = [UInt64](repeating: 0, count: 4)
        var carry: UInt64 = 0
        for i in 0..<4 {
            let (s1, o1) = a.l[i].addingReportingOverflow(p[i])
            let (s2, o2) = s1.addingReportingOverflow(carry)
            sum[i] = s2
            carry = (o1 || o2) ? 1 : 0
        }
        return Fe(l: subRaw(sum, b.l))
    }
    static prefix func - (a: Fe) -> Fe { Fe.zero - a }
    static func * (a: Fe, b: Fe) -> Fe {
        // schoolbook 4x4 -> 8 limbs, then fold high half:
        // 2^256 = 38 (mod p); high limbs shifted by 256 bits.
        var t = [UInt64](repeating: 0, count: 8)
        for i in 0..<4 {
            var carry: UInt64 = 0
            for j in 0..<4 {
                let idx = i + j
                let prod = a.l[i].multipliedFullWidth(by: b.l[j])
                let (s1, o1) = t[idx]
                    .addingReportingOverflow(prod.low)
                let (s2, o2) = s1
                    .addingReportingOverflow(carry)
                t[idx] = s2
                carry = prod.high &+ (o1 ? 1 : 0)
                    &+ (o2 ? 1 : 0)
            }
            var idx = i + 4
            while carry > 0, idx < 8 {
                let (s, o) = t[idx]
                    .addingReportingOverflow(carry)
                t[idx] = s
                carry = o ? 1 : 0
                idx += 1
            }
        }
        // fold: result = low + high * 38
        var r = Array(t[0..<4])
        var carry: UInt64 = 0
        for i in 0..<4 {
            let prod = t[i + 4].multipliedFullWidth(by: 38)
            let (s1, o1) = r[i]
                .addingReportingOverflow(prod.low)
            let (s2, o2) = s1.addingReportingOverflow(carry)
            r[i] = s2
            carry = prod.high &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
        }
        var extra = carry &* 38
        var i = 0
        while extra > 0, i < 4 {
            let (s, o) = r[i].addingReportingOverflow(extra)
            r[i] = s
            extra = o ? 1 : 0
            i += 1
        }
        var x = r
        while geq(x, p) { x = subRaw(x, p) }
        return Fe(l: x)
    }
    func squared() -> Fe { self * self }
    func pow(_ e: [UInt64]) -> Fe {
        var result = Fe.one
        var base = self
        for i in 0..<256 {
            if (e[i / 64] >> UInt64(i % 64)) & 1 == 1 {
                result = result * base
            }
            if i != 255 { base = base.squared() }
        }
        return result
    }
    func inverted() -> Fe {
        // p - 2
        pow([0xffff_ffff_ffff_ffeb, 0xffff_ffff_ffff_ffff,
             0xffff_ffff_ffff_ffff, 0x7fff_ffff_ffff_ffff])
    }
    var isOdd: Bool { l[0] & 1 == 1 }
    func encode(signBit: Bool) -> Data {
        var out = Data()
        for i in 0..<4 {
            var v = l[i].littleEndian
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }
        if signBit { out[31] |= 0x80 }
        return out
    }
    static func decodeY(_ bytes: Data) -> (Fe, Bool)? {
        guard bytes.count == 32 else { return nil }
        var limbs = [UInt64](repeating: 0, count: 4)
        for i in 0..<4 {
            var v: UInt64 = 0
            for j in 0..<8 {
                v |= UInt64(bytes[i * 8 + j]) << UInt64(j * 8)
            }
            limbs[i] = v
        }
        let sign = limbs[3] >> 63 == 1
        limbs[3] &= 0x7fff_ffff_ffff_ffff
        guard !geq(limbs, p) else { return nil }
        return (Fe(l: limbs), sign)
    }
}

private struct EdPoint {
    // Extended coordinates (X, Y, Z, T), x = X/Z, y = Y/Z.
    // Affine addition needs a field inversion per step and
    // is far too slow for 256-bit scalar multiplication.
    var x: Fe
    var y: Fe
    var z: Fe
    var t: Fe
    static let identity = EdPoint(x: .zero, y: .one,
                                  z: .one, t: .zero)
    // d = -121665/121666 mod p
    static let d: Fe = {
        let v: [UInt64] = [0x75eb_4dca_1359_78a3,
                           0x0070_0a4d_4141_d8ab,
                           0x8cc7_4079_7779_e898,
                           0x5203_6cee_2b6f_fe73]
        return Fe(l: v)
    }()
    static let sqrtM1: Fe = {
        // 2^((p-1)/4) mod p
        let v: [UInt64] = [0xc4ee_1b27_4a0e_a0b0,
                           0x2f43_1806_ad2f_e478,
                           0x2b4d_0099_3dfb_d7a7,
                           0x2b83_2480_4fc1_df0b]
        return Fe(l: v)
    }()

    static func + (a: EdPoint, b: EdPoint) -> EdPoint {
        let aa = (a.y - a.x) * (b.y - b.x)
        let bb = (a.y + a.x) * (b.y + b.x)
        let c = Fe(l: [2, 0, 0, 0]) * d * a.t * b.t
        let dd = Fe(l: [2, 0, 0, 0]) * a.z * b.z
        let e = bb - aa
        let f = dd - c
        let g = dd + c
        let h = bb + aa
        return EdPoint(x: e * f, y: g * h, z: f * g,
                       t: e * h)
    }
    static prefix func - (a: EdPoint) -> EdPoint {
        EdPoint(x: -a.x, y: a.y, z: a.z, t: -a.t)
    }
    static func - (a: EdPoint, b: EdPoint) -> EdPoint {
        a + (-b)
    }
    func scalarMult(_ scalar: Data) -> EdPoint {
        var result = EdPoint.identity
        var addend = self
        for i in 0..<256 {
            let byte = scalar[i / 8]
            if (byte >> UInt8(i % 8)) & 1 == 1 {
                result = result + addend
            }
            if i != 255 { addend = addend + addend }
        }
        return result
    }
    func encode() -> Data {
        let zInv = z.inverted()
        let ax = x * zInv
        let ay = y * zInv
        return ay.encode(signBit: ax.isOdd)
    }
    static func decode(_ bytes: Data) -> EdPoint? {
        guard let (y, sign) = Fe.decodeY(bytes) else {
            return nil
        }
        let yy = y.squared()
        let u = yy - Fe.one
        let v = d * yy + Fe.one
        let xx = u * v.inverted()
        // x = xx^((p+3)/8)
        var x = xx.pow([0xffff_ffff_ffff_fffe,
                        0xffff_ffff_ffff_ffff,
                        0xffff_ffff_ffff_ffff,
                        0x0fff_ffff_ffff_ffff])
        if x.squared() != xx {
            x = x * sqrtM1
        }
        guard x.squared() == xx else { return nil }
        if x.isOdd != sign { x = -x }
        if x == Fe.zero, sign { return nil }
        return EdPoint(x: x, y: y, z: .one, t: x * y)
    }
    static var base: EdPoint {
        // encoded base point 0x58 0x66...0x66
        var b = Data(repeating: 0x66, count: 32)
        b[0] = 0x58
        return decode(b)!
    }
    static var maskM: EdPoint {
        decode(Data(hex:
            "5ada7e4bf6ddd9adb6626d32131c6b5c"
            + "51a1e347a3478f53cfcf441b88eed12e"))!
    }
    static var maskN: EdPoint {
        decode(Data(hex:
            "10e3df0ae37d8e7a99b5fe74b4467210"
            + "3dbddcbd06af680d71329a11693bc778"))!
    }
}

extension Data {
    init(hex: String) {
        var out = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let nxt = hex.index(idx, offsetBy: 2)
            out.append(UInt8(hex[idx..<nxt], radix: 16) ?? 0)
            idx = nxt
        }
        self = out
    }
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - SPAKE2 (BoringSSL edwards25519 variant)

private enum Spake2 {
    static let order: [UInt64] = [0x14de_f9de_a2f7_9cd6,
                                  0x5812_631a_5cf5_d3ed,
                                  0, 0].reversed()
    // little-endian limbs of l (above reversed for clarity)
    static var lLimbs: [UInt64] {
        [0x5812_631a_5cf5_d3ed, 0x14de_f9de_a2f7_9cd6,
         0, 0x1000_0000_0000_0000]
    }

    /// 64-byte little-endian integer mod l -> 32 bytes LE.
    static func scReduce(_ input: Data) -> Data {
        var r = [UInt64](repeating: 0, count: 4)
        let l = lLimbs
        for byte in input.reversed() {
            // r = r * 256 + byte, then reduce mod l
            var carry: UInt64 = UInt64(byte)
            for i in 0..<4 {
                let newCarry = r[i] >> 56
                r[i] = (r[i] << 8) | carry
                carry = newCarry
            }
            while Fe.geq(r, l) { r = Fe.subRaw(r, l) }
        }
        var out = Data()
        for i in 0..<4 {
            var v = r[i].littleEndian
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }
        return out
    }

    static func leftShift3(_ data: inout Data) {
        var carry: UInt8 = 0
        for i in 0..<data.count {
            let next = data[i] >> 5
            data[i] = (data[i] << 3) | carry
            carry = next
        }
    }

    /// BoringSSL password-scalar cofactor hack: add l/2l/4l
    /// so low 3 bits clear.
    static func passwordScalar(_ reduced: Data) -> Data {
        var scalar = [UInt8](reduced)
        var order = [UInt8]()
        for i in 0..<4 {
            var v = lLimbs[i].littleEndian
            withUnsafeBytes(of: &v) {
                order.append(contentsOf: $0)
            }
        }
        for bit in 0..<3 {
            if scalar[0] & UInt8(1 << bit) != 0 {
                var carry = 0
                for i in 0..<32 {
                    let s = Int(scalar[i]) + Int(order[i]) + carry
                    scalar[i] = UInt8(s & 0xff)
                    carry = s >> 8
                }
            }
            // order *= 2
            var carry: UInt8 = 0
            for i in 0..<32 {
                let next = order[i] >> 7
                order[i] = (order[i] << 1) | carry
                carry = next
            }
        }
        return Data(scalar)
    }

    struct Context {
        var privateKey: Data
        var passwordHash: Data
        var passwordScalar: Data
        var myMsg: Data
    }

    /// Alice (adb pair client) generate message.
    static func generate(password: Data) -> Context {
        var priv = Data((0..<64).map { _ in
            UInt8.random(in: 0...255)
        })
        priv = scReduce(priv)
        leftShift3(&priv)
        let pwHash = Data(SHA512.hash(data: password))
        let scalar = passwordScalar(scReduce(pwHash))
        let p = EdPoint.base.scalarMult(priv)
        let mask = EdPoint.maskM.scalarMult(scalar)
        let msg = (p + mask).encode()
        return Context(privateKey: priv,
                       passwordHash: pwHash,
                       passwordScalar: scalar,
                       myMsg: msg)
    }

    static func process(_ ctx: Context,
                        theirMsg: Data) -> Data? {
        guard theirMsg.count == 32,
              let qStar = EdPoint.decode(theirMsg)
        else { return nil }
        let peersMask = EdPoint.maskN
            .scalarMult(ctx.passwordScalar)
        let q = qStar - peersMask
        let dh = q.scalarMult(ctx.privateKey)
        var sha = SHA512()
        func update(_ data: Data) {
            var len = UInt64(data.count).littleEndian
            withUnsafeBytes(of: &len) {
                sha.update(data: Data($0))
            }
            sha.update(data: data)
        }
        update(Data("adb pair client\0".utf8))
        update(Data("adb pair server\0".utf8))
        update(ctx.myMsg)
        update(theirMsg)
        update(dh.encode())
        update(ctx.passwordHash)
        return Data(sha.finalize())
    }
}

// MARK: - TLS 1.3 client (X25519 + AES-GCM only)

protocol AdbTransport: AnyObject {
    func writeAll(_ data: Data) throws
    func readExact(_ count: Int) throws -> Data
    func closeTransport()
}

extension AdbSocket: AdbTransport {
    func closeTransport() { close() }
}

private func hmac256(_ key: Data, _ data: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(
        for: data, using: SymmetricKey(data: key)))
}
private func hmac384(_ key: Data, _ data: Data) -> Data {
    Data(HMAC<SHA384>.authenticationCode(
        for: data, using: SymmetricKey(data: key)))
}

final class Tls13Client: AdbTransport {
    private let sock: AdbSocket
    private let certDER: Data?
    private let sign: ((Data, UInt16) -> Data?)?
    private var use384 = false
    private var keyLen = 16
    private var hashLen: Int { use384 ? 48 : 32 }
    private var clientKey = Data(), clientIV = Data()
    private var serverKey = Data(), serverIV = Data()
    private var clientSeq: UInt64 = 0
    private var serverSeq: UInt64 = 0
    private var exporterSecret = Data()
    private var transcript = Data()
    private var appBuffer = Data()
    private var hsBuffer = Data()

    init(sock: AdbSocket, certDER: Data?,
         sign: ((Data, UInt16) -> Data?)?) {
        self.sock = sock
        self.certDER = certDER
        self.sign = sign
    }

    private func hash(_ data: Data) -> Data {
        use384 ? Data(SHA384.hash(data: data))
               : Data(SHA256.hash(data: data))
    }
    private func hmac(_ key: Data, _ data: Data) -> Data {
        use384 ? hmac384(key, data) : hmac256(key, data)
    }
    private func hkdfExtract(salt: Data, ikm: Data) -> Data {
        hmac(salt, ikm)
    }
    private func hkdfExpand(prk: Data, info: Data,
                            length: Int) -> Data {
        var out = Data()
        var t = Data()
        var counter: UInt8 = 1
        while out.count < length {
            t = hmac(prk, t + info + Data([counter]))
            out.append(t)
            counter += 1
        }
        return Data(out.prefix(length))
    }
    private func expandLabel(secret: Data, label: Data,
                             context: Data,
                             length: Int) -> Data {
        var info = Data()
        info.append(UInt8(length >> 8))
        info.append(UInt8(length & 0xff))
        let fullLabel = Data("tls13 ".utf8) + label
        info.append(UInt8(fullLabel.count))
        info.append(fullLabel)
        info.append(UInt8(context.count))
        info.append(context)
        return hkdfExpand(prk: secret, info: info,
                          length: length)
    }
    private func deriveSecret(secret: Data, label: String,
                              transcriptHash: Data) -> Data {
        expandLabel(secret: secret, label: Data(label.utf8),
                    context: transcriptHash, length: hashLen)
    }
    private func trafficKeys(secret: Data) -> (Data, Data) {
        (expandLabel(secret: secret, label: Data("key".utf8),
                     context: Data(), length: keyLen),
         expandLabel(secret: secret, label: Data("iv".utf8),
                     context: Data(), length: 12))
    }

    private func writeRecord(type: UInt8,
                             payload: Data) throws {
        var rec = Data([type, 0x03, 0x03,
                        UInt8(payload.count >> 8),
                        UInt8(payload.count & 0xff)])
        rec.append(payload)
        try sock.writeAll(rec)
    }
    private func readRecord() throws -> (UInt8, Data, Data) {
        let head = try sock.readExact(5)
        let len = Int(head[3]) << 8 | Int(head[4])
        guard len <= 18432 else {
            throw AdbPairError.proto("TLS record too large")
        }
        let body = len > 0 ? try sock.readExact(len) : Data()
        return (head[0], head, body)
    }
    private func seal(key: Data, iv: Data, seq: UInt64,
                      innerType: UInt8,
                      content: Data) throws -> Data {
        var nonce = [UInt8](iv)
        for i in 0..<8 {
            nonce[11 - i] ^= UInt8(
                (seq >> UInt64(i * 8)) & 0xff)
        }
        let plain = content + Data([innerType])
        let cipherLen = plain.count + 16
        let header = Data([23, 0x03, 0x03,
                           UInt8(cipherLen >> 8),
                           UInt8(cipherLen & 0xff)])
        let sealed = try AES.GCM.seal(
            plain, using: SymmetricKey(data: key),
            nonce: AES.GCM.Nonce(data: Data(nonce)),
            authenticating: header)
        return header + sealed.ciphertext + sealed.tag
    }
    private func open(key: Data, iv: Data, seq: UInt64,
                      header: Data,
                      body: Data) throws -> (UInt8, Data) {
        guard body.count >= 17 else {
            throw AdbPairError.proto("TLS record short")
        }
        var nonce = [UInt8](iv)
        for i in 0..<8 {
            nonce[11 - i] ^= UInt8(
                (seq >> UInt64(i * 8)) & 0xff)
        }
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: Data(nonce)),
            ciphertext: body.prefix(body.count - 16),
            tag: body.suffix(16))
        let plain = try AES.GCM.open(
            box, using: SymmetricKey(data: key),
            authenticating: header)
        var content = plain
        while let last = content.last, last == 0 {
            content.removeLast()
        }
        guard let inner = content.last else {
            throw AdbPairError.proto("TLS empty record")
        }
        content.removeLast()
        return (inner, Data(content))
    }

    func handshake() throws {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let pub = priv.publicKey.rawRepresentation
        var hello = Data()
        hello.append(contentsOf: [0x03, 0x03])
        hello.append(Data((0..<32).map { _ in
            UInt8.random(in: 0...255)
        }))
        hello.append(32)
        hello.append(Data((0..<32).map { _ in
            UInt8.random(in: 0...255)
        }))
        // cipher suites: AES128-GCM-SHA256, AES256-GCM-SHA384
        hello.append(contentsOf: [0x00, 0x04, 0x13, 0x01,
                                  0x13, 0x02])
        hello.append(contentsOf: [0x01, 0x00])
        var exts = Data()
        func ext(_ type: UInt16, _ body: Data) {
            exts.append(UInt8(type >> 8))
            exts.append(UInt8(type & 0xff))
            exts.append(UInt8(body.count >> 8))
            exts.append(UInt8(body.count & 0xff))
            exts.append(body)
        }
        ext(43, Data([0x02, 0x03, 0x04])) // supported_versions
        ext(10, Data([0x00, 0x02, 0x00, 0x1d])) // groups x25519
        var ks = Data([0x00, 0x24, 0x00, 0x1d, 0x00, 0x20])
        ks.append(pub)
        ext(51, ks) // key_share
        ext(13, Data([0x00, 0x08, 0x08, 0x04, 0x08, 0x05,
                      0x08, 0x06, 0x04, 0x01])) // sig algs
        ext(45, Data([0x01, 0x01])) // psk modes
        hello.append(UInt8(exts.count >> 8))
        hello.append(UInt8(exts.count & 0xff))
        hello.append(exts)
        var chMsg = Data([1, 0,
                          UInt8(hello.count >> 8),
                          UInt8(hello.count & 0xff)])
        chMsg.append(hello)
        transcript = chMsg
        try writeRecord(type: 22, payload: chMsg)

        // ServerHello (skip CCS)
        var serverHello: Data?
        while serverHello == nil {
            let (type, _, body) = try readRecord()
            if type == 20 { continue }
            guard type == 22, body.count >= 4, body[0] == 2
            else {
                throw AdbPairError.proto("no ServerHello")
            }
            serverHello = body
        }
        let sh = serverHello!
        let shLen = Int(sh[1]) << 16 | Int(sh[2]) << 8
            | Int(sh[3])
        guard sh.count >= 4 + shLen else {
            throw AdbPairError.proto("ServerHello short")
        }
        let shMsg = Data(sh.prefix(4 + shLen))
        // parse: version2 random32 sessionid cipher2 comp1 exts
        var off = 4 + 2
        let serverRandom = shMsg.subdata(in: off..<(off + 32))
        if serverRandom == Data(SHA256.hash(
            data: Data("HelloRetryRequest".utf8))) {
            throw AdbPairError.proto("HelloRetryRequest")
        }
        off += 32
        let sidLen = Int(shMsg[off]); off += 1 + sidLen
        let cipher = UInt16(shMsg[off]) << 8
            | UInt16(shMsg[off + 1])
        off += 3 // cipher + compression
        switch cipher {
        case 0x1301: use384 = false; keyLen = 16
        case 0x1302: use384 = true; keyLen = 32
        default:
            throw AdbPairError.proto("cipher \(cipher)")
        }
        let extLen = Int(shMsg[off]) << 8 | Int(shMsg[off + 1])
        off += 2
        var serverPub: Data?
        var sawVersion = false
        let extEnd = min(off + extLen, shMsg.count)
        while off + 4 <= extEnd {
            let et = Int(shMsg[off]) << 8 | Int(shMsg[off + 1])
            let el = Int(shMsg[off + 2]) << 8
                | Int(shMsg[off + 3])
            let body = shMsg.subdata(
                in: (off + 4)..<min(off + 4 + el, shMsg.count))
            if et == 43, body == Data([0x03, 0x04]) {
                sawVersion = true
            }
            if et == 51, body.count >= 36 {
                // group2 len2 key32
                serverPub = body.subdata(in: 4..<36)
            }
            off += 4 + el
        }
        guard sawVersion, let spub = serverPub else {
            throw AdbPairError.proto("not TLS1.3 x25519")
        }
        transcript.append(shMsg)
        let shared = try priv.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(
                rawRepresentation: spub))
        let sharedData = shared.withUnsafeBytes { Data($0) }

        let zeros = Data(repeating: 0, count: hashLen)
        let early = hkdfExtract(salt: zeros, ikm: zeros)
        let derived1 = deriveSecret(
            secret: early, label: "derived",
            transcriptHash: hash(Data()))
        let handshakeSecret = hkdfExtract(salt: derived1,
                                          ikm: sharedData)
        let thCHSH = hash(transcript)
        let cHs = deriveSecret(secret: handshakeSecret,
                               label: "c hs traffic",
                               transcriptHash: thCHSH)
        let sHs = deriveSecret(secret: handshakeSecret,
                               label: "s hs traffic",
                               transcriptHash: thCHSH)
        let derived2 = deriveSecret(
            secret: handshakeSecret, label: "derived",
            transcriptHash: hash(Data()))
        let master = hkdfExtract(salt: derived2, ikm: zeros)
        let (sHsKey, sHsIV) = trafficKeys(secret: sHs)
        let (cHsKey, cHsIV) = trafficKeys(secret: cHs)

        // server flight until Finished
        var certRequest: Data?
        var serverFinished = false
        var seq: UInt64 = 0
        while !serverFinished {
            let (type, head, body) = try readRecord()
            if type == 20 { continue }
            guard type == 23 else {
                throw AdbPairError.proto("expected encrypted")
            }
            let (inner, content) = try open(
                key: sHsKey, iv: sHsIV, seq: seq,
                header: head, body: body)
            seq += 1
            if inner == 21 {
                throw AdbPairError.proto("TLS alert")
            }
            guard inner == 22 else { continue }
            hsBuffer.append(content)
            while hsBuffer.count >= 4 {
                let mlen = Int(hsBuffer[1]) << 16
                    | Int(hsBuffer[2]) << 8 | Int(hsBuffer[3])
                guard hsBuffer.count >= 4 + mlen else { break }
                let msg = Data(hsBuffer.prefix(4 + mlen))
                hsBuffer.removeFirst(4 + mlen)
                let mtype = msg[0]
                if mtype == 20 {
                    // verify Finished before adding to
                    // transcript-for-verify, then append
                    let finKey = expandLabel(
                        secret: sHs, label: Data("finished".utf8),
                        context: Data(), length: hashLen)
                    let expect = hmac(finKey, hash(transcript))
                    let got = msg.subdata(in: 4..<(4 + mlen))
                    guard got == expect else {
                        throw AdbPairError.proto(
                            "server Finished mismatch")
                    }
                    transcript.append(msg)
                    serverFinished = true
                } else {
                    if mtype == 13 { certRequest = msg }
                    transcript.append(msg)
                }
            }
        }

        // app + exporter secrets use transcript to server Fin
        let thServerFin = hash(transcript)
        let cAp = deriveSecret(secret: master,
                               label: "c ap traffic",
                               transcriptHash: thServerFin)
        let sAp = deriveSecret(secret: master,
                               label: "s ap traffic",
                               transcriptHash: thServerFin)
        exporterSecret = deriveSecret(
            secret: master, label: "exp master",
            transcriptHash: thServerFin)
        (clientKey, clientIV) = trafficKeys(secret: cAp)
        (serverKey, serverIV) = trafficKeys(secret: sAp)

        // client flight
        var flight = Data()
        if let cr = certRequest {
            // request_context
            var context = Data()
            if cr.count > 4 {
                let clen = Int(cr[4])
                if cr.count >= 5 + clen {
                    context = cr.subdata(in: 5..<(5 + clen))
                }
            }
            var certBody = Data([UInt8(context.count)])
            certBody.append(context)
            var entries = Data()
            if let cert = certDER {
                entries.append(UInt8(cert.count >> 16))
                entries.append(UInt8((cert.count >> 8) & 0xff))
                entries.append(UInt8(cert.count & 0xff))
                entries.append(cert)
                entries.append(contentsOf: [0x00, 0x00])
            }
            certBody.append(UInt8(entries.count >> 16))
            certBody.append(UInt8((entries.count >> 8) & 0xff))
            certBody.append(UInt8(entries.count & 0xff))
            certBody.append(entries)
            var certMsg = Data([11, UInt8(certBody.count >> 16),
                                UInt8((certBody.count >> 8) & 0xff),
                                UInt8(certBody.count & 0xff)])
            certMsg.append(certBody)
            flight.append(certMsg)
            transcript.append(certMsg)
            if let cert = certDER, let sign {
                _ = cert
                // pick scheme from CR signature_algorithms
                let scheme = pickScheme(cr)
                var content = Data(repeating: 0x20, count: 64)
                content.append(Data(
                    "TLS 1.3, client CertificateVerify".utf8))
                content.append(0)
                content.append(hash(transcript))
                guard let sig = sign(content, scheme) else {
                    throw AdbPairError.proto("cert sign fail")
                }
                var cvBody = Data([UInt8(scheme >> 8),
                                   UInt8(scheme & 0xff),
                                   UInt8(sig.count >> 8),
                                   UInt8(sig.count & 0xff)])
                cvBody.append(sig)
                var cvMsg = Data([15, 0,
                                  UInt8(cvBody.count >> 8),
                                  UInt8(cvBody.count & 0xff)])
                cvMsg.append(cvBody)
                flight.append(cvMsg)
                transcript.append(cvMsg)
            }
        }
        let finKey = expandLabel(
            secret: cHs, label: Data("finished".utf8),
            context: Data(), length: hashLen)
        let verify = hmac(finKey, hash(transcript))
        var finMsg = Data([20, 0, UInt8(verify.count >> 8),
                           UInt8(verify.count & 0xff)])
        finMsg.append(verify)
        flight.append(finMsg)
        let record = try seal(key: cHsKey, iv: cHsIV, seq: 0,
                              innerType: 22, content: flight)
        try sock.writeAll(record)
        clientSeq = 0
        serverSeq = 0
    }

    private func pickScheme(_ cr: Data) -> UInt16 {
        // scan extensions for signature_algorithms (13)
        var off = 4
        guard cr.count > off else { return 0x0804 }
        let clen = Int(cr[off]); off += 1 + clen
        guard cr.count >= off + 2 else { return 0x0804 }
        let extLen = Int(cr[off]) << 8 | Int(cr[off + 1])
        off += 2
        let end = min(off + extLen, cr.count)
        var offered: [UInt16] = []
        while off + 4 <= end {
            let et = Int(cr[off]) << 8 | Int(cr[off + 1])
            let el = Int(cr[off + 2]) << 8 | Int(cr[off + 3])
            if et == 13, cr.count >= off + 4 + el, el >= 2 {
                var i = off + 6
                while i + 1 < off + 4 + el {
                    offered.append(UInt16(cr[i]) << 8
                                   | UInt16(cr[i + 1]))
                    i += 2
                }
            }
            off += 4 + el
        }
        for want: UInt16 in [0x0804, 0x0805, 0x0806] {
            if offered.contains(want) { return want }
        }
        return 0x0804
    }

    func exportKeyingMaterial(label: Data,
                              length: Int) -> Data {
        let secret = expandLabel(secret: exporterSecret,
                                 label: label,
                                 context: hash(Data()),
                                 length: hashLen)
        // RFC 8446 7.5: both steps take Hash(context),
        // here Hash("") (no context supplied).
        return expandLabel(secret: secret,
                           label: Data("exporter".utf8),
                           context: hash(Data()),
                           length: length)
    }

    func writeAll(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let chunk = data.subdata(
                in: offset..<min(offset + 16384, data.count))
            let record = try seal(key: clientKey, iv: clientIV,
                                  seq: clientSeq, innerType: 23,
                                  content: chunk)
            clientSeq += 1
            try sock.writeAll(record)
            offset += chunk.count
        }
    }
    func readExact(_ count: Int) throws -> Data {
        while appBuffer.count < count {
            let (type, head, body) = try readRecord()
            if type == 20 { continue }
            guard type == 23 else {
                throw AdbPairError.proto("expected app data")
            }
            let (inner, content) = try open(
                key: serverKey, iv: serverIV, seq: serverSeq,
                header: head, body: body)
            serverSeq += 1
            if inner == 23 {
                appBuffer.append(content)
            } else if inner == 21 {
                throw AdbPairError.proto("TLS alert")
            }
            // inner 22: NewSessionTicket etc, ignore
        }
        let out = Data(appBuffer.prefix(count))
        appBuffer.removeFirst(count)
        return out
    }
    func closeTransport() { sock.close() }
}

// MARK: - Self-signed cert from adbkey

enum AdbCert {
    private static func derLen(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 {
            bytes.insert(UInt8(v & 0xff), at: 0)
            v >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }
    private static func tlv(_ tag: UInt8, _ body: Data) -> Data {
        Data([tag]) + derLen(body.count) + body
    }
    private static func oid(_ bytes: [UInt8]) -> Data {
        tlv(0x06, Data(bytes))
    }
    private static func name(_ cn: String) -> Data {
        let atv = tlv(0x30, oid([0x55, 0x04, 0x03])
                      + tlv(0x0c, Data(cn.utf8)))
        return tlv(0x30, tlv(0x31, atv))
    }
    private static func utcTime(_ date: Date) -> Data {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(0x17, Data(fmt.string(from: date).utf8))
    }

    static func make(key: SecKey) throws -> Data {
        guard let pub = SecKeyCopyPublicKey(key) else {
            throw AdbPairError.proto("pubkey")
        }
        var err: Unmanaged<CFError>?
        guard let pubDER = SecKeyCopyExternalRepresentation(
            pub, &err) as Data? else {
            throw AdbPairError.proto("pubkey export")
        }
        let rsaAlg = tlv(0x30, oid(
            [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01,
             0x01]) + Data([0x05, 0x00]))
        let sha256RsaAlg = tlv(0x30, oid(
            [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01,
             0x0b]) + Data([0x05, 0x00]))
        var serial = Data((0..<8).map { _ in
            UInt8.random(in: 0...127)
        })
        if serial[0] == 0 { serial[0] = 1 }
        let now = Date()
        let spki = tlv(0x30, rsaAlg
                       + tlv(0x03, Data([0]) + pubDER))
        var tbs = Data()
        tbs.append(tlv(0x02, serial))
        tbs.append(sha256RsaAlg)
        tbs.append(name("androidcontainer"))
        tbs.append(tlv(0x30,
                       utcTime(now.addingTimeInterval(-86400))
                       + utcTime(now.addingTimeInterval(
                           86400 * 3650))))
        tbs.append(name("androidcontainer"))
        tbs.append(spki)
        let tbsCert = tlv(0x30, tbs)
        guard let sig = SecKeyCreateSignature(
            key, .rsaSignatureMessagePKCS1v15SHA256,
            tbsCert as CFData, &err) as Data? else {
            throw AdbPairError.proto("cert self-sign")
        }
        return tlv(0x30, tbsCert + sha256RsaAlg
                   + tlv(0x03, Data([0]) + sig))
    }

    static func signer(key: SecKey)
        -> (Data, UInt16) -> Data? {
        { content, scheme in
            let alg: SecKeyAlgorithm
            switch scheme {
            case 0x0805: alg = .rsaSignatureMessagePSSSHA384
            case 0x0806: alg = .rsaSignatureMessagePSSSHA512
            default: alg = .rsaSignatureMessagePSSSHA256
            }
            var err: Unmanaged<CFError>?
            return SecKeyCreateSignature(
                key, alg, content as CFData, &err) as Data?
        }
    }
}

// MARK: - Pairing + TLS connect

enum AdbPairing {
    /// Pair with code; returns device GUID if sent.
    static func pair(host: String, port: UInt16,
                     code: String) throws -> String {
        let sock = AdbSocket()
        do {
            try sock.connect(host: host, port: port)
        } catch let e as AdbClientError {
            throw mapConnect(e)
        }
        defer { sock.close() }
        sock.setTimeout(seconds: 15)
        let key = try AdbKey.loadOrCreate()
        let cert = try AdbCert.make(key: key)
        let tls = Tls13Client(sock: sock, certDER: cert,
                              sign: AdbCert.signer(key: key))
        do {
            try tls.handshake()
        } catch let e as AdbPairError {
            throw e
        } catch {
            throw mapIO(error)
        }
        let exporter = tls.exportKeyingMaterial(
            label: Data("adb-label\0".utf8), length: 64)
        let password = Data(code.utf8) + exporter
        let ctx = Spake2.generate(password: password)
        do {
            try writePacket(tls, type: 0, payload: ctx.myMsg)
            let (type, payload) = try readPacket(tls)
            guard type == 0, payload.count == 32 else {
                throw AdbPairError.proto("spake2 msg")
            }
            guard let material = Spake2.process(ctx,
                                                theirMsg: payload)
            else {
                throw AdbPairError.wrongCode
            }
            let aesKey = hkdfSHA256(
                ikm: material,
                info: Data(
                    "adb pairing_auth aes-128-gcm key".utf8),
                length: 16)
            var peer = Data(repeating: 0, count: 8192)
            peer[0] = 0 // ADB_RSA_PUB_KEY
            let pub = try AdbKey.publicKeyString(key)
            let pubData = Data(pub.utf8)
            peer.replaceSubrange(
                1..<(1 + min(pubData.count, 8191)),
                with: pubData.prefix(8191))
            let sealed = try aesGcmSeal(key: aesKey, counter: 0,
                                        plain: peer)
            try writePacket(tls, type: 1, payload: sealed)
            let (type2, payload2) = try readPacket(tls)
            guard type2 == 1 else {
                throw AdbPairError.proto("peer info type")
            }
            let plain: Data
            do {
                plain = try aesGcmOpen(key: aesKey, counter: 0,
                                       sealed: payload2)
            } catch {
                throw AdbPairError.wrongCode
            }
            guard plain.count == 8192, plain[0] == 1 else {
                throw AdbPairError.proto("peer info guid")
            }
            let guidData = plain.subdata(in: 1..<8192)
            let end = guidData.firstIndex(of: 0)
                ?? guidData.endIndex
            return String(
                data: guidData.subdata(
                    in: guidData.startIndex..<end),
                encoding: .utf8) ?? ""
        } catch let e as AdbPairError {
            throw e
        } catch {
            throw mapIO(error)
        }
    }

    private static func writePacket(_ tls: Tls13Client,
                                    type: UInt8,
                                    payload: Data) throws {
        var head = Data([1, type,
                         UInt8(payload.count >> 24),
                         UInt8((payload.count >> 16) & 0xff),
                         UInt8((payload.count >> 8) & 0xff),
                         UInt8(payload.count & 0xff)])
        head.append(payload)
        try tls.writeAll(head)
    }
    private static func readPacket(_ tls: Tls13Client)
        throws -> (UInt8, Data) {
        let head = try tls.readExact(6)
        guard head[0] == 1 else {
            throw AdbPairError.proto("pairing version")
        }
        let len = Int(head[2]) << 24 | Int(head[3]) << 16
            | Int(head[4]) << 8 | Int(head[5])
        guard len >= 0, len <= 16384 else {
            throw AdbPairError.proto("pairing length")
        }
        return (head[1], try tls.readExact(len))
    }
    private static func hkdfSHA256(ikm: Data, info: Data,
                                   length: Int) -> Data {
        let prk = hmac256(Data(repeating: 0, count: 32), ikm)
        var out = Data()
        var t = Data()
        var counter: UInt8 = 1
        while out.count < length {
            t = hmac256(prk, t + info + Data([counter]))
            out.append(t)
            counter += 1
        }
        return Data(out.prefix(length))
    }
    private static func counterNonce(_ counter: UInt64) -> Data {
        var nonce = Data(repeating: 0, count: 12)
        for i in 0..<8 {
            nonce[i] = UInt8((counter >> UInt64(i * 8)) & 0xff)
        }
        return nonce
    }
    private static func aesGcmSeal(key: Data, counter: UInt64,
                                   plain: Data) throws -> Data {
        let sealed = try AES.GCM.seal(
            plain, using: SymmetricKey(data: key),
            nonce: AES.GCM.Nonce(data: counterNonce(counter)))
        return sealed.ciphertext + sealed.tag
    }
    private static func aesGcmOpen(key: Data, counter: UInt64,
                                   sealed: Data) throws -> Data {
        guard sealed.count >= 16 else {
            throw AdbPairError.proto("gcm short")
        }
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: counterNonce(counter)),
            ciphertext: sealed.prefix(sealed.count - 16),
            tag: sealed.suffix(16))
        return try AES.GCM.open(
            box, using: SymmetricKey(data: key))
    }
    static func mapConnect(_ e: AdbClientError) -> AdbPairError {
        switch e {
        case .unreachable(let m):
            return m.contains("超时") ? .timeout
                                      : .unreachable(m)
        default: return .proto(e.text)
        }
    }
    static func mapIO(_ error: Error) -> AdbPairError {
        let text = "\(error)"
        if text.contains("errno 35")
            || text.contains("errno 60")
            || text.contains("超时") {
            return .timeout
        }
        return .proto(text)
    }
}

/// Paired device record (host + guid), persisted locally.
struct AdbPairedDevice: Codable, Identifiable {
    var host: String
    var guid: String
    var id: String { host + "|" + guid }
}

enum AdbPairedStore {
    private static var url: URL {
        PluginHome.directory
            .appendingPathComponent("adb-paired.json")
    }
    static func load() -> [AdbPairedDevice] {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode(
                [AdbPairedDevice].self, from: data)
        else { return [] }
        return list
    }
    static func save(host: String, guid: String) {
        var list = load().filter { $0.host != host }
        list.append(AdbPairedDevice(host: host, guid: guid))
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: url, options: .atomic)
            chmod(url.path, 0o600)
        }
    }
    static func remove(host: String) {
        let list = load().filter { $0.host != host }
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: url, options: .atomic)
            chmod(url.path, 0o600)
        }
    }
}

#endif
