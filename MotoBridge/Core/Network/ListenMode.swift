import Foundation

/// Modo de escucha del ahorro de datos. La app sigue conectada siempre; solo cambia cuánto se anuncia.
/// - `normal`: hubo voz (propia enviada o recibida) en los últimos `deepAfter` s.
/// - `deep` ("escucha profunda"): `deepAfter` s (5 min) sin voz de nadie. La presencia por internet pasa de
///   cada 2 s a cada 8 s y el selector cerca/internet relaja su caducidad de miembros (ver InternetPathSelector).
///   Sale al instante con cualquier voz. La presencia local (1 s) no usa datos móviles y no cambia.
/// Reloj inyectable para las pruebas. Seguro entre hilos.
final class ListenMode {
    static let deepAfter: TimeInterval = 300
    static let normalInternetPresenceInterval: TimeInterval = 2
    static let deepInternetPresenceInterval: TimeInterval = 8
    private let clock: () -> Date
    private let lock = NSLock()
    private var lastVoice: Date
    var onChange: ((Bool) -> Void)?
    private var wasDeep = false

    init(clock: @escaping () -> Date = Date.init) {
        self.clock = clock
        self.lastVoice = clock()
    }
    /// Hubo voz propia enviada o voz recibida.
    func noteVoice() {
        lock.lock(); lastVoice = clock(); lock.unlock()
        notifyIfChanged()
    }
    var isDeep: Bool {
        lock.lock(); defer { lock.unlock() }
        return clock().timeIntervalSince(lastVoice) >= Self.deepAfter
    }
    var internetPresenceInterval: TimeInterval {
        isDeep ? Self.deepInternetPresenceInterval : Self.normalInternetPresenceInterval
    }
    /// Llamar periódicamente (la presencia ya lo hace) para avisar de la entrada en escucha profunda.
    func notifyIfChanged() {
        let d = isDeep
        lock.lock(); let changed = d != wasDeep; wasDeep = d; lock.unlock()
        if changed { onChange?(d) }
    }
}
