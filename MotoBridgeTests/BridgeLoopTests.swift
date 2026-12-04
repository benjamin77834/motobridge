import XCTest
@testable import MotoBridge

/// Tormenta de broadcast en modo Auto: dos dispositivos unidos por Multipeer Y por UDP local,
/// cada uno reenviando lo que recibe por un transporte al otro (log real: ~2000-3000 paquetes/s).
private extension UInt32 { var asByte: UInt8 { UInt8(self & 0xff) } }

final class BridgeLoopTests: XCTestCase {
    // MARK: Red simulada con reloj virtual (1 ms de latencia por salto)

    private final class SimNet {
        var now: TimeInterval = 0
        var deliveries = 0
        var maxDeliveries = 200_000       // tope de seguridad para el caso con bucle
        private var queue: [(at: TimeInterval, run: () -> Void)] = []
        func after(_ dt: TimeInterval, _ run: @escaping () -> Void) {
            queue.append((now + dt, run)); queue.sort { $0.at < $1.at }
        }
        func run(until end: TimeInterval) {
            while let next = queue.first, next.at <= end, deliveries < maxDeliveries {
                queue.removeFirst(); now = next.at; next.run()
            }
        }
    }

    private enum Side { case mpc, udp, net }

    /// Nodo con el mismo cableado que NetworkBridgeController: recibe por un transporte y reenvía por el otro según la política.
    private final class Node {
        let name: String
        let origin: UInt32
        let net: SimNet
        let policy: BridgeRelayPolicy
        var links: [Side: [(peer: Node, name: String)]] = [.mpc: [], .udp: [], .net: []]
        var processed = 0
        var played: [Data: Int] = [:]
        init(name: String, origin: UInt32, net: SimNet, mode: BridgeRelayPolicy.Mode) {
            self.name = name; self.origin = origin; self.net = net
            policy = BridgeRelayPolicy(mode: mode, now: { net.now }, localName: { name }, localOriginId: { origin })
        }
        func send(_ data: Data, on side: Side) {
            for l in links[side] ?? [] {
                let target = l.peer, from = name
                net.after(0.001) { target.receive(data, on: side, from: from) }
            }
        }
        /// Envío propio (como sendAudio del controlador): por los dos transportes.
        func broadcast(_ data: Data) {
            send(data, on: .mpc); send(data, on: .udp); send(data, on: .net); policy.noteSent(data)
        }
        func receive(_ data: Data, on side: Side, from sender: String) {
            net.deliveries += 1
            let other: Side = side == .mpc ? .udp : .mpc
            let otherNames = side == .net ? [] : Set((links[other] ?? []).map { $0.name })
            let v = policy.inbound(data, senderName: sender, otherSideNames: otherNames)
            if v == .drop { return }
            processed += 1
            played[data, default: 0] += 1
            if side != .net, v == .deliverAndForward { send(data, on: other) }
        }
    }

    private func presence(_ name: String, origin: UInt32) -> Data {
        let text = name + "\n" + PresenceCodec.capabilityLines(originId: origin)
        return VoiceChannel.wrap(Data(text.utf8), type: .presence, targetId: 0)
    }

    private func audio(_ seq: Int) -> Data {
        VoiceChannel.wrap(Data([2, UInt8(seq & 0xff), UInt8((seq >> 8) & 0xff), 7, 7, 7, 7, 7]), type: .group, targetId: 0)
    }

    /// Benja (iPhone) e Ipbenja (iPad) unidos por Multipeer y por UDP; Benja emite 1 s de voz (50 paquetes) y un latido.
    private func runScenario(mode: BridgeRelayPolicy.Mode) -> (perSecond: Int, benja: Node, ipad: Node) {
        let net = SimNet()
        let a = Node(name: "Benja", origin: 0xAAAA0001, net: net, mode: mode)
        let b = Node(name: "Ipbenja", origin: 0xBBBB0002, net: net, mode: mode)
        for side in [Side.mpc, .udp] {
            a.links[side] = [(b, "Ipbenja")]
            b.links[side] = [(a, "Benja")]
        }
        a.broadcast(presence("Benja", origin: a.origin))
        for i in 0..<50 { net.after(Double(i) * 0.02) { a.broadcast(self.audio(i)) } }
        net.run(until: 1.0)
        return (net.deliveries, a, b)
    }

