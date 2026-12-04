package com.motobridge.android.audio

import android.media.MediaCodec
import android.media.MediaFormat
import android.util.Log
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Códec Opus para Android usando MediaCodec (nativo, sin dependencias externas).
 *
 * NOTA honesta: el Opus de MediaCodec en tiempo real es delicado y varía entre fabricantes (el codificador
 * solo existe desde Android 10 en la mayoría de equipos; NO se pudo probar en hardware). Si el constructor
 * lanza, AudioIO usa PCM. Reglas:
 * - `encode` devuelve null si MediaCodec no entrega un paquete: el bloque se descarta (nunca PCM marcado como Opus).
 * - Se ignora la salida BUFFER_FLAG_CODEC_CONFIG (cabecera de configuración, no es audio).
 * - El decodificador recibe csd-0 (OpusHead), csd-1 (retardo del códec) y csd-2 (pre-roll), que exige Android.
 * - Un decodificador por emisor (lo gestiona AudioIO); la clase es `synchronized`.
 * Parámetros: 16 kHz mono, 24 kbps, tramas de 20 ms (320 muestras).
 */
class OpusCodec : AudioCodec {
    override val codecId = CodecId.OPUS
    companion object {
        private const val TAG = "MotoBridgeOpus"
        private const val SAMPLE_RATE = 16000
        private const val MIME = MediaFormat.MIMETYPE_AUDIO_OPUS
        private const val INPUT_TIMEOUT_US = 5000L
        private const val OUTPUT_TIMEOUT_US = 20000L
        private const val PRE_SKIP = 312
        private const val CODEC_DELAY_NS = 6_500_000L   // 312 muestras a 48 kHz
        private const val SEEK_PRE_ROLL_NS = 80_000_000L

        /** OpusHead (19 bytes): versión 1, 1 canal, pre-skip, tasa de entrada, ganancia 0, mapeo 0. */
        fun opusHead(): ByteArray = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("OpusHead".toByteArray(Charsets.US_ASCII)); put(1); put(1)
            putShort(PRE_SKIP.toShort()); putInt(SAMPLE_RATE); putShort(0); put(0)
        }.array()
        private fun longLE(v: Long): ByteBuffer = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(v).apply { flip() }
    }
    private val encoder: MediaCodec
    private val decoder: MediaCodec
    private var ptsUs = 0L
    /** Tasa real de la salida de cada MediaCodec (el decodificador Opus de Android suele entregar 48 kHz aunque
     *  el stream sea de 16 kHz; sin convertir, la voz saldria 3 veces mas lenta y grave). */
    private var decoderRate = 0
    init {
        val encFormat = MediaFormat.createAudioFormat(MIME, SAMPLE_RATE, 1).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, 24000)
        }
        val decFormat = MediaFormat.createAudioFormat(MIME, SAMPLE_RATE, 1).apply {
            setByteBuffer("csd-0", ByteBuffer.wrap(opusHead()))
            setByteBuffer("csd-1", longLE(CODEC_DELAY_NS))
            setByteBuffer("csd-2", longLE(SEEK_PRE_ROLL_NS))
        }
        encoder = MediaCodec.createEncoderByType(MIME).apply {
            configure(encFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            start()
        }
        decoder = try {
            MediaCodec.createDecoderByType(MIME).apply { configure(decFormat, null, null, 0); start() }
        } catch (e: Exception) {
            try { encoder.release() } catch (_: Exception) {}
            throw e
        }
        Log.i(TAG, "Opus MediaCodec inicializado")
    }

    @Synchronized
    override fun encode(pcm: ByteArray): ByteArray? = try {
        process(encoder, pcm)
    } catch (e: Exception) {
        Log.w(TAG, "encode falló: ${e.message}")
        null
    }

    @Synchronized
    override fun decode(bytes: ByteArray): ByteArray? {
        if (bytes.isEmpty() || bytes.size > 4000) return null
        return try {
            process(decoder, bytes)?.let { toWireRate(it) }
        } catch (e: Exception) {
            Log.w(TAG, "decode falló: ${e.message}")
            null
        }
    }

    /** Lleva la salida del decodificador a 16 kHz: por la tasa informada o, si no la informo, por el tamano
     *  (una trama de 20 ms a 48 kHz son 1920 bytes). */
    private fun toWireRate(pcm: ByteArray): ByteArray {
        val rate = if (decoderRate > 0) decoderRate else if (pcm.size == 1920) 48000 else SAMPLE_RATE
        return PcmRate.to16k(pcm, rate)
    }

    @Synchronized
    fun release() {
        try { encoder.stop(); encoder.release() } catch (_: Exception) {}
        try { decoder.stop(); decoder.release() } catch (_: Exception) {}
    }

    /** Entra un bloque y devuelve la primera salida que no sea de configuración; null si no hay. */
    private fun process(codec: MediaCodec, input: ByteArray): ByteArray? {
        val inIndex = codec.dequeueInputBuffer(INPUT_TIMEOUT_US)
        if (inIndex < 0) return null
        val inBuf: ByteBuffer = codec.getInputBuffer(inIndex) ?: return null
        inBuf.clear()
        inBuf.put(input)
        codec.queueInputBuffer(inIndex, 0, input.size, ptsUs, 0)
        ptsUs += 20_000
        val info = MediaCodec.BufferInfo()
        var result: ByteArray? = null
        var timeout = OUTPUT_TIMEOUT_US
        while (true) {
            val outIndex = codec.dequeueOutputBuffer(info, timeout)
            if (outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                if (codec === decoder) {
                    val f = codec.outputFormat
                    if (f.containsKey(MediaFormat.KEY_SAMPLE_RATE)) decoderRate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                }
                continue
            }
            if (outIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) continue
            if (outIndex < 0) break   // sin más salida: lo que ya haya se devuelve
            val outBuf = codec.getOutputBuffer(outIndex)
            if (outBuf != null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                val chunk = ByteArray(info.size)
                outBuf.position(info.offset); outBuf.get(chunk)
                result = chunk   // si hay varias salidas pendientes se queda con la más reciente
            }
            codec.releaseOutputBuffer(outIndex, false)
            if (result != null) timeout = 0
        }
        return result
    }
}
