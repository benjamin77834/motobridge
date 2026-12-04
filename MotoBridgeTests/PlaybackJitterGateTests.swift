import XCTest
#if os(iOS)
@testable import MotoBridge
#endif

/// Simula el emisor real (5 tramas de 20 ms en ráfaga cada 100 ms) con jitter de red y un reproductor
/// virtual que consume 20 ms por trama, para medir huecos y descartes del jitter buffer.
final class PlaybackJitterGateTests: XCTestCase {

    struct Result { var gaps = 0; var lateGaps = 0; var silentMs = 0; var dropped = 0; var played = 0; var order: [Int] = [] }

    /// Generador determinista.
    struct LCG { var s: UInt64
        mutating func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(n + 1)) } }

    /// `useGate=false` reproduce el comportamiento anterior: cada trama se programa al llegar, sin colchón.
    func simulate(bursts: Int = 60, jitterMs: Int, lossPercent: Int = 0, useGate: Bool = true, seed: UInt64 = 7) -> Result {
        var rng = LCG(s: seed)
        var arrivals: [(t: Int, id: Int)] = []
        var prev = 0, id = 0
        for b in 0..<bursts {
            let t = max(prev, b * 100 + rng.next(jitterMs)); prev = t
            for _ in 0..<5 { if rng.next(99) >= lossPercent { arrivals.append((t, id)) }; id += 1 }
        }
        let gate = PlaybackJitterGate<Int>()
        var player: [Int] = []; var remaining = 20; var startAt = 0
        var started = false, idle = false
        var res = Result()
        var ai = 0
        func apply(_ rel: PlaybackJitterGate<Int>.Release, _ t: Int) {
            if let d = rel.startDelayMs, player.isEmpty { startAt = t + d }
            if !useGate, player.isEmpty { startAt = t }
            if !rel.items.isEmpty && player.isEmpty { remaining = 20 }
            player.append(contentsOf: rel.items)
            res.dropped += rel.droppedFrames
        }
        let total = arrivals.count
        var t = 0
        while t < bursts * 100 + 2000 && res.played < total - res.dropped {
            while ai < arrivals.count && arrivals[ai].t == t {
                if useGate { apply(gate.push(arrivals[ai].id, nowMs: t), t) }
                else { player.append(arrivals[ai].id); if player.count == 1 { startAt = t; remaining = 20 } }
                ai += 1
            }
            if !player.isEmpty && t >= startAt {
                started = true
                if idle { res.gaps += 1; if t >= 5000 { res.lateGaps += 1 }; idle = false }
                remaining -= 1
                if remaining == 0 {
                    res.order.append(player.removeFirst()); res.played += 1
                    remaining = 20
                    if useGate { apply(gate.played(nowMs: t), t) }
                }
            } else if started && res.played < total - res.dropped {
                res.silentMs += 1; idle = true
            }
            t += 1
        }
        if useGate { res.dropped = gate.stats.droppedFrames }
        return res
    }

    func testNoJitterHasNoGapsOrDrops() {
        let r = simulate(jitterMs: 0)
        XCTAssertEqual(r.gaps, 0); XCTAssertEqual(r.dropped, 0); XCTAssertEqual(r.silentMs, 0)
    }

    func testJitterUpToCushionHasNoGapsOrDrops() {
        for seed in 1...5 as ClosedRange<UInt64> {
            let r = simulate(jitterMs: 60, seed: seed)
            XCTAssertEqual(r.gaps, 0, "seed \(seed)"); XCTAssertEqual(r.dropped, 0); XCTAssertEqual(r.silentMs, 0)
        }
    }

    func testJitter150BeatsImmediateScheduling() {
        var gateGaps = 0, naiveGaps = 0, gateSilent = 0, naiveSilent = 0, drops = 0
        for seed in 1...5 as ClosedRange<UInt64> {
            let g = simulate(jitterMs: 150, seed: seed), n = simulate(jitterMs: 150, useGate: false, seed: seed)
            gateGaps += g.gaps; naiveGaps += n.gaps; gateSilent += g.silentMs; naiveSilent += n.silentMs; drops += g.dropped
        }
        print("JITTER0-150 (5 semillas x 6 s): con gate huecos=\(gateGaps) silencio=\(gateSilent) ms descartes=\(drops) | sin gate huecos=\(naiveGaps) silencio=\(naiveSilent) ms")
        XCTAssertLessThan(gateGaps, naiveGaps)
        XCTAssertEqual(drops, 0)
    }

    func testGapRestartRequestsConcealmentAndGrowsCushionByGapLength() {
        let gate = PlaybackJitterGate<Int>()
        _ = gate.push(0, nowMs: 0)
        _ = gate.played(nowMs: 100)                        // se vació a los 100 ms
        let r = gate.push(1, nowMs: 160)                   // el hueco duró 60 ms
        XCTAssertTrue(r.concealGap)
        XCTAssertEqual(r.startDelayMs, 120)                // tope 120
    }
    /// Ráfagas de 5 tramas cada 100 ms con jitter 0-120 ms: cabe en el tope de 120 ms, así que 0 huecos y 0 descartes.
    func testJitter120HasNoGapsAndNoDrops() {
        for seed in 1...8 as ClosedRange<UInt64> {
            let r = simulate(bursts: 600, jitterMs: 120, seed: seed)
            XCTAssertEqual(r.gaps, 0, "seed \(seed)"); XCTAssertEqual(r.dropped, 0, "seed \(seed)")
            XCTAssertEqual(r.silentMs, 0, "seed \(seed)")
        }
    }
    /// Con jitter 0-150 ms el tope de colchón (120 ms) no cubre el peor caso: 0 descartes siempre y, en 60 s,
    /// no más de UN hueco por fuente (que el colchón ya aprende: no se repite en 10 s).
    func testJitter150LongRunHasNoDropsAndAtMostOneGap() {
        var total = 0
        for seed in 1...8 as ClosedRange<UInt64> {
            let r = simulate(bursts: 600, jitterMs: 150, seed: seed)
            total += r.gaps
            XCTAssertEqual(r.dropped, 0, "seed \(seed)")
            XCTAssertLessThanOrEqual(r.gaps, 1, "seed \(seed)")
        }
        print("JITTER0-150 8 semillas x 60 s: huecos=\(total) descartes=0")
    }
    /// Dos emisores con su propio gate: el jitter de uno no cuenta como hueco del otro.
    func testIndependentGatesDoNotShareState() {
        let a = PlaybackJitterGate<Int>(), b = PlaybackJitterGate<Int>()
        _ = a.push(0, nowMs: 0); _ = b.push(100, nowMs: 0)
        _ = a.played(nowMs: 100)                    // a se vacía: hueco para a
        let rb = b.push(101, nowMs: 50)             // b sigue con su cola
        XCTAssertNil(rb.startDelayMs)
        XCTAssertEqual(b.stats.gaps, 0)
        _ = a.push(1, nowMs: 150)
        XCTAssertEqual(a.stats.gaps, 1)
        XCTAssertEqual(b.stats.gaps, 0)
    }
    func testReportsBaselineGapsForModerateJitter() {
        var naive = 0, gate = 0
        for seed in 1...5 as ClosedRange<UInt64> {
            naive += simulate(jitterMs: 60, useGate: false, seed: seed).gaps
            gate += simulate(jitterMs: 60, seed: seed).gaps
        }
        print("JITTER0-60 (5 semillas x 6 s): con gate huecos=\(gate) | sin gate huecos=\(naive)")
        XCTAssertEqual(gate, 0)
        XCTAssertGreaterThan(naive, 0)
    }

    func testPacketLossDoesNotCrashOrDrop() {
        let r = simulate(jitterMs: 60, lossPercent: 10)
        XCTAssertEqual(r.dropped, 0)
        XCTAssertEqual(r.order, r.order.sorted())   // el orden se conserva
    }

    func testOverflowDropsOldestKeepsNewest() {
        let gate = PlaybackJitterGate<Int>()
        var scheduled: [Int] = []
        for i in 0..<40 { scheduled += gate.push(i, nowMs: 0).items }   // 40 tramas (800 ms) de golpe
        XCTAssertGreaterThan(gate.stats.droppedFrames, 0)
        XCTAssertLessThanOrEqual(gate.stats.depthMs, PlaybackJitterGate<Int>.maxDepthMs)
        var rest: [Int] = scheduled
        var more: [Int] = []
        for _ in 0..<40 { more += gate.played(nowMs: 100).items }
        rest += more
        XCTAssertEqual(rest.last, 39)               // lo nuevo se conserva
        XCTAssertFalse(rest.contains(10))           // lo viejo se descartó
        XCTAssertEqual(rest, rest.sorted())
    }

    func testRealGapRaisesCushionAndRestartsWithDelay() {
        let gate = PlaybackJitterGate<Int>()
        let first = gate.push(0, nowMs: 0)
        XCTAssertEqual(first.startDelayMs, 120)
        _ = gate.played(nowMs: 100)                        // se vació
        let second = gate.push(1, nowMs: 150)              // sigue la misma frase
        XCTAssertEqual(second.startDelayMs, 120)   // tope 120
        XCTAssertEqual(gate.stats.gaps, 1)
        _ = gate.played(nowMs: 300)
        let newPhrase = gate.push(2, nowMs: 5000)          // frase nueva: no cuenta como hueco
        XCTAssertEqual(gate.stats.gaps, 1)
        XCTAssertEqual(newPhrase.startDelayMs, 120)
    }
}