    func testLegacyForwardingLoopsForever() {
        let r = runScenario(mode: .legacyPassthrough)
        print("BRIDGE-LOOP legacy (sin arreglo): \(r.perSecond) paquetes/s entregados, benja procesó \(r.benja.processed), ipad \(r.ipad.processed)")
        XCTAssertGreaterThan(r.perSecond, 2000, "El reenvío sin deduplicar debe disparar los paquetes/s (bucle)")
    }

    func testGuardedBridgeDoesNotLoop() {
        let r = runScenario(mode: .guarded)
        print("BRIDGE-LOOP con arreglo: \(r.perSecond) paquetes/s entregados, benja procesó \(r.benja.processed), ipad \(r.ipad.processed)")
        // 51 paquetes enviados × 2 transportes = 102 entregas; sin reenvíos extra.
        XCTAssertLessThanOrEqual(r.perSecond, 110)
        XCTAssertEqual(r.ipad.processed, 51, "El iPad procesa cada paquete una sola vez aunque llegue por los dos caminos")
        XCTAssertEqual(r.benja.processed, 0, "Benja nunca procesa sus propios paquetes")
    }

    func testForwardsOnceToAndroidOnlyNeighbor() {
        let net = SimNet()
        let phone = Node(name: "Benja", origin: 1, net: net, mode: .guarded)
        let ipad = Node(name: "Ipbenja", origin: 2, net: net, mode: .guarded)
        let android = Node(name: "Pixel", origin: 3, net: net, mode: .guarded)
        // El iPad llega por Multipeer; el Android solo por UDP.
        phone.links[.mpc] = [(ipad, "Ipbenja")]; ipad.links[.mpc] = [(phone, "Benja")]
        phone.links[.udp] = [(android, "Pixel")]; android.links[.udp] = [(phone, "Benja")]
        ipad.broadcast(audio(1))
        net.run(until: 1.0)
        XCTAssertEqual(phone.processed, 1)
        XCTAssertEqual(android.processed, 1, "El puente sí reenvía al vecino que solo existe en el otro transporte")
        XCTAssertLessThanOrEqual(net.deliveries, 3)
    }

    /// Grupo mixto simultáneo: A (iPhone) y B (iPad) por Multipeer + UDP + relay; C (Android) y D (iPhone) solo por relay.
    func testMixedTopologyEveryNodeHearsEveryPacketExactlyOnce() {
        let net = SimNet()
        let a = Node(name: "A", origin: 1, net: net, mode: .guarded)
        let b = Node(name: "B", origin: 2, net: net, mode: .guarded)
        let c = Node(name: "C", origin: 3, net: net, mode: .guarded)
        let d = Node(name: "D", origin: 4, net: net, mode: .guarded)
        for side in [Side.mpc, .udp] { a.links[side] = [(b, "B")]; b.links[side] = [(a, "A")] }
        let all = [a, b, c, d]
        for n in all { n.links[.net] = all.filter { $0 !== n }.map { ($0, $0.name) } }
        for n in all {
            n.broadcast(presence(n.name, origin: n.origin))
            for i in 0..<50 {
                let pkt = VoiceChannel.wrap(Data([2, UInt8(i), n.origin.asByte, 7, 7]), type: .group, targetId: 0)
                net.after(Double(i) * 0.02) { n.broadcast(pkt) }
            }
        }
        net.run(until: 1.0)
        for n in all {
            XCTAssertEqual(n.played.count, 51 * 3, "\(n.name) debe oír 51 paquetes de cada uno de los otros 3")
            XCTAssertTrue(n.played.values.allSatisfy { $0 == 1 }, "\(n.name) reprodujo algún paquete más de una vez")
        }
        // A,B: 5 entregas por paquete propio; C,D: 3. Sin crecimiento.
        XCTAssertLessThanOrEqual(net.deliveries, 51 * 16)
        print("BRIDGE-LOOP topología mixta: \(net.deliveries) paquetes/s entregados")
    }

