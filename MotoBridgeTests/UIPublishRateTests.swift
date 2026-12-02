import XCTest
import Combine
@testable import MotoBridge

/// Simula 2-6 riders a 50 tramas/s (voz recibida), mi propia captura a 50 tramas/s con medidor de nivel,
/// y presencia cada 1 s por rider. Cuenta cuántas veces se invalida la UI (objectWillChange) por segundo
/// y cuántas entradas publica el Logger.
@MainActor
final class UIPublishRateTests: XCTestCase {
    func testHighFrequencyStateIsCoalesced() {
        let c = NetworkBridgeController.shared
        for riders in [2, 6] {
            var publishes = 0
            var logPublishes = 0
            let sub = c.objectWillChange.sink { publishes += 1 }
            let logSub = Logger.shared.objectWillChange.sink { logPublishes += 1 }
            let seconds = 3, perSecond = 50
            let voice = VoiceChannel.wrap(Data(repeating: 1, count: 40), type: .group, targetId: 0)
            let t0 = Date()
            var calls = 0
            for tick in 0..<(seconds * perSecond) {
                for r in 0..<riders {
                    c.playChanneled(voice, neighborId: "rider\(r)"); calls += 1
                    if tick % perSecond == 0 {
                        let p = VoiceChannel.wrap(Data("rider\(r)\nPV=2".utf8), type: .presence, targetId: 0)
                        c.playChanneled(p, neighborId: "rider\(r)"); calls += 1
                    }
                }
                c.audioIO.onInputLevel?(Float(tick % 10) / 10)
                c.audioIO.onCapturedAudio?(Data(repeating: 2, count: 40)); calls += 1
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / Double(perSecond)))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
            let elapsed = Date().timeIntervalSince(t0)
            print("UIRATE riders=\(riders) calls=\(calls) publishes=\(publishes) per_s=\(Double(publishes) / elapsed) logPublishes=\(logPublishes) logPerS=\(Double(logPublishes) / elapsed) received=\(c.packetsReceived) dropped=\(c.packetsDropped) sent=\(c.packetsSent) signals=\(c.riderSignals.count)")
            XCTAssertEqual(c.riderSignals.count, riders)
            XCTAssertLessThanOrEqual(Double(publishes) / elapsed, 10.0)
            sub.cancel(); logSub.cancel()
        }
    }
}
