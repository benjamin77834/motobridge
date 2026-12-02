package com.motobridge.android.net

/**
 * Selección de camino por rider (docs/INTERNET_RELAY.md, "Cerca / Internet").
 * Mismo contrato que InternetPathSelector.swift de iOS.
 *
 * - Miembros: orígenes de los que llegó algún paquete por el relay en ≤ MEMBER_TTL_MS.
 * - Histéresis por origen: pasa a INTERNET tras TO_INTERNET_AFTER_MS sin presencia ni audio local (ambos llaman a noteLocal);
 *   vuelve a LOCAL solo tras TO_LOCAL_AFTER_MS de presencia local continua (un hueco
 *   mayor que TO_INTERNET_AFTER_MS reinicia la cuenta).
 * - Un origen nunca visto localmente está en INTERNET.
 */
class InternetPathSelector(private val clock: () -> Long = System::currentTimeMillis) {
    enum class Path { LOCAL, INTERNET }
    companion object {
        const val TO_INTERNET_AFTER_MS = 1500L
        /** Ventana de la regla R del receptor (descartar audio de internet de un origen oído en local). */
        const val RULE_R_WINDOW_MS = 3000L
        const val TO_LOCAL_AFTER_MS = 10000L
        const val MEMBER_TTL_MS = 10000L
        const val MAX_ORIGINS = 32
    }
    private class Entry {
        var lastLocal: Long? = null
        var localSince: Long? = null
        var lastInternet: Long? = null
        var path = Path.INTERNET
    }
    private val entries = HashMap<Int, Entry>()

    @Synchronized
    fun noteLocal(origin: Int) {
        val now = clock()
        val e = entry(origin)
        val last = e.lastLocal
        if (last != null && now - last <= TO_INTERNET_AFTER_MS) {
            if (e.localSince == null) e.localSince = now
        } else {
            e.localSince = now
            e.path = Path.INTERNET   // hubo un hueco: la histéresis vuelve a contar
        }
        e.lastLocal = now
    }

    /** Llegó un paquete (presencia o audio) de este origen por el relay. */
    @Synchronized
    fun noteInternet(origin: Int) { entry(origin).lastInternet = clock() }

    /** ¿Se oyó a este origen por la red local en los últimos RULE_R_WINDOW_MS? (regla R del receptor) */
    @Synchronized
    fun isActiveLocal(origin: Int): Boolean {
        val t = entries[origin]?.lastLocal ?: return false
        return clock() - t <= RULE_R_WINDOW_MS
    }

    /** Camino actual con histéresis; null si el origen no se conoce. */
    @Synchronized
    fun path(origin: Int): Path? = if (entries.containsKey(origin)) evaluate(origin) else null

    @Synchronized
    fun isMember(origin: Int): Boolean = memberIds(clock()).contains(origin)

    /**
     * ¿Debe salir audio por internet? Sí si algún miembro conocido no está en LOCAL, o si el
     * relay reporta más riders (rosterCount) que miembros identificados (mejor un duplicado
     * descartado que un hueco).
     */
    @Synchronized
    fun shouldSendInternet(rosterCount: Int): Boolean {
        val members = memberIds(clock())
        if (rosterCount > members.size) return true
        return members.any { evaluate(it) == Path.INTERNET }
    }

    @Synchronized
    fun removeAll() = entries.clear()

    private fun entry(origin: Int): Entry {
        entries[origin]?.let { return it }
        if (entries.size >= MAX_ORIGINS) prune()
        return Entry().also { entries[origin] = it }
    }

    private fun prune() {
        fun stamp(e: Entry) = maxOf(e.lastLocal ?: Long.MIN_VALUE, e.lastInternet ?: Long.MIN_VALUE)
        entries.minByOrNull { stamp(it.value) }?.key?.let { entries.remove(it) }
    }

    private fun memberIds(now: Long): List<Int> =
        entries.filter { (_, e) -> e.lastInternet?.let { now - it <= MEMBER_TTL_MS } == true }.keys.toList()

    private fun evaluate(origin: Int): Path {
        val e = entries[origin] ?: return Path.INTERNET
        val now = clock()
        val localActive = e.lastLocal?.let { now - it <= TO_INTERNET_AFTER_MS } ?: false
        when (e.path) {
            Path.LOCAL -> if (!localActive) e.path = Path.INTERNET
            Path.INTERNET -> {
                val since = e.localSince
                if (localActive && since != null && now - since >= TO_LOCAL_AFTER_MS) e.path = Path.LOCAL
            }
        }
        return e.path
    }
}
