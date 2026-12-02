import XCTest
/// Pruebas propias de la Mac sobre el transporte de internet compartido con iOS.
/// El códec, la selección de camino (histéresis, regla R) y la prueba E2E contra un relay
/// real vienen de `InternetRelayTests.swift` (iOS), compilado también en este target.
final class MacInternetTransportTests: XCTestCase {
    func testMacInitKeepsGivenNameAndStartsWithoutUsage() {
        let t = InternetTransport(host: "127.0.0.1", port: 9, group: "g", originId: 1,
                                  uid: "mac-uid", localName: "Mac-TEST")
        XCTAssertEqual(t.localName, "Mac-TEST")
        XCTAssertEqual(t.mode, .internet)
        XCTAssertEqual(t.dataUsage.sent, 0)
        XCTAssertEqual(t.dataUsage.received, 0)
    }

    /// Sin servidor que conteste, el transporte registra datos enviados (con 28 bytes de
    /// cabeceras) y pasa a "conectando"; no cae ni se cuelga. Local, sin red externa.
    func testUnreachableRelayKeepsRetryingAndCountsUsage() {
        let t = InternetTransport(host: "127.0.0.1", port: 9, group: "g", originId: 1,
                                  uid: "mac-uid", localName: "Mac-TEST")
        let connecting = expectation(description: "conectando")
        connecting.assertForOverFulfill = false
        t.onStateChange = { if $0 == .connecting { connecting.fulfill() } }
        t.start()
        wait(for: [connecting], timeout: 5)
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertGreaterThanOrEqual(t.dataUsage.sent, 28)
        t.stop()
        t.resetDataUsage()
        XCTAssertEqual(t.dataUsage.sent, 0)
    }
}

/// Un bloque de captura de ~100 ms (1600 muestras = 3200 B) superaba el límite del relay (1180 B).
final class MacCaptureFramingTests: XCTestCase {
    func testHundredMillisecondBlockSplitsIntoFramesThatFitRelay() {
        var pending = Data()
        let frames = CaptureFraming.splitFrames(pending: &pending, new: Data(count: 3200))
        XCTAssertEqual(frames.count, 5)
        XCTAssertTrue(frames.allSatisfy { $0.count + 1 <= InternetTransport.maxDataBytes })
        XCTAssertTrue(pending.isEmpty)
    }
    func testRemainderIsCarriedToNextBlock() {
        var pending = Data()
        XCTAssertEqual(CaptureFraming.splitFrames(pending: &pending, new: Data(count: 1000)).count, 1)
        XCTAssertEqual(pending.count, 360)
        XCTAssertEqual(CaptureFraming.splitFrames(pending: &pending, new: Data(count: 1000)).count, 2)
    }
}
