import XCTest
import Network
#if canImport(MotoBridge)
@testable import MotoBridge
#endif

final class InternetRelayTests: XCTestCase {
    private func bytes(_ d: Data) -> [UInt8] { [UInt8](d) }

    func testDefaultServerFallbackAndMigration() {
        XCTAssertEqual(InternetEndpoint.resolve("")?.host, "monogateway.monkeyfon.com")
        XCTAssertEqual(InternetEndpoint.resolve("  ")?.port, 47800)
        XCTAssertEqual(InternetEndpoint.resolve("relay.example.com:1234")?.port, 1234)
        XCTAssertNil(InternetEndpoint.resolve("basura"))
        XCTAssertEqual(InternetEndpoint.migratedSaved("1.2.3.4:47800"), "")
        XCTAssertEqual(InternetEndpoint.migratedSaved("relay.example.com:47800"), "relay.example.com:47800")
        XCTAssertEqual(InternetEndpoint.migratedSaved(""), "")
    }
    func testShareTextAndExtractCode() {
        let t = InternetEndpoint.shareText(server: "", code: " NrFepuDKN4Wtkvrx ")
        XCTAssertTrue(t.contains("Servidor: monogateway.monkeyfon.com:47800"))
        XCTAssertTrue(t.contains("Código: NrFepuDKN4Wtkvrx"))
        XCTAssertEqual(InternetEndpoint.extractCode(t), "NrFepuDKN4Wtkvrx")
        XCTAssertEqual(InternetEndpoint.extractCode("abc"), "abc")
    }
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

    func testEndpointParse() {
        XCTAssertEqual(InternetEndpoint.parse("relay.example.com:47800")?.host, "relay.example.com")
        XCTAssertEqual(InternetEndpoint.parse(" 1.2.3.4:47800 ")?.port, 47800)
        XCTAssertEqual(InternetEndpoint.parse("monogateway.monkeyfon.com:47800")?.host, "monogateway.monkeyfon.com")
        XCTAssertEqual(InternetEndpoint.parse("monogateway.monkeyfon.com:47800")?.port, 47800)
        XCTAssertNil(InternetEndpoint.parse("1.2.3.4"))
        XCTAssertNil(InternetEndpoint.parse(":47800"))
        XCTAssertNil(InternetEndpoint.parse("h:0"))
        XCTAssertNil(InternetEndpoint.parse("h:65536"))
        XCTAssertNil(InternetEndpoint.parse("h:"))
        XCTAssertNil(InternetEndpoint.parse("h:80a"))
        XCTAssertEqual(InternetEndpoint.parse("h:65535")?.port, 65535)
    }
}

