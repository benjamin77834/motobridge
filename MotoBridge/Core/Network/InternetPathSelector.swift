import Foundation

/// Selección de camino por rider (docs/INTERNET_RELAY.md, "Cerca / Internet").
/// Con "Conectar por internet" activo, el audio solo sale por internet si hay al
/// menos un miembro del grupo de internet que no se alcanza por la red local.
///
/// - Miembros: orígenes de los que llegó algún paquete por el relay en ≤ `memberTTL`.
/// - Presencia local: la última presencia local de ese origen (`noteLocal`).
/// - Histéresis por origen: pasa a `.internet` tras `toInternetAfter` s sin presencia ni audio local (ambos llaman a `noteLocal`),
///   local; vuelve a `.local` solo tras `toLocalAfter` s de presencia local continua
///   (un hueco mayor que `toInternetAfter` reinicia la cuenta).
/// - Un origen nunca visto localmente está en `.internet`.
final class InternetPathSelector {
    enum Path: Equatable { case local, internet }
    static let toInternetAfter: TimeInterval = 1.5
    /// Ventana de la regla R del receptor (descartar el audio de internet de un origen oído en local).
    static let ruleRWindow: TimeInterval = 3
    static let toLocalAfter: TimeInterval = 10
    static let memberTTL: TimeInterval = 10
    /// En escucha profunda (ListenMode) la presencia por internet llega cada 8 s: la caducidad de miembros sube a 30 s
    /// para que no se pierdan entre latidos. Nada más cambia (1,5 s / 10 s / 3 s siguen igual).
    static let deepMemberTTL: TimeInterval = 30
    static let maxOrigins = 32

    /// Un rider "cerca" solo corta el audio por internet si de él llegó audio local en ≤ este tiempo
    /// (la presencia sola no prueba que su audio llegue por la red local).
    static let audioConfirmTTL: TimeInterval = 30
    /// Contadores de audio por origen y camino (diagnóstico).
    struct AudioStats: Equatable {
        var local = 0, internet = 0, duplicatesDropped = 0
    }
    private struct Entry {
        var lastLocalAudio: Date?
        var stats = AudioStats()
        var lastLocal: Date?
        var localSince: Date?
        var lastInternet: Date?
        var path: Path = .internet
    }
    private var entries: [UInt32: Entry] = [:]
    private let lock = NSLock()
    private var deep = false
    /// true en escucha profunda: usa `deepMemberTTL` en vez de `memberTTL`.
    var deepListen: Bool {
        get { lock.lock(); defer { lock.unlock() }; return deep }
        set { lock.lock(); deep = newValue; lock.unlock() }
    }
    private let clock: () -> Date
    init(clock: @escaping () -> Date = Date.init) { self.clock = clock }

    func noteLocal(origin: UInt32) {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        var e = entry(origin)
        if let last = e.lastLocal, now.timeIntervalSince(last) <= Self.toInternetAfter {
            if e.localSince == nil { e.localSince = now }
        } else {
            e.localSince = now
            e.path = .internet   // hubo un hueco: la histéresis vuelve a contar
        }
        e.lastLocal = now
        entries[origin] = e
    }

