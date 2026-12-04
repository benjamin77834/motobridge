import XCTest
import AVFoundation
@testable import MotoBridge

final class AudioBridgeTests: XCTestCase {

    func testBridgeStartsIdle() {
        let bridge = AudioBridge()
        XCTAssertEqual(bridge.state, .idle)
        XCTAssertNil(bridge.unavailabilityReason.userMessage)
    }

    func testPrepareReportsIOSLimitation() {
        // Con el hardware objetivo, prepare() debe reflejar la limitación de iOS
        // (bridge BT↔BT no viable) en lugar de simular un estado listo.
        let bridge = AudioBridge()
        bridge.prepare()
        XCTAssertEqual(bridge.state, .error)
        XCTAssertEqual(
            bridge.unavailabilityReason.userMessage,
            "El sistema operativo no permite esta configuración de audio Bluetooth."
        )
    }

    func testStopReturnsToIdle() {
        let bridge = AudioBridge()
        bridge.prepare()
        bridge.stop()
        XCTAssertEqual(bridge.state, .idle)
        XCTAssertNil(bridge.unavailabilityReason.userMessage)
    }
}

final class LoggerTests: XCTestCase {

    func testExportTextContainsHeader() {
        let text = Logger.shared.exportText()
        XCTAssertTrue(text.contains("MotoBridge — Diagnostic Export"))
    }
}

final class DeviceTests: XCTestCase {

    func testFreedConnIdentity() {
        let d = FreedConnDevice()
        XCTAssertEqual(d.manufacturer, .freedConn)
        XCTAssertEqual(d.model, "T-COM VB")
        XCTAssertFalse(d.capabilities.mfiCertified)
    }

    func testHysnoxIdentity() {
        let d = HysnoxDevice()
        XCTAssertEqual(d.manufacturer, .hysnox)
        XCTAssertEqual(d.connectionState, .disconnected)
    }

