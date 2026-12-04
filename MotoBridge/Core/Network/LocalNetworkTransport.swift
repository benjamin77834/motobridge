import Foundation
import Network
import UIKit

/// Transporte multiplataforma (iPhone ↔ Android) por red local usando UDP +
/// Bonjour/mDNS con Network framework.
///
/// Modelo: ambos dispositivos deben estar en la MISMA red WiFi/hotspot. Cada
/// dispositivo publica un servicio Bonjour `_motobridge._udp` y busca el del
/// otro. Al encontrarlo, abre una conexión UDP y envía datagramas de audio con
/// el protocolo neutral (ver PROTOCOL.md). Este mismo protocolo lo implementa
/// la app Android para interoperar.
final class LocalNetworkTransport: AudioTransport {

    let mode: TransportMode = .universal
    let localName: String

    var onStateChange: ((TransportState) -> Void)?
    var onPeersChange: ((_ discovered: [TransportPeer], _ connected: [TransportPeer]) -> Void)?
    var onAudioData: ((Data, String) -> Void)?
    var onEvent: ((String) -> Void)?

    /// Tipo de servicio Bonjour (debe coincidir con la app Android).
    static let serviceType = "_motobridge._udp"
    static let serviceDomain = "local."

    private let log = Logger.shared
    private let queue = DispatchQueue(label: "com.motobridge.localnet")

    /// Máximo de conexiones simultáneas (común con Apple/Android). 5 conexiones
    /// = grupo de 6 personas contándote.
    static let maxPeers = 5

    private var listener: NWListener?
    private var browser: NWBrowser?
    /// Conexiones activas del grupo, indexadas por nombre del peer.
    private var connections: [String: NWConnection] = [:]
    private var isRunning = false
    /// Peers de los que ya llegó un paquete válido (para registrar solo el primero).
    private var firstPacketSeen: Set<String> = []

    private var discovered: [TransportPeer] = []
    /// Endpoint Bonjour de cada servicio visto (para conectar a mano al tocar "Conectar").
    private var endpoints: [String: NWEndpoint] = [:]
    /// Pickup pendiente de enviar cuando la conexión saliente a ese peer quede lista.
    private var pendingPickup: [String: Data] = [:]
    /// Quién nos mandó un pickup hace poco: ya nos escribió él, así que NO abrimos
    /// una segunda conexión hacia él (evita sesiones duplicadas / audio doble).
    private var inboundPickups: [String: Date] = [:]
    private static let pickupHold: TimeInterval = 60

    init() {
        self.localName = RiderName.current(prefix: PeerBridgeSession.devicePrefix,
                                           uid: PeerBridgeSession.deviceUID)
    }

    // MARK: - Control

    func start() {
        guard !isRunning else { return }
        isRunning = true
        startListener()
        startBrowser()
        emitEvent("Universal: publicando y buscando en red local")
        setState(.notConnected)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        firstPacketSeen.removeAll()
        discovered.removeAll()
        endpoints.removeAll(); pendingPickup.removeAll(); inboundPickups.removeAll()
        notifyPeers()
        setState(.notConnected)
        emitEvent("Universal: detenido")
    }

    func sendAudio(_ data: Data) {
        // Enviar a TODOS los peers del grupo.
        let packet = MotoBridgePacket.encodeAudio(data)
        for conn in connections.values where conn.state == .ready {
            conn.send(content: packet, completion: .contentProcessed { _ in })
        }
    }

    // MARK: - Listener (recibe conexiones entrantes)

    private func startListener() {
        do {
            let params = NWParameters.udp
            params.includePeerToPeer = true
            let listener = try NWListener(using: params)
            listener.service = NWListener.Service(name: localName, type: Self.serviceType)

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.emitEvent("Listener UDP listo (publicado \(Self.serviceType))")
                case .failed(let err): self?.emitEvent("Listener falló: \(err.localizedDescription)")
                case .waiting(let err): self?.emitEvent("Listener esperando: \(err.localizedDescription)")
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                // Nombre provisional por endpoint (los entrantes no traen nombre
                // de servicio); sirve como clave única en el diccionario.
                let name = "in-\(conn.endpoint)"
                self?.emitEvent("Conexión entrante de \(conn.endpoint)")
                self?.adopt(connection: conn, name: name, incoming: true)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            emitEvent("No se pudo crear listener: \(error.localizedDescription)")
        }
    }