#if os(iOS)
final class AudioIOInputFormatTests: XCTestCase {
    /// Regresión crash build 24 (causa sin confirmar): installTap con formato de entrada inválido lanza NSException.
    func testInputFormatValidation() {
        XCTAssertFalse(AudioIO.isUsableInputFormat(sampleRate: 0, channels: 0))
        XCTAssertFalse(AudioIO.isUsableInputFormat(sampleRate: 48_000, channels: 0))
        XCTAssertFalse(AudioIO.isUsableInputFormat(sampleRate: 0, channels: 1))
        XCTAssertTrue(AudioIO.isUsableInputFormat(sampleRate: 16_000, channels: 1))
    }

    /// start() debe lanzar error (no abortar) con formato de entrada inválido y no quedar corriendo.
    func testStartThrowsOnInvalidInputFormat() {
        let io = AudioIO()
        io.inputFormatProvider = { _ in (0, 0) }
        XCTAssertThrowsError(try io.start()) { XCTAssertEqual($0 as? AudioIOError, .invalidInputFormat) }
        XCTAssertFalse(io.isRunning)
    }

    /// Build 32: tras un arranque fallido con la entrada en 0 Hz se recrea el engine y el siguiente start() parte de cero.
    func testStartRecoversByRecreatingEngineAfterInvalidInput() {
        let io = AudioIO()
        var calls = 0
        // 0 Hz en el arranque y en la comprobación posterior al fallo; válido desde el siguiente arranque.
        io.inputFormatProvider = { _ in calls += 1; return calls <= 2 ? (0, 0) : (16_000, 1) }
        let first = ObjectIdentifier(io.engine)
        XCTAssertThrowsError(try io.start()) { XCTAssertEqual($0 as? AudioIOError, .invalidInputFormat) }
        XCTAssertFalse(io.isRunning)
        XCTAssertEqual(io.engineRecreations, 1)
        XCTAssertNotEqual(ObjectIdentifier(io.engine), first, "el engine debe ser uno nuevo")
        // Segundo intento: ya no falla por formato (en el simulador el motor puede no arrancar por otra causa).
        do { try io.start(); XCTAssertTrue(io.isRunning); io.stop() } catch {
            XCTAssertNotEqual(error as? AudioIOError, .invalidInputFormat)
        }
        XCTAssertEqual(io.engineRecreations, 1, "con la entrada válida no se vuelve a recrear")
    }
    /// Si el formato ya es válido tras limpiar, se conserva el mismo engine.
    func testFailedStartKeepsEngineWhenInputRecovers() {
        let io = AudioIO()
        var calls = 0
        io.inputFormatProvider = { _ in calls += 1; return calls == 1 ? (0, 0) : (16_000, 1) }
        let first = ObjectIdentifier(io.engine)
        XCTAssertThrowsError(try io.start())
        XCTAssertEqual(io.engineRecreations, 0)
        XCTAssertEqual(ObjectIdentifier(io.engine), first)
    }
    /// Regresión build 26: soltar los emisores con un nodo ya desconectado del engine abortaba por NSException.
    func testResetPendingBuffersToleratesNodeDetachedFromEngine() {
        let io = AudioIO()
        let nodes = io.debugAttachSources(["a", "b"])
        XCTAssertEqual(nodes.count, 2)
        io.engine.detach(nodes[0])   // la reconfiguración de ruta ya lo soltó
        io.resetPendingBuffers()
        io.resetPendingBuffers()     // idempotente
        XCTAssertNil(nodes[1].engine)
    }
}

