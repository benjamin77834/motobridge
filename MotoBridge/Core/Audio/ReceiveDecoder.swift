import Foundation

/// Decodifica el payload de audio recibido (1 byte de códec + datos) según el byte de CADA paquete.
/// - Opus tiene estado: un decodificador por emisor (`source`), con tope de `maxSources` (expulsa el más antiguo).
///   Así dos emisores o dos caminos a la vez no mezclan ni corrompen el estado del decodificador.
/// - ADPCM no tiene estado entre tramas.
/// - PCM solo si la longitud es par. Un códec desconocido (p. ej. de una versión futura) se descarta (nil): nunca se trata como PCM.
final class ReceiveDecoder {
    static let maxSources = 8
    private let lock = NSLock()
    private var opus: [String: (codec: OpusCodec, lastUsed: UInt64)] = [:]
    private var tick: UInt64 = 0
    private let adpcm = AdpcmCodec()

    /// Diagnóstico por emisor: último byte de códec recibido, tramas decodificadas, fallos y paquetes de códec desconocido.
    struct SourceStats: Equatable {
        var lastCodec: UInt8 = 0
        var decoded = 0, failed = 0, unknown = 0
    }
    private var stats: [String: SourceStats] = [:]
    func statsSnapshot() -> [String: SourceStats] { lock.lock(); defer { lock.unlock() }; return stats }
    func decode(packet: Data, source: String) -> Data? {
        guard packet.count > 1 else { return nil }
        let out = decodeUncounted(packet: packet, source: source)
        let id = packet[packet.startIndex]
        let known = AudioCodecId(rawValue: id) != nil
        lock.lock()
        if stats[source] != nil || stats.count < 32 {
            var st = stats[source] ?? SourceStats()
            st.lastCodec = id
            if out != nil { st.decoded += 1 } else { st.failed += 1; if !known { st.unknown += 1 } }
            stats[source] = st
        }
        lock.unlock()
        return out
    }
    private func decodeUncounted(packet: Data, source: String) -> Data? {
        let payload = packet.subdata(in: (packet.startIndex + 1)..<packet.endIndex)
        switch packet[packet.startIndex] {
        case AudioCodecId.pcm.rawValue:
            return payload.count % 2 == 0 ? payload : nil
        case AudioCodecId.adpcm.rawValue:
            return adpcm.decode(payload)
        case AudioCodecId.opus.rawValue:
            guard let c = opusDecoder(for: source) else { return nil }
            return c.decode(payload)
        default:
            return nil
        }
    }

    func reset() {
        lock.lock(); opus.removeAll(); lock.unlock()
    }

    private func opusDecoder(for source: String) -> OpusCodec? {
        lock.lock(); defer { lock.unlock() }
        tick += 1
        if var e = opus[source] { e.lastUsed = tick; opus[source] = e; return e.codec }
        if opus.count >= Self.maxSources, let oldest = opus.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            opus[oldest] = nil
        }
        let c = OpusCodec()
        guard c.isReady else { return nil }
        opus[source] = (c, tick)
        return c
    }
}
