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
        /** En escucha profunda la presencia por internet llega cada 8 s: la caducidad de miembros sube a 30 s. */
        const val DEEP_MEMBER_TTL_MS = 30000L
        const val MAX_ORIGINS = 32
        /** Un rider "cerca" solo corta internet si de él llegó audio local en ≤ este tiempo. */
        const val AUDIO_CONFIRM_TTL_MS = 30000L
    }
    /** Contadores de audio por origen y camino (diagnóstico). */
    data class AudioStats(val local: Int = 0, val internet: Int = 0, val duplicatesDropped: Int = 0)
    private class Entry {
        var lastLocalAudio: Long? = null
        var statLocal = 0
        var statInternet = 0
        var statDup = 0
        var lastLocal: Long? = null
        var localSince: Long? = null
        var lastInternet: Long? = null
        var path = Path.INTERNET
    }
    private val entries = HashMap<Int, Entry>()
    /** true en escucha profunda: usa DEEP_MEMBER_TTL_MS en vez de MEMBER_TTL_MS. */
    @Volatile var deepListen = false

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

    /** Llegó AUDIO local de este origen: refresca la cercanía y confirma que su audio local llega. */
    @Synchronized
    fun noteLocalAudio(origin: Int) {
        noteLocal(origin)
        val e = entry(origin)
        e.lastLocalAudio = clock()
        e.statLocal++
    }
    /**
     * Llegó AUDIO de este origen por el relay. false solo si el mismo origen entregó audio por la red
     * local en los últimos RULE_R_WINDOW_MS (duplicado real); si no, debe sonar aunque la presencia diga "cerca".
     */
    @Synchronized
    fun acceptInternetAudio(origin: Int): Boolean {
        val now = clock()
        val e = entry(origin)
        e.lastInternet = now
        val dup = e.lastLocalAudio?.let { now - it <= RULE_R_WINDOW_MS } == true
        if (dup) e.statDup++ else e.statInternet++
        return !dup
    }
    /** El mismo paquete (originId+packetId) ya había llegado por otro camino. */
    @Synchronized
    fun noteDuplicateDropped(origin: Int) { val e = entry(origin); e.lastInternet = clock(); e.statDup++ }
    @Synchronized
    fun audioStats(): Map<Int, AudioStats> = entries.mapValues { AudioStats(it.value.statLocal, it.value.statInternet, it.value.statDup) }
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
        val now = clock()
        return members.any { id ->
            if (evaluate(id) == Path.INTERNET) return@any true
            // Cerca por presencia, pero sin audio local confirmado: se sigue mandando por internet.
            val t = entries[id]?.lastLocalAudio ?: return@any true
            now - t > AUDIO_CONFIRM_TTL_MS
        }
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
        entries.filter { (_, e) -> e.lastInternet?.let { now - it <= (if (deepListen) DEEP_MEMBER_TTL_MS else MEMBER_TTL_MS) } == true }.keys.toList()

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
