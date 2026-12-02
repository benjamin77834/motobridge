import Foundation
import Network

/// Transporte por internet: habla UDP con el relay (docs/INTERNET_RELAY.md).
/// Corre en paralelo con la malla local y no depende de `TransportMode`.
/// Sin cifrado de extremo a extremo: el relay ve el audio en claro.
final class InternetTransport: AudioTransport {
    let mode: TransportMode = .internet
    let localName: String
    var onStateChange: ((TransportState) -> Void)?
    var onPeersChange: ((_ discovered: [TransportPeer], _ connected: [TransportPeer]) -> Void)?
    var onAudioData: ((Data, String) -> Void)?
    var onEvent: ((String) -> Void)?
    /// RTT suavizado en ms; nil cuando no hay enlace.
    var onLatency: ((Int?) -> Void)?
    /// El relay rechazó el código de grupo (no se reintenta).
    var onInvalidGroup: (() -> Void)?

    static let maxDataBytes = 1180
    private static let registerInterval: TimeInterval = 2
    private static let pingInterval: TimeInterval = 5
    private static let silenceTimeout: TimeInterval = 15

    private let host: String
    private let port: UInt16
    private let group: String
    private let uid: String
    private let originId: UInt32
    private let log = Logger.shared
    /// Datos usados por este transporte (datagramas + 28 bytes de cabeceras IP/UDP).
    private let usageLock = NSLock()
    private var usageSent = 0
    private var usageReceived = 0
    var dataUsage: (sent: Int, received: Int) {
        usageLock.lock(); defer { usageLock.unlock() }
        return (usageSent, usageReceived)
    }
    func resetDataUsage() {
        usageLock.lock(); usageSent = 0; usageReceived = 0; usageLock.unlock()
    }
    private func countSent(_ n: Int) {
        usageLock.lock(); usageSent += n + 28; usageLock.unlock()
    }
    private func countReceived(_ n: Int) {
        usageLock.lock(); usageReceived += n + 28; usageLock.unlock()
    }
    private let queue = DispatchQueue(label: "com.motobridge.internet")

    // Todo lo siguiente se toca solo en `queue`.
    private var isRunning = false
    private var halted = false
    private var conn: NWConnection?
    private var connReady = false
    private var generation = 0
    private var monitor: NWPathMonitor?
    private var pathSignature: String?
    private var timer: DispatchSourceTimer?
    private var state: TransportState = .notConnected
    private var lastRx = Date()
    private var lastRegister = Date.distantPast
    private var lastPing = Date.distantPast
    private var retryAt = Date.distantPast
    private var holdRegisterUntil = Date.distantPast
    private var backoff: TimeInterval = 5
    private var nextPacketId: UInt32 = 1
    private var latency: Double?
    private var roster: [String] = []

    /// `uid` y `localName` los pone quien lo usa (la app Mac no tiene `PeerBridgeSession`).
    init(host: String, port: UInt16, group: String, originId: UInt32, uid: String, localName: String) {
        self.host = host
        self.port = port
        self.group = group
        self.originId = originId
        self.uid = uid
        self.localName = localName
    }
    #if os(iOS)
    /// iOS: UID y nombre del rider de siempre (mismo comportamiento que antes).
    convenience init(host: String, port: UInt16, group: String, originId: UInt32) {
        self.init(host: host, port: port, group: group, originId: originId,
                  uid: PeerBridgeSession.deviceUID,
                  localName: RiderName.current(prefix: PeerBridgeSession.devicePrefix,
                                               uid: PeerBridgeSession.deviceUID))
    }
    #endif