final class InternetPathSelectorTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1000)
    private lazy var sel = InternetPathSelector(clock: { self.now })
    private func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s) }
    /// Presencia local cada 1 s durante `seconds` por el/los caminos indicados.
    private func beat(_ seconds: Int, origin: UInt32 = 7, local: Bool, internet: Bool = true) {
        var t = 0
        while t < seconds {
            if local { sel.noteLocalAudio(origin: origin) }
            if internet { sel.noteInternet(origin: origin) }
            advance(1); t += 1
        }
    }

    func testNeverSeenLocallyGoesInternet() {
        sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .internet)
        XCTAssertTrue(sel.shouldSendInternet(rosterCount: 1))
    }

    func testStaysInternetUntilTenSecondsOfStableLocal() {
        beat(8, local: true)                       // 8 s de presencia local
        sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .internet)
        XCTAssertTrue(sel.shouldSendInternet(rosterCount: 1))
        beat(4, local: true)                       // ya 12 s
        sel.noteLocalAudio(origin: 7); sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .local)
        XCTAssertFalse(sel.shouldSendInternet(rosterCount: 1))   // todos cerca: cero audio
    }

    func testLocalLossSwitchesToInternetAfterOneAndAHalfSeconds() {
        beat(12, local: true)
        sel.noteLocalAudio(origin: 7); sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .local)
        advance(1.4); sel.noteInternet(origin: 7)
        XCTAssertFalse(sel.shouldSendInternet(rosterCount: 1))
        advance(0.2); sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .internet)
        XCTAssertTrue(sel.shouldSendInternet(rosterCount: 1))
    }

    func testGapRestartsTheTenSecondCount() {
        beat(12, local: true)
        sel.noteLocalAudio(origin: 7)
        advance(5)                                 // hueco > 1.5 s sin evaluar el camino
        sel.noteLocalAudio(origin: 7); sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .internet)
        beat(6, local: true)
        XCTAssertEqual(sel.path(origin: 7), .internet)   // solo ~6 s estables
        beat(6, local: true)
        sel.noteLocalAudio(origin: 7); sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .local)
    }

    /// El audio local llama a `noteLocal` igual que la presencia: sin presencia, el audio basta
    /// para mantener "local" y para no pasar a internet.
    func testLocalAudioAloneRefreshesProximity() {
        beat(12, local: true)
        sel.noteLocalAudio(origin: 7); sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .local)
        for _ in 0..<6 {                           // 6 s sin presencia, solo tramas de audio local
            advance(1); sel.noteLocalAudio(origin: 7); sel.noteInternet(origin: 7)   // audio local
        }
        XCTAssertEqual(sel.path(origin: 7), .local)
        XCTAssertFalse(sel.shouldSendInternet(rosterCount: 1))
        advance(1.6); sel.noteInternet(origin: 7)
        XCTAssertEqual(sel.path(origin: 7), .internet)
    }
    func testMeshIncomingExposesOrigin() {
        let a = MeshRelay(), b = MeshRelay()
        let pkt = a.wrapOutgoing(Data([1, 2, 3]))
        XCTAssertEqual(b.processIncoming(pkt)?.origin, a.localOriginId)
        XCTAssertEqual(b.processIncoming(pkt)?.origin, a.localOriginId)   // duplicado también
    }
    func testOneFarMemberOpensTheGate() {
        beat(14, origin: 1, local: true)
        beat(0, origin: 2, local: false)
        sel.noteLocalAudio(origin: 1); sel.noteInternet(origin: 1); sel.noteInternet(origin: 2)
        XCTAssertEqual(sel.path(origin: 1), .local)
        XCTAssertEqual(sel.path(origin: 2), .internet)
        XCTAssertTrue(sel.shouldSendInternet(rosterCount: 2))
    }

    func testUnknownRosterMemberOpensTheGate() {
        beat(14, local: true)
        sel.noteLocalAudio(origin: 7); sel.noteInternet(origin: 7)
        XCTAssertFalse(sel.shouldSendInternet(rosterCount: 1))
        XCTAssertTrue(sel.shouldSendInternet(rosterCount: 2))   // alguien sin presencia aún
    }

    func testMemberExpiresAndEmptyGroupSendsNothing() {
        XCTAssertFalse(sel.shouldSendInternet(rosterCount: 0))
        sel.noteInternet(origin: 9)
        XCTAssertTrue(sel.isMember(origin: 9))
        advance(10.5)
        XCTAssertFalse(sel.isMember(origin: 9))
        XCTAssertFalse(sel.shouldSendInternet(rosterCount: 0))
    }

    func testReceiverDedupeWindowIsThreeSeconds() {
        sel.noteLocal(origin: 7)
        advance(2.9)
        XCTAssertTrue(sel.isActiveLocal(origin: 7))
        advance(0.2)
        XCTAssertFalse(sel.isActiveLocal(origin: 7))
    }

    /// Escenario del reporte: presencia local llega, audio local no; el audio por internet llega.
    func testPresenceOnlyNeverDropsInternetAudio() {
        for _ in 0..<14 { sel.noteLocal(origin: 7); sel.noteInternet(origin: 7); advance(1) }   // solo presencia
        sel.noteLocal(origin: 7); sel.noteInternet(origin: 7)
        XCTAssertTrue(sel.isActiveLocal(origin: 7))
        XCTAssertTrue(sel.acceptInternetAudio(origin: 7))
        XCTAssertEqual(sel.audioStats()[7], .init(local: 0, internet: 1, duplicatesDropped: 0))
    }
    func testRealDuplicateIsDroppedAndCounted() {
        sel.noteLocalAudio(origin: 7)
        advance(1)
        XCTAssertFalse(sel.acceptInternetAudio(origin: 7))
        advance(3)                                  // el audio local se calló: el de internet suena
        XCTAssertTrue(sel.acceptInternetAudio(origin: 7))
        XCTAssertEqual(sel.audioStats()[7], .init(local: 1, internet: 1, duplicatesDropped: 1))
    }
    func testPresenceAloneDoesNotCutInternetSending() {
        for _ in 0..<14 { sel.noteLocal(origin: 9); sel.noteInternet(origin: 9); advance(1) }
        sel.noteLocal(origin: 9); sel.noteInternet(origin: 9)
        XCTAssertEqual(sel.path(origin: 9), .local)
        XCTAssertTrue(sel.shouldSendInternet(rosterCount: 1))   // sin audio local confirmado
        sel.noteLocalAudio(origin: 9)
        XCTAssertFalse(sel.shouldSendInternet(rosterCount: 1))
        advance(31); sel.noteLocal(origin: 9); sel.noteInternet(origin: 9)
        XCTAssertTrue(sel.shouldSendInternet(rosterCount: 1))   // la confirmación caducó
    }
}

