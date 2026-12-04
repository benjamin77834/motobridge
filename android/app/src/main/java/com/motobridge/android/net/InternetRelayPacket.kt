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

    /** Servidor fijo por defecto. Solo se cambia a mano en el campo de servidor. */
    const val DEFAULT_SERVER = "monogateway.monkeyfon.com:47800"

    /** Servidor efectivo: el texto si no está vacío; si está vacío, el dominio fijo. Texto inválido -> null. */
    fun resolve(text: String): Endpoint? = parse(text.trim().ifEmpty { DEFAULT_SERVER })

    /** Valor guardado de versiones anteriores: una IP literal se descarta para usar el dominio fijo. */
    fun migratedSaved(text: String): String {
        val ep = parse(text) ?: return text
        val parts = ep.host.split('.')
        val isIPv4 = parts.size == 4 && parts.all { it.isNotEmpty() && it.all { c -> c in '0'..'9' } }
        return if (isIPv4) "" else text
    }

    /** Texto para compartir con otro rider. */
    fun shareText(server: String, code: String): String {
        val s = server.trim().ifEmpty { DEFAULT_SERVER }
        return "Mono Bridge: grupo por internet\nServidor: $s\nCódigo: ${code.trim()}"
    }

    /** Si se pega el texto compartido, extrae solo el código; si no, devuelve el texto tal cual. */
    fun extractCode(text: String): String {
        val i = text.indexOf("Código:")
        if (i < 0) return text
        return text.substring(i + "Código:".length).trim().split(Regex("\\s+")).firstOrNull() ?: ""
    }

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