    func testOwnPresenceIsDropped() {
        let p = BridgeRelayPolicy(localName: { "Benja" }, localOriginId: { 0x1234 })
        // Mismo nombre
        XCTAssertEqual(p.inbound(presence("Benja", origin: 0x9999), senderName: "x", otherSideNames: ["y"]), .drop)
        // Mismo origen con otro nombre
        XCTAssertEqual(p.inbound(presence("Otro", origin: 0x1234), senderName: "x", otherSideNames: ["y"]), .drop)
        // Presencia ajena pasa y se reenvía
        XCTAssertEqual(p.inbound(presence("Ipbenja", origin: 0x77), senderName: "x", otherSideNames: ["y"]), .deliverAndForward)
    }

    func testPickupIsNeverForwarded() {
        let p = BridgeRelayPolicy(localName: { "Benja" }, localOriginId: { 1 })
        let pickup = VoiceChannel.wrapPickup(from: "Ipbenja", to: 5)
        XCTAssertEqual(p.inbound(pickup, senderName: "x", otherSideNames: ["y"]), .deliverOnly)
    }

    func testDuplicateExpiresAfterWindow() {
        var t: TimeInterval = 0
        let p = BridgeRelayPolicy(now: { t }, localName: { "Benja" }, localOriginId: { 1 })
        let pkt = audio(3)
        XCTAssertEqual(p.inbound(pkt, senderName: "x", otherSideNames: ["y"]), .deliverAndForward)
        XCTAssertEqual(p.inbound(pkt, senderName: "x", otherSideNames: ["y"]), .drop)
        t = 2
        XCTAssertEqual(p.inbound(pkt, senderName: "x", otherSideNames: ["y"]), .deliverAndForward)
    }

    // MARK: Log agrupado y aviso único de tormenta

    func testStormWarnsOnceAndDoesNotLogEveryHeartbeat() {
        let agg = HeartbeatLogAggregator()
        var lines: [String] = []
        // 300 latidos/s durante 3 s
        for i in 0..<900 {
            lines += agg.note(name: "Ipbenja", hops: 0, localName: "Benja", at: Double(i) / 300.0)
        }
        XCTAssertEqual(lines.filter { $0.hasPrefix("ALERTA") }.count, 1)
        XCTAssertLessThan(lines.count, 5, "No debe haber una línea por latido: \(lines)")
    }

    func testStormAlertRearmsAfterQuietPeriod() {
        let agg = HeartbeatLogAggregator()
        var alerts = 0
        for i in 0..<300 { alerts += agg.note(name: "A", hops: 0, localName: "B", at: Double(i) / 300.0).filter { $0.hasPrefix("ALERTA") }.count }
        _ = agg.note(name: "A", hops: 0, localName: "B", at: 5.0)    // ventana tranquila
        _ = agg.note(name: "A", hops: 0, localName: "B", at: 6.5)
        for i in 0..<300 { alerts += agg.note(name: "A", hops: 0, localName: "B", at: 10 + Double(i) / 300.0).filter { $0.hasPrefix("ALERTA") }.count }
        XCTAssertEqual(alerts, 2)
    }

    // MARK: Diagnóstico de "Primer paquete"

    func testFirstPacketDiagnosticSkipsChannelHeader() {
        let opus = VoiceChannel.wrap(Data([2, 9, 9]), type: .group, targetId: 0)   // códec 2 tras la cabecera
        let text = LocalNetworkTransport.describeFirstPacket(opus)
        XCTAssertTrue(text.contains("códec 2"), text)
        XCTAssertFalse(text.contains("86"), text)
        XCTAssertTrue(LocalNetworkTransport.describeFirstPacket(presence("Benja", origin: 1)).contains("presence"))
    }
}
