import Foundation
import AVFoundation

/// Lógica pura (sin AVFoundation) del jitter buffer de reproducción, compartida por iOS y Mac.
///
/// Problema que resuelve: el emisor manda 5 tramas de 20 ms casi juntas cada 100 ms. Si cada trama se
/// programa en el reproductor apenas llega, al terminar la ráfaga la cola queda en ~0 y cualquier
/// retraso de red deja un hueco (voz robotizada). Aquí:
/// - Al empezar una frase, o tras un hueco, se pide al reproductor que arranque [targetMs] después (120 ms
///   la primera vez: el jitter relativo de hasta 120 ms queda cubierto desde el primer paquete)
///   (`startDelayMs`), así hay un colchón por delante de la siguiente ráfaga.
/// - Cada hueco real (la cola se vació en medio de una frase) sube el colchón (60–120 ms); sin
///   huecos durante 10 s baja 10 ms al empezar una frase.
/// - Al reproductor solo se le entregan [feedAhead] tramas; el resto espera aquí. Si se acumula más de
///   [maxDepthMs] se descarta lo MÁS VIEJO (no lo nuevo).
/// No es seguro entre hilos: quien lo use debe serializar las llamadas.
final class PlaybackJitterGate<T> {
    static var minTargetMs: Int { 60 }
    static var startTargetMs: Int { 120 }
    static var maxTargetMs: Int { 120 }
    static var maxDepthMs: Int { 400 }

    struct Release {
        var items: [T] = []
        /// Si no es nil, el primer elemento debe empezar a sonar dentro de estos ms (el resto sigue sin huecos).
        var startDelayMs: Int?
        var droppedFrames = 0
        /// true si la cola se vació en medio de una frase: conviene tapar el silencio con `concealment`.
        var concealGap = false
    }
    struct Stats { var gaps = 0; var droppedFrames = 0; var targetMs = PlaybackJitterGate.startTargetMs; var depthMs = 0 }

    private let frameMs: Int
    private let feedAhead: Int
    private var queue: [T] = []
    private var inPlayer = 0
    private var needsStart = true
    private var starvedAt: Int?
    private var lastGapAt: Int?
    private(set) var stats = Stats()

    init(frameMs: Int = 20, feedAhead: Int = 4) {
        self.frameMs = frameMs
        self.feedAhead = feedAhead
    }

    /// Entra una trama decodificada. Devuelve lo que hay que programar ahora en el reproductor.
    func push(_ item: T, nowMs: Int) -> Release {
        var rel = Release()
        // La cola del reproductor se vació sin que llegara el aviso de `played`.
        if !needsStart && inPlayer == 0 && queue.isEmpty { noteStarved(nowMs) }
        queue.append(item)
        let maxFrames = Self.maxDepthMs / frameMs
        if queue.count + inPlayer > maxFrames {
            let keep = max(1, (stats.targetMs + 100) / frameMs - inPlayer)
            let drop = max(0, queue.count - keep)
            queue.removeFirst(drop)
            stats.droppedFrames += drop; rel.droppedFrames = drop
        }
        if needsStart {
            needsStart = false
            if let s = starvedAt, nowMs - s < 400 {
                stats.gaps += 1; lastGapAt = nowMs
                // El colchón sube al menos 20 ms, o lo que duró el hueco (redondeado a 20 ms) si fue mayor.
                let missed = ((nowMs - s) + frameMs - 1) / frameMs * frameMs
                stats.targetMs = min(Self.maxTargetMs, stats.targetMs + max(20, missed))
                rel.concealGap = true
            } else if let g = lastGapAt, nowMs - g > 10_000, stats.targetMs > Self.minTargetMs {
                stats.targetMs = max(Self.minTargetMs, stats.targetMs - 10)
            }
            if lastGapAt == nil { lastGapAt = nowMs }   // arranque sin huecos: también puede bajar tras 10 s
            starvedAt = nil
            rel.startDelayMs = stats.targetMs
        }
        flush(&rel)
        updateDepth()
        return rel
    }

    /// Una trama programada terminó de sonar.
    func played(nowMs: Int) -> Release {
        var rel = Release()
        if inPlayer > 0 { inPlayer -= 1 }
        if inPlayer == 0 && queue.isEmpty { noteStarved(nowMs) } else { flush(&rel) }
        updateDepth()
        return rel
    }

    func reset() {
        queue.removeAll(); inPlayer = 0; needsStart = true; starvedAt = nil
        stats.depthMs = 0
    }

    private func noteStarved(_ now: Int) {
        needsStart = true; starvedAt = now; inPlayer = 0
    }
    private func flush(_ rel: inout Release) {
        while inPlayer < feedAhead && !queue.isEmpty {
            rel.items.append(queue.removeFirst()); inPlayer += 1
        }
    }
    private func updateDepth() { stats.depthMs = (queue.count + inPlayer) * frameMs }
}

extension PlaybackJitterGate where T == AVAudioPCMBuffer {
    /// Ocultamiento simple de un hueco: repite la última trama (Float32) con fundido de salida a 0,
    /// para que el corte no suene a clic ni a silencio brusco.
    static func concealment(from last: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let src = last.floatChannelData,
              let out = AVAudioPCMBuffer(pcmFormat: last.format, frameCapacity: last.frameLength),
              let dst = out.floatChannelData else { return nil }
        let n = Int(last.frameLength)
        guard n > 0 else { return nil }
        out.frameLength = last.frameLength
        for i in 0..<n { dst[0][i] = src[0][i] * 0.5 * (1 - Float(i) / Float(n)) }
        return out
    }
}
