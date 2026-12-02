import Foundation

/// ADPCM IMA de 4 bits por muestra (códec 0x02). Implementación propia, solo Foundation.
/// Cada trama es autocontenida: lleva el predictor y el índice iniciales, así que una trama
/// perdida o reordenada no afecta a las demás. Formato y vectores: PROTOCOL.md.
///
/// Trama = predictor Int16 LE (= muestra[0]) + índice 0..88 + reservado 0 + nibbles de
/// muestra[1...] (nibble bajo primero, con un nibble 0 de relleno si hace falta).
enum AdpcmIma {
    static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80,
        88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598,
        658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327,
        3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289,
        16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]
    static let indexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]
    static let headerBytes = 4
    /// Máximo de bytes de trama aceptado al decodificar (4 + 2000 → 4000 muestras).
    static let maxFrameBytes = 4 + 2000

    /// Comprime muestras (cantidad par ≥ 2). nil si el conteo no es válido.
    static func encode(_ s: [Int16]) -> [UInt8]? {
        guard s.count >= 2, s.count % 2 == 0 else { return nil }
        var total = 0
        for k in 1..<s.count { total += abs(Int(s[k]) - Int(s[k - 1])) }
        let avg = total / (s.count - 1)
        var index = 88
        for i in 0..<stepTable.count where stepTable[i] >= avg { index = i; break }
        var p = Int(s[0])
        var out: [UInt8] = []
        out.reserveCapacity(headerBytes + s.count / 2)
        let u = UInt16(bitPattern: s[0])
        out.append(UInt8(u & 0xFF)); out.append(UInt8(u >> 8)); out.append(UInt8(index)); out.append(0)
        var nibbles: [UInt8] = []
        nibbles.reserveCapacity(s.count)
        for k in 1..<s.count {
            var step = stepTable[index]
            var diff = Int(s[k]) - p
            var c = 0
            if diff < 0 { c = 8; diff = -diff }
            var vp = step >> 3
            if diff >= step { c |= 4; diff -= step; vp += step }
            step >>= 1
            if diff >= step { c |= 2; diff -= step; vp += step }
            step >>= 1
            if diff >= step { c |= 1; vp += step }
            p = max(-32768, min(32767, c & 8 != 0 ? p - vp : p + vp))
            index = max(0, min(88, index + indexTable[c & 7]))
            nibbles.append(UInt8(c))
        }
        nibbles.append(0)
        var k = 0
        while k < nibbles.count { out.append(nibbles[k] | (nibbles[k + 1] << 4)); k += 2 }
        return out
    }

    /// Descomprime una trama. nil si es demasiado corta/larga o el índice es inválido.
    static func decode(_ b: [UInt8]) -> [Int16]? {
        guard b.count > headerBytes, b.count <= maxFrameBytes else { return nil }
        var p = Int(Int16(bitPattern: UInt16(b[0]) | (UInt16(b[1]) << 8)))
        var index = Int(b[2])
        guard index <= 88 else { return nil }
        var out: [Int16] = [Int16(p)]
        out.reserveCapacity((b.count - headerBytes) * 2)
        for byte in b[headerBytes...] {
            for c in [Int(byte & 15), Int(byte >> 4)] {
                let step = stepTable[index]
                var vp = step >> 3
                if c & 4 != 0 { vp += step }
                if c & 2 != 0 { vp += step >> 1 }
                if c & 1 != 0 { vp += step >> 2 }
                p = max(-32768, min(32767, c & 8 != 0 ? p - vp : p + vp))
                index = max(0, min(88, index + indexTable[c & 7]))
                out.append(Int16(p))
            }
        }
        out.removeLast()   // la última salida es el nibble de relleno: quedan 2 * (len - 4) muestras
        return out
    }
}

/// Códec ADPCM sobre `Data` PCM Int16 little-endian.
final class AdpcmCodec: AudioCodec {
    let codecId: UInt8 = AudioCodecId.adpcm.rawValue
    func encode(_ pcm: Data) -> Data? {
        let n = pcm.count / 2
        var s = [Int16](repeating: 0, count: n)
        pcm.withUnsafeBytes { raw in
            for i in 0..<n { s[i] = Int16(bitPattern: UInt16(raw[2 * i]) | (UInt16(raw[2 * i + 1]) << 8)) }
        }
        guard let out = AdpcmIma.encode(s) else { return nil }
        return Data(out)
    }
    func decode(_ bytes: Data) -> Data? {
        guard let s = AdpcmIma.decode([UInt8](bytes)) else { return nil }
        var d = Data(capacity: s.count * 2)
        for v in s { let u = UInt16(bitPattern: v); d.append(UInt8(u & 0xFF)); d.append(UInt8(u >> 8)) }
        return d
    }
}
