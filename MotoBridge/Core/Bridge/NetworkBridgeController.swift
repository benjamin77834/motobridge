import Foundation
import AVFoundation
import AudioToolbox
import Combine
import MediaPlayer
import MultipeerConnectivity
import UIKit
import UserNotifications

/// Une la captura/reproducción de audio (AudioIO) con el transporte de red
/// (PeerBridgeSession). Es el "bridge por red" real: cada dispositivo captura
/// su micrófono y reproduce lo que llega del otro.
///
/// Este es el prototipo de la Alternativa A del FEASIBILITY_REPORT, validado
/// hoy entre iPhone y iPad; en moto, cada teléfono se conectaría a su intercom.
/// Qué hacer con el audio al apagar el modo walkie (decisión pura, probada en AudioBridgeTests).
struct WalkieExitPlan: Equatable {
    /// Volver a intercom: sesión de cascos y micrófono abierto (`setTransmitting(true)`).
    let reopenMic: Bool
    /// Reiniciar el engine (sigue ligado a la ruta del altavoz) en vez de solo arrancarlo.
    let restartEngine: Bool
    static func decide(outputTarget: NetworkBridgeController.OutputTarget, engineRunning: Bool) -> WalkieExitPlan {
        outputTarget == .speakers
            ? WalkieExitPlan(reopenMic: false, restartEngine: false)
            : WalkieExitPlan(reopenMic: true, restartEngine: engineRunning)
    }
}

/// Configuración de la sesión de audio al abrir el intercom con cascos (decisión pura, probada en AudioBridgeTests).
/// El log de build 31 mostró que con AirPods el modo .videoChat deja el micrófono en nivel 0.000; el camino que
/// funcionaba (salir de walkie) usaba .voiceChat y fijaba la entrada HFP. Por eso los cascos premium usan lo mismo.
struct IntercomSessionPlan: Equatable {
    let mode: AVAudioSession.Mode
    /// Fijar el puerto Bluetooth HFP como entrada preferida tras activar la sesión.
    let forceHFPInput: Bool
    static func decide(premiumHeadset: Bool) -> IntercomSessionPlan {
        IntercomSessionPlan(mode: .voiceChat, forceHFPInput: true)
    }
}
/// Mide cuánto tarda el hilo principal en responder a un ping lanzado desde una cola
/// de fondo. Avisa si el retraso supera `threshold` y registra cuándo se recuperó.
/// Sirve para distinguir un congelamiento de main de uno de MultipeerConnectivity.
final class MainThreadWatchdog {
    private let interval: TimeInterval
    private let threshold: TimeInterval
    private let queue = DispatchQueue(label: "motobridge.main-watchdog", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var pingSentAt: Date?
    private var reported = false
    /// Cuántos avisos de bloqueo se han registrado (para pruebas).
    private(set) var blockedReports = 0

    init(interval: TimeInterval = 0.5, threshold: TimeInterval = 1.0) {
        self.interval = interval
        self.threshold = threshold
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        pingSentAt = nil; reported = false
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        timer?.cancel(); timer = nil
        pingSentAt = nil; reported = false
    }

    private func tick() {
        lock.lock()
        guard timer != nil else { lock.unlock(); return }
        if let sent = pingSentAt {
            let ms = Int(Date().timeIntervalSince(sent) * 1000)
            let warn = Date().timeIntervalSince(sent) > threshold
            if warn { reported = true; blockedReports += 1 }
            lock.unlock()
            if warn { Logger.shared.warning(.bridge, "Hilo principal bloqueado \(ms) ms") }
            return
        }
        let sent = Date()
        pingSentAt = sent
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let was = self.reported
            if self.pingSentAt == sent { self.pingSentAt = nil; self.reported = false }
            self.lock.unlock()
            if was {
                let ms = Int(Date().timeIntervalSince(sent) * 1000)
                Logger.shared.info(.bridge, "Hilo principal se recuperó tras \(ms) ms")
            }
        }
    }
}

final class NetworkBridgeController: ObservableObject {

    /// Instancia compartida, para que los App Intents (Siri) puedan controlar
    /// el bridge sin depender de la vista SwiftUI.
    static let shared = NetworkBridgeController()

    private(set) var peer = PeerBridgeSession()   // transporte Apple (Multipeer)
    let audioIO = AudioIO()   // internal para pruebas (UIPublishRateTests)
    private let audioSession = AVAudioSession.sharedInstance()
    private let log = Logger.shared
    private var cancellables = Set<AnyCancellable>()

    /// Transporte activo (según el modo). En modo gateway es el Multipeer.
    private var transport: AudioTransport

    /// Segundo transporte, SOLO en modo gateway: el Universal (Android/WiFi).
    /// En gateway corren los dos a la vez y este objeto traduce entre ambos.
    private var gatewayTransport: AudioTransport?
    /// Antibucle del puente Auto: descarta eco/duplicados/presencia propia y decide si reenviar.
    private(set) lazy var bridgePolicy = BridgeRelayPolicy(localName: { [weak self] in self?.localName ?? "" },
                                                           localOriginId: { [weak self] in self?.mesh.localOriginId ?? 0 })
    private let heartbeatLog = HeartbeatLogAggregator()
    /// Nombres de los vecinos conectados por cada transporte (id → nombre), bajo lock: se leen en hilos de red.
    private let bridgeNamesLock = NSLock()
    private var primaryNeighborNames: [String: String] = [:]
    private var gatewayNeighborNames: [String: String] = [:]
    /// Transporte por internet (relay). Independiente del modo; corre en paralelo.
    private var internetTransport: InternetTransport?

    /// Modo de transporte. No se puede cambiar mientras el bridge corre.
    /// Por defecto Auto (.gateway): corre Apple + Universal a la vez, así conecta
    /// con cualquiera sin que el usuario tenga que elegir el canal correcto.
    @Published private(set) var mode: TransportMode = TransportMode(rawValue: UserDefaults.standard.string(forKey: "transportMode") ?? "") ?? .gateway

    /// Vigila que el hilo principal no se congele mientras el bridge corre.
    let mainWatchdog = MainThreadWatchdog()
    @Published private(set) var isRunning = false
    /// true tras pulsar "Apagar" (todo detenido y liberado); vuelve a false al iniciar el bridge. Nada lo reinicia solo.
    @Published private(set) var isShutDown = false
    @Published private(set) var isTransmitting = false
    @Published private(set) var packetsSent = 0
    @Published private(set) var packetsReceived = 0
    /// Paquetes de audio entrantes descartados (jitter buffer lleno o engine parado).
    @Published private(set) var packetsDropped = 0
    /// El permiso de micrófono está denegado: no se puede transmitir voz.
    @Published private(set) var micPermissionDenied = false

    // Estado genérico del transporte (para la UI, agnóstico del modo).
    @Published private(set) var state: TransportState = .notConnected
    @Published private(set) var discoveredPeers: [TransportPeer] = []
    @Published private(set) var connectedPeers: [TransportPeer] = []
    @Published private(set) var events: [String] = []
    @Published private(set) var localName: String = ""
    /// Muestra la pregunta "¿Cuál es tu nombre?" (primer arranque).
    @Published var showNamePrompt = false
    /// El nombre efectivo cambió con el bridge en marcha; se aplica al detenerlo.
    private var namePendingApply = false

    // Estado POR CANAL para el modo Auto (los dos a la vez). La UI resalta el
    // que esté conectando. Apple = Multipeer (iPhone↔iPhone); Universal = WiFi
    // (iPhone↔Android y también iPhone↔iPhone como respaldo).
    @Published private(set) var applePeerCount = 0
    @Published private(set) var universalPeerCount = 0

    /// Modo de conexión entre iPhones (canal Apple/Multipeer):
    /// true = automático (se conecta solo), false = manual (eliges a quién).
    @Published var peerAutoConnect: Bool = (UserDefaults.standard.object(forKey: "peerAutoConnect") as? Bool) ?? true {
        didSet { peer.autoConnect = peerAutoConnect }
    }

    /// Conecta manualmente a un iPhone descubierto (modo manual), por nombre.
    /// Además de conectar, manda un "pickup" ("X quiere conectarse") por el canal
    /// disponible: contexto de la invitación en Multipeer y/o paquete UDP en
    /// Universal. El otro lado lo anuncia con un timbre suave y conecta de vuelta.
    func connectToPeer(named name: String) {
        let target = NetworkBridgeController.idFor(name: name)
        let plain = VoiceChannel.wrapPickup(from: localName, to: target)
        peer.connectManually(toName: name, pickup: plain)
        let udp = meshEnabled ? mesh.wrapOutgoing(plain) : plain
        for t in [transport, gatewayTransport] {
            (t as? LocalNetworkTransport)?.connectManually(toName: name, pickup: udp)
        }
    }

    // MARK: - Pickup y timbre de conexión

    /// ¿Es un pickup sin envoltura de malla? Va dirigido a un solo dispositivo, así
    /// que no se reenvía entre transportes del puente.
    private static func isPickup(_ data: Data) -> Bool { BridgeRelayPolicy.isPickup(data) }
    /// Consulta la política del puente (solo en modo Auto). Registra la tormenta si se descarta.
    private func bridgeVerdict(_ data: Data, neighborId: String, fromPrimary: Bool) -> BridgeRelayPolicy.Verdict {
        guard gatewayTransport != nil else { return .deliverAndForward }
        bridgeNamesLock.lock()
        let mine = fromPrimary ? primaryNeighborNames : gatewayNeighborNames
        let other = fromPrimary ? gatewayNeighborNames : primaryNeighborNames
        bridgeNamesLock.unlock()
        let v = bridgePolicy.inbound(data, senderName: mine[neighborId] ?? neighborId, otherSideNames: Set(other.values),
                                     link: fromPrimary ? .primary : .gateway)
        if v == .drop, let alert = heartbeatLog.noteDropped(at: ProcessInfo.processInfo.systemUptime) {
            log.warning(.bridge, alert)
        }
        return v
    }

    /// Aviso visible "X quiere conectarse" (se borra solo a los pocos segundos).
    @Published private(set) var pickupNotice: String?
    private var lastPickup: [String: Date] = [:]
    private var chimePlayer: AVAudioPlayer?
    private var pickupClearWork: DispatchWorkItem?

    /// Timbre sintetizado, muy suave y breve. Usa AVAudioPlayer sobre la sesión
    /// ya activa (no cambia categoría ni toca el micrófono) y solo suena con el
    /// bridge en marcha, así sale por la misma ruta que el intercom.
    private func playChime(_ kind: ChimeSynth.Kind) {
        guard isRunning else { return }
        DispatchQueue.main.async {
            guard let player = try? AVAudioPlayer(data: ChimeSynth.wav(kind)) else { return }
            player.volume = 0.3
            player.prepareToPlay()
            player.play()
            self.chimePlayer = player
        }
    }

