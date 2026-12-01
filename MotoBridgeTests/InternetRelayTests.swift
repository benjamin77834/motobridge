import XCTest
@testable import MotoBridge

final class InternetRelayTests: XCTestCase {
    private func bytes(_ d: Data) -> [UInt8] { [UInt8](d) }

    func testRegisterVector() {
        let d = InternetRelayPacket.encodeRegister(group: "g", uid: "u1", name: "Ana")
        XCTAssertEqual(bytes(d), [0x4D, 1, 0x20, 0, 1, 0x67, 2, 0x75, 0x31, 3, 0x41, 0x6E, 0x61])
    }

    func testPingByeVectors() {
        XCTAssertEqual(bytes(InternetRelayPacket.encodePing(t: 42)),
                       [0x4D, 1, 0x23, 0, 0, 0, 0, 0, 0, 0, 0, 42])
        XCTAssertEqual(bytes(InternetRelayPacket.encodeBye()), [0x4D, 1, 0x26, 0])
    }

    func testRelayVectorAndRoundTrip() {
        let d = InternetRelayPacket.encodeRelay(origin: 0x01020304, packet: 5, data: Data("hola".utf8))
        XCTAssertEqual(bytes(d), [0x4D, 1, 0x02, 0, 1, 2, 3, 4, 0, 0, 0, 5, 0x68, 0x6F, 0x6C, 0x61])
        XCTAssertEqual(InternetRelayPacket.decode(d),
                       .relay(origin: 0x01020304, packet: 5, data: Data("hola".utf8)))
    }

    func testDecodeControl() {
        XCTAssertEqual(InternetRelayPacket.decode(Data([0x4D, 1, 0x21, 0, 3])), .registerOK(3))
        XCTAssertEqual(InternetRelayPacket.decode(Data([0x4D, 1, 0x22, 0, 1])), .reject(1))
        let pong = Data([0x4D, 1, 0x24, 0, 0, 0, 0, 0, 0, 0, 0, 42, 1, 4, 0x42, 0x65, 0x74, 0x6F])
        XCTAssertEqual(InternetRelayPacket.decode(pong), .pong(42, ["Beto"]))
        XCTAssertEqual(InternetRelayPacket.decode(Data([0x4D, 1, 0x25, 0, 2, 1, 0x41, 1, 0x42])),
                       .roster(["A", "B"]))
    }

    func testTruncatedAndForeign() {
        XCTAssertNil(InternetRelayPacket.decode(Data()))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x4D, 1, 0x21, 0])))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x4D, 1, 0x24, 0, 0, 0, 0, 0])))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x4D, 1, 0x24, 0, 0, 0, 0, 0, 0, 0, 0, 42, 1, 9, 0x42])))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x4D, 1, 0x25, 0, 2, 1, 0x41])))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x4D, 1, 0x02, 0, 0, 0, 0, 1, 0, 0])))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x58, 1, 0x21, 0, 1])))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x4D, 2, 0x21, 0, 1])))
        XCTAssertNil(InternetRelayPacket.decode(Data([0x4D, 1, 0x7F, 0, 1])))
    }

    func testLocalOriginTracker() {
        var now = Date(timeIntervalSince1970: 1000)
        let t = LocalOriginTracker(clock: { now })
        XCTAssertFalse(t.isActiveLocal(origin: 7))
        t.noteLocalPresence(origin: 7)
        now = now.addingTimeInterval(2.9)
        XCTAssertTrue(t.isActiveLocal(origin: 7))
        now = now.addingTimeInterval(0.2)
        XCTAssertFalse(t.isActiveLocal(origin: 7))
    }

    func testLocalOriginTrackerCap() {
        var now = Date(timeIntervalSince1970: 1000)
        let t = LocalOriginTracker(clock: { now })
        for i in 1...40 { t.noteLocalPresence(origin: UInt32(i)); now = now.addingTimeInterval(0.01) }
        XCTAssertFalse(t.isActiveLocal(origin: 1))
        XCTAssertTrue(t.isActiveLocal(origin: 40))
    }

    func testEndpointParse() {
        XCTAssertEqual(InternetEndpoint.parse("relay.example.com:47800")?.host, "relay.example.com")
        XCTAssertEqual(InternetEndpoint.parse(" 1.2.3.4:47800 ")?.port, 47800)
        XCTAssertNil(InternetEndpoint.parse("1.2.3.4"))
        XCTAssertNil(InternetEndpoint.parse(":47800"))
        XCTAssertNil(InternetEndpoint.parse("h:0"))
        XCTAssertNil(InternetEndpoint.parse("h:65536"))
        XCTAssertNil(InternetEndpoint.parse("h:"))
        XCTAssertNil(InternetEndpoint.parse("h:80a"))
        XCTAssertEqual(InternetEndpoint.parse("h:65535")?.port, 65535)
    }
}
