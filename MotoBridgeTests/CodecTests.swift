import XCTest
import CryptoKit
#if os(iOS)
@testable import MotoBridge
#endif

/// Códecs de audio: ADPCM IMA (vectores idénticos en iOS, Mac y Android), Opus a 20 ms, ReceiveDecoder.
final class ReceiveDecoderStatsTests: XCTestCase {
    func testStatsCountPerSourceAndFlagUnknownCodec() {
        let rd = ReceiveDecoder()
        let adpcm = AdpcmCodec(); let pcm = Data(count: 640)
        let good = Data([AudioCodecId.adpcm.rawValue]) + adpcm.encode(pcm)!
        for _ in 0..<3 { XCTAssertNotNil(rd.decode(packet: good, source: "a")) }
        XCTAssertNil(rd.decode(packet: Data([0x7F, 1, 2, 3]), source: "b"))
        let s = rd.statsSnapshot()
        XCTAssertEqual(s["a"], ReceiveDecoder.SourceStats(lastCodec: 0x02, decoded: 3, failed: 0, unknown: 0))
        XCTAssertEqual(s["b"], ReceiveDecoder.SourceStats(lastCodec: 0x7F, decoded: 0, failed: 1, unknown: 1))
    }
}
final class CodecTests: XCTestCase {
    static let v1: [Int16] = [0, 100, -100, 1000, -1000, 32767, -32768, 0]
    static let v2: [Int16] = (0..<320).map { Int16(($0 * 997) % 8001 - 4000) }
    static let v3: [Int16] = [Int16](repeating: 0, count: 320)
    static let v4: [Int16] = (0..<320).map { Int16(abs(($0 * 400) % 16000 - 8000) - 4000) }
    static let v2Hex = "60f03a0012233224df1011119f1010119f0101118f0001118f0001118f1000010f0010100f0000010f0010000e0001100f0000010e0010000e0001100f0010000e0010100f0000010e0010100f0000010e0010100f0000010f0010000e0001100f0000010e0010000e0001100f0000010e0001100f0000010e0010100f0000010f0010000e0001100f0000010e0001000e0001100f0000010e0010100f0000010e001000"
    static let v4Hex = "a00f2a00cbcbbbcbbbbcacacbbcb33343433344343423233bccbbbbcbcbbbccbcbca33333443434232333424bbbccbcbcababbbcacac33433334343334434342bbbbbccbcbcababbbcac33344343423233342424bbcbbbbcbcbbbccbcbca33333443434232333424bbbccbcbcababbbcacac33433334343334434342bbbbbccbcbcababbbcac33344343423233342424bbcbbbbcbcbbbccbcbca33333443434232333404"

    func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
    func sha(_ b: [UInt8]) -> String { SHA256.hash(data: Data(b)).map { String(format: "%02x", $0) }.joined() }
    func pcm(_ s: [Int16]) -> Data {
        var d = Data(); for v in s { let u = UInt16(bitPattern: v); d.append(UInt8(u & 0xFF)); d.append(UInt8(u >> 8)) }; return d
    }
    /// Voz sintética (seno con armónicos), trama `n` de 20 ms.
    func voice(_ n: Int, amp: Double = 8000) -> [Int16] {
        (0..<320).map { k in
            let t = Double(n * 320 + k) / 16000
            return Int16(amp * (0.6 * sin(2 * .pi * 220 * t) + 0.3 * sin(2 * .pi * 660 * t) + 0.1 * sin(2 * .pi * 1500 * t)))
        }
    }

