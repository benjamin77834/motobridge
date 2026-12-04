import Foundation
import MultipeerConnectivity
import Combine

/// Estado de la conexión peer-to-peer.
enum PeerConnectionState: String {
    case notConnected = "Sin conexión"
    case connecting = "Conectando"
    case connected = "Conectado"
}

/// Puente de red local entre dos dispositivos usando MultipeerConnectivity.
///
/// MultipeerConnectivity elige automáticamente el mejor transporte disponible
/// (WiFi de infraestructura o WiFi peer-to-peer directo; en los sistemas actuales
/// ya no usa Bluetooth), así que
/// funciona en el mismo WiFi, en un hotspot, o incluso sin ninguna red — sin
/// que el usuario configure nada.
///
/// Este objeto actúa a la vez como advertiser (se anuncia) y browser (busca),
/// de modo que ambos dispositivos se descubren mutuamente de forma simétrica.
final class PeerBridgeSession: NSObject, ObservableObject {

    /// Nombre de servicio: máx 15 chars, solo [a-z0-9-] (requisito de MC).
    /// DEBE ser distinto del Bonjour del canal Universal (`_motobridge._udp`):
    /// si comparten huella, en modo Auto (ambos a la vez) colisionan en mDNS y
    /// Multipeer no descubre a nadie. Por eso usamos "mbapple" (solo Apple).
    static let serviceType = "mbapple"

