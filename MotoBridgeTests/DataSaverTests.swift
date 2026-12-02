import XCTest
import AVFoundation
#if os(iOS)
@testable import MotoBridge
#endif

/// Ahorro de datos: VAD (pre-roll/hangover), escucha profunda, selector de camino y ráfagas con el jitter buffer.
final class DataSaverTests: XCTestCase {
    func frame(_ amp: Double, _ n: Int = 0) -> Data {
        var d = Data()
        for k in 0..<320 {
            let t = Double(n * 320 + k) / 16000
            let v = Int16(amp * (0.7 * sin(2 * .pi * 300 * t) + 0.3 * sin(2 * .pi * 900 * t)))
            let u = UInt16(bitPattern: v); d.append(UInt8(u & 0xFF)); d.append(UInt8(u >> 8))
        }
        return d
    }
    func noise(_ amp: Int16, _ seed: inout UInt64) -> Data {
        var d = Data()
        for _ in 0..<320 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let v = Int16(Int((seed >> 33) % UInt64(2 * Int(amp) + 1)) - Int(amp))
            let u = UInt16(bitPattern: v); d.append(UInt8(u & 0xFF)); d.append(UInt8(u >> 8))
        }
        return d
    }

    func testSilenceSendsNothing() {
        let g = VoiceActivityGate()
        let silence = Data(count: 640)
        var sent = 0
        for _ in 0..<3000 { sent += g.process(silence).count }   // 60 s
        XCTAssertEqual(sent, 0)
        XCTAssertFalse(g.isActive)
    }

    func testPreRollAndHangoverDoNotCutStartOrEnd() {
        let g = VoiceActivityGate()
        var sentIds: [Int] = []
        var all: [Data] = []
        // 30 tramas de silencio, 50 de voz, 100 de silencio. Cada trama distinta (por contenido) para identificarlas.
        for i in 0..<30 { all.append(i % 2 == 0 ? Data(count: 640) : Data(repeating: 0, count: 638) + Data([UInt8(i), 0])) }
        let voiceStart = all.count
        for i in 0..<50 { all.append(frame(8000, i)) }
        let voiceEnd = all.count
        for _ in 0..<100 { all.append(Data(count: 640)) }
        var out: [Data] = []
        for (i, f) in all.enumerated() {
            let r = g.process(f)
            out.append(contentsOf: r)
            if !r.isEmpty { sentIds.append(i) }
        }
        // Primera trama con voz y las 10 anteriores presentes.
        XCTAssertTrue(out.contains(all[voiceStart]))
        for i in (voiceStart - VoiceActivityGate.preRollFrames)..<voiceStart { XCTAssertTrue(out.contains(all[i]), "pre-roll \(i)") }
        // Tras la última trama con voz siguen saliendo 40 tramas (800 ms) y luego nada.
        let lastVoice = voiceEnd - 1
        let lastSentIndex = sentIds.last!
        XCTAssertEqual(lastSentIndex - lastVoice, VoiceActivityGate.hangoverFrames)
        // Total: 10 pre-roll + 50 voz + 40 hangover.
        XCTAssertEqual(out.count, 100)
    }

    func testPauseShorterThanHangoverStaysOpen() {
        let g = VoiceActivityGate()
        for i in 0..<20 { _ = g.process(frame(8000, i)) }
        var sent = 0
        for _ in 0..<30 { sent += g.process(Data(count: 640)).count }   // pausa de 600 ms
        XCTAssertEqual(sent, 30)
        XCTAssertEqual(g.process(frame(8000, 1)).count, 1)
    }

    func testStationaryWindRaisesThresholdAndStops() {
        let g = VoiceActivityGate()
        var seed: UInt64 = 42
        var lateSent = 0
        for i in 0..<3000 {   // 60 s de ruido estacionario rms ≈ 0.03
            let n = g.process(noise(1700, &seed)).count
            if i >= 1500 { lateSent += n }
        }
        XCTAssertEqual(lateSent, 0, "el viento estacionario no debe disparar tras adaptarse")
        // La voz (mucho más fuerte que el viento) sí se detecta encima del viento.
        XCTAssertFalse(g.process(frame(30000, 0)).isEmpty)
    }

    func testListenModeDeepAfter300sAndImmediateExit() {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let lm = ListenMode(clock: { now })
        var changes: [Bool] = []
        lm.onChange = { changes.append($0) }
        XCTAssertFalse(lm.isDeep)
        XCTAssertEqual(lm.internetPresenceInterval, 2)
        now += 299; XCTAssertFalse(lm.isDeep)
        now += 1; XCTAssertTrue(lm.isDeep)
        XCTAssertEqual(lm.internetPresenceInterval, 8)
        lm.notifyIfChanged()
        lm.noteVoice()   // voz propia o recibida: sale al instante
        XCTAssertFalse(lm.isDeep)
        XCTAssertEqual(lm.internetPresenceInterval, 2)
        XCTAssertEqual(changes, [true, false])
    }

    func testSelectorKeepsPathInDeepListen() {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let sel = InternetPathSelector(clock: { now })
        let o: UInt32 = 0xAB
        // 12 s de presencia local (1 s) + internet (2 s): el rider pasa a .local.
        for i in 0..<12 {
            sel.noteLocal(origin: o)
            if i % 2 == 0 { sel.noteInternet(origin: o) }
            now += 1
        }
        XCTAssertEqual(sel.path(origin: o), .local)
        sel.deepListen = true
        // Silencio de 120 s: local cada 1 s, internet cada 8 s (escucha profunda).
        for i in 0..<120 {
            sel.noteLocal(origin: o)
            if i % 8 == 0 { sel.noteInternet(origin: o) }
            now += 1
            XCTAssertTrue(sel.isMember(origin: o), "miembro caducó en \(i) s")
            XCTAssertEqual(sel.path(origin: o), .local, "cambió de camino en \(i) s")
        }
        // Sin escucha profunda, con 8 s entre latidos de internet el miembro caduca a los 10 s: por eso existe deepMemberTTL.
        sel.deepListen = false
        for _ in 0..<9 { now += 1 }
        XCTAssertFalse(sel.isMember(origin: o))
    }

    /// Ráfagas de voz separadas por silencio largo: cada ráfaga arranca por la ruta de "arranque diferido" y no se acumula latencia.
    func testBurstsAfterLongSilenceNoDropsNoAccumulatedLatency() {
        let gate = PlaybackJitterGate<Int>()
        var dropped = 0, maxDepth = 0, id = 0
        var startDelays: [Int] = []
        var playerFree = 0
        var played: [Int] = []   // instantes en que termina de sonar cada trama
        func apply(_ rel: PlaybackJitterGate<Int>.Release, _ now: Int) {
            dropped += rel.droppedFrames
            for (i, _) in rel.items.enumerated() {
                var start = max(playerFree, now)
                if i == 0, let d = rel.startDelayMs { start = now + d; startDelays.append(d) }
                playerFree = start + 20
                played.append(start + 20)
            }
        }
        var t = 0
        for _ in 0..<5 {
            for _ in 0..<20 {   // 2 s de voz: 5 tramas cada 100 ms
                for _ in 0..<5 { apply(gate.push(id, nowMs: t), t); id += 1; maxDepth = max(maxDepth, gate.stats.depthMs) }
                let end = t + 100
                while let next = played.sorted().first, next <= end {
                    played.remove(at: played.firstIndex(of: next)!)
                    apply(gate.played(nowMs: next), next)
                }
                t = end
            }
            // Silencio largo de 10 s: el reproductor vacía la cola y el gate queda listo para reiniciar el colchón.
            while let next = played.sorted().first, next <= t + 10_000 {
                played.remove(at: played.firstIndex(of: next)!)
                apply(gate.played(nowMs: next), next)
            }
            t += 10_000
        }
        XCTAssertEqual(dropped, 0)
        XCTAssertLessThanOrEqual(maxDepth, 400)
        XCTAssertEqual(startDelays.count, 5, "cada ráfaga arranca con colchón propio")
        XCTAssertTrue(startDelays.allSatisfy { $0 <= PlaybackJitterGate<Int>.maxTargetMs })
        XCTAssertEqual(gate.stats.gaps, 0, "el silencio largo no cuenta como hueco")
    }
}