    /// Llegó AUDIO local de este origen: refresca la cercanía y confirma que su audio local llega.
    func noteLocalAudio(origin: UInt32) {
        noteLocal(origin: origin)
        lock.lock(); defer { lock.unlock() }
        var e = entry(origin)
        e.lastLocalAudio = clock()
        e.stats.local += 1
        entries[origin] = e
    }
    /// Llegó AUDIO de este origen por el relay. Devuelve false solo si el mismo origen entregó audio
    /// por la red local en los últimos `ruleRWindow` s (duplicado real); si no, el audio debe sonar,
    /// aunque la presencia local diga "cerca".
    func acceptInternetAudio(origin: UInt32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        var e = entry(origin)
        e.lastInternet = now
        let dup = e.lastLocalAudio.map { now.timeIntervalSince($0) <= Self.ruleRWindow } ?? false
        if dup { e.stats.duplicatesDropped += 1 } else { e.stats.internet += 1 }
        entries[origin] = e
        return !dup
    }
    /// El mismo paquete (originId+packetId) ya había llegado por otro camino.
    func noteDuplicateDropped(origin: UInt32) {
        lock.lock(); defer { lock.unlock() }
        var e = entry(origin)
        e.lastInternet = clock()
        e.stats.duplicatesDropped += 1
        entries[origin] = e
    }
    func audioStats() -> [UInt32: AudioStats] {
        lock.lock(); defer { lock.unlock() }
        return entries.mapValues { $0.stats }
    }
    /// Llegó un paquete (presencia o audio) de este origen por el relay.
    func noteInternet(origin: UInt32) {
        lock.lock(); defer { lock.unlock() }
        var e = entry(origin)
        e.lastInternet = clock()
        entries[origin] = e
    }

    /// ¿Se oyó a este origen por la red local en los últimos `ruleRWindow` s?
    /// (Es la regla R del receptor: el audio de internet de ese origen se descarta.)
    func isActiveLocal(origin: UInt32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = entries[origin]?.lastLocal else { return false }
        return clock().timeIntervalSince(t) <= Self.ruleRWindow
    }

    /// Camino actual con histéresis. nil si el origen no se conoce.
    func path(origin: UInt32) -> Path? {
        lock.lock(); defer { lock.unlock() }
        guard entries[origin] != nil else { return nil }
        return evaluate(origin)
    }

    func isMember(origin: UInt32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return memberIds(clock()).contains(origin)
    }

    /// Cuántos miembros de internet se conocen por origen (para comparar con el roster).
    var memberCount: Int {
        lock.lock(); defer { lock.unlock() }
        return memberIds(clock()).count
    }

    /// ¿Debe salir audio por internet? Sí si algún miembro conocido no está en `.local`,
    /// o si el relay reporta más riders (`rosterCount`) que miembros identificados
    /// (alguien sin presencia aún: mejor un duplicado descartado que un hueco).
    func shouldSendInternet(rosterCount: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let members = memberIds(clock())
        if rosterCount > members.count { return true }
        let now = clock()
        return members.contains { id in
            if evaluate(id) == .internet { return true }
            // Cerca por presencia, pero sin audio local confirmado: se sigue mandando por internet.
            guard let t = entries[id]?.lastLocalAudio else { return true }
            return now.timeIntervalSince(t) > Self.audioConfirmTTL
        }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
    }

    // MARK: - Interno (con el lock tomado)

    private func entry(_ origin: UInt32) -> Entry {
        if let e = entries[origin] { return e }
        if entries.count >= Self.maxOrigins { prune() }
        return Entry()
    }

    private func prune() {
        func stamp(_ e: Entry) -> Date { max(e.lastLocal ?? .distantPast, e.lastInternet ?? .distantPast) }
        if let oldest = entries.min(by: { stamp($0.value) < stamp($1.value) })?.key { entries[oldest] = nil }
    }

    private func memberIds(_ now: Date) -> [UInt32] {
        entries.compactMap { k, e in
            if let t = e.lastInternet, now.timeIntervalSince(t) <= (deep ? Self.deepMemberTTL : Self.memberTTL) { return k }
            return nil
        }
    }

    private func evaluate(_ origin: UInt32) -> Path {
        guard var e = entries[origin] else { return .internet }
        let now = clock()
        let localActive = e.lastLocal.map { now.timeIntervalSince($0) <= Self.toInternetAfter } ?? false
        switch e.path {
        case .local:
            if !localActive { e.path = .internet }
        case .internet:
            if localActive, let since = e.localSince, now.timeIntervalSince(since) >= Self.toLocalAfter {
                e.path = .local
            }
        }
        entries[origin] = e
        return e.path
    }
}