    func testAdpcmVectorsByteForByte() {
        XCTAssertEqual(hex(AdpcmIma.encode(Self.v1)!), "000053008080f703")
        XCTAssertEqual(AdpcmIma.decode(AdpcmIma.encode(Self.v1)!)!, [0, 2543, 231, 2333, 422, 26481, -29382, -713])
        let e2 = AdpcmIma.encode(Self.v2)!
        XCTAssertEqual(hex(e2), Self.v2Hex)
        XCTAssertEqual(sha(e2), "442f960788be43797783f3355af029b5842ec7518a98728c9ef0ac41ba350b2c")
        XCTAssertEqual(Array(AdpcmIma.decode(e2)!.prefix(8)), [-4000, -2827, -2188, -830, 51, 852, 1871, 3063])
        let e3 = AdpcmIma.encode(Self.v3)!
        XCTAssertEqual(e3, [UInt8](repeating: 0, count: 164))
        XCTAssertEqual(sha(e3), "4b22ee6807a2e4ddfd1bf16851609a7a009f4c6bd5aeb78162f121cb89492f02")
        let e4 = AdpcmIma.encode(Self.v4)!
        XCTAssertEqual(hex(e4), Self.v4Hex)
        XCTAssertEqual(sha(e4), "a7b481d6caacb9e6de38b65b438d9af36513d4d8778a274580c2f2ade53b2377")
        let d4 = AdpcmIma.decode(e4)!
        XCTAssertEqual(d4.count, 320)
        XCTAssertLessThanOrEqual(zip(Self.v4, d4).map { abs(Int($0) - Int($1)) }.max()!, 100)
    }

    func testAdpcmRejectsInvalid() {
        XCTAssertNil(AdpcmIma.encode([1]))
        XCTAssertNil(AdpcmIma.encode([1, 2, 3]))
        XCTAssertNil(AdpcmIma.decode([0, 0, 0, 0]))
        XCTAssertNil(AdpcmIma.decode([0, 0, 89, 0, 1]))
        XCTAssertNil(AdpcmIma.decode([UInt8](repeating: 0, count: 4 + 2001)))
    }

    /// Cada trama es autocontenida: perder o reordenar tramas no cambia cómo decodifican las demás.
    func testAdpcmLossAndReorder() {
        let frames = (0..<20).map { AdpcmIma.encode(voice($0))! }
        let reference = frames.map { AdpcmIma.decode($0)! }
        var order = Array(0..<20).filter { $0 != 3 && $0 != 7 }
        order.swapAt(order.firstIndex(of: 5)!, order.firstIndex(of: 6)!)
        for i in order { XCTAssertEqual(AdpcmIma.decode(frames[i])!, reference[i], "trama \(i)") }
        // La calidad es razonable: error medio bajo frente al original.
        let orig = voice(5), dec = reference[5]
        let err = zip(orig, dec).map { abs(Double($0) - Double($1)) }.reduce(0, +) / 320
        XCTAssertLessThan(err, 600)
    }

    func testAdpcmCodecClass() {
        let c = AdpcmCodec()
        let enc = c.encode(pcm(Self.v4))!
        XCTAssertEqual(enc.count, 164)
        XCTAssertEqual(c.decode(enc)!.count, 640)
        XCTAssertEqual(c.codecId, 0x02)
    }

    func testOpusRoundTrip20msAndGaps() throws {
        let enc = OpusCodec(), dec = OpusCodec()
        try XCTSkipUnless(enc.isReady && dec.isReady, "Opus no disponible")
        var sizes: [Int] = []
        for n in 0..<30 {
            guard let p = enc.encode(pcm(voice(n))) else { return XCTFail("encode \(n)") }
            sizes.append(p.count)
            if n >= 10 && n < 15 { continue }   // 5 tramas perdidas
            XCTAssertEqual(dec.decode(p)?.count, 640, "trama \(n)")
        }
        XCTAssertTrue(sizes.allSatisfy { $0 > 1 })
    }

    func testReceiveDecoderDispatchByCodecByte() {
        let rd = ReceiveDecoder()
        let p = pcm(voice(0))
        XCTAssertEqual(rd.decode(packet: Data([0x00]) + p, source: "a"), p)
        XCTAssertNil(rd.decode(packet: Data([0x00]) + p + Data([1]), source: "a"), "PCM impar")
        let a = AdpcmCodec().encode(p)!
        XCTAssertEqual(rd.decode(packet: Data([0x02]) + a, source: "a")?.count, 640)
        XCTAssertNil(rd.decode(packet: Data([0x7F]) + p, source: "a"), "códec desconocido nunca se trata como PCM")
        XCTAssertNil(rd.decode(packet: Data([0x01]), source: "a"))
    }

