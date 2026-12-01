package com.motobridge.android.net

/**
 * Códec del protocolo app ↔ relay de internet (docs/INTERNET_RELAY.md).
 * Todo big-endian. Cabecera de 4 bytes: 'M', 0x01, tipo, 0x00. Idéntico byte a
 * byte al InternetRelayPacket de iOS.
 */
object InternetRelayPacket {
    const val MAGIC: Byte = 0x4D
    const val VERSION: Byte = 0x01
    const val MAX_FIELD = 64

    const val RELAY: Byte = 0x02
    const val REGISTER: Byte = 0x20
    const val REGISTER_OK: Byte = 0x21
    const val REJECT: Byte = 0x22
    const val PING: Byte = 0x23
    const val PONG: Byte = 0x24
    const val ROSTER: Byte = 0x25
    const val BYE: Byte = 0x26

    sealed class Message {
        data class RegisterOk(val members: Int) : Message()
        data class Reject(val reason: Int) : Message()
        data class Pong(val t: Long, val roster: List<String>) : Message()
        data class Roster(val roster: List<String>) : Message()
        class Relay(val origin: Int, val packet: Int, val data: ByteArray) : Message() {
            override fun equals(other: Any?) = other is Relay && origin == other.origin &&
                packet == other.packet && data.contentEquals(other.data)
            override fun hashCode() = 31 * (31 * origin + packet) + data.contentHashCode()
        }
    }

    private fun header(type: Byte) = byteArrayOf(MAGIC, VERSION, type, 0)

    private fun field(s: String): ByteArray {
        var b = s.toByteArray(Charsets.UTF_8)
        if (b.size > MAX_FIELD) b = b.copyOf(MAX_FIELD)
        return byteArrayOf(b.size.toByte()) + b
    }

    private fun be32(v: Int) = byteArrayOf((v ushr 24).toByte(), (v ushr 16).toByte(), (v ushr 8).toByte(), v.toByte())

    private fun be64(v: Long) = ByteArray(8) { (v ushr (56 - 8 * it)).toByte() }

    fun encodeRegister(group: String, uid: String, name: String): ByteArray =
        header(REGISTER) + field(group) + field(uid) + field(name)

    fun encodePing(t: Long): ByteArray = header(PING) + be64(t)

    fun encodeBye(): ByteArray = header(BYE)

    fun encodeRelay(origin: Int, packet: Int, data: ByteArray): ByteArray =
        header(RELAY) + be32(origin) + be32(packet) + data

    /** null si el datagrama es ajeno, de otra versión o está truncado. */
    fun decode(b: ByteArray, length: Int = b.size): Message? {
        if (length < 5 || b[0] != MAGIC || b[1] != VERSION) return null
        return when (b[2]) {
            REGISTER_OK -> Message.RegisterOk(b[4].toInt() and 0xFF)
            REJECT -> Message.Reject(b[4].toInt() and 0xFF)
            PONG -> {
                if (length < 13) return null
                val t = u64(b, 4)
                val roster = names(b, length, 12) ?: return null
                Message.Pong(t, roster)
            }
            ROSTER -> Message.Roster(names(b, length, 4) ?: return null)
            RELAY -> {
                if (length < 12) return null
                Message.Relay(u32(b, 4), u32(b, 8), b.copyOfRange(12, length))
            }
            else -> null
        }
    }

    private fun u32(b: ByteArray, i: Int): Int =
        ((b[i].toInt() and 0xFF) shl 24) or ((b[i + 1].toInt() and 0xFF) shl 16) or
            ((b[i + 2].toInt() and 0xFF) shl 8) or (b[i + 3].toInt() and 0xFF)

    private fun u64(b: ByteArray, i: Int): Long {
        var v = 0L
        for (k in 0 until 8) v = (v shl 8) or (b[i + k].toLong() and 0xFF)
        return v
    }

    /** `u8 n` + n×(`u8 len + nombre`) desde `start`. null si está truncado. */
    private fun names(b: ByteArray, length: Int, start: Int): List<String>? {
        if (length <= start) return null
        val n = b[start].toInt() and 0xFF
        var i = start + 1
        val out = ArrayList<String>(n)
        repeat(n) {
            if (i >= length) return null
            val len = b[i].toInt() and 0xFF
            i++
            if (i + len > length) return null
            out.add(String(b, i, len, Charsets.UTF_8))
            i += len
        }
        return out
    }

    /** ID de origen como 8 hex en mayúsculas (igual que PresenceCodec.idString). */
    fun idString(id: Int): String = String.format("%08X", id)
}

/** Servidor del relay escrito como "host:puerto". */
object InternetEndpoint {
    data class Endpoint(val host: String, val port: Int)

    fun parse(text: String): Endpoint? {
        val s = text.trim()
        val colon = s.lastIndexOf(':')
        if (colon < 0) return null
        val host = s.substring(0, colon).trim()
        val portText = s.substring(colon + 1)
        if (host.isEmpty() || portText.isEmpty() || !portText.all { it in '0'..'9' }) return null
        val port = portText.toIntOrNull() ?: return null
        if (port < 1 || port > 65535) return null
        return Endpoint(host, port)
    }
}

/**
 * Regla R (docs/INTERNET_RELAY.md): recuerda qué orígenes se oyen por la red
 * local. Un origen es "activo local" si su última presencia local tiene ≤ 3 s
 * (la presencia sale cada 2 s). El audio de ese origen por internet se descarta.
 */
class LocalOriginTracker(private val clock: () -> Long = System::currentTimeMillis) {
    companion object {
        const val MAX_ORIGINS = 32
        const val ACTIVE_WINDOW_MS = 3000L
    }

    private val seen = HashMap<Int, Long>()

    @Synchronized
    fun noteLocalPresence(origin: Int) {
        if (!seen.containsKey(origin) && seen.size >= MAX_ORIGINS) {
            seen.minByOrNull { it.value }?.key?.let { seen.remove(it) }
        }
        seen[origin] = clock()
    }

    @Synchronized
    fun isActiveLocal(origin: Int): Boolean {
        val t = seen[origin] ?: return false
        return clock() - t <= ACTIVE_WINDOW_MS
    }

    @Synchronized
    fun removeAll() = seen.clear()
}
