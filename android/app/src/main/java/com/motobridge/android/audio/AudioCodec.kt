package com.motobridge.android.audio
/**
 * Códec de audio para el transporte. Igual que en iOS: cada paquete lleva 1 byte
 * de cabecera de códec (0x00 = PCM, 0x01 = Opus, 0x02 = ADPCM IMA) para que el
 * receptor decodifique según el byte de CADA paquete; cada emisor puede elegir uno distinto.
 */
interface AudioCodec {
    val codecId: Byte
    /** Comprime PCM Int16 mono (bytes LE) -> bytes. null = falló: el llamador descarta el bloque
     *  (nunca se envía PCM marcado con el id de otro códec). */
    fun encode(pcm: ByteArray): ByteArray?
    /** Descomprime -> PCM Int16 mono (bytes LE), o null si falla. */
    fun decode(bytes: ByteArray): ByteArray?
}
object CodecId {
    const val PCM: Byte = 0x00
    const val OPUS: Byte = 0x01
    const val ADPCM: Byte = 0x02
}
/** Selector de códec de envío (Ajustes). Se persiste con `id`. */
enum class AudioCodecChoice(val id: String, val label: String) {
    PCM("pcm", "Sin comprimir (PCM)"),
    OPUS("opus", "Opus"),
    ADPCM("adpcm", "ADPCM");
    companion object {
        fun fromId(id: String?) = values().firstOrNull { it.id == id } ?: PCM
    }
}
/** Passthrough PCM: no comprime. Garantiza que el pipeline siempre funcione. */
class PcmCodec : AudioCodec {
    override val codecId = CodecId.PCM
    override fun encode(pcm: ByteArray): ByteArray? = pcm
    override fun decode(bytes: ByteArray): ByteArray? = bytes
}