    /// ID único y estable de ESTE dispositivo. Se manda al anunciarse y sirve para
    /// el desempate de "quién invita". No se puede usar el nombre: en iOS moderno
    /// casi todos los iPhones se llaman "iPhone", y con nombres iguales ambos
    /// invitaban a la vez (se cancelan) o ninguno invitaba (tardaba en unirse).
    static let deviceUID: String = {
        if let saved = UserDefaults.standard.string(forKey: "peerDeviceUID") { return saved }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: "peerDeviceUID")
        return new
    }()

    /// "iPad" o "iPhone" para el nombre automático (UIDevice.name casi siempre es "iPhone").
    static var devicePrefix: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    /// ¿Debo invitar yo a este peer? Determinista y simétrico: invita el de UID
    /// menor, el otro espera. Si el otro no manda UID (versión vieja), cae al nombre.
    static func shouldInvite(myName: String, otherName: String, otherUID: String?) -> Bool {
        MultipeerInvitePolicy.shouldInvite(myUID: deviceUID, myName: myName,
                                           otherName: otherName, otherUID: otherUID)
    }

    /// Nombre efectivo (con el que se crea el MCPeerID). Sirve para saber si un
    /// cambio de nombre pendiente es real antes de recrear la sesión.
    static func currentDisplayName() -> String {
        let name = RiderName.current(prefix: devicePrefix, uid: deviceUID)
        let safe = String(name.prefix(60))
        return safe.isEmpty ? "Rider" : safe
    }

    // Estado por peer. Todo se toca solo en el hilo principal.
    /// UID de cada peer descubierto (para decidir quién invita).
    /// Se lee también desde el hilo del delegate de MC (invitaciones entrantes): bajo lock.
    private var peerUIDs: [MCPeerID: String] = [:]
    private let uidLock = NSLock()
    private func setUID(_ uid: String, for p: MCPeerID) { uidLock.lock(); peerUIDs[p] = uid; uidLock.unlock() }
    private func uid(for p: MCPeerID) -> String? { uidLock.lock(); defer { uidLock.unlock() }; return peerUIDs[p] }
    private var discoveredAt: [MCPeerID: Date] = [:]
    private var inviteSentAt: [MCPeerID: Date] = [:]
    private var failures: [MCPeerID: Int] = [:]
    private var attemptWork: [MCPeerID: DispatchWorkItem] = [:]
    /// Peers a los que hay una invitación nuestra en curso (se lee desde el hilo
    /// del delegate al recibir una invitación cruzada).
    private var outbound = Set<MCPeerID>()
    private let outboundLock = NSLock()
    /// Copia de `session.connectedPeers` bajo lock: main y la hebra de captura nunca
    /// tocan MCSession (sus llamadas se bloquean durante un handshake).
    private var connectedSnapshotStore: [MCPeerID] = []
    private let snapshotLock = NSLock()
    private var connectedSnapshot: [MCPeerID] {
        get { snapshotLock.lock(); defer { snapshotLock.unlock() }; return connectedSnapshotStore }
        set { snapshotLock.lock(); connectedSnapshotStore = newValue; snapshotLock.unlock() }
    }
    /// Cola serial de envío de audio y paquetes pendientes (tope: se descarta).
    private let sendQueue = DispatchQueue(label: "motobridge.multipeer.send", qos: .userInitiated)
    static let maxPendingSends = 10
    private var pendingSends = 0
    private let pendingLock = NSLock()
    /// Umbral para loguear un `session.send` o `invitationHandler` lento.
    static let slowCallMs = 250.0
    private func setOutbound(_ p: MCPeerID, _ on: Bool) {
        outboundLock.lock(); if on { outbound.insert(p) } else { outbound.remove(p) }; outboundLock.unlock()
    }
    private func isOutbound(_ p: MCPeerID) -> Bool {
        outboundLock.lock(); defer { outboundLock.unlock() }
        return outbound.contains(p)
    }

    /// Máximo de riders en el grupo (común con Android). El anfitrión cuenta,
    /// así que son hasta MAX_PEERS conexiones = MAX_PEERS+1 personas... limitamos
    /// a MAX_PEERS conexiones para mantener calidad en WiFi local.
    static let maxPeers = 5   // 5 conexiones = grupo de 6 personas contando a ti

    @Published private(set) var state: PeerConnectionState = .notConnected
    @Published private(set) var discoveredPeers: [MCPeerID] = []
    @Published private(set) var connectedPeers: [MCPeerID] = []

    /// Modo de conexión entre iPhones:
    ///  - true  (automático): al encontrar un iPhone, se conecta solo (default).
    ///  - false (manual): solo descubre; el usuario elige a cuál conectarse
    ///    tocándolo en la lista (como un escáner/emparejado).
    var autoConnect: Bool = (UserDefaults.standard.object(forKey: "peerAutoConnect") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "peerAutoConnect") }
    }

    /// Invitación manual: la vista llama a esto cuando el usuario toca un peer
    /// descubierto para conectarse a él (modo manual).
    /// `pickup` (opcional) viaja como contexto de la invitación: es el aviso
    /// "X quiere conectarse". Los peers viejos ignoran el contexto.
    ///
    /// Con ambos en automático el desempate manda: si el otro ya nos está invitando
    /// (o ya hay una invitación nuestra en curso) no se invita otra vez. Si no, la
    /// invitación sale igual aunque nos toque esperar, porque lleva el pickup; el
    /// cruce con la del otro lado se resuelve aceptando siempre las entrantes.
    func connectManually(to peerID: MCPeerID, pickup: Data? = nil) {
        guard !connectedSnapshot.contains(peerID) else { return }
        guard connectedSnapshot.count < Self.maxPeers else {
            addEvent("Grupo lleno")
            return
        }
        if autoConnect, inbound.isRecent(peerID) || isOutbound(peerID) {
            log.info(.bridge, "Multipeer: conexión manual con \(peerID.displayName) omitida (ya hay invitación en curso)")
            return
        }
        invite(peerID, context: pickup)
        if autoConnect {
            DispatchQueue.main.async { self.scheduleAttempt(peerID, after: MultipeerInvitePolicy.invitationTimeout + MultipeerInvitePolicy.safetyMargin) }
        }
    }

    /// Conecta manualmente a un peer descubierto por su nombre (para la UI).
    func connectManually(toName name: String, pickup: Data? = nil) {
        if let p = discoveredPeers.first(where: { $0.displayName == name }) {
            connectManually(to: p, pickup: pickup)
        }
    }

    /// Se invoca cuando una invitación entrante trae un pickup (nombre del emisor).
    var onPickup: ((String) -> Void)?

    /// Invitaciones entrantes recientes. Mientras una siga viva NO invitamos de
    /// vuelta; se borra al conectar o fallar para no bloquear la propia (M7).
    private let inbound = InboundInviteBook<MCPeerID>(window: MultipeerInvitePolicy.inboundSuppressionIOS)

    /// Diagnóstico visible en pantalla para depurar el descubrimiento.
    @Published private(set) var isAdvertising = false
    @Published private(set) var isBrowsing = false
    @Published private(set) var lastError: String = "—"
    /// Últimos eventos del ciclo de conexión, visibles en pantalla.
    @Published private(set) var events: [String] = []

    private func addEvent(_ text: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date())) · \(text)"
        DispatchQueue.main.async {
            self.events.insert(line, at: 0)
            if self.events.count > 12 { self.events.removeLast() }
            self.onEvent?(line)
        }
    }

    /// Se invoca en un hilo de fondo cuando llegan datos de audio.
    var onAudioData: ((Data, String) -> Void)?

    // Callbacks de AudioTransport (opcionales; la UI también puede leer los @Published).
    var onStateChange: ((TransportState) -> Void)?
    var onPeersChange: ((_ discovered: [TransportPeer], _ connected: [TransportPeer]) -> Void)?
    var onEvent: ((String) -> Void)?

    let myPeerID: MCPeerID
    private let session: MCSession
    private let advertiser: MCNearbyServiceAdvertiser
    private let browser: MCNearbyServiceBrowser
    private let log = Logger.shared

    private var isRunning = false

    override init() {
        // Nombre del rider (elegido por el usuario) o el del dispositivo.
        // MCPeerID.displayName: 1..63 UTF-8 bytes. El MCPeerID se archiva y se
        // reutiliza mientras el nombre no cambie (Apple lo recomienda).
        self.myPeerID = PeerIDStore.peerID(displayName: Self.currentDisplayName())
        // .optional (no .required): el cifrado obligatorio provoca fallos de
        // handshake y desconexiones con envíos de audio frecuentes. Para audio
        // en vivo en red local, optional es mucho más estable.
        self.session = MCSession(peer: myPeerID,
                                 securityIdentity: nil,
                                 encryptionPreference: .optional)
        self.advertiser = MCNearbyServiceAdvertiser(peer: myPeerID,
                                                    discoveryInfo: ["uid": Self.deviceUID],
                                                    serviceType: Self.serviceType)
        self.browser = MCNearbyServiceBrowser(peer: myPeerID,
                                              serviceType: Self.serviceType)
        super.init()

        session.delegate = self
        advertiser.delegate = self
        browser.delegate = self
    }

    // MARK: - Control

    /// ¿El escaneo (anunciarse + buscar) está activo? Consume batería/radio, así
    /// que se puede apagar cuando ya estás conectado.
    @Published private(set) var isScanning = false

    /// Arranca la sesión. En modo AUTOMÁTICO empieza a escanear de una vez; en
    /// MANUAL arranca SIN escanear (el usuario enciende el escaneo cuando quiere
    /// emparejar, como Bluetooth), para no gastar batería de fondo.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        if autoConnect { startDiscovery() }
        log.info(.bridge, "Multipeer listo como \"\(myPeerID.displayName)\" uid=\(Self.deviceUID.prefix(8)) (escaneo=\(autoConnect))")
    }

    /// Bandera síncrona del escaneo (la @Published se actualiza en main, después).
    private var scanActive = false

    /// Enciende el escaneo (anunciarse + buscar peers). Lo llama el botón de
    /// "Buscar dispositivos" en modo manual, o el arranque en automático.
    func startDiscovery() {
        guard isRunning, !scanActive else { return }
        scanActive = true
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()
        DispatchQueue.main.async {
            self.isScanning = true
            self.isAdvertising = true
            self.isBrowsing = true
            self.lastError = "—"
        }
        log.info(.bridge, "Multipeer: escaneo ON")
    }

    /// Apaga el escaneo (ahorra batería). La conexión ya establecida se mantiene;
    /// solo deja de buscar/anunciar nuevos.
    func stopDiscovery() {
        guard scanActive else { return }
        scanActive = false
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        DispatchQueue.main.async {
            self.isScanning = false
            self.isAdvertising = false
            self.isBrowsing = false
        }
        log.info(.bridge, "Multipeer: escaneo OFF (ahorro de batería)")
    }

    /// Al volver a primer plano: en automático el descubrimiento debe estar activo.
    /// Si no hay nadie conectado se reinicia el anuncio/búsqueda (iOS los puede
    /// haber suspendido en segundo plano) y se reevalúan los peers conocidos.
    func resumeDiscovery() {
        guard isRunning, autoConnect else { return }
        if !scanActive {
            startDiscovery()
        } else if connectedSnapshot.isEmpty {
            advertiser.stopAdvertisingPeer(); browser.stopBrowsingForPeers()
            advertiser.startAdvertisingPeer(); browser.startBrowsingForPeers()
            log.info(.bridge, "Multipeer: descubrimiento reiniciado al volver a primer plano")
        }
        DispatchQueue.main.async {
            for p in self.discoveredPeers where !self.connectedSnapshot.contains(p) && self.attemptWork[p] == nil {
                self.scheduleAttempt(p, after: 0)
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        scanActive = false
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        session.disconnect()
        connectedSnapshot = []
        inbound.clearAll()
        outboundLock.lock(); outbound.removeAll(); outboundLock.unlock()
        DispatchQueue.main.async {
            self.attemptWork.values.forEach { $0.cancel() }
            self.attemptWork.removeAll()
            self.failures.removeAll(); self.discoveredAt.removeAll(); self.inviteSentAt.removeAll()
            self.discoveredPeers.removeAll()
            self.connectedPeers.removeAll()
            self.state = .notConnected
            self.isScanning = false
            self.isAdvertising = false
            self.isBrowsing = false
        }
        log.info(.bridge, "Multipeer: detenido")
    }

    /// Invita a un peer descubierto a conectarse.
    func invite(_ peer: MCPeerID, context: Data? = nil) {
        let n = (failures[peer] ?? 0) + 1
        log.info(.bridge, "Multipeer: invitación enviada a \(peer.displayName) (intento \(n), timeout \(Int(MultipeerInvitePolicy.invitationTimeout)) s)")
        addEvent("Invitando a \(peer.displayName)")
        setOutbound(peer, true)
        inviteSentAt[peer] = Date()
        DispatchQueue.main.async { self.state = .connecting }
        browser.invitePeer(peer, to: session, withContext: context, timeout: MultipeerInvitePolicy.invitationTimeout)
    }

    /// ¿Me toca invitar a este peer según el desempate?
    private func iShouldInvite(_ peerID: MCPeerID) -> Bool {
        Self.shouldInvite(myName: myPeerID.displayName, otherName: peerID.displayName, otherUID: uid(for: peerID))
    }

    /// Programa el siguiente intento de invitar a `peerID` (sustituye al pendiente).
    /// Se cancela al conectar o al perder el peer. Solo en el hilo principal.
    private func scheduleAttempt(_ peerID: MCPeerID, after delay: TimeInterval) {
        attemptWork[peerID]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.attempt(peerID) }
        attemptWork[peerID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attempt(_ peerID: MCPeerID) {
        attemptWork[peerID] = nil
        guard isRunning, autoConnect, discoveredPeers.contains(peerID) else { return }
        guard !connectedSnapshot.contains(peerID) else { return }
        guard connectedSnapshot.count < Self.maxPeers else { return }
        // Una invitación nuestra que ya no responde (expiró): se da por fallida.
        if isOutbound(peerID) {
            setOutbound(peerID, false)
            noteFailure(peerID, reason: "timeout")
        }
        // El otro ya nos está invitando: dejarle terminar, revisar en 2 s.
        if inbound.isRecent(peerID) {
            log.info(.bridge, "Multipeer: \(peerID.displayName) nos está invitando, espero")
            scheduleAttempt(peerID, after: 2)
            return
        }
        if !iShouldInvite(peerID) {
            // Respaldo del que espera: solo si el otro lleva ≥ 24 s sin invitarnos.
            let since = inbound.lastSeen(peerID).map { Date().timeIntervalSince($0) }
            guard MultipeerInvitePolicy.waiterMayBackupInvite(secondsSinceLastInbound: since, inboundRecent: false) else {
                log.info(.bridge, "Multipeer: respaldo de \(peerID.displayName) aplazado (última invitación suya hace \(String(format: "%.1f", since ?? 0)) s), espero")
                scheduleAttempt(peerID, after: 2)
                return
            }
            log.info(.bridge, "Multipeer: respaldo del que espera, invito a \(peerID.displayName)")
        }
        invite(peerID)
        // Red de seguridad sin depender de didChange(.notConnected).
        scheduleAttempt(peerID, after: MultipeerInvitePolicy.invitationTimeout + MultipeerInvitePolicy.safetyMargin)
    }

    private func noteFailure(_ peerID: MCPeerID, reason: String) {
        failures[peerID, default: 0] += 1
        let elapsed = inviteSentAt[peerID].map { Date().timeIntervalSince($0) } ?? 0
        log.warning(.bridge, "Multipeer: invitación a \(peerID.displayName) falló (\(reason)) tras \(String(format: "%.1f", elapsed)) s, fallos=\(failures[peerID] ?? 0)")
    }

    /// Tras un fallo (didChange(.notConnected)): reintento con backoff 1/2/4/5 s.
    private func scheduleRetry(after peerID: MCPeerID) {
        guard isRunning, autoConnect, discoveredPeers.contains(peerID),
              !connectedSnapshot.contains(peerID) else { return }
        let n = max(1, failures[peerID] ?? 1)
        let delay = MultipeerInvitePolicy.retryDelay(afterFailures: n, iInvite: iShouldInvite(peerID))
        log.info(.bridge, "Multipeer: reintento con \(peerID.displayName) en \(delay) s")
        scheduleAttempt(peerID, after: delay)
    }

    // MARK: - Envío de audio

    /// Envía datos de audio a los peers conectados.
    ///
    /// El audio se envía con `.unreliable` (ver el cuerpo): un paquete tardío o
    /// perdido se descarta, no se reintenta.
    func sendAudio(_ data: Data) {
        // La hebra llamante (captura) nunca toca MCSession: solo lee la copia de
        // peers y encola. Con demasiados envíos pendientes se descarta (audio en vivo).
        let peers = connectedSnapshot
        guard !peers.isEmpty else { return }
        pendingLock.lock()
        guard pendingSends < Self.maxPendingSends else { pendingLock.unlock(); return }
        pendingSends += 1
        pendingLock.unlock()
        sendQueue.async { [weak self] in
            guard let self else { return }
            defer { self.pendingLock.lock(); self.pendingSends -= 1; self.pendingLock.unlock() }
            // .unreliable para audio en vivo: NO satura el canal (a diferencia de
            // .reliable con muchos paquetes/segundo, que provoca desconexiones).
            // En audio es mejor perder un paquete ocasional que romper la conexión.
            let t0 = Date()
            do {
                try self.session.send(data, toPeers: peers, with: .unreliable)
            } catch {
                self.log.error(.bridge, "Multipeer: error al enviar audio: \(error.localizedDescription)")
            }
            let ms = Date().timeIntervalSince(t0) * 1000
            if ms > Self.slowCallMs {
                self.pendingLock.lock(); let pend = self.pendingSends; self.pendingLock.unlock()
                self.log.warning(.bridge, "Multipeer: session.send tardó \(Int(ms)) ms (peers=\(peers.count), pendientes=\(pend))")
            }
        }
    }
}

// MARK: - MCSessionDelegate

extension PeerBridgeSession: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        // Copia para main/captura antes del hop: nadie más toca session.connectedPeers.
        let snapshot = session.connectedPeers
        connectedSnapshot = snapshot
        let callbackAt = Date()
        DispatchQueue.main.async {
            let hopMs = Int(Date().timeIntervalSince(callbackAt) * 1000)
            self.log.info(.bridge, "Multipeer: didChange(\(state.rawValue)) con \(peerID.displayName) entregado a main tras \(hopMs) ms")
            self.connectedPeers = snapshot
            switch state {
            case .connected:
                self.state = .connected
                self.attemptWork[peerID]?.cancel(); self.attemptWork[peerID] = nil
                self.failures[peerID] = nil
                self.setOutbound(peerID, false)
                self.inbound.clear(peerID)
                let secs = self.discoveredAt[peerID].map { Date().timeIntervalSince($0) }
                self.log.info(.bridge, "Multipeer: conectado con \(peerID.displayName)" +
                              (secs.map { " (\(String(format: "%.1f", $0)) s desde que se descubrió)" } ?? ""))
                if let secs { MultipeerMetrics.shared.record(peer: peerID.displayName, seconds: secs) }
                self.addEvent("✅ Conectado con \(peerID.displayName)")
            case .connecting:
                self.state = .connecting
                self.log.info(.bridge, "Multipeer: conectando con \(peerID.displayName)")
                self.addEvent("Conectando con \(peerID.displayName)…")
            case .notConnected:
                self.state = snapshot.isEmpty ? .notConnected : .connected
                self.log.warning(.bridge, "Multipeer: \(peerID.displayName) desconectado")
                self.addEvent("❌ Desconectado \(peerID.displayName)")
                // Una invitación fallida (nuestra o entrante) ya no debe bloquear la propia.
                self.inbound.clear(peerID)
                if self.isOutbound(peerID) {
                    self.setOutbound(peerID, false)
                    self.noteFailure(peerID, reason: "notConnected")
                }
                self.scheduleRetry(after: peerID)
            @unknown default:
                break
            }
            self.notifyTransportState()
        }
    }

    /// Notifica el estado y los peers a los callbacks de AudioTransport.
    private func notifyTransportState() {
        let ts: TransportState
        switch state {
        case .connected: ts = .connected
        case .connecting: ts = .connecting
        case .notConnected: ts = .notConnected
        }
        onStateChange?(ts)
        let discovered = discoveredPeers.map { TransportPeer(id: $0.displayName, name: $0.displayName) }
        let connected = connectedPeers.map { TransportPeer(id: $0.displayName, name: $0.displayName) }
        onPeersChange?(discovered, connected)
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        // Llega en hilo de fondo; lo pasamos directo al reproductor de audio.
        onAudioData?(data, peerID.displayName)
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

// MARK: - MCNearbyServiceAdvertiserDelegate

extension PeerBridgeSession: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                    didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        // Invitación cruzada (a ese peer ya le invitamos): gana la del UID menor. Si
        // soy el UID menor y mi invitación sigue en curso, rechazo la entrante; el UID
        // mayor acepta siempre. Sin UID del otro se acepta. Con el grupo lleno y sin
        // invitación nuestra en curso se rechaza.
        let crossed = isOutbound(peerID)
        let snapshot = connectedSnapshot
        if snapshot.count >= Self.maxPeers && !crossed
            && !snapshot.contains(peerID) {
            log.warning(.bridge, "Multipeer: invitación de \(peerID.displayName) rechazada (grupo lleno)")
            addEvent("Grupo lleno, rechazado \(peerID.displayName)")
            invitationHandler(false, nil)
            return
        }
        let otherUID = uid(for: peerID)
        let accept = MultipeerInvitePolicy.shouldAcceptIncoming(
            myUID: Self.deviceUID, otherUID: otherUID, myName: myPeerID.displayName,
            otherName: peerID.displayName, haveOutboundInFlight: crossed)
        let uids = "mi uid \(Self.deviceUID.prefix(8)) / suyo \(otherUID.map { String($0.prefix(8)) } ?? "nil")"
        if !accept {
            log.info(.bridge, "Multipeer: invitación de \(peerID.displayName) cruzada: rechazo (\(uids), gana la del UID menor)")
            addEvent("Cruce con \(peerID.displayName): rechazo")
            inbound.note(peerID)
            let t0 = Date()
            invitationHandler(false, nil)
            logHandlerDuration(t0, peerID, accepted: false)
            return
        }
        log.info(.bridge, "Multipeer: invitación recibida de \(peerID.displayName)\(crossed ? " cruzada: acepto (\(uids))" : ""), aceptada")
        addEvent("Invitación recibida de \(peerID.displayName)")
        inbound.note(peerID)
        // Pickup en el contexto: "X quiere conectarse". La invitación ya es la
        // conexión de vuelta (se acepta aunque el auto-conectar esté apagado).
        if let context, let p = VoiceChannel.parsePickup(context) {
            onPickup?(p.sender)
        }
        DispatchQueue.main.async { self.state = .connecting }
        let t0 = Date()
        invitationHandler(true, session)
        logHandlerDuration(t0, peerID, accepted: true)
    }

    private func logHandlerDuration(_ t0: Date, _ peerID: MCPeerID, accepted: Bool) {
        let ms = Date().timeIntervalSince(t0) * 1000
        let text = "Multipeer: invitationHandler(\(accepted ? "acepto" : "rechazo")) de \(peerID.displayName) tardó \(Int(ms)) ms"
        if ms > Self.slowCallMs { log.warning(.bridge, text) } else { log.info(.bridge, text) }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                    didNotStartAdvertisingPeer error: Error) {
        log.error(.bridge, "Multipeer: fallo al anunciar: \(error.localizedDescription)")
        DispatchQueue.main.async {
            self.isAdvertising = false
            self.lastError = "Anuncio: \(error.localizedDescription)"
        }
    }
}

