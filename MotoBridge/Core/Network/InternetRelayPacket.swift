import Foundation

/// Códec del protocolo app ↔ relay de internet (docs/INTERNET_RELAY.md).
/// Todo big-endian. Cabecera de 4 bytes: 'M', 0x01, tipo, 0x00. Los tipos de
/// control solo existen entre la app y el relay; la red local no los ve.
enum InternetRelayPacket {
    static let magic: UInt8 = 0x4D
    static let version: UInt8 = 0x01
    static let maxField = 64

    enum Kind {
        static let relay: UInt8 = 0x02
        static let register: UInt8 = 0x20
        static let registerOK: UInt8 = 0x21
        static let reject: UInt8 = 0x22
        static let ping: UInt8 = 0x23
        static let pong: UInt8 = 0x24
        static let roster: UInt8 = 0x25
        static let bye: UInt8 = 0x26
    }

    enum Message: Equatable {
        case registerOK(Int)
        case reject(Int)
        case pong(UInt64, [String])
        case roster([String])
        case relay(origin: UInt32, packet: UInt32, data: Data)
    }

    private static func header(_ type: UInt8) -> [UInt8] { [magic, version, type, 0] }

    private static func field(_ s: String) -> [UInt8] {
        var b = Array(s.utf8)
        if b.count > maxField { b = Array(b.prefix(maxField)) }
        return [UInt8(b.count)] + b
    }

    private static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }

    private static func be64(_ v: UInt64) -> [UInt8] {
        (0..<8).map { UInt8((v >> UInt64(56 - 8 * $0)) & 0xFF) }
    }

    static func encodeRegister(group: String, uid: String, name: String) -> Data {
        Data(header(Kind.register) + field(group) + field(uid) + field(name))
    }

    static func encodePing(t: UInt64) -> Data {
        Data(header(Kind.ping) + be64(t))
    }

    static func encodeBye() -> Data { Data(header(Kind.bye)) }

    static func encodeRelay(origin: UInt32, packet: UInt32, data: Data) -> Data {
        var out = Data(header(Kind.relay) + be32(origin) + be32(packet))
        out.append(data)
        return out
    }

    /// nil si el datagrama es ajeno, de otra versión o está truncado.
    static func decode(_ datagram: Data) -> Message? {
        let b = [UInt8](datagram)
        guard b.count >= 5, b[0] == magic, b[1] == version else { return nil }
        let body = Array(b[4...])
        switch b[2] {
        case Kind.registerOK:
            return .registerOK(Int(body[0]))
        case Kind.reject:
            return .reject(Int(body[0]))
        case Kind.pong:
            guard body.count >= 9, let t = u64(body, 0),
                  let roster = names(body, from: 8) else { return nil }
            return .pong(t, roster)
        case Kind.roster:
            guard let roster = names(body, from: 0) else { return nil }
            return .roster(roster)
        case Kind.relay:
            guard b.count >= 12, let o = u32(b, 4), let p = u32(b, 8) else { return nil }
            return .relay(origin: o, packet: p, data: Data(b[12...]))
        default:
            return nil
        }
    }

    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32? {
        guard b.count >= i + 4 else { return nil }
        return b[i..<i + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64? {
        guard b.count >= i + 8 else { return nil }
        return b[i..<i + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    /// `u8 n` + n×(`u8 len + nombre`). nil si está truncado.
    private static func names(_ b: [UInt8], from start: Int) -> [String]? {
        guard b.count > start else { return nil }
        let n = Int(b[start])
        var i = start + 1
        var out: [String] = []
        for _ in 0..<n {
            guard i < b.count else { return nil }
            let len = Int(b[i]); i += 1
            guard i + len <= b.count else { return nil }
            out.append(String(decoding: b[i..<i + len], as: UTF8.self))
            i += len
        }
        return out
    }
}