    func testUpdateFromAudioRoute() {
        let d = HysnoxDevice()
        d.updateFromAudioRoute(isPresentInRoute: true)
        XCTAssertEqual(d.connectionState, .connected)
        d.updateFromAudioRoute(isPresentInRoute: false)
        XCTAssertEqual(d.connectionState, .disconnected)
    }
}
/// Captura a 24 kHz (entrada HFP de AirPods en .videoChat): la voz debe salir con nivel y tramas de 20 ms correctas.
final class CaptureSampleRateTests: XCTestCase {
    private func sine(rate: Double, frames: Int, freq: Double = 440, amp: Float = 0.3, startPhase: Int = 0) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        b.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { b.floatChannelData![0][i] = amp * Float(sin(2 * Double.pi * freq * Double(i + startPhase) / rate)) }
        return b
    }
    private func pcm(_ packet: Data) -> [Int16] {
        let d = packet.dropFirst()   // 1 byte de códec
        return stride(from: d.startIndex, to: d.endIndex - 1, by: 2).map { Int16(bitPattern: UInt16(d[$0]) | UInt16(d[$0 + 1]) << 8) }
    }
    private func rms(_ x: [Int16]) -> Double { (x.map { Double($0) * Double($0) }.reduce(0, +) / Double(max(1, x.count))).squareRoot() / 32768 }
    private func captured(rate: Double, frames: Int, buffers: Int, dataSaver: Bool) -> [Data] {
        let io = AudioIO()
        io.dataSaverEnabled = dataSaver
        io.isTransmitting = true
        var out: [Data] = []
        io.onCapturedAudio = { out.append($0) }
        for n in 0..<buffers { io.handleCapturedBuffer(sine(rate: rate, frames: frames, startPhase: n * frames)) }
        return out
    }
    func testVoiceAt24kHzProducesFiftyFramesPerSecondWithLevel() {
        // 2400 frames a 24 kHz = 100 ms; 20 buffers = 2 s.
        let out = captured(rate: 24_000, frames: 2400, buffers: 20, dataSaver: false)
        XCTAssertGreaterThanOrEqual(out.count, 98, "≈50 tramas/s (2 s); salieron \(out.count)")
        XCTAssertLessThanOrEqual(out.count, 100)
        for p in out { XCTAssertEqual(p.count, 1 + AudioIO.frameBytes) }
        let body = out.dropFirst(5).flatMap { pcm($0) }
        XCTAssertGreaterThan(rms(body), 0.05, "la voz sintética a 24 kHz no debe salir en silencio")
    }
    func testVoiceAt24kHzKeepsPitchAfterResampling() {
        let out = captured(rate: 24_000, frames: 2400, buffers: 10, dataSaver: false)
        let x = out.dropFirst(5).flatMap { pcm($0) }.map { Double($0) }
        var crossings = 0
        for i in 1..<x.count where x[i - 1] < 0 && x[i] >= 0 { crossings += 1 }
        let hz = Double(crossings) / (Double(x.count) / AudioIO.networkSampleRate)
        XCTAssertEqual(hz, 440, accuracy: 25)
    }
    func testVoiceAt24kHzPassesDataSaverGate() {
        let out = captured(rate: 24_000, frames: 2400, buffers: 20, dataSaver: true)
        XCTAssertGreaterThan(out.count, 90, "con ahorro de datos la voz a 24 kHz debe abrir el detector: \(out.count)")
    }
    func testSameVoiceAt48kAnd24kGivesSimilarFramesAndLevel() {
        let a = captured(rate: 48_000, frames: 4800, buffers: 10, dataSaver: false)
        let b = captured(rate: 24_000, frames: 2400, buffers: 10, dataSaver: false)
        XCTAssertEqual(a.count, b.count, accuracy: 2)
        XCTAssertEqual(rms(a.dropFirst(5).flatMap { pcm($0) }), rms(b.dropFirst(5).flatMap { pcm($0) }), accuracy: 0.05)
    }
}
/// CallKit sin permiso (código 1): no se reintenta en cada inicio dentro de la misma build.
final class CallKitAvailabilityTests: XCTestCase {
    private func defaults() -> UserDefaults { let d = UserDefaults(suiteName: "ck-\(UUID().uuidString)")!; return d }
    func testUnentitledIsRememberedPerBuild() {
        let d = defaults()
        XCTAssertFalse(CallKitAvailability.isBlocked(defaults: d, build: "31"))
        XCTAssertTrue(CallKitAvailability.noteStartFailure(code: 1, defaults: d, build: "31"))
        XCTAssertTrue(CallKitAvailability.isBlocked(defaults: d, build: "31"))
        XCTAssertFalse(CallKitAvailability.isBlocked(defaults: d, build: "32"), "una build nueva reintenta")
    }
    func testTransientErrorIsNotRemembered() {
        let d = defaults()
        XCTAssertFalse(CallKitAvailability.noteStartFailure(code: 5, defaults: d, build: "31"))
        XCTAssertFalse(CallKitAvailability.isBlocked(defaults: d, build: "31"))
    }
}
/// Punto 2: al apagar walkie con cascos se reabre el micrófono; con bocinas no.
final class WalkieExitPlanTests: XCTestCase {
    func testHeadsetReopensMicAndRestartsRunningEngine() {
        let p = WalkieExitPlan.decide(outputTarget: .headset, engineRunning: true)
        XCTAssertTrue(p.reopenMic)
        XCTAssertTrue(p.restartEngine)
    }
    func testHeadsetWithStoppedEngineStartsIt() {
        let p = WalkieExitPlan.decide(outputTarget: .headset, engineRunning: false)
        XCTAssertTrue(p.reopenMic)
        XCTAssertFalse(p.restartEngine)
    }
    func testSpeakersDoNotReopenMic() {
        XCTAssertFalse(WalkieExitPlan.decide(outputTarget: .speakers, engineRunning: true).reopenMic)
    }
}

/// Arranque del bridge con AirPods/cascos: mismo modo y entrada HFP que el camino que funcionaba (salir de walkie).
final class IntercomSessionPlanTests: XCTestCase {
    func testPremiumHeadsetUsesVoiceChatAndForcesHFP() {
        let p = IntercomSessionPlan.decide(premiumHeadset: true)
        XCTAssertEqual(p.mode, .voiceChat)
        XCTAssertTrue(p.forceHFPInput)
    }
    func testOtherHeadsetUsesVoiceChatAndForcesHFP() {
        let p = IntercomSessionPlan.decide(premiumHeadset: false)
        XCTAssertEqual(p.mode, .voiceChat)
        XCTAssertTrue(p.forceHFPInput)
    }
    func testPremiumNameDetection() {
        XCTAssertTrue(NetworkBridgeController.isPremiumAppleHeadset("AirPods de Benjamin"))
        XCTAssertFalse(NetworkBridgeController.isPremiumAppleHeadset("FreedConn"))
    }
}