// MARK: - MCNearbyServiceBrowserDelegate

extension PeerBridgeSession: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser,
                 foundPeer peerID: MCPeerID,
                 withDiscoveryInfo info: [String: String]?) {
        // Ignorar nuestro propio anuncio, si Multipeer lo entrega.
        guard peerID.displayName != myPeerID.displayName else { return }
        let uid = info?["uid"]
        DispatchQueue.main.async {
            if let uid { self.setUID(uid, for: peerID) }
            if !self.discoveredPeers.contains(peerID) { self.discoveredPeers.append(peerID) }
            if self.discoveredAt[peerID] == nil { self.discoveredAt[peerID] = Date() }
            let iInvite = self.iShouldInvite(peerID)
            self.log.info(.bridge, "Multipeer: peer encontrado \(peerID.displayName) uid=\(uid.map { String($0.prefix(8)) } ?? "nil") " +
                          "(yo uid=\(Self.deviceUID.prefix(8))) → \(self.autoConnect ? (iInvite ? "invito yo" : "espero invitación") : "manual")")
            self.addEvent("Encontrado \(peerID.displayName)")
            // Modo MANUAL: no conectar solo; queda en la lista para elegirlo.
            guard self.autoConnect else {
                self.addEvent("Manual: toca \(peerID.displayName) para conectar")
                return
            }
            guard !self.connectedSnapshot.contains(peerID) else { return }
            guard self.connectedSnapshot.count < Self.maxPeers else {
                self.addEvent("Grupo lleno, no invito a \(peerID.displayName)")
                return
            }
            // El que invita lo hace ya; el que espera revisa a los 3 s y, si no
            // llegó invitación ni conexión, invita él (respaldo).
            self.failures[peerID] = 0
            self.scheduleAttempt(peerID, after: MultipeerInvitePolicy.firstAttemptDelay(iInvite: iInvite))
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async {
            self.discoveredPeers.removeAll { $0 == peerID }
            self.attemptWork[peerID]?.cancel(); self.attemptWork[peerID] = nil
            self.discoveredAt[peerID] = nil
            self.failures[peerID] = nil
        }
        log.warning(.bridge, "Multipeer: peer perdido \(peerID.displayName)")
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        log.error(.bridge, "Multipeer: fallo al buscar: \(error.localizedDescription)")
        DispatchQueue.main.async {
            self.isBrowsing = false
            self.lastError = "Búsqueda: \(error.localizedDescription)"
        }
    }
}


// MARK: - AudioTransport

extension PeerBridgeSession: AudioTransport {
    var mode: TransportMode { .apple }
    var localName: String { myPeerID.displayName }
}
