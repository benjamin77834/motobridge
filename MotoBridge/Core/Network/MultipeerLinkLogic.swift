import Foundation
import Combine
import MultipeerConnectivity

/// Lógica pura de invitación Multipeer, compartida por iPhone (PeerBridgeSession)
/// y Mac (RelaySession). Sin estado ni UI para poder probarla sin dispositivos.
enum MultipeerInvitePolicy {
    /// Tiempo que MC espera la respuesta a una invitación (antes 10 s).
    static let invitationTimeout: TimeInterval = 20
    /// El que espera invita si pasado este tiempo no hay conexión ni invitación entrante.
    static let waiterBackupDelay: TimeInterval = 3
    /// Pausa entre reintentos tras un fallo o timeout: 1, 2, 4 y 5 s (y 5 s después).
    static let backoffSteps: [TimeInterval] = [1, 2, 4, 5]
    /// Tiempo durante el que una invitación entrante reciente suprime la propia.
    static let inboundSuppression: TimeInterval = 12
    /// Ventana de supresión en iPhone/iPad: una invitación del que invita dura hasta
    /// `invitationTimeout` (+ margen), así que la supresión debe cubrirla entera.
    /// `inboundSuppression` (12 s) no cambia porque el Mac usa el valor por defecto.
    static let inboundSuppressionIOS: TimeInterval = invitationTimeout + safetyMargin
    /// Red de seguridad: si tras invitar no hay ni conexión ni callback de fallo,
    /// se reintenta pasado el timeout de la invitación más este margen.
    static let safetyMargin: TimeInterval = 1

    /// ¿Debo invitar yo? Determinista y simétrico: invita el UID menor. Sin UID del
    /// otro (versión vieja) se cae al nombre (`<=` para que con nombres iguales
    /// invite uno de los dos y el respaldo del que espera cubra el otro caso).
    static func shouldInvite(myUID: String, myName: String, otherName: String, otherUID: String?) -> Bool {
        if let otherUID, !otherUID.isEmpty, myUID != otherUID { return myUID < otherUID }
        return myName <= otherName
    }

    /// Pausa antes del reintento número `failures` (1 = primer fallo).
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        let i = max(1, failures) - 1
        return backoffSteps[min(i, backoffSteps.count - 1)]
    }

    /// Espera antes del primer intento: el que invita, ya; el que espera, 3 s de respaldo.
    static func firstAttemptDelay(iInvite: Bool) -> TimeInterval {
        iInvite ? 0 : waiterBackupDelay
    }

    /// Invitación entrante mientras hay una nuestra en curso hacia el mismo peer: gana
    /// la del UID menor. El UID menor (el que invita) rechaza la entrante del mayor
    /// solo si su invitación sigue en curso; el mayor acepta siempre. Sin UID del otro
    /// (versión vieja) se acepta siempre, como antes.
    static func shouldAcceptIncoming(myUID: String, otherUID: String?, myName: String,
                                     otherName: String, haveOutboundInFlight: Bool) -> Bool {
        guard haveOutboundInFlight else { return true }
        guard let otherUID, !otherUID.isEmpty, myUID != otherUID else { return true }
        return !(myUID < otherUID)
    }
    /// ¿Puede el que espera invitar de respaldo? Solo si no hay invitación entrante
    /// reciente y pasó `invitationTimeout + safetyMargin + waiterBackupDelay` (24 s)
    /// desde el último indicio de que el otro le invita. Sin indicio previo (nil) sí.
    static func waiterMayBackupInvite(secondsSinceLastInbound: TimeInterval?, inboundRecent: Bool) -> Bool {
        if inboundRecent { return false }
        guard let s = secondsSinceLastInbound else { return true }
        return s >= invitationTimeout + safetyMargin + waiterBackupDelay
    }
    /// Pausa de un reintento: el que espera añade el respaldo para no cruzarse con
    /// el reintento del que invita.
    static func retryDelay(afterFailures failures: Int, iInvite: Bool) -> TimeInterval {
        retryDelay(afterFailures: failures) + (iInvite ? 0 : waiterBackupDelay)
    }
}

/// Invitaciones entrantes recientes por peer. Mientras una sea reciente no se
/// invita de vuelta (evita el cruce), pero se borra en cuanto falla o conecta, así
/// una invitación fallida no bloquea la propia.
final class InboundInviteBook<Key: Hashable> {
    private var at: [Key: Date] = [:]
    /// Última vez que llegó una invitación (no se borra con `clear`, solo con `clearAll`).
    private var seen: [Key: Date] = [:]
    private let lock = NSLock()
    private let window: TimeInterval
    private let now: () -> Date
    init(window: TimeInterval = MultipeerInvitePolicy.inboundSuppression, now: @escaping () -> Date = Date.init) {
        self.window = window
        self.now = now
    }
    func note(_ key: Key) { lock.lock(); let t = now(); at[key] = t; seen[key] = t; lock.unlock() }
    func clear(_ key: Key) { lock.lock(); at[key] = nil; lock.unlock() }
    func clearAll() { lock.lock(); at.removeAll(); seen.removeAll(); lock.unlock() }
    /// Cuándo llegó la última invitación de `key` (aunque ya se haya borrado con `clear`).
    func lastSeen(_ key: Key) -> Date? { lock.lock(); defer { lock.unlock() }; return seen[key] }
    func isRecent(_ key: Key) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = at[key] else { return false }
        return now().timeIntervalSince(t) < window
    }
}

/// MCPeerID persistente: Apple recomienda archivarlo y reutilizarlo; uno nuevo en
/// cada arranque deja "fantasmas" con el mismo nombre en los otros dispositivos.
enum PeerIDStore {
    static let key = "mcPeerIDArchive"

    /// Devuelve el MCPeerID guardado si su displayName coincide; si no, crea uno
    /// nuevo, lo guarda y lo devuelve.
    static func peerID(displayName: String, defaults: UserDefaults = .standard) -> MCPeerID {
        if let data = defaults.data(forKey: key),
           let saved = try? NSKeyedUnarchiver.unarchivedObject(ofClass: MCPeerID.self, from: data),
           saved.displayName == displayName {
            return saved
        }
        let fresh = MCPeerID(displayName: displayName)
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: fresh, requiringSecureCoding: true) {
            defaults.set(data, forKey: key)
        }
        return fresh
    }
}

/// Tiempos descubrir→conectado por peer (visibles en Métricas / Diagnóstico).
final class MultipeerMetrics: ObservableObject {
    static let shared = MultipeerMetrics()
    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let peer: String
        let seconds: Double
        let date: Date
    }
    @Published private(set) var entries: [Entry] = []
    func record(peer: String, seconds: Double) {
        let e = Entry(peer: peer, seconds: seconds, date: Date())
        DispatchQueue.main.async {
            self.entries.insert(e, at: 0)
            if self.entries.count > 5 { self.entries.removeLast() }
        }
    }
}