    // MARK: - Control

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            self.halted = false
            self.backoff = 5
            self.startMonitor()
            self.startTimer()
            self.emitEvent("Conectando a \(self.host):\(self.port)")
            self.rebuildConnection(reason: nil)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.isRunning = false
            self.monitor?.cancel(); self.monitor = nil
            self.timer?.cancel(); self.timer = nil
            self.generation += 1
            if let c = self.conn, self.connReady {
                c.send(content: InternetRelayPacket.encodeBye(),
                       completion: .contentProcessed { _ in c.cancel() })
            } else {
                self.conn?.cancel()
            }
            self.conn = nil
            self.connReady = false
            self.roster = []
            self.latency = nil
            self.notifyPeers()
            self.onLatencyMain(nil)
            self.setState(.notConnected)
            self.emitEvent("Detenido")
        }
    }

    func sendAudio(_ data: Data) {
        queue.async { [weak self] in
            guard let self, self.isRunning, self.state == .connected, self.connReady,
                  let c = self.conn else { return }
            guard data.count <= Self.maxDataBytes else {
                self.emitEvent("Paquete de \(data.count) bytes descartado (máx. \(Self.maxDataBytes))")
                return
            }
            let id = self.nextPacketId
            self.nextPacketId &+= 1
            let pkt = InternetRelayPacket.encodeRelay(origin: self.originId, packet: id, data: data)
            self.countSent(pkt.count)
            c.send(content: pkt, completion: .contentProcessed { _ in })
        }
    }

    // MARK: - Conexión

    private func rebuildConnection(reason: String?) {
        generation += 1
        let gen = generation
        conn?.cancel()
        conn = nil
        connReady = false
        if let reason { emitEvent(reason) }
        if state == .connected { latency = nil; onLatencyMain(nil) }
        setState(.connecting)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        conn = c
        lastRx = Date()
        c.stateUpdateHandler = { [weak self] st in
            guard let self, gen == self.generation else { return }
            switch st {
            case .ready:
                self.connReady = true
                self.lastRx = Date()
                self.receive(on: c, gen: gen)
                if !self.halted, Date() >= self.holdRegisterUntil { self.sendRegister() }
            case .failed(let err):
                self.emitEvent("Conexión falló: \(err.localizedDescription)")
                self.conn = nil
                self.connReady = false
                self.retryAt = Date().addingTimeInterval(2)
            default:
                break
            }
        }
        c.start(queue: queue)
    }

    private func receive(on c: NWConnection, gen: Int) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self, gen == self.generation else { return }
            if let data { self.countReceived(data.count) }
            if let data, let msg = InternetRelayPacket.decode(data) { self.handle(msg) }
            if error == nil { self.receive(on: c, gen: gen) }
        }
    }

    private func send(_ data: Data) {
        guard connReady, let c = conn else { return }
        countSent(data.count)
        c.send(content: data, completion: .contentProcessed { _ in })
    }

    private func sendRegister() {
        lastRegister = Date()
        send(InternetRelayPacket.encodeRegister(group: group, uid: uid, name: localName))
    }

    private func sendPing() {
        lastPing = Date()
        send(InternetRelayPacket.encodePing(t: UInt64(Date().timeIntervalSince1970 * 1000)))
    }

    // MARK: - Mensajes

    private func handle(_ msg: InternetRelayPacket.Message) {
        lastRx = Date()
        switch msg {
        case .registerOK(let count):
            backoff = 5
            holdRegisterUntil = .distantPast
            if state != .connected {
                setState(.connected)
                emitEvent("✅ Conectado al relay (\(count) en el grupo)")
            }
            sendPing()
        case .reject(let reason):
            switch reason {
            case 1:
                halted = true
                generation += 1
                conn?.cancel(); conn = nil; connReady = false
                roster = []; latency = nil
                notifyPeers(); onLatencyMain(nil)
                setState(.notConnected)
                emitEvent("Código de grupo no válido")
                DispatchQueue.main.async { self.onInvalidGroup?() }
            case 5:
                if state == .connected { setState(.connecting) }
                sendRegister()
            default:
                // 2 mal formado, 3 grupo lleno, 4 límite de tasa: reintento con backoff.
                if state == .connected { setState(.connecting) }
                holdRegisterUntil = Date().addingTimeInterval(backoff)
                emitEvent("Relay rechazó el registro (\(reason)); reintento en \(Int(backoff)) s")
                backoff = min(backoff * 2, 30)
            }
        case .pong(let t, let names):
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            if nowMs >= t, nowMs - t < 60_000 {
                let rtt = Double(nowMs - t)
                latency = latency.map { 0.3 * rtt + 0.7 * $0 } ?? rtt
                onLatencyMain(Int(latency!.rounded()))
            }
            updateRoster(names)
        case .roster(let names):
            updateRoster(names)
        case .relay(let origin, _, let data):
            guard state == .connected else { return }
            onAudioData?(data, "i:" + PresenceCodec.idString(origin))
        }
    }

    private func updateRoster(_ names: [String]) {
        guard names != roster else { return }
        roster = names
        notifyPeers()
    }

    // MARK: - Temporizador y red

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard isRunning, !halted else { return }
        let now = Date()
        if conn == nil {
            if now >= retryAt, pathSatisfied { rebuildConnection(reason: nil) }
            return
        }
        guard connReady else {
            if now.timeIntervalSince(lastRx) > Self.silenceTimeout { rebuildConnection(reason: "Sin respuesta, reconectando") }
            return
        }
        if now.timeIntervalSince(lastRx) > Self.silenceTimeout {
            rebuildConnection(reason: "Sin respuesta del relay, reconectando")
            return
        }
        if state == .connected {
            if now.timeIntervalSince(lastPing) >= Self.pingInterval { sendPing() }
        } else if now >= holdRegisterUntil, now.timeIntervalSince(lastRegister) >= Self.registerInterval {
            sendRegister()
        }
    }

    private var pathSatisfied = true

    private func startMonitor() {
        pathSignature = nil
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            guard let self, self.isRunning else { return }
            let sig = "\(path.status)|" + path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
            let previous = self.pathSignature
            self.pathSignature = sig
            self.pathSatisfied = path.status == .satisfied
            guard let previous, previous != sig, !self.halted else { return }
            if self.pathSatisfied {
                self.retryAt = .distantPast
                self.holdRegisterUntil = .distantPast
                self.rebuildConnection(reason: "Cambio de red, reconectando")
            } else {
                self.generation += 1
                self.conn?.cancel(); self.conn = nil; self.connReady = false
                self.latency = nil; self.onLatencyMain(nil)
                self.setState(.connecting)
                self.emitEvent("Sin red")
            }
        }
        m.start(queue: queue)
        monitor = m
    }

    // MARK: - Notificaciones

    private func setState(_ s: TransportState) {
        guard s != state else { return }
        state = s
        DispatchQueue.main.async { self.onStateChange?(s) }
    }

    private func onLatencyMain(_ ms: Int?) {
        DispatchQueue.main.async { self.onLatency?(ms) }
    }

    private func notifyPeers() {
        let peers = roster.map { TransportPeer(id: "i:" + $0, name: $0) }
        DispatchQueue.main.async { self.onPeersChange?([], peers) }
    }

    private func emitEvent(_ text: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date())) · \(text)"
        log.info(.bridge, "Internet: \(text)")
        DispatchQueue.main.async { self.onEvent?(line) }
    }
}