    // MARK: - Browser (descubre al peer)

    private func startBrowser() {
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: Self.serviceDomain), using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            self.endpoints = [:]
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint { self.endpoints[name] = result.endpoint }
            }
            let seen = Set(self.discovered.map { $0.id })
            self.discovered = results.compactMap { result in
                // Nuestro propio servicio Bonjour no es un peer (ni una colisión de nombre).
                if case let .service(name, _, _, _) = result.endpoint, name != self.localName {
                    return TransportPeer(id: name, name: name)
                }
                return nil
            }
            for p in self.discovered where !seen.contains(p.id) { self.emitEvent("Descubierto: \(p.name)") }
            self.notifyPeers()

            // Auto-conexión a TODOS los peers del grupo (hasta el límite).
            // Regla determinista: el nombre menor inicia; el otro espera.
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint, name != self.localName {
                    if self.connections[name] != nil { continue }         // ya conectado
                    if self.connections.count >= Self.maxPeers { break }   // grupo lleno
                    if let t = self.inboundPickups[name],
                       Date().timeIntervalSince(t) < Self.pickupHold { continue }   // él ya nos escribió
                    if self.localName < name {
                        self.emitEvent("Conectando a \(name)…")
                        self.connect(to: result.endpoint, name: name)
                    } else {
                        self.emitEvent("Esperando conexión de \(name)")
                    }
                }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.emitEvent("Browser Bonjour listo (buscando \(Self.serviceType))")
            case .failed(let err): self?.emitEvent("Browser falló: \(err.localizedDescription)")
            case .waiting(let err): self?.emitEvent("Browser esperando: \(err.localizedDescription)")
            default: break
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    // MARK: - Conexión

    /// Botón "Conectar" sobre un dispositivo de la lista: abre la conexión (aunque
    /// la regla de nombre diga que debería esperar) y le manda un pickup. Si ya hay
    /// conexión lista, solo envía el pickup.
    func connectManually(toName name: String, pickup: Data) {
        queue.async { [weak self] in
            guard let self, self.isRunning, name != self.localName else { return }
            let framed = MotoBridgePacket.encodeAudio(pickup)
            if let conn = self.connections[name], conn.state == .ready {
                conn.send(content: framed, completion: .contentProcessed { _ in })
                self.emitEvent("Pickup enviado a \(name)")
                return
            }
            guard self.connections[name] == nil, let endpoint = self.endpoints[name] else { return }
            self.pendingPickup[name] = framed
            self.emitEvent("Conectando a \(name) (pickup)…")
            self.connect(to: endpoint, name: name)
        }
    }

    private func connect(to endpoint: NWEndpoint, name: String) {
        let params = NWParameters.udp
        params.includePeerToPeer = true
        let conn = NWConnection(to: endpoint, using: params)
        adopt(connection: conn, name: name, incoming: false)
    }

    private func adopt(connection conn: NWConnection, name: String, incoming: Bool) {
        // Límite del grupo.
        if connections.count >= Self.maxPeers, connections[name] == nil {
            conn.cancel(); return
        }
        connections[name] = conn
        if connections.count == 1 { setState(.connecting) }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.setState(.connected)
                self.emitEvent("✅ Conectado con \(name)")
                self.notifyPeers()
                self.receive(on: conn, name: name)
                if let framed = self.pendingPickup.removeValue(forKey: name) {
                    conn.send(content: framed, completion: .contentProcessed { _ in })
                    self.emitEvent("Pickup enviado a \(name)")
                }
            case .waiting(let err):
                self.emitEvent("Conexión \(name) esperando: \(err.localizedDescription)")
            case .failed(let err):
                self.emitEvent("Conexión \(name) falló: \(err.localizedDescription)")
                self.removeConnection(name)
            case .cancelled:
                self.emitEvent("Conexión \(name) cancelada")
                self.removeConnection(name)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func removeConnection(_ name: String) {
        connections[name] = nil
        firstPacketSeen.remove(name)
        if connections.isEmpty { setState(.notConnected) }
        notifyPeers()
    }

    /// Describe el primer paquete saltando la cabecera de canal (0x56 'V' + tipo + targetId).
    /// Con cabecera de malla delante (9 B) no empieza por 0x56 y se indica sin leer el códec.
    static func describeFirstPacket(_ audio: Data) -> String {
        guard let first = audio.first else { return "vacío" }
        guard first == VoiceChannel.magic, let msg = VoiceChannel.unwrap(audio) else {
            return audio.count > MeshRelay.headerSize ? "con malla, tipo de canal no leído" : "sin cabecera de canal"
        }
        switch msg.type {
        case .group, .privateWhisper, .alarm:
            return "canal \(msg.type), códec \(msg.audio.first.map { String($0) } ?? "?")"
        case .subgroup:
            return "canal subgrupo\(msg.isText ? " (texto)" : ""), códec \(msg.isText ? "-" : (msg.audio.first.map { String($0) } ?? "?"))"
        default:
            return "canal \(msg.type)"
        }
    }
    private func receive(on conn: NWConnection, name: String) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let audio = MotoBridgePacket.decodeAudio(data) {
                if !self.firstPacketSeen.contains(name) {
                    self.firstPacketSeen.insert(name)
                    self.emitEvent("Primer paquete de \(name) (\(data.count) B, \(Self.describeFirstPacket(audio)))")
                }
                if let p = VoiceChannel.parsePickup(audio) { self.inboundPickups[p.sender] = Date() }
                // El audio de todos los peers se entrega igual; el motor de
                // audio (AVAudioEngine) mezcla los streams automáticamente.
                self.onAudioData?(audio, name)
            }
            if let error { self.emitEvent("Recepción de \(name) terminó: \(error.localizedDescription)") }
            if error == nil, self.connections[name] != nil {
                self.receive(on: conn, name: name)
            }
        }
    }

    // MARK: - Notificaciones

    private func setState(_ s: TransportState) {
        DispatchQueue.main.async { self.onStateChange?(s) }
    }

    private func notifyPeers() {
        let connected = connections.keys.map { name -> TransportPeer in
            // Limpiar prefijo de entrantes para mostrar algo legible.
            let display = name.hasPrefix("in-") ? "Rider" : name
            return TransportPeer(id: name, name: display)
        }
        let disc = discovered
        DispatchQueue.main.async { self.onPeersChange?(disc, connected) }
    }

    private func emitEvent(_ text: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date())) · \(text)"
        log.info(.bridge, "LocalNet: \(text)")
        DispatchQueue.main.async { self.onEvent?(line) }
    }
}

/// Protocolo neutral de paquetes MotoBridge (compartido con Android).
/// Formato del datagrama de audio:
///   byte 0     : magic 'M' (0x4D)
///   byte 1     : version (0x01)
///   byte 2     : tipo (0x01 = audio PCM)
///   byte 3     : reservado (0x00)
///   bytes 4..N : PCM Int16 little-endian, mono, 8 kHz
enum MotoBridgePacket {
    static let magic: UInt8 = 0x4D  // 'M'
    static let version: UInt8 = 0x01
    static let typeAudio: UInt8 = 0x01

    static func encodeAudio(_ pcm: Data) -> Data {
        var out = Data([magic, version, typeAudio, 0x00])
        out.append(pcm)
        return out
    }

    static func decodeAudio(_ packet: Data) -> Data? {
        guard packet.count > 4,
              packet[packet.startIndex] == magic,
              packet[packet.startIndex + 2] == typeAudio else { return nil }
        return packet.subdata(in: (packet.startIndex + 4)..<packet.endIndex)
    }
}