#if os(iOS)
/// Reporte "no los oigo": el iPhone captura bloques de 100 ms (4800 frames a 48 kHz = 1600 muestras a 16 kHz,
/// ~3200 B de PCM) y el transporte de internet descartaba todo paquete > 1180 B.
final class CaptureFramingTests: XCTestCase {
    static let block = Data(repeating: 1, count: 1600 * 2)   // bloque de 100 ms ya a 16 kHz

    func testBlockUnsplitWasOverTheInternetLimit() {
        var packet = Data([0x00]); packet.append(Self.block)
        let wrapped = VoiceChannel.wrap(packet, type: .group, targetId: 0)
        XCTAssertGreaterThan(wrapped.count, InternetTransport.maxDataBytes)   // lo que se descartaba (~3.2 KB)
    }

    func testSplitFramesFitInternetLimitAndKeepEverySample() {
        var pending = Data()
        let frames = AudioIO.splitFrames(pending: &pending, new: Self.block)
        XCTAssertEqual(frames.count, 5)
        XCTAssertTrue(frames.allSatisfy { $0.count == 640 })
        XCTAssertTrue(pending.isEmpty)
        for f in frames {
            var packet = Data([0x00]); packet.append(f)
            let wrapped = VoiceChannel.wrapSubgroup(packet, targets: [1, 2, 3, 4, 5, 6], isText: false)
            XCTAssertLessThanOrEqual(wrapped.count + 16, InternetTransport.maxDataBytes)   // +16 cabecera de malla
        }
    }

    func testRemainderCarriesToNextBlock() {
        var pending = Data()
        let odd = Data(repeating: 2, count: 1000)
        XCTAssertEqual(AudioIO.splitFrames(pending: &pending, new: odd).count, 1)
        XCTAssertEqual(pending.count, 360)
        XCTAssertEqual(AudioIO.splitFrames(pending: &pending, new: odd).count, 2)
        XCTAssertEqual(pending.count, 80)
    }
}

#endif
/// Extremo a extremo contra un relay real. Solo corre con RELAY_HOST, RELAY_PORT y RELAY_GROUP
/// en el entorno (TEST_RUNNER_RELAY_* con xcodebuild); si no, se omite. Nada se guarda en el repo.
final class InternetPathE2ETests: XCTestCase {
    func testNoAudioOverInternetWhileLocalThenAudioWhenFar() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["RELAY_HOST"], let group = env["RELAY_GROUP"],
              let portText = env["RELAY_PORT"], let port = UInt16(portText) else {
            throw XCTSkip("Sin RELAY_HOST/RELAY_PORT/RELAY_GROUP")
        }
        let bOrigin: UInt32 = 0x0B0B0B0B
        var now = Date(timeIntervalSince1970: 5000)
        let selector = InternetPathSelector(clock: { now })
        var roster = 0
        let lock = NSLock()
        let queue = DispatchQueue(label: "e2e.b")

        // B: cliente crudo del grupo.
        var bRelay: [(UInt32, Data)] = []
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        let bReady = expectation(description: "B registrado")
        func recv() {
            conn.receiveMessage { data, _, _, err in
                if let data, let msg = InternetRelayPacket.decode(data) {
                    switch msg {
                    case .registerOK: bReady.fulfill()
                    case .relay(_, let p, let d): lock.lock(); bRelay.append((p, d)); lock.unlock()
                    default: break
                    }
                }
                if err == nil { recv() }
            }
        }
        conn.stateUpdateHandler = { st in
            if case .ready = st {
                recv()
                conn.send(content: InternetRelayPacket.encodeRegister(group: group, uid: "e2e-b-\(UUID().uuidString.prefix(8))", name: "E2E-B"),
                          completion: .contentProcessed { _ in })
            }
        }
        conn.start(queue: queue)
        wait(for: [bReady], timeout: 10)

        // A: el transporte real de la app; el gate replica NetworkBridgeController.sendInternet.
        let a = InternetTransport(host: host, port: port, group: group, originId: 0x0A0A0A0A,
                                  uid: "e2e-a-\(UUID().uuidString.prefix(8))", localName: "E2E-A")
        let aUp = expectation(description: "A conectado")
        aUp.assertForOverFulfill = false
        a.onStateChange = { if $0 == .connected { aUp.fulfill() } }
        a.onPeersChange = { _, c in lock.lock(); roster = c.count; lock.unlock() }
        a.onAudioData = { _, nid in
            if let o = UInt32(nid.dropFirst(2), radix: 16) { selector.noteInternet(origin: o) }
        }
        a.start()
        defer { a.stop(); conn.cancel() }
        wait(for: [aUp], timeout: 10)

