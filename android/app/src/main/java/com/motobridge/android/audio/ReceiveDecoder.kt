package com.motobridge.android.audio

/** Estadisticas de recepcion de UN emisor (diagnostico de codec). */
data class CodecStats(
    /** Ultimo byte de codec recibido (0 PCM, 1 Opus, 2 ADPCM, otro = desconocido). */
    val lastCodecByte: Int,
    val decoded: Long,
    val failed: Long,
    /** El emisor mando un byte de codec que esta version no entiende (app vieja o mas nueva). */
    val unknownCodec: Boolean,
) {
    val codecName: String get() = CodecNames.of(lastCodecByte)
}

object CodecNames {
    fun of(b: Int): String = when (b) {
        0 -> "PCM"; 1 -> "Opus"; 2 -> "ADPCM"
        else -> "desconocido (0x%02x)".format(b and 0xFF)
    }
}

/** Arma el paquete de envio: 1 byte de codec + payload. El codec se lee UNA sola vez por llamada, asi
 *  el byte siempre corresponde al payload aunque el selector cambie desde otro hilo. null = fallo (se descarta). */
object CodecFramer {
    fun frame(codec: AudioCodec, pcm: ByteArray): ByteArray? {
        val payload = codec.encode(pcm) ?: return null
        val packet = ByteArray(payload.size + 1)
        packet[0] = codec.codecId
        System.arraycopy(payload, 0, packet, 1, payload.size)
        return packet
    }
}

/**
 * Decodifica paquetes recibidos segun el byte de CADA paquete (0x00 PCM, 0x01 Opus, 0x02 ADPCM) y cuenta
 * aciertos/fallos por emisor. Sin dependencias de Android: `opusFactory` crea un decodificador Opus por emisor
 * (puede lanzar si el equipo no tiene Opus; entonces los paquetes Opus se descartan y se cuentan como fallos).
 */
class ReceiveDecoder(private val opusFactory: () -> AudioCodec) {
    private class Counter { var last = -1; var ok = 0L; var bad = 0L; var unknown = false }
    private val adpcm = AdpcmCodec()
    private val opus = HashMap<String, AudioCodec>()
    private val stats = LinkedHashMap<String, Counter>()
    @Volatile var opusUnavailable = false
        private set
    /** true si algun paquete Opus se descarto porque este equipo no tiene decodificador Opus. */
    @Volatile var opusMissingHit = false
        private set

    /** Devuelve PCM16 LE a 16 kHz, o null si el paquete se descarta (nunca se trata como PCM lo que no lo es). */
    @Synchronized
    fun decode(peerId: String, packet: ByteArray): ByteArray? {
        if (packet.size <= 1) return null
        val b = packet[0]
        val c = stats.getOrPut(peerId) {
            if (stats.size >= MAX_PEERS) stats.keys.firstOrNull()?.let { stats.remove(it) }
            Counter()
        }
        c.last = b.toInt() and 0xFF
        val payload = packet.copyOfRange(1, packet.size)
        val out: ByteArray? = when (b) {
            CodecId.PCM -> if (payload.size % 2 == 0) payload else null
            CodecId.ADPCM -> adpcm.decode(payload)
            CodecId.OPUS -> opusFor(peerId)?.decode(payload).also { if (opusUnavailable) opusMissingHit = true }
            else -> { c.unknown = true; null }
        }
        if (out == null || out.size < 2) { c.bad++; return null }
        c.ok++
        return out
    }

    @Synchronized
    fun snapshot(): Map<String, CodecStats> =
        stats.mapValues { CodecStats(it.value.last, it.value.ok, it.value.bad, it.value.unknown) }

    @Synchronized
    fun release() {
        opus.values.forEach { (it as? OpusCodec)?.release() }
        opus.clear()
    }

    private fun opusFor(peerId: String): AudioCodec? {
        opus[peerId]?.let { return it }
        if (opusUnavailable) return null
        if (opus.size >= MAX_OPUS) opus.keys.firstOrNull()?.let { (opus.remove(it) as? OpusCodec)?.release() }
        val d = try { opusFactory() } catch (e: Exception) { opusUnavailable = true; return null }
        opus[peerId] = d
        return d
    }

    companion object { const val MAX_PEERS = 32; const val MAX_OPUS = 8 }
}

/** Conversion de tasa de muestreo de PCM16 LE (el decodificador Opus de MediaCodec puede entregar 48 kHz). */
object PcmRate {
    /** Reduce `src` (Hz) a 16 kHz promediando grupos de `src/16000` muestras. Si no es multiplo entero, devuelve igual. */
    fun to16k(pcm: ByteArray, src: Int): ByteArray {
        if (src <= 16000 || src % 16000 != 0) return pcm
        val k = src / 16000
        val n = pcm.size / 2 / k
        val out = ByteArray(n * 2)
        for (i in 0 until n) {
            var sum = 0
            for (j in 0 until k) {
                val p = (i * k + j) * 2
                sum += ((pcm[p].toInt() and 0xFF) or (pcm[p + 1].toInt() shl 8)).toShort().toInt()
            }
            val v = sum / k
            out[2 * i] = (v and 0xFF).toByte(); out[2 * i + 1] = ((v shr 8) and 0xFF).toByte()
        }
        return out
    }
}

/** Una vez apagado, ningun reinicio diferido (temporizadores, Handler) puede volver a arrancar el bridge. */
class ShutdownGate {
    @Volatile var isShutDown = false
        private set
    fun shutDown() { isShutDown = true }
    fun reopen() { isShutDown = false }
    /** Ejecuta `block` solo si no se apago. Devuelve si corrio. */
    fun runIfActive(block: () -> Unit): Boolean { if (isShutDown) return false; block(); return true }
}