/// Build 33: la recepción de red no puede bloquearse con el engine/locks de AudioIO, y el ciclo de vida está acotado.
final class AudioIODecouplingTests: XCTestCase {
    /// Retiene `locks` en otra hebra durante `seconds` y vuelve cuando ya los tiene tomados.
    private func holdLocks(_ locks: [NSLocking], for seconds: TimeInterval) {
        let held = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            locks.forEach { $0.lock() }
            held.signal()
            Thread.sleep(forTimeInterval: seconds)
            locks.reversed().forEach { $0.unlock() }
        }
        held.wait()
    }
    func testPlayReceivedAudioDoesNotBlockWithLocksHeld() {
        let io = AudioIO()
        io.debugSetRunning(true)
        let lock = NSLock(); var dropped = 0
        io.onPacketDropped = { lock.lock(); dropped += 1; lock.unlock() }
        holdLocks([io.lifecycleLock, io.pendingLock], for: 1.0)
        let packet = Data([0]) + Data(count: 640)
        let t0 = Date()
        for _ in 0..<100 { io.playReceivedAudio(packet, from: "x") }
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 0.05, "100 paquetes deben encolarse sin esperar a los locks")
        lock.lock(); let d = dropped; lock.unlock()
        XCTAssertGreaterThanOrEqual(d, 100 - (AudioIO.maxPlaybackPending + 1), "con la cola llena (tope 64) se descarta")
        Thread.sleep(forTimeInterval: 1.2)   // que la hebra suelte los locks y la cola se vacíe antes de parar
        io.debugSetRunning(false)
    }
    func testStoppedEngineDropsAndCountsPackets() {
        let io = AudioIO()
        var dropped = 0
        io.onPacketDropped = { dropped += 1 }
        for _ in 0..<5 { io.playReceivedAudio(Data([0]) + Data(count: 640), from: "x") }
        XCTAssertEqual(dropped, 5)
    }
    func testRestartWithLifecycleLockHeldThrowsBusy() {
        let io = AudioIO()
        io.lifecycleLockTimeout = 0.2
        holdLocks([io.lifecycleLock], for: 1.0)
        let t0 = Date()
        XCTAssertThrowsError(try io.restart()) { XCTAssertEqual($0 as? AudioIOError, .busy) }
        XCTAssertThrowsError(try io.start()) { XCTAssertEqual($0 as? AudioIOError, .busy) }
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertGreaterThanOrEqual(elapsed, 0.4)
        XCTAssertLessThan(elapsed, 0.9, "no espera al lock más allá del tope")
        Thread.sleep(forTimeInterval: 0.7)
    }
    /// El observer de AVAudioEngineConfigurationChange corre en main: no puede esperar a lifecycleLock.
    func testConfigurationChangeDoesNotTakeLifecycleLockOnMain() {
        let io = AudioIO()
        io.lifecycleLockTimeout = 0.2
        io.debugSetRunning(true)
        holdLocks([io.lifecycleLock], for: 1.0)
        let t0 = Date()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: io.engine)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5, "main no debe quedar esperando el lock")
        Thread.sleep(forTimeInterval: 1.0)
        io.debugSetRunning(false)
    }
}
#endif