        func bSend() {
            conn.send(content: InternetRelayPacket.encodeRelay(origin: bOrigin, packet: UInt32.random(in: 1...1_000_000), data: Data("b".utf8)),
                      completion: .contentProcessed { _ in })
        }
        func sendFromA(_ tag: String, alwaysSend: Bool = false) {
            lock.lock(); let r = roster; lock.unlock()
            if alwaysSend || selector.shouldSendInternet(rosterCount: r) { a.sendAudio(Data(tag.utf8)) }
        }
        func count(_ tag: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return bRelay.filter { $0.1 == Data(tag.utf8) }.count
        }
        // Espera a que A conozca el roster y a B como miembro (B manda un paquete).
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            bSend(); Thread.sleep(forTimeInterval: 0.3)
            lock.lock(); let r = roster; lock.unlock()
            if r == 1, selector.isMember(origin: bOrigin) { break }
        }
        XCTAssertTrue(selector.isMember(origin: bOrigin))

        // 1) Presencia local simulada estable (>10 s): cero audio por internet, la presencia sí sale.
        for _ in 0..<14 { selector.noteLocalAudio(origin: bOrigin); now = now.addingTimeInterval(1); selector.noteInternet(origin: bOrigin) }
        selector.noteLocalAudio(origin: bOrigin)
        XCTAssertEqual(selector.path(origin: bOrigin), .local)
        for _ in 0..<5 { sendFromA("voz-cerca"); Thread.sleep(forTimeInterval: 0.02) }
        sendFromA("presencia", alwaysSend: true)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(count("voz-cerca"), 0, "con B cerca no debe salir audio por internet")
        XCTAssertEqual(count("presencia"), 1, "la presencia sí sale siempre")

        // 2) Sin presencia local (B se alejó): el audio sale por internet.
        now = now.addingTimeInterval(2); selector.noteInternet(origin: bOrigin)
        XCTAssertEqual(selector.path(origin: bOrigin), .internet)
        for _ in 0..<5 { sendFromA("voz-lejos"); Thread.sleep(forTimeInterval: 0.02) }
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(count("voz-lejos"), 5, "con B lejos el audio debe llegar por internet")
    }

#if os(iOS)
    /// El bloque de 100 ms de un iPhone (3200 B de PCM) llega completo a otro miembro del relay, en tramas de 20 ms.
    func testHundredMillisecondBlockArrivesInFrames() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["RELAY_HOST"], let group = env["RELAY_GROUP"],
              let portText = env["RELAY_PORT"], let port = UInt16(portText) else {
            throw XCTSkip("Sin RELAY_HOST/RELAY_PORT/RELAY_GROUP")
        }
        let lock = NSLock()
        var received: [Data] = []
        let queue = DispatchQueue(label: "e2e.b2")
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        let bReady = expectation(description: "B registrado")
        bReady.assertForOverFulfill = false
        func recv() {
            conn.receiveMessage { data, _, _, err in
                if let data, let msg = InternetRelayPacket.decode(data) {
                    switch msg {
                    case .registerOK: bReady.fulfill()
                    case .relay(_, _, let d): lock.lock(); received.append(d); lock.unlock()
                    default: break
                    }
                }
                if err == nil { recv() }
            }
        }
        conn.stateUpdateHandler = { st in
            if case .ready = st {
                recv()
                conn.send(content: InternetRelayPacket.encodeRegister(group: group, uid: "e2e-b2-\(UUID().uuidString.prefix(8))", name: "E2E-B2"),
                          completion: .contentProcessed { _ in })
            }
        }
        conn.start(queue: queue)
        wait(for: [bReady], timeout: 10)
        let a = InternetTransport(host: host, port: port, group: group, originId: 0x0C0C0C0C,
                                  uid: "e2e-a2-\(UUID().uuidString.prefix(8))", localName: "E2E-A2")
        let aUp = expectation(description: "A conectado")
        aUp.assertForOverFulfill = false
        a.onStateChange = { if $0 == .connected { aUp.fulfill() } }
        a.start()
        defer { a.stop(); conn.cancel() }
        wait(for: [aUp], timeout: 10)
        // Antes: el bloque entero (> 1180 B) se descartaba en el emisor.
        var oneBlock = Data([0x00]); oneBlock.append(CaptureFramingTests.block)
        a.sendAudio(VoiceChannel.wrap(oneBlock, type: .group, targetId: 0))
        // Ahora: tramas de 20 ms.
        var pending = Data()
        for f in AudioIO.splitFrames(pending: &pending, new: CaptureFramingTests.block) {
            var packet = Data([0x00]); packet.append(f)
            a.sendAudio(VoiceChannel.wrap(packet, type: .group, targetId: 0))
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 1.5)
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(received.filter { $0.count > InternetTransport.maxDataBytes }.count, 0)
        XCTAssertEqual(received.count, 5, "las 5 tramas de 20 ms deben llegar; el bloque sin partir no sale")
        let header = VoiceChannel.wrap(Data(), type: .group, targetId: 0).count
        XCTAssertEqual(received.reduce(0) { $0 + $1.count - header }, 5 * 641)
    }
#endif
}