    /// Pickup recibido (por Multipeer o UDP): aviso discreto. La conexión de
    /// vuelta ya la hace la propia sesión (acepta la invitación / responde por la
    /// misma conexión UDP). Se ignoran repetidos del mismo emisor (llega por 2 canales).
    private func handlePickup(from name: String) {
        DispatchQueue.main.async {
            let now = Date()
            if let t = self.lastPickup[name], now.timeIntervalSince(t) < 8 { return }
            self.lastPickup[name] = now
            self.log.info(.bridge, "Pickup de \(name)")
            self.pickupNotice = "\(name) quiere conectarse"
            self.playChime(.pickup)
            let content = UNMutableNotificationContent()
            content.title = "Mono Bridge"
            content.body = "\(name) quiere conectarse"
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            self.pickupClearWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.pickupNotice = nil }
            self.pickupClearWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
        }
    }

    /// ¿El escaneo de dispositivos está activo? (consume batería/radio). Espejo
    /// del peer para que la UI reaccione.
    @Published private(set) var isScanning = false

    /// Enciende/apaga el escaneo de dispositivos cercanos (botón Buscar).
    func toggleScan() {
        if peer.isScanning { peer.stopDiscovery() } else { peer.startDiscovery() }
        isScanning = peer.isScanning
    }

    /// Nombre del rider (cómo te ven los demás). Se guarda y se aplica antes de
    /// conectar. Cambiarlo solo tiene efecto con el bridge detenido.
    @Published var riderName: String = UserDefaults.standard.string(forKey: "riderName") ?? ""

    /// Ganancia digital del micrófono (1.0–6.0). Sube el volumen de tu voz.
    @Published var micGain: Float = 3.0 {
        didSet { audioIO.captureGain = micGain; saveActiveHeadsetProfile() }
    }

    /// Ganancia de salida (1.0–6.0). Sube el volumen de lo que escuchas,
    /// útil para salidas "bajas" como las Ray-Ban Meta.
    @Published var speakerGain: Float = 1.0 {
        didSet { audioIO.outputGain = speakerGain; saveActiveHeadsetProfile() }
    }

    /// Umbral del noise gate (0.0–0.1). Más alto = corta más ruido de fondo
    /// (música, calle) cuando no hablas. Filtra la voz de la música ambiente.
    @Published var noiseGate: Float = 0.015 {
        didSet { audioIO.gateThreshold = noiseGate; saveActiveHeadsetProfile() }
    }
    /// Realce de voz (paso-banda, presencia, gate). Se recuerda por audífono.
    @Published var voiceEnhancement: Bool = true {
        didSet { audioIO.voiceEnhancementEnabled = voiceEnhancement; saveActiveHeadsetProfile() }
    }
    // MARK: Perfil por audífono
    private let headsetProfiles = HeadsetProfileStore()
    /// Clave del audífono activo (nil = micrófono/altavoz del teléfono, sin perfil).
    private var activeHeadsetKey: String?
    /// Valores por defecto del audífono activo (según calidad), para restablecer.
    private var headsetDefaults = HeadsetProfile(speakerGain: 1.0, gateThreshold: 0.012, voiceEnhancement: true, micGain: 3.0)
    /// true mientras la app (no el usuario) cambia los valores: no se guardan.
    private var applyingHeadsetProfile = false
    @Published private(set) var activeHeadsetName: String = ""
    @Published private(set) var activeHeadsetHasProfile: Bool = false
    private func saveActiveHeadsetProfile() {
        guard !applyingHeadsetProfile, let key = activeHeadsetKey else { return }
        headsetProfiles.save(HeadsetProfile(speakerGain: speakerGain, gateThreshold: noiseGate,
                                            voiceEnhancement: voiceEnhancement, micGain: micGain), for: key)
        activeHeadsetHasProfile = true
    }
    private func setHeadsetValues(_ p: HeadsetProfile) {
        applyingHeadsetProfile = true
        speakerGain = p.speakerGain
        noiseGate = p.gateThreshold
        voiceEnhancement = p.voiceEnhancement
        micGain = p.micGain
        applyingHeadsetProfile = false
    }
    /// Borra el perfil guardado del audífono activo y vuelve a sus valores por defecto.
    func resetActiveHeadsetProfile() {
        guard let key = activeHeadsetKey else { return }
        headsetProfiles.remove(key)
        activeHeadsetHasProfile = false
        setHeadsetValues(headsetDefaults)
    }
    /// Aplica el perfil del audífono activo (o los valores por defecto la primera
    /// vez que se ve). Debe llamarse en el hilo principal.
    private func applyHeadsetProfile(key: String?, name: String, defaults: HeadsetProfile) {
        let changed = key != activeHeadsetKey
        activeHeadsetKey = key
        activeHeadsetName = key == nil ? "" : name
        headsetDefaults = defaults
        guard let key else { activeHeadsetHasProfile = false; return }
        if let saved = headsetProfiles.profile(for: key) {
            activeHeadsetHasProfile = true
            setHeadsetValues(saved)
        } else {
            activeHeadsetHasProfile = false
            if changed { setHeadsetValues(defaults) }
        }
    }

    /// Códec del audio que ENVÍO (PCM por defecto, persistido). El receptor decodifica según el primer byte
    /// de cada paquete (0x00 PCM, 0x01 Opus, 0x02 ADPCM), así que cada emisor puede elegir distinto.
    /// Si el codificador falla, el bloque se descarta (no se envía PCM marcado con otro códec).
    /// Las apps anteriores a ADPCM no entienden 0x02 (PROTOCOL.md).
    @Published var audioCodec: AudioCodecChoice =
        AudioCodecChoice(rawValue: UserDefaults.standard.string(forKey: "audioCodec") ?? "") ?? .pcm {
        didSet {
            UserDefaults.standard.set(audioCodec.rawValue, forKey: "audioCodec")
            audioIO.codecChoice = audioCodec
        }
    }
    /// Ahorro de datos: solo enviar audio cuando hablas (VAD con pre-roll 200 ms y hangover 800 ms). Activado por
    /// defecto. No aplica en modo walkie. Siempre sigue conectado y recibiendo (modo escucha).
    @Published var dataSaver: Bool = (UserDefaults.standard.object(forKey: "dataSaver") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(dataSaver, forKey: "dataSaver")
            applyDataSaver()
        }
    }
    /// true mientras mi voz se está enviando (voz detectada + hangover). Con el ahorro apagado: mic abierto.
    @Published private(set) var voiceTransmitting = false
    /// "Escucha profunda": 5 min sin voz de nadie (presencia por internet cada 8 s).
    @Published private(set) var deepListening = false
    /// Audio enviado/recibido en esta sesión (bytes de aplicación, sin cabeceras IP/UDP; sin presencia).
    @Published private(set) var sessionAudioBytesSent: Int = 0
    @Published private(set) var sessionAudioBytesReceived: Int = 0
    private let sessionBytesLock = NSLock()
    private var sessionSentRaw = 0, sessionReceivedRaw = 0
    private let listenMode = ListenMode()
    private var lastInternetPresenceAt = Date.distantPast
    private func applyDataSaver() {
        audioIO.dataSaverEnabled = dataSaver && !walkieMode
        if !dataSaver { deepListening = false; pathSelector.deepListen = false }
    }
    /// Recalcula escucha profunda (solo con el ahorro activo) y la aplica al selector de camino.
    private func refreshDeepListen() {
        let deep = dataSaver && !walkieMode && listenMode.isDeep
        pathSelector.deepListen = deep
        if deepListening != deep {
            DispatchQueue.main.async { self.deepListening = deep }
            if !deep { lastInternetPresenceAt = .distantPast }   // al salir, la presencia vuelve a 2 s ya
        }
    }

    /// Al conectar un rider, abrir el micrófono automáticamente (modo intercom).
    @Published var autoIntercom: Bool = true

    /// Vibrar al conectar un rider (UserDefaults, activo por defecto).
    @Published var vibrateOnConnect: Bool = (UserDefaults.standard.object(forKey: "vibrateOnConnect") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(vibrateOnConnect, forKey: "vibrateOnConnect") }
    }
    private var lastVibrateByRider: [String: Date] = [:]

    /// Vibración corta al conectar un rider. No toca la sesión de audio ni el micrófono.
    /// Una vez por rider: ignora reconexiones del mismo rider en menos de 10 s.
    private func vibrateForRider(_ rider: String) {
        guard vibrateOnConnect else { return }
        let now = Date()
        if let last = lastVibrateByRider[rider], now.timeIntervalSince(last) < 10 { return }
        lastVibrateByRider[rider] = now
        // Háptico de UIKit (app activa) + respaldo por vibración del sistema
        // (segundo plano / pantalla bloqueada).
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }

    /// Nombres de riders ya conectados (para notificar solo los nuevos).
    private var localPeerNames = Set<String>()
    private var internetPeerNames = Set<String>()
    private var knownPeerNames: Set<String> { localPeerNames.union(internetPeerNames) }

    // MARK: - Internet (relay)
    /// "Conectar por internet": apagado por defecto. Sin cifrado de extremo a extremo.
    @Published var internetEnabled: Bool = (UserDefaults.standard.object(forKey: "internetEnabled") as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(internetEnabled, forKey: "internetEnabled")
            applyInternetTransport()
        }
    }
    @Published var internetServer: String = InternetEndpoint.migratedSaved(UserDefaults.standard.string(forKey: "internetServer") ?? "") {
        didSet {
            UserDefaults.standard.set(internetServer, forKey: "internetServer")
            scheduleInternetApply()
        }
    }
    @Published var internetGroupCode: String = UserDefaults.standard.string(forKey: "internetGroupCode") ?? "" {
        didSet {
            let c = InternetEndpoint.extractCode(internetGroupCode)
            if c != internetGroupCode { internetGroupCode = c; return }
            UserDefaults.standard.set(internetGroupCode, forKey: "internetGroupCode")
            scheduleInternetApply()
        }
    }
    @Published private(set) var internetState: TransportState = .notConnected
    @Published private(set) var internetLatencyMs: Int?
    @Published private(set) var internetPeers: [TransportPeer] = []
    /// Paquetes de internet descartados porque ese rider se oye por la red local (regla R).
    @Published private(set) var internetDuplicatesDropped: Int = 0
    /// Audio recibido por rider y camino (local / internet) y duplicados descartados.
    struct RiderAudioStats: Identifiable, Equatable {
        let name: String
        let local: Int, internet: Int, duplicates: Int
        var id: String { name }
    }
    @Published private(set) var riderAudioStats: [RiderAudioStats] = []
    /// Diagnóstico de códec por rider (recibido) y de envío, para confirmar en campo el reporte "no funciona la compresión".
    struct RiderCodecStats: Identifiable, Equatable {
        let name: String
        let codec: String
        let decoded: Int, failed: Int, unknown: Int
        var id: String { name }
    }
    @Published private(set) var riderCodecStats: [RiderCodecStats] = []
    @Published private(set) var sentCodecText: String = ""
    /// Riders que mandan un códec que este teléfono no entiende (probable versión vieja o futura).
    @Published private(set) var unknownCodecRiders: [String] = []
    private var neighborNames: [String: String] = [:]
    static func codecName(_ id: UInt8) -> String {
        switch AudioCodecId(rawValue: id) {
        case .pcm: return "PCM"
        case .opus: return "Opus"
        case .adpcm: return "ADPCM"
        case nil: return String(format: "desconocido 0x%02X", id)
        }
    }
    @Published private(set) var internetStatusText: String = ""
    private var internetCodeInvalid = false
    private var internetApplyWork: DispatchWorkItem?
    /// Orígenes oídos por la red local (regla R: la malla local gana).
    /// Camino por rider (Cerca / Internet) con histéresis; decide si sale audio por internet.
    private let pathSelector = InternetPathSelector()
    /// Riders que el relay reporta en el grupo (sin mí). Se lee desde hilos de audio.
    private var internetRosterCount = 0
    /// Origen (ID= de la presencia) por nombre de rider. Solo en main.
    private var riderOrigins: [String: UInt32] = [:]
    /// Datos usados por internet en esta sesión (con cabeceras IP/UDP estimadas).
    @Published private(set) var internetBytesSent: Int = 0
    @Published private(set) var internetBytesReceived: Int = 0
    private var internetUsageBase: (sent: Int, received: Int) = (0, 0)
    private var internetNeighborIds = Set<String>()
    private let internetNeighborLock = NSLock()

    /// Cambios de texto en Ajustes: esperar a que el usuario termine de escribir
    /// para no registrar con un código a medias (el relay limita los REGISTER).
    private func scheduleInternetApply() {
        internetApplyWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.applyInternetTransport() }
        internetApplyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func applyInternetTransport() {
        internetApplyWork?.cancel()
        if let old = internetTransport {
            let u = old.dataUsage
            internetUsageBase.sent += u.sent
            internetUsageBase.received += u.received
        }
        internetTransport?.stop()
        internetTransport = nil
        internetCodeInvalid = false
        internetState = .notConnected
        internetLatencyMs = nil
        internetPeers = []
        internetPeerNames = []
        setInternetNeighborIds([])
        pathSelector.removeAll()
        setInternetRosterCount(0)
        let code = internetGroupCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if internetEnabled, let ep = InternetEndpoint.resolve(internetServer), !code.isEmpty {
            let t = InternetTransport(host: ep.host, port: ep.port, group: code,
                                      originId: mesh.localOriginId)
            wireInternetTransport(t)
            internetTransport = t
            if isRunning { t.start() }
        }
        refreshInternetStatus()
    }

    private func refreshInternetStatus() {
        guard internetEnabled else { internetStatusText = ""; return }
        if internetTransport == nil {
            internetStatusText = "Internet: falta servidor (host:puerto) o código"
        } else if internetCodeInvalid {
            internetStatusText = "Internet: Código no válido"
        } else if !isRunning {
            internetStatusText = "Internet: se conecta al iniciar el bridge"
        } else {
            switch internetState {
            case .connected:
                var t = "Internet: Conectado"
                if let ms = internetLatencyMs { t += " · \(ms) ms" }
                t += " · \(internetPeers.count) rider\(internetPeers.count == 1 ? "" : "s")"
                internetStatusText = t
            case .connecting: internetStatusText = "Internet: Conectando…"
            case .notConnected: internetStatusText = "Internet: Sin conexión"
            }
        }
    }

    /// Voz (grupo, privado, alarma, subgrupo) o audio crudo sin cabecera de canal.
    static func isVoiceFrame(_ data: Data) -> Bool {
        guard let m = VoiceChannel.unwrap(data) else { return true }
        switch m.type {
        case .group, .privateWhisper, .alarm, .subgroup: return true
        default: return false
        }
    }
    private let localOriginLock = NSLock()
    private var localNeighborOrigins: [String: UInt32] = [:]
    private func noteLocalNeighborOrigin(_ neighborId: String, _ origin: UInt32) {
        localOriginLock.lock(); localNeighborOrigins[neighborId] = origin; localOriginLock.unlock()
    }
    private func localOrigin(of neighborId: String) -> UInt32? {
        localOriginLock.lock(); defer { localOriginLock.unlock() }
        return localNeighborOrigins[neighborId]
    }
    /// Audio recibido por un camino local: confirma el origen (cabecera de malla, o el origen
    /// que ese vecino anunció en su presencia).
    private func noteLocalVoice(_ payload: Data, meshOrigin: UInt32?, neighborId: String) {
        guard Self.isVoiceFrame(payload) else { return }
        if let o = meshOrigin ?? localOrigin(of: neighborId), o != mesh.localOriginId {
            pathSelector.noteLocalAudio(origin: o)
        }
    }
    private func setInternetRosterCount(_ n: Int) {
        internetNeighborLock.lock(); internetRosterCount = n; internetNeighborLock.unlock()
    }
    /// Envía por internet. La presencia siempre sale (es lo que da a conocer a los miembros y es
    /// mínima); todo lo demás solo si algún miembro no se alcanza por el camino local.
    private func sendInternet(_ data: Data, alwaysSend: Bool = false) {
        guard let t = internetTransport else { return }
        if !alwaysSend {
            internetNeighborLock.lock(); let roster = internetRosterCount; internetNeighborLock.unlock()
            guard pathSelector.shouldSendInternet(rosterCount: roster) else { return }
        }
        t.sendAudio(data)
    }
    private func refreshCodecDiagnostics() {
        var byName: [String: RiderCodecStats] = [:]
        for (src, st) in audioIO.receiveCodecStats() {
            let name = neighborNames[src] ?? (src.isEmpty ? "—" : src)
            let prev = byName[name]
            byName[name] = RiderCodecStats(name: name, codec: Self.codecName(st.lastCodec),
                                           decoded: st.decoded + (prev?.decoded ?? 0), failed: st.failed + (prev?.failed ?? 0),
                                           unknown: st.unknown + (prev?.unknown ?? 0))
        }
        let rows = byName.values.sorted { $0.name < $1.name }
        if rows != riderCodecStats {
            riderCodecStats = rows
            for r in rows where r.failed > 0 {
                log.warning(.audioSession, "Códec de \(r.name): \(r.codec), decodificadas=\(r.decoded) fallos=\(r.failed) desconocido=\(r.unknown)")
            }
        }
        let unk = rows.filter { $0.unknown > 0 }.map { $0.name }
        if unk != unknownCodecRiders { unknownCodecRiders = unk }
        let bytes = audioIO.lastSentFrameBytes
        let txt = bytes > 0 ? "\(Self.codecName(audioIO.lastSentCodecId)) · \(bytes) B/trama" : ""
        if txt != sentCodecText { sentCodecText = txt }
    }
    /// Actualiza el camino mostrado por rider y los datos usados. Corre en main cada 2 s.
    private func refreshInternetPathsAndUsage() {
        for i in riderSignals.indices {
            var label: String? = nil
            if internetEnabled, let origin = riderOrigins[riderSignals[i].name] {
                if pathSelector.isMember(origin: origin) {
                    label = pathSelector.path(origin: origin) == .local ? "Cerca" : "Internet"
                } else if pathSelector.isActiveLocal(origin: origin) {
                    label = "Cerca"
                }
            }
            if riderSignals[i].path != label { riderSignals[i].path = label }
        }
        let st = pathSelector.audioStats()
        let rows = riderOrigins.compactMap { (name, origin) -> RiderAudioStats? in
            guard let s = st[origin], s.local + s.internet + s.duplicatesDropped > 0 else { return nil }
            return RiderAudioStats(name: name, local: s.local, internet: s.internet, duplicates: s.duplicatesDropped)
        }.sorted { $0.name < $1.name }
        if rows != riderAudioStats {
            riderAudioStats = rows
            for r in rows {
                log.info(.bridge, "Audio por camino: \(r.name) local=\(r.local) internet=\(r.internet) duplicados=\(r.duplicates)")
            }
        }
        refreshCodecDiagnostics()
        sessionBytesLock.lock(); let sAudio = sessionSentRaw, rAudio = sessionReceivedRaw; sessionBytesLock.unlock()
        if sessionAudioBytesSent != sAudio { sessionAudioBytesSent = sAudio }
        if sessionAudioBytesReceived != rAudio { sessionAudioBytesReceived = rAudio }
        let u = internetTransport?.dataUsage ?? (0, 0)
        let sent = internetUsageBase.sent + u.0, received = internetUsageBase.received + u.1
        if internetBytesSent != sent { internetBytesSent = sent }
        if internetBytesReceived != received { internetBytesReceived = received }
    }
    private func setInternetNeighborIds(_ ids: Set<String>) {
        internetNeighborLock.lock(); internetNeighborIds = ids; internetNeighborLock.unlock()
        syncNeighbors()
    }

    private func noteInternetNeighbor(_ id: String) {
        internetNeighborLock.lock()
        let isNew = internetNeighborIds.insert(id).inserted
        internetNeighborLock.unlock()
        if isNew { syncNeighbors() }
    }

    private func wireInternetTransport(_ t: InternetTransport) {
        t.onAudioData = { [weak self] data, neighborId in
            guard let self else { return }
            let origin = UInt32(neighborId.dropFirst(2), radix: 16)
            if let origin { self.pathSelector.noteInternet(origin: origin) }   // miembro del grupo de internet
            var payload = data
            var hops = 0
            if self.meshEnabled {
                // Dedupe por originId+packetId; lo de internet nunca se reenvía (sin puente).
                guard let incoming = self.mesh.processIncoming(data) else { return }
                guard incoming.isNew else {
                    if let origin { self.pathSelector.noteDuplicateDropped(origin: origin) }
                    self.addPending { $0.duplicates += 1 }
                    return
                }
                payload = incoming.payload; hops = incoming.hops
            }
            if let origin {
                if Self.isVoiceFrame(payload) {
                    // La voz solo se descarta si ese origen entregó AUDIO por la red local hace ≤ 3 s.
                    // Que su presencia llegue por local no basta: sería descartar su único audio.
                    guard self.pathSelector.acceptInternetAudio(origin: origin) else {
                        self.addPending { $0.duplicates += 1 }
                        return
                    }
                } else if self.pathSelector.isActiveLocal(origin: origin) {
                    self.addPending { $0.duplicates += 1 }   // presencia/texto duplicados
                    return
                }
            }
            self.playChanneled(payload, hops: hops, neighborId: neighborId)
        }
        t.onStateChange = { [weak self] s in
            guard let self else { return }
            self.internetState = s
            self.refreshInternetStatus()
        }
        t.onLatency = { [weak self] ms in
            guard let self else { return }
            self.internetLatencyMs = ms
            self.refreshInternetStatus()
        }
        t.onInvalidGroup = { [weak self] in
            guard let self else { return }
            self.internetCodeInvalid = true
            self.refreshInternetStatus()
        }
        t.onPeersChange = { [weak self] _, connected in
            guard let self else { return }
            let names = Set(connected.map { $0.name })
            let added = names.subtracting(self.knownPeerNames)
            if !added.isEmpty, !self.knownPeerNames.isEmpty { self.playChime(.connected) }
            for rider in added { self.notifyRiderConnected(rider) }
            if self.autoIntercom, self.knownPeerNames.isEmpty, !names.isEmpty {
                self.setTransmitting(true)
            }
            self.internetPeerNames = names
            self.internetPeers = connected
            self.setInternetRosterCount(connected.count)
            if connected.isEmpty { self.setInternetNeighborIds([]) }
            self.refreshInternetStatus()
        }
        t.onEvent = { [weak self] line in
            DispatchQueue.main.async {
                self?.events.insert("[Internet] " + line, at: 0)
                if let count = self?.events.count, count > 12 { self?.events.removeLast() }
            }
        }
    }

    /// Modo llamada (CallKit): trata el bridge como una llamada real para activar
    /// el micrófono HFP de intercoms como el FreedConn. Al activarlo, iOS muestra
    /// la interfaz de llamada. Incompatible con coexistir (la llamada toma el
    /// control del audio). Si se cambia con el bridge activo, se reinicia solo.
    /// Activado por defecto: en modo llamada, iOS deja que Siri conviva con el
    /// bridge (como en una llamada telefónica real), así los comandos de voz
    /// siguen funcionando mientras estás conectado. Se persiste la preferencia.
    @Published var useCallKit: Bool = (UserDefaults.standard.object(forKey: "useCallKit") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(useCallKit, forKey: "useCallKit")
            guard oldValue != useCallKit, isRunning else { return }
            // Reiniciar el bridge para aplicar el nuevo modo de audio.
            let wasRunning = isRunning
            stop()
            if wasRunning {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.start()
                }
            }
        }
    }

    /// CallKit falló en este dispositivo (permiso denegado, o error de esta sesión): la app trabaja sin modo
    /// llamada y no lo reintenta (el permiso no cambia dentro de una misma build). El interruptor no se toca.
    private var callKitFailedThisSession = false
    private var callKitBlocked: Bool { callKitFailedThisSession || CallKitAvailability.isBlocked() }
    /// Modo llamada realmente en uso: preferencia del usuario y CallKit disponible.
    private var callKitActive: Bool { useCallKit && !callKitBlocked }
    /// Aviso visible cuando CallKit no está disponible (nil = sin aviso).
    @Published private(set) var callKitNotice: String?
    private func handleCallKitStartFailure(code: Int) {
        callKitFailedThisSession = true
        let permanent = CallKitAvailability.noteStartFailure(code: code)
        log.warning(.bridge, "CallKit no disponible (código \(code)\(permanent ? ", se recuerda para esta build" : "")): el bridge sigue sin modo llamada")
        DispatchQueue.main.async { self.callKitNotice = "Modo llamada no disponible en este dispositivo: el intercom funciona sin él (Siri puede no convivir con el bridge)." }
        guard isRunning, !walkieMode, !autoMusicMode else { return }
        startPlainAudio()   // sin CallKit nadie más arrancaría el motor de audio
    }
    /// Modo "coexistir": no interrumpe la música de otras fuentes (CarPlay de la
    /// moto, Spotify, Apple Music). La voz del intercom se suma encima y la
    /// música baja un poco al hablar (ducking). Requiere reiniciar la sesión.
    @Published var coexistWithOtherAudio: Bool = true {
        didSet {
            // Evita reconfigurar cuando el cambio viene de forceBluetoothMic
            // (que ya reconfigura por su cuenta).
            if coexistWithOtherAudioSilent { coexistWithOtherAudioSilent = false; return }
            if isRunning {
                audioQueue.async { [weak self] in
                    guard let self else { return }
                    self.startAudioWithRetry(restart: true, sessionOK: self.configureAudioSession(),
                                             reconfigure: { [weak self] in self?.configureAudioSession() ?? false })
                }
            }
        }
    }
    private var coexistWithOtherAudioSilent = false

    /// Modo "Música + intercom automático": cuando NADIE habla, suelta el
    /// micrófono y deja la sesión en modo música (A2DP estéreo por CarPlay/
    /// bocinas). Al hablar tú o llegar voz de otro rider, cambia a modo voz
    /// (HFP + micrófono) y la música baja (duck); al cesar la voz vuelve solo a
    /// música. Pensado para escuchar Spotify/CarPlay en la moto sin perder el
    /// intercom. Incompatible con CallKit (que corta la música).
    @Published var autoMusicMode: Bool = (UserDefaults.standard.object(forKey: "autoMusicMode") as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(autoMusicMode, forKey: "autoMusicMode")
            guard oldValue != autoMusicMode else { return }
            if autoMusicMode {
                // Incompatible con modo llamada: se desactiva para que la música suene.
                if useCallKit { useCallKit = false }
                coexistWithOtherAudio = true
            }
            if isRunning {
                let wasRunning = isRunning
                stop()
                if wasRunning {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.start() }
                }
            }
        }
    }

    /// Destino de salida elegido manualmente por el rider.
    ///  - headset: cascos / intercom (HFP, con micrófono para hablar).
    ///  - speakers: bocinas de la moto / CarPlay (A2DP estéreo, sin micrófono).
    /// Es el switch "Cascos ↔ Bocinas". No aplica en modo automático.
    enum OutputTarget: String { case headset, speakers }
    @Published private(set) var outputTarget: OutputTarget =
        OutputTarget(rawValue: UserDefaults.standard.string(forKey: "outputTarget") ?? "") ?? .headset

    /// Modo Walkie-Talkie: usa el ALTAVOZ y micrófono del propio teléfono, en
    /// manos libres (sin audífonos). Pensado para campismo, cuevas y
    /// emergencias. El cancelador de eco del sistema (modo .voiceChat) reduce
    /// el acople; aun así conviene turnarse para hablar.
    @Published private(set) var walkieMode: Bool =
        UserDefaults.standard.bool(forKey: "walkieMode")

    /// Activa/desactiva el modo Walkie-Talkie. Si el bridge está corriendo, se
    /// reinicia el audio para aplicar la ruta (altavoz del teléfono).
    func updateWalkieMode(_ on: Bool) {
        guard walkieMode != on else { return }
        walkieMode = on
        if !on { walkieHeadsetIgnored = false }
        UserDefaults.standard.set(on, forKey: "walkieMode")
        applyDataSaver()   // el walkie sigue como hoy: sin gate de voz
        log.info(.audioRoute, "Modo walkie-talkie: \(on ? "ON" : "OFF")")
        guard isRunning else { return }
        if on {
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.startAudioWithRetry(sessionOK: self.configureSessionForWalkie(),
                                         reconfigure: { [weak self] in self?.configureSessionForWalkie() ?? false },
                                         onStarted: { DispatchQueue.main.async { self.setTransmitting(true) } })
            }
        } else {
            // Volver al comportamiento normal según la salida elegida.
            setTransmitting(false)
            audioQueue.async { [weak self] in
                guard let self else { return }
                let plan = WalkieExitPlan.decide(outputTarget: self.outputTarget, engineRunning: self.audioIO.isRunning)
                if plan.reopenMic {
                    // Volver a intercom con el micrófono ABIERTO (el ahorro de datos vuelve a aplicar su gate de voz).
                    // Antes solo se reconfiguraba la sesión y el micrófono quedaba cerrado (transmit=false) para siempre.
                    self.reopenIntercomAudio(restartEngine: plan.restartEngine)
                } else {
                    self.configureSessionForMusic(); self.audioIO.stop(); self.routeToCarPlayIfAvailable()
                }
            }
        }
    }

    /// Configura la sesión de audio para walkie-talkie: altavoz + mic del
    /// teléfono, con cancelación de eco (modo .voiceChat) y salida forzada al
    /// altavoz. No usa Bluetooth: es deliberadamente manos libres por el propio
    /// teléfono.
    @discardableResult
    private func configureSessionForWalkie() -> Bool {
        do {
            // allowBluetooth quedó deprecado en iOS 18 (ahora allowBluetoothHFP).
            let btHFP: AVAudioSession.CategoryOptions
            if #available(iOS 18.0, *) { btHFP = .allowBluetoothHFP } else { btHFP = AVAudioSession.CategoryOptions(rawValue: 0x4) }
            try audioStep("setCategory(walkie)") {
                try audioSession.setCategory(.playAndRecord, mode: .voiceChat,
                                             options: [.defaultToSpeaker, btHFP])
            }
            try audioStep("setActive(true)") { try audioSession.setActive(true) }
            try audioStep("overrideOutputAudioPort(.speaker)") { try audioSession.overrideOutputAudioPort(.speaker) }
            log.info(.audioRoute, "Walkie: sesión altavoz+mic activa")
            return true
        } catch {
            log.error(.audioRoute, "configureSessionForWalkie: \(Self.describe(error))")
            return false
        }
    }

    /// Cambia el destino de salida (switch manual Cascos ↔ Bocinas).
    /// En bocinas: música por CarPlay/A2DP y se suelta el micrófono.
    /// En cascos: intercom por HFP con micrófono abierto para hablar.
    func setOutput(_ target: OutputTarget) {
        guard outputTarget != target else { return }
        outputTarget = target
        UserDefaults.standard.set(target.rawValue, forKey: "outputTarget")
        log.info(.audioRoute, "Salida elegida: \(target.rawValue)")
        guard isRunning, !autoMusicMode else { return }
        audioQueue.async { [weak self] in
            guard let self else { return }
            switch target {
            case .speakers:
                // Modo música: A2DP estéreo. iOS enruta a CarPlay si está
                // conectado (es la salida A2DP/HDMI del vehículo).
                self.configureSessionForMusic()
                self.audioIO.stop()   // libera mic → música por bocinas/CarPlay
                self.routeToCarPlayIfAvailable()
            case .headset:
                // Modo intercom: HFP con el audífono/Hysnox como entrada+salida.
                let reconfigure: () -> Bool = { [weak self] in
                    guard let self, self.configureAudioSession() else { return false }
                    self.forcePreferredHFPInput()
                    return true
                }
                self.startAudioWithRetry(sessionOK: reconfigure(), reconfigure: reconfigure)
                self.refreshInputs()
            }
            self.logCurrentRoute()
        }
    }

    /// Fija el puerto Bluetooth HFP (audífono / Hysnox) como entrada preferida,
    /// para que el intercom use ese micrófono y altavoz.
    private func forcePreferredHFPInput() {
        let inputs = audioSession.availableInputs ?? []
        if let hfp = inputs.first(where: { $0.portType == .bluetoothHFP }) {
            do {
                try audioStep("setPreferredInput(HFP)") { try audioSession.setPreferredInput(hfp) }
                log.info(.audioRoute, "Cascos: entrada HFP fijada → \(hfp.portName)")
            } catch {
                log.warning(.audioRoute, "No se pudo fijar HFP: \(error.localizedDescription)")
            }
        } else {
            log.warning(.audioRoute, "Cascos: no hay puerto HFP (¿intercom en modo teléfono?)")
        }
    }

    /// En modo música, si hay CarPlay conectado, se prefiere esa salida. iOS ya
    /// enruta A2DP/CarPlay automáticamente; aquí solo lo registramos y quitamos
    /// cualquier override a altavoz que hubiéramos puesto antes.
    private func routeToCarPlayIfAvailable() {
        do { try audioStep("overrideOutputAudioPort(.none)") { try audioSession.overrideOutputAudioPort(.none) } } catch {
            log.warning(.audioRoute, "override .none falló: \(error.localizedDescription)")
        }
        let outs = audioSession.currentRoute.outputs.map { "\($0.portName) [\($0.portType.rawValue)]" }
        let hasCarPlay = audioSession.currentRoute.outputs.contains { $0.portType == .carAudio }
        log.info(.audioRoute, "Bocinas: salida actual = \(outs.joined(separator: ", ")); CarPlay=\(hasCarPlay)")
    }

    /// Registra la ruta de audio activa (diagnóstico del switch de salida).
    private func logCurrentRoute() {
        let route = audioSession.currentRoute
        let ins = route.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        let outs = route.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        log.info(.audioRoute, "Ruta activa → in:[\(ins)] out:[\(outs)]")
    }

    /// Alterna entre cascos y bocinas (para el botón del intercom / switch).
    func toggleOutput() {
        setOutput(outputTarget == .headset ? .speakers : .headset)
    }

    // MARK: - Control de música del sistema (Spotify / Apple Music)

    /// ¿Está sonando música del reproductor del sistema? (para el icono play/pausa)
    @Published private(set) var musicPlaying: Bool = false

    /// Reproductor del sistema: controla la música de Apple Music / Spotify que
    /// ya esté cargada, sin tener que abrir esa app.
    private let systemPlayer = MPMusicPlayerController.systemMusicPlayer

    /// Play/Pausa de la música del sistema. Así el rider no tiene que salir de
    /// Mono Bridge para pausar o reanudar Spotify/Apple Music.
    /// Pide autorización primero: sin ella, iOS aborta la app al tocar el player.
    func toggleMusic() {
        let status = MPMediaLibrary.authorizationStatus()
        switch status {
        case .authorized:
            performToggleMusic()
        case .notDetermined:
            MPMediaLibrary.requestAuthorization { [weak self] newStatus in
                DispatchQueue.main.async {
                    if newStatus == .authorized { self?.performToggleMusic() }
                    else { self?.log.warning(.bridge, "Música: permiso denegado") }
                }
            }
        default:
            log.warning(.bridge, "Música: sin permiso para controlar la reproducción")
        }
    }

    private func performToggleMusic() {
        if systemPlayer.playbackState == .playing {
            systemPlayer.pause()
            musicPlaying = false
            log.info(.bridge, "Música: pausa")
        } else {
            systemPlayer.play()
            musicPlaying = true
            log.info(.bridge, "Música: play")
        }
    }

    /// Sincroniza el estado visible del botón con el reproductor real.
    /// Solo consulta si ya hay permiso (evita abortar la app sin autorización).
    func refreshMusicState() {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return }
        musicPlaying = systemPlayer.playbackState == .playing
    }

    /// Estado interno del conmutador música/voz.
    private enum AudioFocus { case music, voice }
    private var audioFocus: AudioFocus = .music
    /// Última vez que hubo voz (mi mic abierto o audio entrante de un rider).
    private var lastVoiceActivity = Date.distantPast
    /// Segundos de silencio antes de volver a música full.
    private let voiceHangoverSeconds: TimeInterval = 1.5
    private var focusTimer: Timer?

    /// Nivel de entrada del micrófono (0.0–1.0) para el medidor visual.
    /// El nivel vive en su propio objeto observable: solo el medidor se redibuja (~15 fps),
    /// no toda la pantalla que observa al controlador.
    let levelMeter = InputLevelMeter()
    var inputLevel: Float { levelMeter.level }

    /// Descripción del puerto de entrada activo (para diagnóstico).
    @Published private(set) var inputRoute: String = "—"

    /// Calidad de audio detectada según el dispositivo (AirPods/Beats = alta).
    enum AudioQuality: String { case high = "Alta (AirPods/Beats)", standard = "Estándar", low = "Voz (intercom HFP)" }
    @Published private(set) var detectedQuality: AudioQuality = .standard

    /// Nombre del audífono premium detectado (AirPods/Beats), para mostrarlo en
    /// la UI. "" si no hay ninguno. La app asume la mejor configuración para él.
    @Published private(set) var premiumHeadsetName: String = ""

    /// ¿Es un audífono premium de Apple (AirPods / Beats) por el nombre del
    /// puerto? Estos exponen su micrófono SIN truco de "modo llamada" y, en los
    /// modelos nuevos (AirPods 4, Pro 2+), usan LE Audio (LC3): mejor micrófono
    /// y menos latencia. Para ellos NO forzamos HFP.
    static func isPremiumAppleHeadset(_ portName: String) -> Bool {
        let n = portName.lowercased()
        return n.contains("airpod") || n.contains("beats")
            || n.contains("powerbeats") || n.contains("beatspill") || n.contains("beats pill")
    }

    /// ¿Se detectaron unas Ray-Ban Meta como salida? (volumen bajo → sube ganancia).
    @Published private(set) var rayBanDetected = false
    /// Para subir la ganancia una sola vez al detectarlas (no pisar ajustes del usuario después).
    private var rayBanAutoBoosted = false

    /// Abrir el micrófono en cuanto el audio arranque. Se usa cuando elegir un
    /// audífono reinicia el bridge (al activar modo llamada): el mic debe quedar
    /// abierto DESPUÉS del reinicio, no antes (si no, se pierde).
    private var pendingMicOpen = false

    /// Mensaje visible mientras se prepara el audífono/intercom (feedback para
    /// que el usuario no sienta que "no pasó nada" durante la negociación BT).
    @Published private(set) var headsetPreparing: String = ""

    /// Consejo de conexión cuando el bridge corre pero no hay riders conectados.
    /// Ayuda a diagnosticar por qué no conectan (modo, red, cercanía).
    var connectionHint: String {
        guard isRunning, connectedPeers.isEmpty else { return "" }
        switch mode {
        case .apple:
            return "Buscando riders… Entre iPhones se conectan solos: acérquense y asegúrense de que todos estén en modo Apple con el bridge iniciado. No hace falta WiFi."
        case .universal:
            return "Buscando riders… Todos deben estar en la MISMA red WiFi (o el mismo hotspot) y en modo Android, con el bridge iniciado."
        case .gateway:
            return "Modo Puente activo. El Android debe estar en tu misma WiFi/hotspot; los demás iPhones en modo Apple. Todos con el bridge iniciado."
        case .internet:
            return ""   // no es un modo elegible; corre en paralelo
        }
    }

    /// Entradas de audio disponibles (AirPods, casco, mic del teléfono…).
    @Published private(set) var availableInputs: [AudioInputOption] = []

    /// UID de la entrada seleccionada actualmente.
    @Published private(set) var selectedInputUID: String?

    /// Una opción de entrada de audio seleccionable.
    struct AudioInputOption: Identifiable, Hashable {
        let id: String        // portUID
        let name: String      // nombre visible
        let type: String      // portType
    }

    init() {
        // Transporte inicial según el modo guardado (por defecto Auto). Se asigna
        // peer provisionalmente para satisfacer el 'let'; applyModeTransports lo
        // ajusta al final del init (puede levantar también el canal Universal).
        self.transport = peer
        wireTransport(peer)
        startHighFrequencyFlush()

        // Nivel de entrada -> medidor visual.
        audioIO.onInputLevel = { [weak self] level in
            self?.publishInputLevel(level)
        }
        // Nivel de voz ENTRANTE -> detector de rumbo del Modo Rescate (la señal
        // más fuerte indica hacia dónde conviene buscar, combinado con brújula).
        audioIO.onPacketDropped = { [weak self] in
            self?.addPending { $0.dropped += 1 }
        }
        audioIO.onReceivedLevel = { [weak self] level in
            guard let self, self.rescueMode else { return }
            DispatchQueue.main.async { self.rescueSensors.noteSignalSample(level) }
        }
        // Audio capturado -> envolver con canal (grupo/privado/alarma) -> enviar.
        audioIO.onCapturedAudio = { [weak self] data in
            guard let self else { return }
            // En alarma, el targetId transporta MI id de nombre para que los
            // demás sepan quién pide ayuda. En privado, el id del destinatario.
            let channeled: Data
            if self.channelType == .subgroup, !self.activeSubgroupTargets.isEmpty {
                // Voz dirigida a un subgrupo de riders elegidos.
                channeled = VoiceChannel.wrapSubgroup(data, targets: self.activeSubgroupTargets, isText: false)
            } else {
                let target = self.channelType == .alarm ? self.myNameId : self.privateTargetId
                channeled = VoiceChannel.wrap(data, type: self.channelType, targetId: target)
            }
            let toSend = self.meshEnabled ? self.mesh.wrapOutgoing(channeled) : channeled
            self.listenMode.noteVoice()
            self.sessionBytesLock.lock(); self.sessionSentRaw += toSend.count; self.sessionBytesLock.unlock()
            self.transport.sendAudio(toSend)
            // En modo puente, mi voz también sale por el otro transporte (Android).
            self.gatewayTransport?.sendAudio(toSend)
            self.bridgePolicy.noteSent(toSend)
            self.sendInternet(toSend)
            self.hfLock.lock()
            self.hfPending.sent += 1
            self.hfSentTotal += 1
            let sentTotal = self.hfSentTotal
            self.hfLock.unlock()
            if sentTotal % 20 == 1 {
                self.log.info(.bridge, "TX audio #\(sentTotal)")
            }
        }

        // CallKit: el sistema decide cuándo activar/desactivar el audio (así se
        // activa el micrófono HFP del intercom, como en una llamada real).
        CallKitManager.shared.onActivateAudio = { [weak self] in
            self?.audioQueue.async {
                // Si el bridge ya se detuvo, la activación tardía de CallKit no debe reabrir el micrófono.
                guard let self, self.isRunning else { return }
                self.startAudioWithRetry(sessionOK: self.configureAudioSession(),
                                         reconfigure: { [weak self] in self?.configureAudioSession() ?? false },
                                         onStarted: { [weak self] in
                    guard let self else { return }
                    self.refreshInputs()
                    self.log.info(.audioSession, "Audio arrancado por CallKit")
                    // Si quedó pendiente abrir el mic (p. ej. tras elegir audífono),
                    // abrirlo ahora que el audio ya está listo.
                    if self.pendingMicOpen {
                        self.pendingMicOpen = false
                        DispatchQueue.main.async { self.setTransmitting(true) }
                    }
                })
            }
        }
        CallKitManager.shared.onStartFailed = { [weak self] code in self?.handleCallKitStartFailure(code: code) }
        CallKitManager.shared.onDeactivateAudio = { [weak self] in
            self?.audioQueue.async { self?.audioIO.stop() }
        }
        CallKitManager.shared.onEndedByUser = { [weak self] in
            DispatchQueue.main.async { self?.stop() }
        }

        // Botones del intercom (Hysnox) → acciones del bridge.
        // Botón central (play/pause): hablar (PTT toggle).
        remoteControl.onTogglePressed = { [weak self] in
            guard let self, self.isRunning else { return }
            DispatchQueue.main.async { self.setTransmitting(!self.isTransmitting) }
        }
        // Siguiente (▶▶): salida a las bocinas de la moto.
        remoteControl.onNextPressed = { [weak self] in
            DispatchQueue.main.async { self?.setOutput(.speakers) }
        }
        // Anterior (◀◀): salida a los cascos / intercom.
        remoteControl.onPreviousPressed = { [weak self] in
            DispatchQueue.main.async { self?.setOutput(.headset) }
        }

        // Aplicar calidad por defecto (Opus) y pedir permiso de notificaciones.
        // Se omite la petición al capturar screenshots para las tiendas (evita
        // que el diálogo del sistema tape la pantalla).
        audioIO.codecChoice = audioCodec
        audioIO.onVoiceStateChange = { [weak self] active in
            guard let self else { return }
            if active { self.listenMode.noteVoice(); self.refreshDeepListen() }
            DispatchQueue.main.async { self.voiceTransmitting = active }
        }
        applyDataSaver()
        let skipPrompts = ProcessInfo.processInfo.environment["MB_SCREENSHOTS"] != nil
            || CommandLine.arguments.contains("-MBScreenshots")
        if !skipPrompts {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }

        // Reaccionar al conectar/desconectar audífonos (AirPods, intercom): iOS
        // avisa con routeChange. Así la lista de entradas se refresca SOLA y, si
        // son AirPods/Beats, se asume su configuración sin que el usuario pulse
        // "Detectar" ni espere.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            self?.handleRouteChange(note)
        }

        // Mantener la app viva con la pantalla apagada: tras una interrupción
        // (llamada, Siri, alarma) reactivar sesión y motor para no quedar dormidos.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.isRunning else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap({ AVAudioSession.InterruptionType(rawValue: $0) }) == .ended else { return }
            self.audioQueue.async {
                let reactivate: () -> Bool = { [weak self] in
                    guard let self else { return false }
                    do { try self.audioSession.setActive(true); return true } catch {
                        self.log.error(.audioSession, "Reactivando AudioSession tras interrupción: \(Self.describe(error))")
                        return false
                    }
                }
                self.startAudioWithRetry(restart: true, sessionOK: reactivate(), reconfigure: reactivate,
                                         onStarted: { [weak self] in self?.log.info(.audioSession, "Interrupción terminada: audio reactivado") })
            }
        }

        // Armar los transportes según el modo guardado (por defecto Auto =
        // Apple + Universal a la vez). Debe ir tras wireTransport inicial.
        applyModeTransports()
        applyInternetTransport()
        peer.autoConnect = peerAutoConnect   // aplicar modo manual/auto guardado
        peer.onPickup = { [weak self] name in self?.handlePickup(from: name) }
        // Al volver a primer plano, el descubrimiento automático debe seguir activo.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.peer.resumeDiscovery()
            self.isScanning = self.peer.isScanning
        }
        // Control remoto desde el Apple Watch: publica estado y recibe comandos.
        WatchBridge.shared.attach(self)
    }

    /// Maneja un cambio de ruta de audio del sistema (p. ej. conectar AirPods).
    private func handleRouteChange(_ note: Notification) {
        let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        handleRouteChange(reason: reasonRaw.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) })
    }
    /// Época de ruta: sube con cada llegada/salida de dispositivo. El trabajo de asentamiento y los pasos largos
    /// (`enableForAirPods`, `reopenIntercomAudio`) comparan contra ella para no actuar sobre una ruta vieja.
    /// Los cambios que provoca la propia app (categoría, override) no la tocan, para que no se aborten a sí mismos.
    var routeEpoch: Int { routeLock.lock(); defer { routeLock.unlock() }; return _routeEpoch }
    private let routeLock = NSLock()
    private var _routeEpoch = 0
    private var routeSettleWork: DispatchWorkItem?
    /// Espera tras el último cambio de dispositivo antes de reevaluar la ruta (gana la última).
    var routeSettleDelay: TimeInterval = 0.7
    /// Recuperaciones de ruta ejecutadas y época de la última (diagnóstico y pruebas).
    private(set) var routeRecoveries = 0
    private(set) var lastRecoveryEpoch = -1
    private static func routeReasonName(_ r: AVAudioSession.RouteChangeReason?) -> String {
        guard let r else { return "desconocida" }
        switch r {
        case .newDeviceAvailable: return "dispositivo nuevo"
        case .oldDeviceUnavailable: return "dispositivo desaparecido"
        case .categoryChange: return "cambio de categoría"
        case .override: return "override"
        case .wakeFromSleep: return "despertar"
        case .noSuitableRouteForCategory: return "sin ruta para la categoría"
        case .routeConfigurationChange: return "cambio de configuración de ruta"
        default: return "desconocida"
        }
    }
    private func routePortsSummary() -> String {
        let r = audioSession.currentRoute
        let i = r.inputs.map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: ",")
        let o = r.outputs.map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: ",")
        return "entradas: \(i.isEmpty ? "-" : i); salidas: \(o.isEmpty ? "-" : o)"
    }
    #if DEBUG
    /// Solo pruebas: simula un cambio de ruta sin notificación del sistema.
    func debugSimulateRouteChange(reason: AVAudioSession.RouteChangeReason) { handleRouteChange(reason: reason) }
    #endif
    func handleRouteChange(reason: AVAudioSession.RouteChangeReason?) {
        log.info(.audioRoute, "Cambio de ruta: \(Self.routeReasonName(reason)) (\(reason.map { "\($0.rawValue)" } ?? "?")); \(routePortsSummary())")
        if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
            routeLock.lock()
            _routeEpoch += 1
            let epoch = _routeEpoch
            routeSettleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.routeEpoch == epoch else { return }
                self.recoverAudioForCurrentRoute(reason: reason, epoch: epoch)
            }
            routeSettleWork = work
            routeLock.unlock()
            log.info(.audioRoute, "Ruta: época \(epoch); reevaluo en \(String(format: "%.1f", routeSettleDelay)) s si no cambia")
            audioQueue.asyncAfter(deadline: .now() + routeSettleDelay, execute: work)
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            // Activar brevemente la sesión asegura que iOS exponga los nuevos
            // dispositivos Bluetooth en availableInputs.
            if !self.isRunning {
                let opt: AVAudioSession.CategoryOptions
                if #available(iOS 18.0, *) { opt = .allowBluetoothHFP } else { opt = AVAudioSession.CategoryOptions(rawValue: 0x4) }
                self.audioStep("setCategory(sondeo de ruta)") { try? self.audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [opt]) }
                self.audioStep("setActive(true)") { try? self.audioSession.setActive(true) }
            }
            self.refreshInputs()

            // Con walkie activo la ruta de audífono se ignora: avisar en vez de callar.
            if reason == .newDeviceAvailable, self.audioSession.availableInputs?.contains(where: { $0.portType != .builtInMic }) == true {
                DispatchQueue.main.async { self.noteHeadsetIgnoredByWalkie() }
            }
            // Cambió el audífono (conectado o desconectado): volver a modo intercom (estado de UI y
            // salida; no reinicia el engine). La selección de AirPods o la vuelta a los integrados la
            // decide `recoverAudioForCurrentRoute` cuando la ruta se asienta.
            if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
                DispatchQueue.main.async { self.scheduleIntercomMode() }
            }
        }
    }
    /// Reevalúa la ruta ACTUAL una vez asentada (corre en `audioQueue`): AirPods/Beats → seleccionarlos;
    /// sin ellos → volver al micrófono/altavoz integrados (o al intercom HFP si lo hay).
    private func recoverAudioForCurrentRoute(reason: AVAudioSession.RouteChangeReason?, epoch: Int) {
        routeRecoveries += 1
        lastRecoveryEpoch = epoch
        let inputs = audioSession.availableInputs ?? []
        let premium = inputs.first(where: { Self.isPremiumAppleHeadset($0.portName) })
        let plan = RouteRecoveryPlan.decide(hasPremium: premium != nil, walkie: walkieMode, autoMusic: autoMusicMode,
                                            isRunning: isRunning, outputTarget: outputTarget)
        log.info(.audioRoute, "Recuperación de ruta (época \(epoch), tras \(Self.routeReasonName(reason))): \(plan.rawValue); \(routePortsSummary())")
        switch plan {
        case .selectPremium:
            guard let premium else { return }
            selectInput(AudioInputOption(id: premium.uid, name: premium.portName, type: premium.portType.rawValue))
        case .useBuiltIn:
            let hasHFP = inputs.contains { $0.portType == .bluetoothHFP }
            if !hasHFP {
                audioStep("setPreferredInput(nil)") { try? audioSession.setPreferredInput(nil) }
            }
            let reconfigure: () -> Bool = { [weak self] in
                guard let self, self.configureAudioSession(forAirPods: false) else { return false }
                if hasHFP { self.forcePreferredHFPInput() }
                return true
            }
            let sessionOK = reconfigure()
            guard epoch == routeEpoch else {
                log.info(.audioRoute, "Recuperación reemplazada por cambio de ruta (época \(epoch) → \(routeEpoch))")
                return
            }
            startAudioWithRetry(restart: true, sessionOK: sessionOK, reconfigure: reconfigure,
                                onStarted: { [weak self] in
                self?.refreshInputs()
                self?.log.info(.audioRoute, "Audio recuperado en \(hasHFP ? "el intercom" : "el micrófono/altavoz integrados"): \(self?.routePortsSummary() ?? "")")
            })
        case .none:
            break
        }
    }

    /// true cuando se conectó un audífono con walkie activo (el banner se resalta).
    @Published private(set) var walkieHeadsetIgnored = false
    /// Con walkie activo, un audífono nuevo no cambia nada: se registra, se resalta el banner
    /// y, en segundo plano, se manda una notificación local. No cambia de modo solo.
    func noteHeadsetIgnoredByWalkie() {
        guard walkieMode else { return }
        log.info(.audioRoute, "walkie activo: se ignora la ruta de audífono")
        walkieHeadsetIgnored = true
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "Mono Bridge"
        content.body = "Modo Walkie activo: el audio sigue en el altavoz del teléfono. Abre la app para usar los audífonos."
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "walkie-headset-ignored", content: content, trigger: nil))
    }
    /// Un toque: apaga walkie y vuelve a intercom con audífonos.
    func useHeadsetInsteadOfWalkie() { updateWalkieMode(false) }
    private var intercomWork: DispatchWorkItem?

    /// Pone el modo intercom (cascos, mic abierto) con un debounce para no hacer
    /// bucles cuando iOS dispara varios cambios de ruta seguidos. No aplica a
    /// walkie ni a música automática, que gestionan su propio audio.
    private func scheduleIntercomMode() {
        guard isRunning, !walkieMode, !autoMusicMode else { return }
        intercomWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.applyIntercomMode() }
        intercomWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func applyIntercomMode() {
        guard isRunning, !walkieMode, !autoMusicMode else { return }
        outputTarget = .headset
        UserDefaults.standard.set(OutputTarget.headset.rawValue, forKey: "outputTarget")
        log.info(.audioRoute, "Modo intercom aplicado (inicio/cambio de audífonos)")
        if callKitActive {
            // El sistema gestiona la sesión; solo asegurar el micrófono abierto.
            if !isTransmitting { setTransmitting(true) }
            return
        }
        audioQueue.async { [weak self] in self?.reopenIntercomAudio(restartEngine: false) }
    }
    /// Sesión intercom (cascos) + micrófono abierto. Corre en `audioQueue`. `restartEngine`: tras salir de
    /// walkie el engine sigue ligado a la ruta del altavoz y hay que reiniciarlo para tomar la entrada de los cascos.
    private func reopenIntercomAudio(restartEngine: Bool) {
        let epoch = routeEpoch
        let premium = (audioSession.availableInputs ?? [])
            .contains { Self.isPremiumAppleHeadset($0.portName) }
        let reconfigure: () -> Bool = { [weak self] in
            guard let self, self.configureAudioSession(forAirPods: premium) else { return false }
            if !premium { self.forcePreferredHFPInput() }   // premium ya lo fija configureAudioSession
            return true
        }
        let sessionOK = reconfigure()
        if restartEngine, epoch != routeEpoch || runningOnStaleAudioQueue {
            log.info(.audioRoute, "reopenIntercomAudio reemplazado por cambio de ruta (época \(epoch) → \(routeEpoch))")
            return
        }
        startAudioWithRetry(restart: restartEngine, sessionOK: sessionOK, reconfigure: reconfigure)
        refreshInputs()
        DispatchQueue.main.async { if !self.isTransmitting { self.setTransmitting(true) } }
    }

    /// Lee los botones del intercom (Hysnox) vía control remoto multimedia.
    private let remoteControl = RemoteControlManager()

    private let speech = AVSpeechSynthesizer()
    private var lastAlarmAnnounce = Date.distantPast

    /// Aviso cuando un rider se conecta: por VOZ (se oye en el audífono/intercom,
    /// ideal para moto) y notificación visual de respaldo.
    private func notifyRiderConnected(_ rider: String) {
        // 0) Vibración (main thread).
        if Thread.isMainThread { vibrateForRider(rider) } else { DispatchQueue.main.async { self.vibrateForRider(rider) } }
        // 1) Aviso por voz.
        let utterance = AVSpeechUtterance(string: "\(rider) se conectó")
        utterance.voice = AVSpeechSynthesisVoice(language: "es-MX") ?? AVSpeechSynthesisVoice(language: "es-ES")
        speech.speak(utterance)

        // 2) Notificación visual.
        let content = UNMutableNotificationContent()
        content.title = "Rider conectado"
        content.body = "\(rider) se unió al grupo"
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: - Radar de riders (LED por saltos)

    /// Estado de señal de un rider para el "radar": color según cercanía.
    struct RiderSignal: Identifiable {
        var id: String { name }
        let name: String
        var hops: Int          // saltos (0 = directo/cerca)
        var lastSeen: Date     // último latido/voz recibido
        /// Altura relativa en metros reportada por el otro teléfono (altímetro
        /// barométrico). nil si el otro no envía datos de rescate.
        var altitudeMeters: Double? = nil
        /// Batería del otro teléfono en % (para priorizar el rescate). nil = n/d.
        var batteryPercent: Int? = nil
        /// Camino actual con internet activo: "Cerca" o "Internet". nil = n/d.
        var path: String? = nil
        /// Color del LED: verde (cerca), amarillo (lejos), rojo (perdido).
        enum Level { case near, far, lost }
        var level: Level {
            let age = Date().timeIntervalSince(lastSeen)
            if age > 7 { return .lost }
            return hops <= 1 ? .near : .far
        }
    }
    @Published private(set) var riderSignals: [RiderSignal] = []
    private var presenceTimer: Timer?
    private var presenceTick = 0

    // MARK: - Modo Rescate (localizar persona atrapada sin GPS)

    /// Sensores del teléfono: altímetro barométrico + brújula.
    let rescueSensors = RescueSensors()

    /// ¿Está activo el Modo Rescate? Al activarse, el latido de presencia incluye
    /// la altura barométrica y la batería, y se arrancan los sensores. Pensado
    /// para terremoto/derrumbe: víctima y rescatista con la app comparan altura
    /// (pisos) y la señal para orientar el rescate.
    @Published private(set) var rescueMode: Bool = UserDefaults.standard.bool(forKey: "rescueMode")

    func updateRescueMode(_ on: Bool) {
        guard rescueMode != on else { return }
        rescueMode = on
        UserDefaults.standard.set(on, forKey: "rescueMode")
        if on { rescueSensors.start() } else { rescueSensors.stop() }
        log.info(.bridge, "Modo rescate: \(on ? "ON" : "OFF")")
    }

    /// Lee el nivel de batería del propio teléfono (0–100), o nil si no se sabe.
    private func currentBatteryPercent() -> Int? {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let lvl = UIDevice.current.batteryLevel   // -1 si desconocido
        guard lvl >= 0 else { return nil }
        return Int((lvl * 100).rounded())
    }

    /// Diferencia de pisos entre OTRA persona y yo, con signo.
    /// Positivo = la otra persona está ARRIBA; negativo = ABAJO. nil si falta dato.
    func floorsTo(_ sig: RiderSignal) -> Int? {
        guard let m = metersTo(sig) else { return nil }
        return RescueSensors.floorsFrom(metersDelta: m)
    }

    /// Diferencia de ALTURA en metros entre OTRA persona y yo, con signo.
    /// Positivo = la otra persona está ARRIBA; negativo = ABAJO. nil si falta dato.
    func metersTo(_ sig: RiderSignal) -> Double? {
        guard let theirAlt = sig.altitudeMeters,
              let myAlt = rescueSensors.relativeAltitudeMeters else { return nil }
        return theirAlt - myAlt
    }

    /// Registra que se oyó a un rider (por latido o voz) y actualiza su LED.
    /// altitudeMeters/batteryPercent llegan solo en latidos de Modo Rescate.
    private func noteRiderSeen(_ name: String, hops: Int,
                               altitudeMeters: Double? = nil, batteryPercent: Int? = nil) {
        for line in heartbeatLog.note(name: name, hops: hops, localName: localName,
                                      at: ProcessInfo.processInfo.systemUptime) {
            if line.hasPrefix("ALERTA") { log.warning(.bridge, line) } else { log.info(.bridge, line) }
        }
        guard name != localName else { return }  // no me cuento a mí
        // Se acumula y se publica en lote (flushHighFrequencyUI): una sola asignación de riderSignals.
        hfLock.lock()
        var u = hfPending.seen[name] ?? PendingSeen(hops: hops, lastSeen: Date())
        u.hops = hops; u.lastSeen = Date()
        if let a = altitudeMeters { u.altitudeMeters = a }
        if let b = batteryPercent { u.batteryPercent = b }
        hfPending.seen[name] = u
        hfLock.unlock()
    }

    // MARK: - Publicación en lote de estado de alta frecuencia
    // Antes cada trama (50/s por rider) mutaba un @Published y re-evaluaba toda la vista (objectWillChange).
    // Ahora los contadores se acumulan bajo lock y se publican 2 veces por segundo; el nivel va a su propio objeto.

    struct PendingSeen {
        var hops: Int
        var lastSeen: Date
        var altitudeMeters: Double?
        var batteryPercent: Int?
    }
    struct PendingUI {
        var sent = 0, received = 0, dropped = 0, duplicates = 0
        var seen: [String: PendingSeen] = [:]
        var isEmpty: Bool { sent == 0 && received == 0 && dropped == 0 && duplicates == 0 && seen.isEmpty }
    }
    private let hfLock = NSLock()
    private var hfPending = PendingUI()
    private var hfSentTotal = 0
    private var hfLastLevelAt: TimeInterval = 0
    private var hfFlushTimer: Timer?

    private func addPending(_ f: (inout PendingUI) -> Void) {
        hfLock.lock(); f(&hfPending); hfLock.unlock()
    }

    /// Medidor de nivel a ~15 fps como máximo.
    private func publishInputLevel(_ level: Float) {
        let now = ProcessInfo.processInfo.systemUptime
        hfLock.lock()
        let due = now - hfLastLevelAt >= 1.0 / 15.0
        if due { hfLastLevelAt = now }
        hfLock.unlock()
        guard due else { return }
        DispatchQueue.main.async { [meter = levelMeter] in meter.level = level }
    }

    /// Aplica en main, en una sola pasada, lo acumulado desde el último lote. Solo publica lo que cambió.
    func flushHighFrequencyUI() {
        hfLock.lock()
        let p = hfPending
        hfPending = PendingUI()
        hfLock.unlock()
        guard !p.isEmpty else { return }
        if p.sent > 0 { packetsSent += p.sent }
        if p.received > 0 { packetsReceived += p.received }
        if p.dropped > 0 { packetsDropped += p.dropped }
        if p.duplicates > 0 { internetDuplicatesDropped += p.duplicates }
        if !p.seen.isEmpty {
            var signals = riderSignals
            for (name, u) in p.seen {
                if let idx = signals.firstIndex(where: { $0.name == name }) {
                    signals[idx].hops = u.hops
                    signals[idx].lastSeen = u.lastSeen
                    if let a = u.altitudeMeters { signals[idx].altitudeMeters = a }
                    if let b = u.batteryPercent { signals[idx].batteryPercent = b }
                } else {
                    signals.append(RiderSignal(name: name, hops: u.hops, lastSeen: u.lastSeen,
                                               altitudeMeters: u.altitudeMeters, batteryPercent: u.batteryPercent))
                }
            }
            riderSignals = signals
        }
    }

    private func startHighFrequencyFlush() {
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.flushHighFrequencyUI() }
        RunLoop.main.add(t, forMode: .common)
        hfFlushTimer = t
    }

    /// Capacidades por vecino/origen (spec protocol-capabilities-baseline). Los ids de
    /// vecino del transporte Android/WiFi llevan prefijo "g:" para no chocar con Multipeer.
    let capabilities = CapabilityTable()
    private var primaryNeighborIds = Set<String>()
    private var gatewayNeighborIds = Set<String>()
    private var presenceOversizeCount = 0
    private func syncNeighbors() {
        internetNeighborLock.lock()
        let internetIds = internetNeighborIds
        internetNeighborLock.unlock()
        capabilities.retainNeighbors(primaryNeighborIds.union(gatewayNeighborIds).union(internetIds))
    }
    /// Emite un latido de presencia para que el radar de los demás nos vea.
    /// Payload: "<nombre>[\nALT=<m>\nBAT=<%>]\nPV=2\nID=<8 hex>\nCAP=<tokens>".
    /// ALT/BAT solo en Modo Rescate. La primera línea sigue siendo el nombre, así
    /// los lectores viejos ignoran PV/ID/CAP y no se rompen.
    private func sendPresence(toInternet: Bool = true) {
        guard isRunning, !localName.isEmpty else { return }
        var text = localName
        if rescueMode {
            if let alt = rescueSensors.relativeAltitudeMeters {
                text += "\nALT=\(String(format: "%.2f", alt))"
            }
            if let bat = currentBatteryPercent() {
                text += "\nBAT=\(bat)"
            }
        }
        text += "\n" + PresenceCodec.capabilityLines(originId: mesh.localOriginId)
        guard let payload = text.data(using: .utf8) else { return }
        let channeled = VoiceChannel.wrap(payload, type: .presence, targetId: 0)
        let toSend = meshEnabled ? mesh.wrapOutgoing(channeled) : channeled
        transport.sendAudio(toSend)
        gatewayTransport?.sendAudio(toSend)   // modo puente: también al lado Android
        bridgePolicy.noteSent(toSend)
        if toInternet { sendInternet(toSend, alwaysSend: true) }
    }

    /// Arranca el latido periódico y la limpieza del radar.
    private func startPresenceTimer() {
        presenceTimer?.invalidate()
        presenceTick = 0
        // Presencia local cada 1 s (la cercanía se pierde a 1.5 s); a internet cada 2 s como antes.
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.presenceTick += 1
            self.refreshDeepListen()
            // Internet: cada 2 s (cada 8 s en escucha profunda); la local sigue cada 1 s. Si el selector de camino
            // pierde a un miembro entre latidos, el roster del relay hace que el audio salga igual (shouldSendInternet).
            let interval = self.deepListening ? ListenMode.deepInternetPresenceInterval : ListenMode.normalInternetPresenceInterval
            let due = Date().timeIntervalSince(self.lastInternetPresenceAt) >= interval - 0.1
            if due { self.lastInternetPresenceAt = Date() }
            self.sendPresence(toInternet: due)
            // Refrescar la vista (para que los LED cambien a rojo al expirar).
            DispatchQueue.main.async {
                self.refreshInternetPathsAndUsage()
                self.riderSignals = self.riderSignals
            }
        }
        RunLoop.main.add(t, forMode: .common)
        presenceTimer = t
    }
    private func stopPresenceTimer() {
        presenceTimer?.invalidate(); presenceTimer = nil
        hfLock.lock(); hfPending.seen = [:]; hfLock.unlock()
        DispatchQueue.main.async { self.riderSignals = [] }
    }

    /// Relay de malla: reenvía audio de otros para extender el alcance.
    private let mesh = MeshRelay()
    /// Activa el reenvío mesh. DESACTIVADO por defecto: solo tiene sentido con
    /// 3+ motos. Con 2 dispositivos (iPad↔iPhone) añade overhead innecesario.
    /// Debe estar IGUAL en todos los dispositivos del grupo.
    @Published var meshEnabled: Bool = false

    // MARK: - Canales de voz (grupo / privado / alarma)

    /// Canal de envío actual.
    @Published private(set) var channelType: VoiceChannelType = .group
    /// Rider con el que hablas en privado (nombre visible).
    @Published private(set) var privatePeerName: String?
    private var privateTargetId: UInt32 = 0

    /// ID estable derivado del nombre del rider (para dirigir el privado sin
    /// depender del originId numérico interno del mesh).
    static func idFor(name: String) -> UInt32 {
        var hash: UInt32 = 2166136261
        for byte in name.utf8 { hash = (hash ^ UInt32(byte)) &* 16777619 }
        return hash
    }

    /// Mi id derivado de mi nombre (para que el privado me reconozca).
    private var myNameId: UInt32 { NetworkBridgeController.idFor(name: localName) }

    /// Traduce un id de nombre (FNV-1a) al nombre visible de un rider conectado.
    /// Se usa en la alarma para anunciar quién pide ayuda. Devuelve "" si no se
    /// reconoce (p. ej. el emisor no está en la lista de conectados).
    private func nameForId(_ id: UInt32) -> String {
        if id == 0 { return "" }
        for peer in connectedPeers where NetworkBridgeController.idFor(name: peer.name) == id {
            return peer.name
        }
        return ""
    }

    // MARK: - Subgrupos (varios riders elegidos)

    /// Un subgrupo con nombre y la lista de riders que lo forman.
    struct Subgroup: Identifiable, Codable, Hashable {
        var id: String { name }
        var name: String
        var members: [String]   // nombres de riders
    }

    /// Subgrupos guardados por el usuario (persisten).
    @Published private(set) var subgroups: [Subgroup] = NetworkBridgeController.loadSubgroups()
    /// Subgrupo activo para hablar por voz (nil = no dirigido a subgrupo).
    @Published private(set) var activeSubgroupName: String?
    /// nameIds de los miembros del subgrupo activo (para envоlver el audio).
    private var activeSubgroupTargets: [UInt32] = []

    private static func loadSubgroups() -> [Subgroup] {
        guard let data = UserDefaults.standard.data(forKey: "subgroups"),
              let list = try? JSONDecoder().decode([Subgroup].self, from: data) else { return [] }
        return list
    }
    private func saveSubgroups() {
        if let data = try? JSONEncoder().encode(subgroups) {
            UserDefaults.standard.set(data, forKey: "subgroups")
        }
    }

    /// Crea o actualiza un subgrupo.
    func saveSubgroup(name: String, members: [String]) {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !members.isEmpty else { return }
        if let idx = subgroups.firstIndex(where: { $0.name == clean }) {
            subgroups[idx].members = members
        } else {
            subgroups.append(Subgroup(name: clean, members: members))
        }
        saveSubgroups()
        log.info(.bridge, "Subgrupo guardado: \(clean) (\(members.count) riders)")
    }

    /// Elimina un subgrupo.
    func deleteSubgroup(name: String) {
        subgroups.removeAll { $0.name == name }
        if activeSubgroupName == name { backToGroup() }
        saveSubgroups()
    }

    /// Activa hablar por voz hacia un subgrupo: tu voz solo llega a esos riders.
    func startSubgroup(_ name: String) {
        guard let sg = subgroups.first(where: { $0.name == name }) else { return }
        activeSubgroupTargets = sg.members.map { NetworkBridgeController.idFor(name: $0) }
        activeSubgroupName = name
        privatePeerName = nil
        privateTargetId = 0
        channelType = .subgroup
        log.info(.bridge, "Hablando al subgrupo \(name): \(sg.members.joined(separator: ", "))")
    }

    /// Activa canal privado (susurro) con un rider: tu voz solo le llega a él,
    /// pero tú sigues oyendo al grupo (modo b).
    func startPrivate(with peerName: String) {
        privateTargetId = NetworkBridgeController.idFor(name: peerName)
        privatePeerName = peerName
        activeSubgroupName = nil
        activeSubgroupTargets = []
        channelType = .privateWhisper
        log.info(.bridge, "Canal privado con \(peerName)")
    }

    /// Vuelve al grupo (deja de susurrar / de hablar al subgrupo).
    func backToGroup() {
        channelType = .group
        privatePeerName = nil
        privateTargetId = 0
        activeSubgroupName = nil
        activeSubgroupTargets = []
        log.info(.bridge, "De vuelta al grupo")
    }

    /// Envía un mensaje de texto a un subgrupo (todos sus miembros lo leen por voz).
    func sendTextToSubgroup(_ text: String, subgroup name: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, !clean.isEmpty,
              let sg = subgroups.first(where: { $0.name == name }),
              let payload = clean.data(using: .utf8) else { return }
        let targets = sg.members.map { NetworkBridgeController.idFor(name: $0) }
        let channeled = VoiceChannel.wrapSubgroup(payload, targets: targets, isText: true)
        let toSend = meshEnabled ? mesh.wrapOutgoing(channeled) : channeled
        transport.sendAudio(toSend)
        sendInternet(toSend)
        let u = AVSpeechUtterance(string: "Mensaje enviado al grupo \(name)")
        u.voice = AVSpeechSynthesisVoice(language: "es-MX")
        DispatchQueue.main.async { self.speech.speak(u) }
        log.info(.bridge, "Texto a subgrupo \(name): \(clean)")
    }

    /// Envía un mensaje ESCRITO que el receptor leerá por voz (TTS) en su casco.
    ///  - text: el texto a leer.
    ///  - privateTo: nombre del rider destinatario; nil = a todo el grupo.
    /// Viaja por el transporte igual que el audio, con cabecera de canal texto.
    func sendTextMessage(_ text: String, privateTo peerName: String? = nil) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, !clean.isEmpty else { return }
        let target = peerName != nil ? NetworkBridgeController.idFor(name: peerName!) : 0
        guard let payload = clean.data(using: .utf8) else { return }
        let channeled = VoiceChannel.wrap(payload, type: .text, targetId: target)
        let toSend = meshEnabled ? mesh.wrapOutgoing(channeled) : channeled
        transport.sendAudio(toSend)
        gatewayTransport?.sendAudio(toSend)
        bridgePolicy.noteSent(toSend)
        sendInternet(toSend)
        // Reiniciar estado de entrega: esperamos los acuses de recibo.
        DispatchQueue.main.async {
            self.lastMessageDeliveredTo = []
            self.lastMessageStatus = "Enviado · esperando confirmación…"
        }
        // Confirmación local por voz de que se envió.
        let who = peerName != nil ? "a \(peerName!)" : "al grupo"
        let u = AVSpeechUtterance(string: "Mensaje enviado \(who)")
        u.voice = AVSpeechSynthesisVoice(language: "es-MX")
        DispatchQueue.main.async { self.speech.speak(u) }
        log.info(.bridge, "Mensaje de texto enviado (\(who)): \(clean)")
    }

    /// Envía un acuse de recibo (ack) al emisor de un mensaje de texto.
    /// El targetId lleva MI nameId para que el emisor sepa quién recibió.
    private func sendAck() {
        guard isRunning else { return }
        let channeled = VoiceChannel.wrap(Data(), type: .ack, targetId: myNameId)
        let toSend = meshEnabled ? mesh.wrapOutgoing(channeled) : channeled
        transport.sendAudio(toSend)
        gatewayTransport?.sendAudio(toSend)
        bridgePolicy.noteSent(toSend)
        sendInternet(toSend)
    }

    /// Procesa un acuse de recibo recibido: marca que ese rider recibió el mensaje.
    private func handleAck(fromNameId id: UInt32) {
        let name = nameForId(id)
        guard !name.isEmpty else { return }
        DispatchQueue.main.async {
            if !self.lastMessageDeliveredTo.contains(name) {
                self.lastMessageDeliveredTo.append(name)
            }
            self.lastMessageStatus = "Entregado a " + self.lastMessageDeliveredTo.joined(separator: ", ") + " ✓"
        }
        log.info(.bridge, "Acuse de recibo de \(name)")
    }

    /// Estado del último mensaje de texto enviado (para mostrar "Entregado ✓").
    /// Lista de nombres de riders que confirmaron recibir el último mensaje.
    @Published private(set) var lastMessageDeliveredTo: [String] = []
    /// Texto de estado del último mensaje para la UI (ej. "Entregado a Juan").
    @Published private(set) var lastMessageStatus: String = ""

    /// ¿Está transmitiendo una alarma ahora?
    @Published private(set) var alarmActive = false

    /// Envía una ALARMA de emergencia a todo el grupo durante unos segundos:
    /// abre el micrófono, marca el canal como alarma (todos la oyen aunque estén
    /// en privado o con música), y anuncia por voz. Se autolimita a ~6s.
    func sendAlarm() {
        guard isRunning else { return }
        channelType = .alarm
        alarmActive = true
        setTransmitting(true)
        // Aviso local por voz para el que dispara la alarma.
        let u = AVSpeechUtterance(string: "Alarma enviada")
        u.voice = AVSpeechSynthesisVoice(language: "es-MX")
        speech.speak(u)
        log.warning(.bridge, "ALARMA de emergencia enviada")
        // Volver al estado normal tras 6 segundos.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self else { return }
            self.setTransmitting(false)
            self.alarmActive = false
            self.channelType = self.privatePeerName != nil ? .privateWhisper : .group
        }
    }

    /// Conecta los callbacks de un transporte a las propiedades observables
    /// genéricas y al audio. Se llama al iniciar y al cambiar de modo.
    private func wireTransport(_ t: AudioTransport) {
        localName = t.localName

        t.onAudioData = { [weak self] data, neighborId in
            guard let self else { return }
            let verdict = self.bridgeVerdict(data, neighborId: neighborId, fromPrimary: true)
            if verdict == .drop { return }
            var forwardToGateway = verdict == .deliverAndForward
            if self.meshEnabled {
                guard let incoming = self.mesh.processIncoming(data) else { return }
                if !incoming.isNew { forwardToGateway = false }
                // El audio recibido por el camino local también refresca la cercanía de su origen.
                if incoming.origin != self.mesh.localOriginId { self.pathSelector.noteLocal(origin: incoming.origin) }
                self.noteLocalVoice(incoming.payload, meshOrigin: incoming.origin, neighborId: neighborId)
                if incoming.isNew {
                    self.playChanneled(incoming.payload, hops: incoming.hops, neighborId: neighborId)
                }
                if let relay = incoming.relay, self.connectedPeers.count > 1 {
                    self.transport.sendAudio(relay)
                }
            } else {
                self.noteLocalVoice(data, meshOrigin: nil, neighborId: neighborId)
                self.playChanneled(data, hops: 0, neighborId: neighborId)   // sin mesh = conexión directa
            }
            // En modo puente, reenviar al lado Android lo que llega de los iPhones.
            if forwardToGateway, !Self.isPickup(data) { self.gatewayTransport?.sendAudio(data) }
        }
        t.onStateChange = { [weak self] s in
            DispatchQueue.main.async {
                self?.state = s
            }
        }
        t.onPeersChange = { [weak self] discovered, connected in
            DispatchQueue.main.async {
                guard let self else { return }
                let newNames = Set(connected.map { $0.name })
                let added = newNames.subtracting(self.knownPeerNames)
                // Si ya había gente y llega alguien nuevo: timbre suave (además de la voz).
                if !added.isEmpty, !self.knownPeerNames.isEmpty { self.playChime(.connected) }
                for rider in added { self.notifyRiderConnected(rider) }
                // Modo intercom: abrir micrófono solo al conectar el primer rider.
                if self.autoIntercom, self.knownPeerNames.isEmpty, !newNames.isEmpty {
                    self.setTransmitting(true)
                }
                self.bridgeNamesLock.lock()
                self.primaryNeighborNames = Dictionary(connected.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                self.bridgeNamesLock.unlock()
                self.localPeerNames = newNames
                self.primaryNeighborIds = Set(connected.map { $0.id })
                self.syncNeighbors()
                self.discoveredPeers = discovered
                self.connectedPeers = connected
                self.detectNameCollision(discovered + connected)
                // Conteo del canal principal para resaltar el canal activo. En
                // modo Universal puro el principal ES el canal WiFi.
                if self.mode == .universal {
                    self.universalPeerCount = connected.count
                } else {
                    self.applePeerCount = connected.count
                }
                // Radar: sembrar con los peers conectados (verde) aunque el
                // latido de presencia aún no llegue. El presence refina los saltos.
                for peer in connected { self.noteRiderSeen(peer.name, hops: 0) }
                // Quitar del radar los que ya no están conectados.
                self.riderSignals.removeAll { sig in
                    !newNames.contains(sig.name) && !self.internetPeerNames.contains(sig.name)
                }
            }
        }
        t.onEvent = { [weak self] line in
            DispatchQueue.main.async {
                self?.events.insert(line, at: 0)
                if let count = self?.events.count, count > 12 { self?.events.removeLast() }
            }
        }
    }

    /// Conecta el SEGUNDO transporte en modo puente (gateway). El audio que llega
    /// por aquí (del Android/WiFi) se reproduce localmente Y se reenvía por el
    /// transporte principal (Multipeer) para que los iPhones lo oigan.
    private func wireGatewayTransport(_ t: AudioTransport) {
        t.onAudioData = { [weak self] data, rawNeighborId in
            guard let self else { return }
            let neighborId = "g:" + rawNeighborId
            let verdict = self.bridgeVerdict(data, neighborId: rawNeighborId, fromPrimary: false)
            if verdict == .drop { return }
            var forwardToPrimary = verdict == .deliverAndForward
            // Reproducir localmente lo que viene del Android.
            if self.meshEnabled {
                let incoming = self.mesh.processIncoming(data)
                if incoming?.isNew != true { forwardToPrimary = false }
                if let incoming {
                    if incoming.origin != self.mesh.localOriginId { self.pathSelector.noteLocal(origin: incoming.origin) }
                    self.noteLocalVoice(incoming.payload, meshOrigin: incoming.origin, neighborId: neighborId)
                    if incoming.isNew { self.playChanneled(incoming.payload, hops: incoming.hops, neighborId: neighborId) }
                }
            } else {
                self.noteLocalVoice(data, meshOrigin: nil, neighborId: neighborId)
                self.playChanneled(data, hops: 0, neighborId: neighborId)
            }
            // Reenviar al lado Apple (Multipeer) para que los iPhones lo oigan.
            if forwardToPrimary, !Self.isPickup(data) { self.transport.sendAudio(data) }
        }
        // El estado/eventos del lado Android se registran como eventos de puente.
        t.onEvent = { [weak self] line in
            DispatchQueue.main.async {
                self?.events.insert("[Android] " + line, at: 0)
                if let count = self?.events.count, count > 12 { self?.events.removeLast() }
            }
        }
        t.onPeersChange = { [weak self] _, connected in
            DispatchQueue.main.async {
                guard let self else { return }
                // Conteo del canal Universal (WiFi) en modo Auto, para resaltarlo.
                self.universalPeerCount = connected.count
                self.bridgeNamesLock.lock()
                self.gatewayNeighborNames = Dictionary(connected.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                self.bridgeNamesLock.unlock()
                self.gatewayNeighborIds = Set(connected.map { "g:" + $0.id })
                self.syncNeighbors()
                // Sembrar el radar con los riders conectados por el canal WiFi.
                for peer in connected { self.noteRiderSeen(peer.name, hops: 0) }
            }
        }
        t.onStateChange = { _ in }   // el estado visible lo lleva el transporte Apple
    }

    /// Desenvuelve el canal y decide si reproducir según el tipo:
    /// - grupo: siempre.
    /// - privado: solo si soy el destinatario (modo b: sigo oyendo al grupo).
    /// - alarma: siempre, con prioridad (aviso por voz).
    func playChanneled(_ data: Data, hops: Int = 0, neighborId: String = "") {
        guard let msg = VoiceChannel.unwrap(data) else {
            // Compatibilidad: si no trae cabecera de canal, tratar como grupo.
            audioIO.playReceivedAudio(data, from: neighborId)
            return
        }
        if msg.type != .presence {
            sessionBytesLock.lock(); sessionReceivedRaw += data.count; sessionBytesLock.unlock()
        }
        switch msg.type {
        case .presence:
            // Latido de otro rider para el radar. Primera línea = nombre; en
            // Modo Rescate trae también altura barométrica y batería.
            switch PresenceCodec.parse(msg.audio) {
            case .ok(let info):
                if !neighborId.isEmpty {
                    if neighborId.hasPrefix("i:") {
                        noteInternetNeighbor(neighborId)
                    } else if let origin = info.originId {
                        pathSelector.noteLocal(origin: origin)   // regla R + histéresis
                        noteLocalNeighborOrigin(neighborId, origin)
                    }
                    capabilities.update(neighborId: neighborId, parsed: info, direct: hops == 0)
                }
                DispatchQueue.main.async {
                    if let origin = info.originId { self.riderOrigins[info.name] = origin }
                    if !neighborId.isEmpty { self.neighborNames[neighborId] = info.name }
                }
                if info.isLegacy { LegacyPeerCounter.shared.noteLegacy(name: info.name) }
                noteRiderSeen(info.name, hops: hops,
                              altitudeMeters: info.alt, batteryPercent: info.bat)
            case .oversize:
                presenceOversizeCount += 1
            case .invalid:
                break
            }
            return
        case .group:
            noteVoiceActivity()
            audioIO.playReceivedAudio(msg.audio, from: neighborId)
        case .privateWhisper:
            // Solo reproducir si el mensaje privado es para mí (por nombre).
            if msg.targetId == myNameId {
                noteVoiceActivity()
                audioIO.playReceivedAudio(msg.audio, from: neighborId)
            }
        case .alarm:
            noteVoiceActivity()
            // Emergencia: siempre se reproduce, aunque estés en privado/música.
            audioIO.playReceivedAudio(msg.audio, from: neighborId)
            // Anunciar por voz una sola vez por ráfaga de alarma, diciendo QUIÉN
            // pide ayuda (el targetId trae el id de nombre del emisor).
            let now = Date()
            if now.timeIntervalSince(lastAlarmAnnounce) > 4 {
                lastAlarmAnnounce = now
                let who = nameForId(msg.targetId)
                let text = who.isEmpty
                    ? "Emergencia. Un rider necesita ayuda"
                    : "Emergencia. \(who) necesita ayuda"
                let u = AVSpeechUtterance(string: text)
                u.voice = AVSpeechSynthesisVoice(language: "es-MX")
                DispatchQueue.main.async { self.speech.speak(u) }
            }
        case .text:
            // Mensaje escrito: si es privado (targetId != 0) solo lo leo si es
            // para mí; si es 0, es para todo el grupo. Se lee por voz (TTS).
            if msg.targetId != 0, msg.targetId != myNameId { break }
            guard let text = String(data: msg.audio, encoding: .utf8), !text.isEmpty else { break }
            let who = nameForId(msg.targetId)   // "" si es al grupo
            let prefix = msg.targetId == 0 ? "Mensaje del grupo. " : "Mensaje privado. "
            let u = AVSpeechUtterance(string: prefix + text)
            u.voice = AVSpeechSynthesisVoice(language: "es-MX")
            DispatchQueue.main.async { self.speech.speak(u) }
            log.info(.bridge, "Mensaje de texto recibido (de \(who.isEmpty ? "grupo" : who)): \(text)")
            sendAck()   // confirmar al emisor que lo recibí
        case .subgroup:
            // Subgrupo: solo proceso si mi nameId está en la lista de destinatarios.
            guard msg.targets.contains(myNameId) else { break }
            if msg.isText {
                guard let text = String(data: msg.audio, encoding: .utf8), !text.isEmpty else { break }
                let u = AVSpeechUtterance(string: "Mensaje de grupo privado. " + text)
                u.voice = AVSpeechSynthesisVoice(language: "es-MX")
                DispatchQueue.main.async { self.speech.speak(u) }
                log.info(.bridge, "Texto de subgrupo recibido: \(text)")
                sendAck()   // confirmar recibo del texto de subgrupo
            } else {
                noteVoiceActivity()
                audioIO.playReceivedAudio(msg.audio, from: neighborId)
            }
        case .ack:
            // Acuse de recibo de un mensaje que YO envié: marcar entregado.
            handleAck(fromNameId: msg.targetId)
        case .pickup:
            // "X quiere conectarse" (llegó por UDP; por Multipeer va en la invitación).
            if msg.targetId == 0 || msg.targetId == myNameId,
               let who = String(data: msg.audio, encoding: .utf8), !who.isEmpty {
                handlePickup(from: who)
            }
            return
        }
        addPending { $0.received += 1 }
    }

    /// Cambia el modo de transporte. Solo permitido con el bridge detenido.
    func setMode(_ newMode: TransportMode) {
        guard !isRunning, newMode != mode else { return }
        mode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: "transportMode")
        applyModeTransports()
        // Reset de estado visible.
        state = .notConnected
        discoveredPeers = []
        connectedPeers = []
        applePeerCount = 0
        universalPeerCount = 0
        events = []
        log.info(.bridge, "Modo de transporte: \(newMode.rawValue)")
    }

    /// Arma los transportes según el modo actual (Apple, Universal o Auto=ambos).
    private func applyModeTransports() {
        gatewayTransport = nil
        switch mode {
        case .apple:
            transport = peer
        case .universal:
            transport = LocalNetworkTransport()
        case .gateway:
            // Auto: Multipeer (Apple) + Universal (WiFi) a la vez.
            transport = peer
            gatewayTransport = LocalNetworkTransport()
        case .internet:
            transport = peer   // no elegible (TransportMode.selectable); por seguridad
        }
        wireTransport(transport)
        if let gw = gatewayTransport { wireGatewayTransport(gw) }
    }

    // MARK: - Control

    /// Cola de fondo para operaciones de audio (evita bloquear el hilo principal,
    /// que provoca el "AVAudioSession Hang Risk").
    /// Se puede sustituir por una nueva si un paso queda colgado (ver `audioStep`). Se lee siempre por esta propiedad.
    var audioQueue: DispatchQueue { audioQueueLock.lock(); defer { audioQueueLock.unlock() }; return _audioQueue }
    private let audioQueueLock = NSLock()
    private static let audioQueueKey = DispatchSpecificKey<Int>()
    private var _audioQueue: DispatchQueue = NetworkBridgeController.makeAudioQueue(generation: 0)
    private var _audioQueueGeneration = 0
    /// Número de veces que se sustituyó la cola de audio (la vieja puede seguir colgada en su hebra).
    var audioQueueGeneration: Int { audioQueueLock.lock(); defer { audioQueueLock.unlock() }; return _audioQueueGeneration }
    private static func makeAudioQueue(generation: Int) -> DispatchQueue {
        let q = DispatchQueue(label: "com.motobridge.audio.\(generation)", qos: .userInitiated)
        q.setSpecific(key: audioQueueKey, value: generation)
        return q
    }
    /// Aviso y sustitución de un paso de audio que no termina (segundos; inyectables para pruebas).
    var audioWatchdogWarnAfter: TimeInterval = 2
    var audioWatchdogReplaceAfter: TimeInterval = 5
    private let audioWatchdogQueue = DispatchQueue(label: "com.motobridge.audio.watchdog", qos: .utility)
    /// true si el código corre en una cola de audio que ya fue sustituida (hebra vieja que volvió de un cuelgue).
    private var runningOnStaleAudioQueue: Bool {
        guard let g = DispatchQueue.getSpecific(key: Self.audioQueueKey) else { return false }
        return g != audioQueueGeneration
    }
    private func replaceAudioQueue(reason: String) {
        audioQueueLock.lock()
        _audioQueueGeneration += 1
        _audioQueue = Self.makeAudioQueue(generation: _audioQueueGeneration)
        let g = _audioQueueGeneration
        audioQueueLock.unlock()
        log.error(.audioSession, "Audio: cola sustituida (generación \(g)) por paso BLOQUEADO: \(reason)")
    }
    /// Ejecuta un paso bloqueante de AVAudioSession/AVAudioEngine midiéndolo: loguea inicio/fin (ms, cola, ruta) y
    /// arma un watchdog que avisa a `audioWatchdogWarnAfter` y sustituye `audioQueue` a `audioWatchdogReplaceAfter`.
    @discardableResult
    func audioStep<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let queue = Thread.isMainThread ? "main" : String(cString: __dispatch_queue_get_label(nil))
        let generation = audioQueueGeneration
        let t0 = DispatchTime.now()
        let finished = NSLock(); var done = false
        func isDone() -> Bool { finished.lock(); defer { finished.unlock() }; return done }
        let warnAfter = audioWatchdogWarnAfter, replaceAfter = audioWatchdogReplaceAfter
        audioWatchdogQueue.asyncAfter(deadline: .now() + warnAfter) { [weak self] in
            guard !isDone() else { return }
            self?.log.warning(.audioSession, "Audio paso \(name) BLOQUEADO > \(String(format: "%.1f", warnAfter)) s [cola=\(queue)] ruta: \(AudioIO.routeSummary())")
        }
        audioWatchdogQueue.asyncAfter(deadline: .now() + replaceAfter) { [weak self] in
            guard let self, !isDone(), self.audioQueueGeneration == generation else { return }
            self.replaceAudioQueue(reason: "\(name) lleva más de \(String(format: "%.1f", replaceAfter)) s")
        }
        log.info(.audioSession, "Audio paso \(name) inicio [cola=\(queue)] ruta: \(AudioIO.routeSummary())")
        defer {
            finished.lock(); done = true; finished.unlock()
            let ms = Int((DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000)
            log.info(.audioSession, "Audio paso \(name) fin (\(ms) ms) [cola=\(queue)] ruta: \(AudioIO.routeSummary())")
        }
        return try body()
    }
    /// Actualiza el aviso de permiso de micrófono denegado.
    func refreshMicPermission() {
        micPermissionDenied = AVAudioApplication.shared.recordPermission == .denied
    }

    /// Configura la sesión de audio, arranca captura/reproducción y descubrimiento.
    func start() {
        guard !isRunning else { return }
        isShutDown = false
        mainWatchdog.start()
        // Pedir permiso de micrófono si aún no se ha decidido. Se hace aquí (al
        // iniciar el bridge, acción explícita del usuario) y NO al abrir la app,
        // para no acceder al micrófono en frío (causa del crash al arranque).
        if AVAudioApplication.shared.recordPermission == .undetermined {
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async { self?.refreshMicPermission() }
                // El audio arrancó sin esperar la respuesta: con el permiso recién concedido se reintenta.
                if granted { self?.audioQueue.async { self?.retryAudioAfterMicPermission() } }
            }
        }
        refreshMicPermission()
        logAudioDiagnostics("inicio del bridge")
        isRunning = true
        checkNamePrompt(.bridgeStart)   // recordatorio; el audio arranca sin esperar
        // Siempre arrancar en modo intercom (cascos), salvo walkie/música auto.
        if !walkieMode && !autoMusicMode && outputTarget != .headset {
            outputTarget = .headset
            UserDefaults.standard.set(OutputTarget.headset.rawValue, forKey: "outputTarget")
        }
        // Mientras el bridge corre, no dejar que el iPhone/iPad se duerma por
        // inactividad; con pantalla bloqueada sigue vivo por el modo de fondo audio.
        UIApplication.shared.isIdleTimerDisabled = true
        // El descubrimiento de red arranca de inmediato (barato y seguro en main).
        transport.start()
        gatewayTransport?.start()   // modo puente: también el lado Android/WiFi
        internetUsageBase = (0, 0)
        sessionBytesLock.lock(); sessionSentRaw = 0; sessionReceivedRaw = 0; sessionBytesLock.unlock()
        internetTransport?.resetDataUsage()
        internetTransport?.start()
        refreshInternetStatus()
        isScanning = peer.isScanning  // reflejar si el escaneo arrancó (auto) o no (manual)
        remoteControl.start()   // escuchar botones del intercom (Hysnox)
        startPresenceTimer()    // radar: latido de presencia
        if rescueMode { rescueSensors.start() }  // altímetro + brújula para rescate
        log.info(.bridge, "NetworkBridge iniciado (\(mode.rawValue))")

        // Modo Walkie-Talkie: altavoz + micrófono del teléfono, manos libres.
        // Tiene prioridad sobre CallKit (que enrutaría a HFP, no al altavoz).
        if walkieMode {
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.startAudioWithRetry(sessionOK: self.configureSessionForWalkie(),
                                         reconfigure: { [weak self] in self?.configureSessionForWalkie() ?? false },
                                         onStarted: {
                    DispatchQueue.main.async { self.setTransmitting(true) }
                    self.log.info(.audioSession, "Walkie-talkie iniciado (altavoz del teléfono)")
                })
            }
            return
        }

        // Modo CallKit: el audio lo arranca el sistema en onActivateAudio.
        // El micrófono HFP del intercom se activa como en una llamada real.
        if callKitActive {
            // CallKit no coexiste con otra música: toma control del audio.
            coexistWithOtherAudioSilent = true
            DispatchQueue.main.async { self.coexistWithOtherAudio = false }
            CallKitManager.shared.startCall(peerName: connectedPeers.first?.name ?? "MotoBridge")
            return
        }

        // Modo música automático: arrancar en reposo (música full, sin mic).
        // El micrófono se activa solo cuando hay voz.
        if autoMusicMode {
            audioFocus = .music
            lastVoiceActivity = .distantPast
            audioQueue.async { [weak self] in
                self?.configureSessionForMusic()
            }
            startFocusTimer()
            return
        }

        startPlainAudio()
    }
    /// Arranca sesión y motor de audio sin CallKit (según el switch cascos/bocinas). Se usa al iniciar y
    /// como respaldo cuando CallKit rechaza la llamada.
    private func startPlainAudio() {
        // El audio se configura en background para no colgar la UI.
        audioQueue.async { [weak self] in
            guard let self else { return }
            // Respetar el switch de salida: si el rider eligió bocinas, arrancar
            // en modo música (A2DP, sin mic). Si eligió cascos, intercom HFP.
            if self.outputTarget == .speakers {
                self.configureSessionForMusic()
                self.log.info(.audioSession, "Arranque en BOCINAS (A2DP, sin mic)")
                return
            }
            // Si la entrada activa son AirPods/Beats, usar el modo .videoChat
            // (menor latencia) desde el arranque, no el .voiceChat de intercom.
            let airPodsActive = (self.audioSession.availableInputs ?? [])
                .contains { Self.isPremiumAppleHeadset($0.portName) }
            self.startAudioWithRetry(sessionOK: self.configureAudioSession(forAirPods: airPodsActive),
                                     reconfigure: { [weak self] in self?.configureAudioSession(forAirPods: airPodsActive) ?? false },
                                     onStarted: { [weak self] in
                guard let self else { return }
                self.log.info(.audioSession, "AudioIO iniciado\(airPodsActive ? " (AirPods, baja latencia)" : "")")
                self.refreshInputs()
                if self.pendingMicOpen {
                    self.pendingMicOpen = false
                    DispatchQueue.main.async { self.setTransmitting(true) }
                }
            })
        }
    }

    // MARK: - Arranque del motor con reintentos
    /// Intentos totales y espera entre ellos al arrancar el motor (ajustable en pruebas).
    var audioStartMaxAttempts = 3
    var audioRetryDelay: TimeInterval = 0.4
    /// Arranca (o reinicia) `audioIO` solo si la sesión quedó activa. Si la sesión falló o el motor lanza error
    /// (p. ej. entrada en 0 Hz), reintenta con espera, reconfigurando la sesión antes de cada intento.
    /// Se llama desde `audioQueue`. `shouldContinue` decide si siguen los reintentos (por defecto, bridge en marcha).
    func startAudioWithRetry(restart: Bool = false, sessionOK: Bool, reconfigure: @escaping () -> Bool,
                             onStarted: (() -> Void)? = nil, attempt: Int = 1,
                             shouldContinue: (() -> Bool)? = nil) {
        let keepGoing = shouldContinue ?? { [weak self] in self?.isRunning ?? false }
        if runningOnStaleAudioQueue {
            log.warning(.audioSession, "Audio: arranque descartado, la cola de audio fue sustituida mientras esperaba")
            return
        }
        if attempt > 1, audioIO.isRunning { onStarted?(); return }   // otro camino ya lo arrancó
        if sessionOK {
            do {
                try audioStep(restart ? "audioIO.restart" : "audioIO.start") {
                    if restart { try audioIO.restart() } else { try audioIO.start() }
                }
                if attempt > 1 { log.info(.audioSession, "Audio recuperado en el intento \(attempt) de \(audioStartMaxAttempts)") }
                onStarted?()
                return
            } catch {
                log.error(.audioSession, "No se pudo iniciar AudioIO (intento \(attempt)/\(audioStartMaxAttempts)): \(Self.describe(error))")
            }
        } else {
            log.warning(.audioSession, "Sesión de audio sin activar (intento \(attempt)/\(audioStartMaxAttempts)): no se arranca el motor")
        }
        guard attempt < audioStartMaxAttempts else {
            log.error(.audioSession, "Audio sin arrancar tras \(attempt) intentos")
            logAudioDiagnostics("fallo de arranque")
            return
        }
        audioQueue.asyncAfter(deadline: .now() + audioRetryDelay) { [weak self] in
            guard let self, keepGoing() else { return }
            self.startAudioWithRetry(restart: restart, sessionOK: reconfigure(), reconfigure: reconfigure,
                                     onStarted: onStarted, attempt: attempt + 1, shouldContinue: shouldContinue)
        }
    }
    /// El usuario concedió el micrófono con el bridge ya en marcha: reintenta el arranque si el motor sigue parado.
    private func retryAudioAfterMicPermission() {
        guard isRunning, !audioIO.isRunning else { return }
        if walkieMode {
            log.info(.audioSession, "Permiso de micrófono concedido: reintentando audio (walkie)")
            startAudioWithRetry(sessionOK: configureSessionForWalkie(),
                                reconfigure: { [weak self] in self?.configureSessionForWalkie() ?? false },
                                onStarted: { DispatchQueue.main.async { self.setTransmitting(true) } })
        } else if !autoMusicMode && outputTarget == .headset {
            log.info(.audioSession, "Permiso de micrófono concedido: reintentando audio")
            let premium = (audioSession.availableInputs ?? []).contains { Self.isPremiumAppleHeadset($0.portName) }
            startAudioWithRetry(sessionOK: configureAudioSession(forAirPods: premium),
                                reconfigure: { [weak self] in self?.configureAudioSession(forAirPods: premium) ?? false },
                                onStarted: { [weak self] in self?.refreshInputs() })
        }
    }
    /// Permiso de micrófono y disponibilidad de entrada (diagnóstico del 0 Hz de build 32).
    private func logAudioDiagnostics(_ context: String) {
        let perm: String
        switch AVAudioApplication.shared.recordPermission {
        case .granted: perm = "concedido"
        case .denied: perm = "denegado"
        case .undetermined: perm = "sin decidir"
        @unknown default: perm = "desconocido"
        }
        log.info(.audioSession, "Diagnóstico de audio (\(context)): recordPermission=\(perm), isInputAvailable=\(audioSession.isInputAvailable)")
    }
    /// Descripción con dominio y código NSError (los errores de AVAudioSession solo dicen "activation failed").
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(error.localizedDescription) [\(ns.domain) \(ns.code)]"
    }

    /// Refresca la lista de entradas disponibles y la entrada activa.
    func refreshInputs() {
        let inputs = audioSession.availableInputs ?? []
        let options = inputs.map {
            AudioInputOption(id: $0.uid, name: $0.portName, type: $0.portType.rawValue)
        }
        let route = audioSession.currentRoute
        let activeUID = route.inputs.first?.uid
        let ins = route.inputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")

        // Detectar calidad según el dispositivo (por nombre y perfil).
        let allPortNames = (route.inputs + route.outputs).map { $0.portName }
        let allNames = allPortNames.map { $0.lowercased() }
        let premiumName = allPortNames.first { Self.isPremiumAppleHeadset($0) }
        let isHighEnd = premiumName != nil
        let isA2DP = route.outputs.contains { $0.portType == .bluetoothA2DP }
        let quality: AudioQuality = (isHighEnd || isA2DP) ? .high : (route.inputs.contains { $0.portType == .bluetoothHFP } ? .low : .standard)
        DispatchQueue.main.async { self.premiumHeadsetName = premiumName ?? "" }

        // Ray-Ban Meta: se conectan como audífono normal pero su volumen de
        // salida es bajo. Al detectarlas, subir la ganancia de escucha una vez.
        let isRayBan = allNames.contains { $0.contains("ray-ban") || $0.contains("ray ban") || $0.contains("rayban") || $0.contains("meta") }
        if isRayBan, !rayBanAutoBoosted {
            rayBanAutoBoosted = true
            DispatchQueue.main.async {
                // Valor por defecto, no un ajuste del usuario: no se guarda en el perfil.
                self.applyingHeadsetProfile = true
                if self.speakerGain < 3.0 { self.speakerGain = 3.0 } // sube volumen de escucha
                self.applyingHeadsetProfile = false
            }
            log.info(.audioRoute, "Ray-Ban Meta detectadas: ganancia de escucha aumentada")
        } else if !isRayBan {
            rayBanAutoBoosted = false
        }
        DispatchQueue.main.async { self.rayBanDetected = isRayBan }

        // Ajuste adaptativo del procesamiento según el dispositivo:
        // - AirPods/Beats: su hardware ya cancela ruido → filtrado suave y SIN
        //   realce agresivo (suena más natural y limpio).
        // - Intercom HFP barato: filtrado y realce más fuertes.
        switch quality {
        case .high:
            audioIO.gateThreshold = 0.006
            audioIO.voiceEnhancementEnabled = false // dejar que el hardware bueno mande
        case .standard:
            audioIO.gateThreshold = 0.012
            audioIO.voiceEnhancementEnabled = true
        case .low:
            audioIO.gateThreshold = 0.018
            audioIO.voiceEnhancementEnabled = true
        }
        // Perfil por audífono: el activo es la primera entrada no integrada
        // (o, sin ella, la primera salida no integrada).
        let headsetPort = (route.inputs + route.outputs).first {
            HeadsetIdentity.key(portName: $0.portName, portType: $0.portType.rawValue) != nil
        }
        let headsetKey = headsetPort.flatMap { HeadsetIdentity.key(portName: $0.portName, portType: $0.portType.rawValue) }
        let headsetName = headsetPort?.portName ?? ""
        let profileDefaults = HeadsetProfile(speakerGain: isRayBan ? 3.0 : 1.0,
                                             gateThreshold: audioIO.gateThreshold,
                                             voiceEnhancement: audioIO.voiceEnhancementEnabled,
                                             micGain: 3.0)
        DispatchQueue.main.async {
            self.applyHeadsetProfile(key: headsetKey, name: headsetName, defaults: profileDefaults)
        }

        DispatchQueue.main.async {
            self.availableInputs = options
            self.selectedInputUID = activeUID
            self.inputRoute = ins.isEmpty ? "sin entrada" : ins
            self.detectedQuality = quality
        }
    }

    /// Selecciona una entrada preferida (AirPods, intercom, mic del teléfono).
    /// Fija el puerto preferido SIN reiniciar el motor completo (eso rompía la
    /// conexión); iOS aplica el cambio de entrada en caliente. El engine capta
    /// el nuevo formato en el siguiente route-change automáticamente.
    func selectInput(_ option: AudioInputOption) {
        // Feedback inmediato: el usuario ve que se está preparando el audífono.
        DispatchQueue.main.async { self.headsetPreparing = "Preparando \(option.name)…" }
        audioQueue.async { [weak self] in
            guard let self else { return }
            guard let port = (self.audioSession.availableInputs ?? []).first(where: { $0.uid == option.id }) else {
                self.log.warning(.audioRoute, "Entrada no encontrada: \(option.name)")
                DispatchQueue.main.async { self.headsetPreparing = ""; self.refreshInputs() }
                return
            }
            do {
                try self.audioStep("setPreferredInput(\(option.name))") { try self.audioSession.setPreferredInput(port) }
                self.log.info(.audioRoute, "Entrada preferida: \(option.name) (\(option.type))")
            } catch {
                self.log.error(.audioRoute, "No se pudo fijar entrada \(option.name): \(error.localizedDescription)")
            }
            // Distinguir AirPods/audífonos buenos de intercoms de moto baratos:
            //  - AirPods/Beats: exponen su micrófono SIN truco de "modo llamada".
            //    Forzar CallKit/HFP los mete en modo teléfono (16 kHz, con mucho
            //    retardo = "lento") y provoca un rebote de ruta que a veces deja
            //    el mic cerrado. Por eso NO activamos CallKit: abrimos el mic
            //    directo y dejamos que iOS use su modo de voz nativo (baja
            //    latencia y micrófono activo).
            //  - Intercom HFP (FreedConn/Hysnox): sí necesita el modo llamada
            //    para habilitar su micrófono.
            let isAirPodsLike = Self.isPremiumAppleHeadset(port.portName)
            let isBluetoothMic = port.portType == .bluetoothHFP || port.portType == .bluetoothA2DP
                || port.portType == .bluetoothLE
            if isAirPodsLike {
                self.enableForAirPods()
            } else if isBluetoothMic {
                self.autoEnableForHeadset()
            }
            // Refrescar la UI con la ruta aplicada y quitar el aviso de preparando.
            self.audioQueue.asyncAfter(deadline: .now() + 0.2) {
                self.refreshInputs()
                DispatchQueue.main.async { self.headsetPreparing = "" }
            }
        }
    }

    /// Al elegir un intercom/audífono Bluetooth: activa el modo llamada (para que
    /// se habilite el micrófono HFP de intercoms como el FreedConn) y abre el
    /// micrófono automáticamente. Así el rider no tiene que configurarlo a mano.
    private func autoEnableForHeadset() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Con CallKit bloqueado en este dispositivo no se activa (reiniciaría el bridge para nada).
            let wasCallKitOff = !self.useCallKit && !self.callKitBlocked
            // Modo llamada ON (si no estaba) para activar el micrófono del intercom.
            if wasCallKitOff {
                self.useCallKit = true
                self.log.info(.bridge, "Auto: modo llamada activado al elegir audífono/intercom")
            }
            if self.isRunning {
                if wasCallKitOff {
                    // Activar CallKit reinicia el bridge (didSet). El mic debe
                    // abrirse DESPUÉS del reinicio → lo dejamos pendiente.
                    self.pendingMicOpen = true
                    self.log.info(.bridge, "Auto: mic quedará abierto tras reiniciar por modo llamada")
                } else {
                    // CallKit ya estaba activo, no hay reinicio: abrir mic ya.
                    self.setTransmitting(true)
                    self.log.info(.bridge, "Auto: micrófono abierto al elegir audífono/intercom")
                }
            }
        }
    }

    /// Al elegir AirPods/Beats: NO forzamos CallKit/HFP (eso los vuelve lentos y
    /// rompe la ruta). Configuramos la sesión de voz, aseguramos que la salida
    /// vaya a los AirPods y abrimos el micrófono para poder hablar y oír por
    /// ellos de inmediato, con baja latencia.
    private func enableForAirPods() {
        let epoch = routeEpoch
        audioQueue.async { [weak self] in
            guard let self else { return }
            // Sesión de voz optimizada para AirPods (.videoChat, menor latencia),
            // sin modo llamada. Reinicia el motor para captar su formato.
            let sessionOK = self.configureAudioSession(forAirPods: true)
            // Salida al dispositivo Bluetooth (no al altavoz): .none deja que iOS
            // enrute a los AirPods, que son la ruta preferida conectada.
            if sessionOK { self.audioStep("overrideOutputAudioPort(.none)") { try? self.audioSession.overrideOutputAudioPort(.none) } }
            // Si mientras tanto cambió la ruta (AirPods se fueron/llegaron otra vez), no reiniciar el engine con una
            // configuración vieja: el trabajo de asentamiento de la época nueva decide.
            guard epoch == self.routeEpoch, !self.runningOnStaleAudioQueue else {
                self.log.info(.audioRoute, "enableForAirPods reemplazado por cambio de ruta (época \(epoch) → \(self.routeEpoch))")
                return
            }
            self.startAudioWithRetry(restart: true, sessionOK: sessionOK,
                                     reconfigure: { [weak self] in self?.configureAudioSession(forAirPods: true) ?? false },
                                     onStarted: { [weak self] in
                guard let self else { return }
                self.refreshInputs()
                if self.isRunning {
                    DispatchQueue.main.async {
                        self.setTransmitting(true)
                        self.log.info(.audioRoute, "AirPods: micrófono abierto, sin modo llamada (baja latencia)")
                    }
                }
            })
        }
    }

    /// Selecciona de un toque los AirPods/Beats detectados como entrada+salida.
    /// Para el botón rápido de la pantalla principal (sin entrar a Configuración).
    func selectPremiumHeadset() {
        guard let premium = (audioSession.availableInputs ?? [])
            .first(where: { Self.isPremiumAppleHeadset($0.portName) }) else {
            log.warning(.audioRoute, "No hay AirPods/Beats disponibles para seleccionar")
            return
        }
        selectInput(AudioInputOption(id: premium.uid, name: premium.portName, type: premium.portType.rawValue))
    }

    /// Selecciona la SALIDA de audio (dónde escuchas): altavoz, o el dispositivo
    /// Bluetooth conectado (AirPods/intercom). iOS enruta la salida a la ruta
    /// preferida disponible.
    func selectOutputSpeaker(_ toSpeaker: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.audioStep("overrideOutputAudioPort") { try self.audioSession.overrideOutputAudioPort(toSpeaker ? .speaker : .none) }
                self.log.info(.audioRoute, "Salida: \(toSpeaker ? "altavoz" : "dispositivo BT/auto")")
            } catch {
                self.log.error(.audioRoute, "No se pudo cambiar salida: \(error.localizedDescription)")
            }
            self.audioQueue.asyncAfter(deadline: .now() + 0.2) { self.refreshInputs() }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        mainWatchdog.stop()
        intercomWork?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        remoteControl.stop()
        stopPresenceTimer()
        rescueSensors.stop()
        stopFocusTimer()
        audioFocus = .music
        setTransmitting(false)
        localPeerNames.removeAll()
        internetPeerNames.removeAll()
        transport.stop()
        gatewayTransport?.stop()   // modo puente: parar también el lado Android
        refreshInternetPathsAndUsage()
        internetTransport?.stop()
        internetPeers = []
        internetLatencyMs = nil
        pathSelector.removeAll()
        setInternetRosterCount(0)
        refreshInternetStatus()
        if useCallKit {
            CallKitManager.shared.endCall()
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.audioIO.stop()
            self.deactivateAudioSession()
        }
        if namePendingApply { rebuildTransportsForName() }
        log.info(.bridge, "NetworkBridge detenido")
    }


    /// Push-to-talk: solo se transmite mientras esté activo.
    func setTransmitting(_ transmitting: Bool) {
        // En modo música automático, abrir el mic implica pasar a foco voz.
        if transmitting { noteVoiceActivity() }
        audioIO.isTransmitting = transmitting
        DispatchQueue.main.async { self.isTransmitting = transmitting }
        log.debug(.bridge, "PTT \(transmitting ? "ON" : "OFF")")
    }

    /// Guarda el nombre del rider y recrea el transporte para aplicarlo.
    /// Con el bridge en marcha solo se guarda; se aplica al detenerlo.
    func applyRiderName(_ name: String) {
        let clean = RiderName.sanitize(name)
        UserDefaults.standard.set(clean, forKey: "riderName")
        // Un nombre nuevo parte sin la marca de colisión del anterior.
        UserDefaults.standard.set(false, forKey: RiderName.collisionKey)
        riderName = clean
        guard !isRunning else { namePendingApply = true; return }
        rebuildTransportsForName()
        log.info(.bridge, "Nombre de rider: \(localName)")
    }
    /// Recrea los transportes para que tomen el nombre efectivo vigente.
    private func rebuildTransportsForName() {
        namePendingApply = false
        // Mismo nombre = mismo MCPeerID: no se recrea la sesión (evita fantasmas
        // en los otros equipos y perder el descubrimiento en curso).
        guard PeerBridgeSession.currentDisplayName() != peer.localName else { return }
        peer = PeerBridgeSession()
        peer.autoConnect = peerAutoConnect
        peer.onPickup = { [weak self] name in self?.handlePickup(from: name) }
        applyModeTransports()
    }
    // MARK: Nombre único y pregunta de primer arranque
    /// Sugerencia mostrada en "¿Cuál es tu nombre?" (automática: iPhone-XXXX).
    var suggestedRiderName: String {
        RiderName.automatic(prefix: PeerBridgeSession.devicePrefix, uid: PeerBridgeSession.deviceUID)
    }
    /// Pide el nombre si corresponde (ver `RiderNamePromptPolicy`). No bloquea el audio.
    func checkNamePrompt(_ trigger: RiderNamePromptPolicy.Trigger) {
        let policy = RiderNamePromptPolicy()
        guard !showNamePrompt, policy.shouldPrompt(trigger) else { return }
        policy.markShown()
        showNamePrompt = true
    }
    /// El usuario confirmó (o editó) el nombre del cuadro.
    func submitNamePrompt(_ name: String) {
        showNamePrompt = false
        if RiderNamePromptPolicy().save(name) { applyRiderName(RiderName.sanitize(name)) }
    }
    /// El usuario omitió: se usa el automático con sufijo.
    func skipNamePrompt() { showNamePrompt = false }
    /// Si otro peer lleva mi mismo nombre, se marca la colisión y se añade el
    /// sufijo del UID al reiniciar los transportes (MCPeerID no cambia en caliente).
    private func detectNameCollision(_ peers: [TransportPeer]) {
        guard !localName.isEmpty, !UserDefaults.standard.bool(forKey: RiderName.collisionKey),
              RiderName.collides(local: localName, peers: peers.map(\.name)) else { return }
        UserDefaults.standard.set(true, forKey: RiderName.collisionKey)
        namePendingApply = true
        log.warning(.bridge, "Nombre repetido \"\(localName)\": se añadirá el sufijo del UID al reiniciar el bridge")
    }
    /// Prepara/lista las rutas de audio SIN iniciar el bridge, para elegir
    /// audífono/intercom antes de conectar. Activa la sesión brevemente para
    /// que iOS exponga los dispositivos Bluetooth disponibles.
    func prepareAudioRoutes() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            do {
                let opt: AVAudioSession.CategoryOptions
                if #available(iOS 18.0, *) { opt = .allowBluetoothHFP } else { opt = AVAudioSession.CategoryOptions(rawValue: 0x4) }
                try self.audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [opt])
                try self.audioSession.setActive(true)
            } catch {
                self.log.error(.audioRoute, "prepareAudioRoutes: \(error.localizedDescription)")
            }
            self.refreshInputs()
        }
    }

    /// Botón de apagado: detiene el bridge por completo y libera motor de audio y sesión de audio
    /// (se apaga el indicador del micrófono). iOS no permite que una app se cierre sola, así que ya no se llama
    /// a exit(0): era lo que dejaba la app abierta cuando la cola de audio estaba ocupada.
    func shutdown() {
        stop()
        isShutDown = true
        // Aunque el bridge ya estuviera detenido, asegurar motor parado y sesión liberada (idempotente).
        audioQueue.async { [weak self] in
            self?.audioIO.stop()
            self?.deactivateAudioSession()
        }
    }
    // MARK: - Acciones para comandos de voz (App Intents / Siri)

    /// Arranca o detiene el bridge (comando de voz).
    func toggleBridge() {
        if isRunning { stop() } else { start() }
    }

    /// Micrófono abierto (transmitir continuo) on/off por voz.
    func setMicOpen(_ open: Bool) {
        setTransmitting(open)
    }

    /// Sube el volumen de escucha un paso (tope 6.0).
    func volumeUp() {
        DispatchQueue.main.async { self.speakerGain = min(6.0, self.speakerGain + 1.0) }
    }

    /// Baja el volumen de escucha un paso (mínimo 1.0).
    func volumeDown() {
        DispatchQueue.main.async { self.speakerGain = max(1.0, self.speakerGain - 1.0) }
    }

    /// Fuerza el modo "llamada" y selecciona el puerto Bluetooth HFP como
    /// entrada. Esto activa el micrófono de intercoms (como el FreedConn) que
    /// solo lo habilitan en contexto de llamada. Desactiva coexistir porque
    /// mezclar audio impide que iOS abra bien el canal HFP.
    func forceBluetoothMic() {
        // Coexistir OFF en main (sin sync desde la cola de audio → evita bloqueos
        // y el rebote de ruta que causaba conectar/desconectar).
        coexistWithOtherAudioSilent = false
        DispatchQueue.main.async { self.coexistWithOtherAudio = false }
        audioQueue.async { [weak self] in
            guard let self else { return }
            let sessionOK = self.configureAudioSession()

            // Buscar un puerto de entrada Bluetooth HFP y fijarlo.
            let inputs = self.audioSession.availableInputs ?? []
            if let hfp = inputs.first(where: { $0.portType == .bluetoothHFP }) {
                do {
                    try self.audioSession.setPreferredInput(hfp)
                    self.log.info(.audioRoute, "Forzado micrófono HFP: \(hfp.portName)")
                } catch {
                    self.log.error(.audioRoute, "No se pudo forzar HFP: \(error.localizedDescription)")
                }
            } else {
                self.log.warning(.audioRoute, "No hay puerto Bluetooth HFP disponible. ¿El intercom está en modo teléfono?")
            }
            self.startAudioWithRetry(restart: true, sessionOK: sessionOK,
                                     reconfigure: { [weak self] in self?.configureAudioSession() ?? false })
            self.refreshInputs()
        }
    }

    // MARK: - Conmutador música / voz (modo autoMusicMode)

    /// Marca que hubo actividad de voz (mi mic o audio entrante) y, si estamos
    /// en música, cambia a modo voz. El temporizador se encarga de volver.
    private func noteVoiceActivity() {
        lastVoiceActivity = Date()
        listenMode.noteVoice()   // voz recibida: sale de escucha profunda al instante
        if deepListening { refreshDeepListen() }
        if autoMusicMode, audioFocus == .music {
            switchFocus(to: .voice)
        }
    }

    /// Arranca el temporizador que devuelve a música tras el silencio.
    private func startFocusTimer() {
        focusTimer?.invalidate()
        guard autoMusicMode else { return }
        let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self, self.autoMusicMode, self.isRunning else { return }
            // Si estoy en voz y ya pasó el hangover sin actividad, vuelvo a música.
            if self.audioFocus == .voice,
               !self.isTransmitting,
               Date().timeIntervalSince(self.lastVoiceActivity) > self.voiceHangoverSeconds {
                self.switchFocus(to: .music)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        focusTimer = t
    }

    private func stopFocusTimer() {
        focusTimer?.invalidate()
        focusTimer = nil
    }

    /// Cambia la sesión de audio entre música (A2DP, sin mic) y voz (HFP, con mic).
    private func switchFocus(to focus: AudioFocus) {
        guard audioFocus != focus else { return }
        audioFocus = focus
        audioQueue.async { [weak self] in
            guard let self else { return }
            switch focus {
            case .music:
                self.configureSessionForMusic()
                self.audioIO.stop()   // suelta el micrófono → música full por A2DP
                self.log.info(.audioSession, "Foco: MÚSICA (A2DP, mic liberado)")
            case .voice:
                // playAndRecord + HFP + duck
                self.startAudioWithRetry(sessionOK: self.configureAudioSession(),
                                         reconfigure: { [weak self] in self?.configureAudioSession() ?? false },
                                         onStarted: { [weak self] in
                    self?.refreshInputs()
                    self?.log.info(.audioSession, "Foco: VOZ (HFP, mic activo)")
                })
            }
        }
    }

    /// Sesión en modo música: reproducción estéreo por A2DP/CarPlay, mezclando
    /// con la música de otras apps, SIN micrófono. Usada en reposo (sin voz).
    ///
    /// Para recuperar ALTA FIDELIDAD: al venir del modo voz, el Bluetooth quedó
    /// negociado en perfil HFP (mono, calidad de llamada). iOS no re-negocia a
    /// A2DP si la sesión sigue activa con el mismo dispositivo, así que la
    /// música se oye "de llamada". La solución es DESACTIVAR la sesión primero
    /// (suelta HFP) y reconfigurar limpio en .playback → iOS re-negocia A2DP
    /// estéreo (o usa la salida CarPlay de alta calidad si está conectada).
    private func configureSessionForMusic() {
        do {
            // 1) Soltar la ruta HFP actual para forzar re-negociación.
            audioStep("setActive(false)") { try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation]) }
            // 2) Categoría de reproducción pura, alta fidelidad. NO usamos
            //    .allowBluetoothHFP aquí (eso fuerza el perfil de llamada mono).
            try audioStep("setCategory(música)") {
                try audioSession.setCategory(
                    .playback,
                    mode: .default,
                    options: [.mixWithOthers, .allowBluetoothA2DP]
                )
            }
            try audioStep("setActive(true)") { try audioSession.setActive(true, options: []) }
            let outs = audioSession.currentRoute.outputs.map { "\($0.portName)[\($0.portType.rawValue)]" }
            log.info(.audioSession, "Modo música (A2DP/CarPlay HiFi): \(outs.joined(separator: ", "))")
        } catch {
            log.error(.audioSession, "Error modo música: \(error.localizedDescription)")
        }
    }

    // MARK: - Audio session

    /// forAirPods: cuando el audífono activo son AirPods/Beats, usamos el modo
    /// .videoChat, que en iOS da a los AirPods un canal de voz de menor latencia
    /// y mejor códec que el .voiceChat clásico. Para intercoms de moto baratos
    /// mantenemos .voiceChat (más compatible con su HFP).
    /// Devuelve false si la sesión no quedó activa: los llamadores no deben arrancar el motor.
    @discardableResult
    private func configureAudioSession(forAirPods: Bool = false) -> Bool {
        do {
            let bluetoothOption: AVAudioSession.CategoryOptions
            if #available(iOS 18.0, *) {
                bluetoothOption = .allowBluetoothHFP
            } else {
                bluetoothOption = AVAudioSession.CategoryOptions(rawValue: 0x4)
            }
            // IMPORTANTE: NO usamos .allowBluetoothA2DP aquí. A2DP da salida
            // estéreo de alta calidad pero NO tiene micrófono. Para un intercom
            // bidireccional necesitamos HFP (mono, con micrófono + altavoz).
            let plan = IntercomSessionPlan.decide(premiumHeadset: forAirPods)
            var options: AVAudioSession.CategoryOptions = [bluetoothOption]

            if coexistWithOtherAudio {
                // Modo Coexistir: NO interrumpe la música de CarPlay/Spotify/etc.
                // La voz se suma encima; la música baja un poco al hablar (duck).
                options.insert(.mixWithOthers)
                options.insert(.duckOthers)
            }

            try audioStep("setCategory(\(plan.mode.rawValue))") {
                try audioSession.setCategory(
                    .playAndRecord,
                    mode: plan.mode,
                    options: options
                )
            }
            // Buffer IO corto para menos latencia (captura + reproducción).
            try? audioSession.setPreferredIOBufferDuration(0.01) // ~10 ms
            try audioStep("setActive(true)") { try audioSession.setActive(true, options: []) }
            if forAirPods && plan.forceHFPInput { forcePreferredHFPInput() }
            log.info(.audioSession, "AudioSession lista (modo=\(plan.mode.rawValue), SR=\(Int(audioSession.sampleRate)), coexistir=\(coexistWithOtherAudio), IOBuf=\(String(format: "%.1fms", audioSession.ioBufferDuration*1000)))")
            return true
        } catch {
            log.error(.audioSession, "Error configurando AudioSession: \(Self.describe(error))")
            return false
        }
    }

    private func deactivateAudioSession() {
        do {
            try audioStep("setActive(false)") { try audioSession.setActive(false, options: [.notifyOthersOnDeactivation]) }
        } catch {
            log.error(.audioSession, "Error desactivando AudioSession: \(error.localizedDescription)")
        }
    }
}

/// Qué hacer con el audio cuando la ruta se asienta tras llegar/irse un dispositivo (lógica pura, probada).
enum RouteRecoveryPlan: String {
    case selectPremium = "elegir AirPods/Beats"
    case useBuiltIn = "volver a la entrada/salida integrada"
    case none = "nada que hacer"
    static func decide(hasPremium: Bool, walkie: Bool, autoMusic: Bool, isRunning: Bool,
                       outputTarget: NetworkBridgeController.OutputTarget) -> RouteRecoveryPlan {
        guard isRunning, !walkie, !autoMusic else { return .none }
        if hasPremium { return .selectPremium }
        return outputTarget == .headset ? .useBuiltIn : .none
    }
}
/// Nivel del micrófono (0–1) en un objeto observable aparte para que solo el medidor se redibuje.
final class InputLevelMeter: ObservableObject {
    @Published var level: Float = 0
}
