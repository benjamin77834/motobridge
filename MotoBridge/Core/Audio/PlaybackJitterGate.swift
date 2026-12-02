import Foundation

/// Lógica pura (sin AVFoundation) del jitter buffer de reproducción, compartida por iOS y Mac.
///
/// Problema que resuelve: el emisor manda 5 tramas de 20 ms casi juntas cada 100 ms. Si cada trama se
/// programa en el reproductor apenas llega, al terminar la ráfaga la cola queda en ~0 y cualquier
/// retraso de red deja un hueco (voz robotizada). Aquí:
/// - Al empezar una frase, o tras un hueco, se pide al reproductor que arranque [targetMs] después
///   (`startDelayMs`), así hay un colchón por delante de la siguiente ráfaga.
/// - Cada hueco real (la cola se vació en medio de una frase) sube el colchón 20 ms (60–120 ms); sin
///   huecos durante 10 s baja 10 ms al empezar una frase.
/// - Al reproductor solo se le entregan [feedAhead] tramas; el resto espera aquí. Si se acumula más de
///   [maxDepthMs] se descarta lo MÁS VIEJO (no lo nuevo).
/// No es seguro entre hilos: quien lo use debe serializar las llamadas.
final class PlaybackJitterGate<T> {
    static var minTargetMs: Int { 60 }
    static var startTargetMs: Int { 80 }
    static var maxTargetMs: Int { 120 }
    static var maxDepthMs: Int { 400 }

    struct Release {
        var items: [T] = []
        /// Si no es nil, el primer elemento debe empezar a sonar dentro de estos ms (el resto sigue sin huecos).
        var startDelayMs: Int?
        var droppedFrames = 0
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
                stats.targetMs = min(Self.maxTargetMs, stats.targetMs + 20)
            } else if let g = lastGapAt, nowMs - g > 10_000, stats.targetMs > Self.minTargetMs {
                stats.targetMs = max(Self.minTargetMs, stats.targetMs - 10)
            }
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
