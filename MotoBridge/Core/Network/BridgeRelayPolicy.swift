import Foundation

/// Reglas del puente Auto (Multipeer + Universal a la vez) para no crear bucles.
///
/// Sin malla, los paquetes no traen ID. Si dos dispositivos están unidos por los DOS
/// transportes, cada uno reenvía lo que recibe por uno al otro y el paquete rebota sin
/// fin (tormenta de broadcast). Esta política decide, por cada paquete recibido:
///  - `drop`: es mi propia presencia, o ya lo vi (eco o llegada por los dos caminos).
///  - `deliverOnly`: procesarlo localmente pero NO reenviarlo al otro transporte
///    (pickup dirigido, o el único vecino del otro lado es quien lo envió).
///  - `deliverAndForward`: procesarlo y reenviarlo.
/// El formato de red no cambia: la huella se calcula sobre los bytes del paquete.
final class BridgeRelayPolicy {
    enum Verdict: Equatable { case drop, deliverOnly, deliverAndForward }

    /// `legacyPassthrough` reproduce el comportamiento anterior (reenviar todo siempre). Solo para pruebas.
    enum Mode { case guarded, legacyPassthrough }

    private let mode: Mode
    private let window: TimeInterval
    private let capacity: Int
    private let now: () -> TimeInterval
    private let localName: () -> String
    private let localOriginId: () -> UInt32
    private var seen: [UInt64: TimeInterval] = [:]
    private let lock = NSLock()

    init(mode: Mode = .guarded,
         window: TimeInterval = 1.0,
         capacity: Int = 1024,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         localName: @escaping () -> String,
         localOriginId: @escaping () -> UInt32) {
        self.mode = mode
        self.window = window
        self.capacity = capacity
        self.now = now
        self.localName = localName
        self.localOriginId = localOriginId
    }

    /// Registra un paquete propio que acabo de enviar, para reconocer su eco si vuelve.
    func noteSent(_ data: Data) {
        guard mode == .guarded else { return }
        lock.lock(); defer { lock.unlock() }
        remember(Self.fingerprint(data), at: now())
    }

    /// - senderName: nombre del vecino directo que lo envió (nil si no se conoce).
    /// - otherSideNames: nombres de los vecinos conectados en el OTRO transporte.
    func inbound(_ data: Data, senderName: String?, otherSideNames: Set<String>) -> Verdict {
        if Self.isPickup(data) { return .deliverOnly }
        guard mode == .guarded else { return .deliverAndForward }
        if isOwnPresence(data) { return .drop }
        let key = Self.fingerprint(data)
        let t = now()
        lock.lock()
        if let last = seen[key], t - last < window {
            lock.unlock()
            return .drop
        }
        remember(key, at: t)
        lock.unlock()
        // Nadie más al otro lado (o solo quien lo envió, que ya lo tiene): no hay a quién reenviar.
        let others = senderName.map { otherSideNames.subtracting([$0]) } ?? otherSideNames
        return others.isEmpty ? .deliverOnly : .deliverAndForward
    }

    private func remember(_ key: UInt64, at t: TimeInterval) {
        if seen.count >= capacity {
            seen = seen.filter { t - $0.value < window }
            if seen.count >= capacity { seen.removeAll() }
        }
        seen[key] = t
    }

    private func isOwnPresence(_ data: Data) -> Bool {
        guard data.count > VoiceChannel.headerSize,
              data[data.startIndex] == VoiceChannel.magic,
              data[data.startIndex + 1] == VoiceChannelType.presence.rawValue,
              let msg = VoiceChannel.unwrap(data), msg.type == .presence,
              case .ok(let info) = PresenceCodec.parse(msg.audio) else { return false }
        if let origin = info.originId, origin == localOriginId() { return true }
        return info.name == localName()
    }

    static func isPickup(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == VoiceChannel.magic
            && data[data.startIndex + 1] == VoiceChannelType.pickup.rawValue
    }

    /// FNV-1a de 64 bits sobre los bytes del paquete (mezclando la longitud).
    static func fingerprint(_ data: Data) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in data { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return (h ^ UInt64(data.count)) &* 0x100000001b3
    }
}

/// Agrupa el log del radar: una línea por rider nuevo, un resumen cada 5 s y un único
/// aviso por tormenta (> `stormThreshold` latidos en 1 s), en vez de una línea por latido.
final class HeartbeatLogAggregator {
    static let stormThreshold = 200
    private let summaryInterval: TimeInterval = 5
    private var knownNames = Set<String>()
    private var windowStart: TimeInterval?
    private var windowCount = 0
    private var stormActive = false
    private var summaryStart: TimeInterval?
    private var summaryCount = 0
    private var lastName = ""
    private var lastHops = 0
    private let lock = NSLock()

    /// Cuenta un paquete descartado por duplicado/eco/presencia propia para detectar la tormenta
    /// aunque el puente ya la esté frenando. Devuelve el aviso (una vez por tormenta) o nil.
    func noteDropped(at t: TimeInterval) -> String? {
        lock.lock(); defer { lock.unlock() }
        return tickStorm(label: "paquete repetido", at: t)
    }

    /// Cuenta un latido en la ventana de 1 s. Requiere el lock tomado.
    private func tickStorm(label: String, at t: TimeInterval) -> String? {
        if windowStart == nil { windowStart = t }
        if t - (windowStart ?? t) >= 1 {
            if windowCount <= Self.stormThreshold / 4 { stormActive = false }
            windowStart = t
            windowCount = 0
        }
        windowCount += 1
        guard windowCount > Self.stormThreshold, !stormActive else { return nil }
        stormActive = true
        return "ALERTA: tormenta de latidos (>\(Self.stormThreshold)/s, último: \(label)). Posible bucle de reenvío entre transportes; se descartan duplicados y presencia propia."
    }

    /// Devuelve las líneas de log que corresponde escribir ahora (casi siempre ninguna).
    func note(name: String, hops: Int, localName: String, at t: TimeInterval) -> [String] {
        lock.lock(); defer { lock.unlock() }
        var lines: [String] = []
        if knownNames.insert(name).inserted {
            lines.append("RADAR: primer latido de \"\(name)\" (yo soy \"\(localName)\"), hops=\(hops)")
        }
        if let alert = tickStorm(label: name, at: t) { lines.append(alert) }
        if summaryStart == nil { summaryStart = t }
        summaryCount += 1
        lastName = name; lastHops = hops
        if t - (summaryStart ?? t) >= summaryInterval {
            lines.append("RADAR: \(summaryCount) latidos en \(Int(t - (summaryStart ?? t))) s (último de \"\(lastName)\", hops=\(lastHops))")
            summaryStart = t
            summaryCount = 0
        }
        return lines
    }
}