    func testReceiveDecoderConcurrentOpus() throws {
        let enc = OpusCodec()
        try XCTSkipUnless(enc.isReady, "Opus no disponible")
        let packets = (0..<20).map { Data([0x01]) + enc.encode(pcm(voice($0)))! }
        let rd = ReceiveDecoder()
        let failures = NSLock(); var bad = 0
        DispatchQueue.concurrentPerform(iterations: 4) { t in
            for p in packets + packets { if rd.decode(packet: p, source: "src\(t % 2)")?.count != 640 { failures.lock(); bad += 1; failures.unlock() } }
        }
        XCTAssertEqual(bad, 0)
    }

    /// Mide y muestra los bytes por trama de 20 ms (con el byte de códec) de cada códec.
    func testMeasureBytesPerFrame() {
        let frames = (0..<50).map { voice($0) }
        let pcmBytes = frames.map { 1 + pcm($0).count }
        let adpcmBytes = frames.map { 1 + AdpcmCodec().encode(pcm($0))!.count }
        print("BYTES_POR_TRAMA PCM=\(pcmBytes.min()!)..\(pcmBytes.max()!) ADPCM=\(adpcmBytes.min()!)..\(adpcmBytes.max()!)")
        XCTAssertEqual(pcmBytes.first, 641)
        XCTAssertEqual(adpcmBytes.first, 165)
        let enc = OpusCodec()
        if enc.isReady {
            let o = frames.map { 1 + enc.encode(pcm($0))!.count }
            let silence = (0..<50).map { _ in 1 + enc.encode(pcm(Self.v3))!.count }
            print("BYTES_POR_TRAMA OPUS voz min=\(o.min()!) max=\(o.max()!) media=\(Double(o.reduce(0, +)) / 50) silencio_media=\(Double(silence.reduce(0, +)) / 50)")
        }
    }
}
#if os(iOS)
import AVFoundation
/// Reporte "no funciona la compresión en iPhone": el códec elegido llega al paquete saliente, y el receptor lo decodifica.
final class IOSCodecSendPathTests: XCTestCase {
    /// 100 ms de seno a 16 kHz mono Float32 (lo que entrega el tap tras convertir): 5 tramas de 20 ms.
    private func captureBuffer(offset: Int) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600)!
        b.frameLength = 1600
        for i in 0..<1600 {
            let t = Double(offset + i) / 16000
            b.floatChannelData![0][i] = Float(0.06 * sin(2 * .pi * 220 * t) + 0.02 * sin(2 * .pi * 660 * t))  // x3 de captureGain: sin recorte
        }
        return b
    }
    private func capture(_ choice: AudioCodecChoice) -> [Data] {
        let io = AudioIO()
        io.voiceEnhancementEnabled = false
        io.dataSaverEnabled = false
        io.codecChoice = choice
        io.isTransmitting = true
        var out: [Data] = []
        io.onCapturedAudio = { out.append($0) }
        for k in 0..<3 { io.handleCapturedBuffer(captureBuffer(offset: k * 1600)) }
        return out
    }
    func testSelectedCodecIsUsedAfterSplittingInto20msFrames() throws {
        for (choice, id, maxBytes, exact) in [(AudioCodecChoice.pcm, UInt8(0x00), 641, true),
                                              (.adpcm, UInt8(0x02), 165, true),
                                              (.opus, UInt8(0x01), 120, false)] {
            if choice == .opus { try XCTSkipUnless(OpusCodec().isReady, "Opus no disponible") }
            let packets = capture(choice)
            XCTAssertEqual(packets.count, 15, "\(choice): 3 bloques de 100 ms = 15 tramas de 20 ms")
            let rd = ReceiveDecoder()
            for p in packets {
                XCTAssertEqual(p.first, id, "\(choice): byte de códec")
                if exact { XCTAssertEqual(p.count, maxBytes, "\(choice): bytes por trama") }
                else { XCTAssertLessThanOrEqual(p.count, maxBytes, "\(choice): bytes por trama"); XCTAssertGreaterThan(p.count, 2) }
                XCTAssertEqual(rd.decode(packet: p, source: "tx")?.count, 640, "\(choice): el receptor entrega 320 muestras")
            }
        }
    }
    func testChangingCodecWhileCapturingNeverMislabelsPackets() {
        let io = AudioIO()
        io.voiceEnhancementEnabled = false; io.dataSaverEnabled = false; io.isTransmitting = true
        let lock = NSLock(); var packets: [Data] = []
        io.onCapturedAudio = { lock.lock(); packets.append($0); lock.unlock() }
        let done = expectation(description: "capture")
        DispatchQueue.global().async {
            for k in 0..<60 { io.handleCapturedBuffer(self.captureBuffer(offset: k * 1600)) }
            done.fulfill()
        }
        for i in 0..<200 { io.codecChoice = [.pcm, .adpcm, .opus][i % 3]; usleep(200) }
        wait(for: [done], timeout: 20)
        let rd = ReceiveDecoder()
        lock.lock(); defer { lock.unlock() }
        XCTAssertFalse(packets.isEmpty)
        for p in packets { XCTAssertEqual(rd.decode(packet: p, source: "tx")?.count, 640, "paquete con id \(p[0]) y \(p.count) B no decodifica") }
    }
    /// Cambio de códec en caliente PCM<->ADPCM<->Opus con salida y entrada a la vez (sin motor de audio, corre en el simulador).
    func testHotCodecSwitchWithOutgoingAndIncomingTraffic() throws {
        var inbound: [AudioCodecChoice: [Data]] = [:]
        for c in AudioCodecChoice.allCases {
            if c == .opus && !OpusCodec().isReady { continue }
            inbound[c] = capture(c)
        }
        let choices = inbound.keys.sorted { $0.rawValue < $1.rawValue }
        let io = AudioIO()
        io.voiceEnhancementEnabled = false; io.dataSaverEnabled = false; io.isTransmitting = true
        let lock = NSLock(); var sent: [Data] = []
        io.onCapturedAudio = { lock.lock(); sent.append($0); lock.unlock() }
        let rd = ReceiveDecoder()
        let done = expectation(description: "traffic"); done.expectedFulfillmentCount = 2
        DispatchQueue.global().async {
            for k in 0..<60 { io.handleCapturedBuffer(self.captureBuffer(offset: k * 1600)) }
            done.fulfill()
        }
        let bad = NSLock(); var undecodable = 0
        DispatchQueue.global().async {
            for i in 0..<300 {
                let c = choices[i % choices.count]
                for p in inbound[c]! where rd.decode(packet: p, source: "rx-\(i % 2)")?.count != 640 { bad.lock(); undecodable += 1; bad.unlock() }
            }
            done.fulfill()
        }
        for i in 0..<200 { io.codecChoice = choices[i % choices.count]; usleep(200) }
        wait(for: [done], timeout: 60)
        XCTAssertEqual(undecodable, 0)
        lock.lock(); defer { lock.unlock() }
        XCTAssertFalse(sent.isEmpty)
        let rd2 = ReceiveDecoder()
        for p in sent { XCTAssertEqual(rd2.decode(packet: p, source: "tx")?.count, 640) }
    }
    /// Tras el cambio en caliente, un cambio de ruta (restart del motor) conserva el códec y el audio entrante se reproduce.
    func testCodecSurvivesEngineRestartAfterHotSwitch() throws {
        let packets = capture(.adpcm)
        let io = AudioIO()
        io.inputFormatProvider = { _ in (16_000, 1) }
        do { try io.start() } catch { throw XCTSkip("Motor de audio no arranca en este entorno: \(error)") }
        defer { io.stop() }
        io.voiceEnhancementEnabled = false; io.dataSaverEnabled = false; io.isTransmitting = true
        for c in [AudioCodecChoice.adpcm, .pcm, .adpcm] { io.codecChoice = c }
        try io.restart()
        XCTAssertEqual(io.codec.codecId, AudioCodecId.adpcm.rawValue)
        let lock = NSLock(); var dropped = 0, levels = 0
        io.onPacketDropped = { lock.lock(); dropped += 1; lock.unlock() }
        io.onReceivedLevel = { _ in lock.lock(); levels += 1; lock.unlock() }
        for p in packets { io.playReceivedAudio(p, from: "rx-after") }
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(dropped, 0); XCTAssertEqual(levels, packets.count)
    }
    /// Sin motor de audio (el simulador no lo arranca): lo que el receptor entrega al jitter buffer conserva la señal.
    func testDecodedSignalKeepsEnergyPerCodec() throws {
        func rms(_ d: Data) -> Double {
            let n = d.count / 2; var sum = 0.0
            d.withUnsafeBytes { r in for v in r.bindMemory(to: Int16.self) { let x = Double(v); sum += x * x } }
            return (sum / Double(n)).squareRoot()
        }
        var ref = 0.0
        for choice in [AudioCodecChoice.pcm, .adpcm, .opus] {
            if choice == .opus { try XCTSkipUnless(OpusCodec().isReady, "Opus no disponible") }
            let rd = ReceiveDecoder()
            // El decodificador ve el flujo desde la 1.ª trama (un Opus que entra a mitad tarda >200 ms en llegar al nivel).
            let out = capture(choice).compactMap { rd.decode(packet: $0, source: "a") }.dropFirst(2)
            XCTAssertEqual(out.count, 13, "\(choice)")
            let e = out.map(rms).reduce(0, +) / Double(out.count)
            if choice == .pcm { ref = e }
            XCTAssertGreaterThan(e, 500, "\(choice): no es silencio")
            XCTAssertEqual(e, ref, accuracy: ref * 0.35, "\(choice): energía parecida a PCM")
        }
    }
    /// Punta a punta en un mismo proceso: emisor (codec elegido) -> paquete -> AudioIO receptor (decodifica por byte,
    /// jitter buffer por fuente). Exige que lleguen niveles de audio y que no se descarte ningún paquete.
    func testEndToEndSenderToReceiverPlaybackPerCodec() throws {
        for choice in AudioCodecChoice.allCases {
            if choice == .opus { try XCTSkipUnless(OpusCodec().isReady, "Opus no disponible") }
            let packets = capture(choice)
            let rx = AudioIO()
            rx.inputFormatProvider = { _ in (16_000, 1) }
            do { try rx.start() } catch { throw XCTSkip("Motor de audio no arranca en este entorno: \(error)") }
            defer { rx.stop() }
            let lock = NSLock(); var levels: [Float] = []; var dropped = 0
            rx.onReceivedLevel = { lock.lock(); levels.append($0); lock.unlock() }
            rx.onPacketDropped = { lock.lock(); dropped += 1; lock.unlock() }
            for p in packets { rx.playReceivedAudio(p, from: "tx-\(choice.rawValue)") }
            lock.lock(); defer { lock.unlock() }
            XCTAssertEqual(levels.count, packets.count, "\(choice): cada paquete se decodifica y entra al jitter buffer")
            XCTAssertGreaterThan(levels.max() ?? 0, 0.05, "\(choice): el audio decodificado no es silencio")
            XCTAssertEqual(dropped, 0, "\(choice): sin descartes")
        }
    }
    @MainActor
    func testSelectorAppliesToEncoderAndIsPersisted() {
        let c = NetworkBridgeController.shared
        let saved = c.audioCodec
        defer { c.audioCodec = saved }
        for choice in AudioCodecChoice.allCases {
            c.audioCodec = choice
            XCTAssertEqual(UserDefaults.standard.string(forKey: "audioCodec"), choice.rawValue)
            XCTAssertEqual(c.audioIO.codecChoice, choice)
            if choice != .opus || OpusCodec().isReady { XCTAssertEqual(c.audioIO.codec.codecId, choice == .pcm ? 0 : choice == .opus ? 1 : 2) }
        }
    }
}
/// Reporte "el botón de apagado no apaga la app": shutdown() detiene el bridge y no vuelve a arrancar solo.
/// Build 32: el motor no debe arrancar con la sesión sin activar, y los fallos se reintentan.
@MainActor
final class AudioStartRetryTests: XCTestCase {
    private func waitForQueue(_ c: NetworkBridgeController, seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
    func testFailedSessionNeverStartsEngine() {
        let c = NetworkBridgeController.shared
        let (savedDelay, savedMax) = (c.audioRetryDelay, c.audioStartMaxAttempts)
        c.audioRetryDelay = 0.01; c.audioStartMaxAttempts = 3
        defer { c.audioRetryDelay = savedDelay; c.audioStartMaxAttempts = savedMax }
        let before = c.audioIO.startAttempts
        let lock = NSLock(); var reconfigures = 0; var started = false
        c.startAudioWithRetry(sessionOK: false,
                              reconfigure: { lock.lock(); reconfigures += 1; lock.unlock(); return false },
                              onStarted: { started = true },
                              shouldContinue: { true })
        waitForQueue(c, seconds: 0.5)
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(reconfigures, 2, "reintenta la sesión hasta agotar los intentos")
        XCTAssertFalse(started)
        XCTAssertEqual(c.audioIO.startAttempts, before, "audioIO.start() no debe llamarse con la sesión fallida")
    }
    func testRetryStartsEngineOnceSessionRecovers() {
        let c = NetworkBridgeController.shared
        let (savedDelay, savedMax) = (c.audioRetryDelay, c.audioStartMaxAttempts)
        c.audioRetryDelay = 0.01; c.audioStartMaxAttempts = 3
        defer { c.audioRetryDelay = savedDelay; c.audioStartMaxAttempts = savedMax }
        let before = c.audioIO.startAttempts
        c.startAudioWithRetry(sessionOK: false, reconfigure: { true }, shouldContinue: { true })
        waitForQueue(c, seconds: 0.5)
        XCTAssertGreaterThan(c.audioIO.startAttempts, before, "con la sesión recuperada se intenta arrancar el motor")
        c.audioIO.stop()
    }
    func testRetryStopsWhenBridgeIsNotRunning() {
        let c = NetworkBridgeController.shared
        let (savedDelay, savedMax) = (c.audioRetryDelay, c.audioStartMaxAttempts)
        c.audioRetryDelay = 0.01; c.audioStartMaxAttempts = 3
        defer { c.audioRetryDelay = savedDelay; c.audioStartMaxAttempts = savedMax }
        var reconfigures = 0
        c.startAudioWithRetry(sessionOK: false, reconfigure: { reconfigures += 1; return true }, shouldContinue: { false })
        waitForQueue(c, seconds: 0.3)
        XCTAssertEqual(reconfigures, 0)
    }
}
@MainActor
final class BridgeShutdownTests: XCTestCase {
    func testShutdownStopsBridgeAndReleasesAudio() {
        let c = NetworkBridgeController.shared
        let savedCK = c.useCallKit
        c.useCallKit = false
        defer { c.useCallKit = savedCK }
        c.start()
        XCTAssertTrue(c.isRunning)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        c.shutdown()
        XCTAssertFalse(c.isRunning)
        XCTAssertTrue(c.isShutDown)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        // Una activación tardía de CallKit no debe reabrir el motor de audio (no depende de que el motor arranque).
        let before = c.audioIO.startAttempts
        CallKitManager.shared.onActivateAudio?()
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        XCTAssertEqual(c.audioIO.startAttempts, before, "audioIO.start() no debe llamarse tras apagar")
        XCTAssertFalse(c.audioIO.isRunning)
        XCTAssertFalse(c.isRunning, "no se reinicia solo")
    }
    func testShutdownWhenAlreadyStoppedIsHarmless() {
        let c = NetworkBridgeController.shared
        if c.isRunning { c.stop() }
        c.shutdown()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(c.isRunning)
        XCTAssertFalse(c.audioIO.isRunning)
    }
}

/// Build 33: recuperación por época de ruta, cola de audio sustituible y bridge que no depende de `audioQueue`.
final class AudioRouteRecoveryTests: XCTestCase {
    private func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func logCount(_ text: String) -> Int {
        Logger.shared.flushPending()
        return Logger.shared.entries.filter { $0.message.contains(text) }.count
    }
    func testRouteRecoveryPlanDecisions() {
        typealias P = RouteRecoveryPlan
        XCTAssertEqual(P.decide(hasPremium: true, walkie: false, autoMusic: false, isRunning: true, outputTarget: .headset), .selectPremium)
        XCTAssertEqual(P.decide(hasPremium: true, walkie: false, autoMusic: false, isRunning: true, outputTarget: .speakers), .selectPremium)
        XCTAssertEqual(P.decide(hasPremium: false, walkie: false, autoMusic: false, isRunning: true, outputTarget: .headset), .useBuiltIn)
        XCTAssertEqual(P.decide(hasPremium: false, walkie: false, autoMusic: false, isRunning: true, outputTarget: .speakers), .none)
        XCTAssertEqual(P.decide(hasPremium: false, walkie: true, autoMusic: false, isRunning: true, outputTarget: .headset), .none)
        XCTAssertEqual(P.decide(hasPremium: true, walkie: true, autoMusic: false, isRunning: true, outputTarget: .headset), .none)
        XCTAssertEqual(P.decide(hasPremium: false, walkie: false, autoMusic: true, isRunning: true, outputTarget: .headset), .none)
        XCTAssertEqual(P.decide(hasPremium: true, walkie: false, autoMusic: false, isRunning: false, outputTarget: .headset), .none)
    }
    /// AirPods llegan y se van en seguida: una sola recuperación, con la época final, y audioQueue libre.
    func testQuickArriveAndLeaveRunsSingleRecovery() {
        let c = NetworkBridgeController.shared
        if c.isRunning { c.stop() }
        let savedDelay = c.routeSettleDelay
        c.routeSettleDelay = 0.15
        defer { c.routeSettleDelay = savedDelay }
        let recoveries = c.routeRecoveries
        let epoch = c.routeEpoch
        c.debugSimulateRouteChange(reason: .newDeviceAvailable)
        c.debugSimulateRouteChange(reason: .oldDeviceUnavailable)
        XCTAssertEqual(c.routeEpoch, epoch + 2)
        settle(0.8)
        XCTAssertEqual(c.routeRecoveries, recoveries + 1, "gana la última: una sola recuperación")
        XCTAssertEqual(c.lastRecoveryEpoch, epoch + 2, "basada en la ruta final")
        let free = expectation(description: "audioQueue libre")
        c.audioQueue.async { free.fulfill() }
        wait(for: [free], timeout: 1)
    }
    /// Un cambio que provoca la propia app (categoría) no sube la época ni dispara recuperación.
    func testSelfInducedRouteChangeDoesNotBumpEpoch() {
        let c = NetworkBridgeController.shared
        let epoch = c.routeEpoch
        c.debugSimulateRouteChange(reason: .categoryChange)
        XCTAssertEqual(c.routeEpoch, epoch)
    }
    func testWatchdogReplacesHungAudioQueue() {
        let c = NetworkBridgeController.shared
        let (savedWarn, savedReplace) = (c.audioWatchdogWarnAfter, c.audioWatchdogReplaceAfter)
        c.audioWatchdogWarnAfter = 0.1; c.audioWatchdogReplaceAfter = 0.25
        defer { c.audioWatchdogWarnAfter = savedWarn; c.audioWatchdogReplaceAfter = savedReplace }
        let generation = c.audioQueueGeneration
        let hung = DispatchSemaphore(value: 0)
        c.audioQueue.async { c.audioStep("bloqueo de prueba") { _ = hung.wait(timeout: .now() + 3) } }
        settle(0.7)
        XCTAssertEqual(c.audioQueueGeneration, generation + 1, "la cola colgada se sustituye")
        let ran = expectation(description: "trabajo posterior corre")
        c.audioQueue.async { ran.fulfill() }
        wait(for: [ran], timeout: 1)
        hung.signal()
        XCTAssertGreaterThan(self.logCount("BLOQUEADO"), 0)
    }
    /// Con la audioQueue colgada, start()/stop()/start() del controlador siguen arrancando y parando transportes.
    func testStartStopStartWithHungAudioQueue() {
        let c = NetworkBridgeController.shared
        let savedCK = c.useCallKit
        c.useCallKit = false
        defer { c.useCallKit = savedCK }
        if c.isRunning { c.stop() }
        settle(0.2)
        Logger.shared.clear()
        let hung = DispatchSemaphore(value: 0)
        c.audioQueue.async { _ = hung.wait(timeout: .now() + 4) }
        settle(0.1)
        let t0 = Date()
        c.start()
        XCTAssertTrue(c.isRunning)
        c.stop()
        XCTAssertFalse(c.isRunning)
        c.start()
        XCTAssertTrue(c.isRunning)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.5, "main no espera a audioQueue")
        settle(0.3)   // el Logger vuelca en su propia cola
        // transport.start()/stop() se ejecutan dentro de start()/stop() (log "NetworkBridge iniciado/detenido").
        XCTAssertEqual(logCount("NetworkBridge iniciado"), 2)
        XCTAssertEqual(logCount("NetworkBridge detenido"), 1)
        c.stop()
        hung.signal()
        settle(0.3)
        XCTAssertFalse(c.isRunning)
    }
}
#endif
