package com.motobridge.android.audio

/**
 * ADPCM IMA de 4 bits por muestra (códec 0x02). Kotlin puro (corre en JVM), mismas tablas y reglas que
 * AdpcmCodec.swift: los bytes producidos son idénticos. Cada trama es autocontenida (predictor + índice
 * iniciales en la cabecera), así que perder o reordenar tramas no afecta a las demás. Formato: PROTOCOL.md.
 *
 * Trama = predictor Int16 LE (= muestra[0]) + índice 0..88 + reservado 0 + nibbles de muestra[1..]
 * (nibble bajo primero, más un nibble 0 de relleno).
 */
object AdpcmIma {
    private val STEP = intArrayOf(
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80,
        88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598,
        658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327,
        3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289,
        16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    )
    private val INDEX_ADJ = intArrayOf(-1, -1, -1, -1, 2, 4, 6, 8)
    const val HEADER_BYTES = 4
    const val MAX_FRAME_BYTES = 4 + 2000

    /** Comprime muestras (cantidad par ≥ 2). null si el conteo no es válido. */
    fun encode(s: ShortArray): ByteArray? {
        if (s.size < 2 || s.size % 2 != 0) return null
        var total = 0
        for (k in 1 until s.size) total += Math.abs(s[k].toInt() - s[k - 1].toInt())
        val avg = total / (s.size - 1)
        var index = 88
        for (i in STEP.indices) if (STEP[i] >= avg) { index = i; break }
        var p = s[0].toInt()
        val out = ByteArray(HEADER_BYTES + s.size / 2)
        out[0] = (p and 0xFF).toByte(); out[1] = ((p shr 8) and 0xFF).toByte(); out[2] = index.toByte(); out[3] = 0
        for (k in 1..s.size) {
            val c: Int
            if (k < s.size) {
                var step = STEP[index]
                var diff = s[k].toInt() - p
                var code = 0
                if (diff < 0) { code = 8; diff = -diff }
                var vp = step shr 3
                if (diff >= step) { code = code or 4; diff -= step; vp += step }
                step = step shr 1
                if (diff >= step) { code = code or 2; diff -= step; vp += step }
                step = step shr 1
                if (diff >= step) { code = code or 1; vp += step }
                p = (if (code and 8 != 0) p - vp else p + vp).coerceIn(-32768, 32767)
                index = (index + INDEX_ADJ[code and 7]).coerceIn(0, 88)
                c = code
            } else c = 0   // nibble de relleno
            val pos = HEADER_BYTES + (k - 1) / 2
            if ((k - 1) % 2 == 0) out[pos] = c.toByte() else out[pos] = (out[pos].toInt() or (c shl 4)).toByte()
        }
        return out
    }

    /** Descomprime una trama. null si es demasiado corta/larga o el índice es inválido. */
    fun decode(b: ByteArray): ShortArray? {
        if (b.size <= HEADER_BYTES || b.size > MAX_FRAME_BYTES) return null
        var p = ((b[0].toInt() and 0xFF) or (b[1].toInt() shl 8)).toShort().toInt()
        var index = b[2].toInt() and 0xFF
        if (index > 88) return null
        val n = (b.size - HEADER_BYTES) * 2
        val out = ShortArray(n)
        out[0] = p.toShort()
        // Salen 2 * (len - 4) muestras: muestra[0] + los nibbles de datos; el último nibble es relleno y no se emite.
        for (i in 1 until n) {
            val byte = b[HEADER_BYTES + (i - 1) / 2].toInt() and 0xFF
            val c = if ((i - 1) % 2 == 0) byte and 15 else byte shr 4
            val step = STEP[index]
            var vp = step shr 3
            if (c and 4 != 0) vp += step
            if (c and 2 != 0) vp += step shr 1
            if (c and 1 != 0) vp += step shr 2
            p = (if (c and 8 != 0) p - vp else p + vp).coerceIn(-32768, 32767)
            index = (index + INDEX_ADJ[c and 7]).coerceIn(0, 88)
            out[i] = p.toShort()
        }
        return out
    }
}

/** ADPCM sobre PCM Int16 little-endian en ByteArray. */
class AdpcmCodec : AudioCodec {
    override val codecId = CodecId.ADPCM
    override fun encode(pcm: ByteArray): ByteArray? {
        val n = pcm.size / 2
        val s = ShortArray(n) { ((pcm[2 * it].toInt() and 0xFF) or (pcm[2 * it + 1].toInt() shl 8)).toShort() }
        return AdpcmIma.encode(s)
    }
    override fun decode(bytes: ByteArray): ByteArray? {
        val s = AdpcmIma.decode(bytes) ?: return null
        val out = ByteArray(s.size * 2)
        for (i in s.indices) { out[2 * i] = (s[i].toInt() and 0xFF).toByte(); out[2 * i + 1] = ((s[i].toInt() shr 8) and 0xFF).toByte() }
        return out
    }
}
