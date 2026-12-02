package com.motobridge.android.audio

/**
 * Detector de actividad de voz por energía ("ahorro de datos"). Kotlin puro, mismos parámetros que
 * VoiceActivityGate.swift. Se aplica por trama de 20 ms (320 muestras Int16 LE) DESPUÉS del realce y
 * ANTES de codificar; devuelve las tramas que hay que enviar (vacío = no enviar nada).
 * - Suelo de ruido adaptativo: baja al instante; sube 1 %/trama en espera, 0,5 %/trama mientras se envía;
 *   tope 0,05. Umbral = max(suelo × 3, 0,02).
 * - Pre-roll: las últimas 10 tramas (200 ms) salen con la primera trama con voz. Hangover: 40 tramas (800 ms).
 */
class VoiceActivityGate {
    companion object {
        const val PRE_ROLL_FRAMES = 10
        const val HANGOVER_FRAMES = 40
        const val MIN_THRESHOLD = 0.02f
        const val THRESHOLD_FACTOR = 3f
        const val MIN_FLOOR = 0.0005f
        const val MAX_FLOOR = 0.05f
        const val IDLE_RISE = 1.01f
        const val ACTIVE_RISE = 1.005f

        /** RMS normalizado 0..1 de una trama PCM Int16 LE. */
        fun rms(frame: ByteArray): Float {
            val n = frame.size / 2
            if (n == 0) return 0f
            var sum = 0.0
            for (i in 0 until n) {
                val v = ((frame[2 * i].toInt() and 0xFF) or (frame[2 * i + 1].toInt() shl 8)).toShort() / 32768.0
                sum += v * v
            }
            return Math.sqrt(sum / n).toFloat()
        }
    }
    @Volatile var isActive = false
        private set
    var noiseFloor = MIN_FLOOR
        private set
    private var hangover = 0
    private val preRoll = ArrayDeque<ByteArray>()

    val threshold: Float get() = maxOf(noiseFloor * THRESHOLD_FACTOR, MIN_THRESHOLD)

    @Synchronized
    fun process(frame: ByteArray): List<ByteArray> {
        val level = rms(frame)
        val voice = level > threshold
        noiseFloor = if (level < noiseFloor) maxOf(MIN_FLOOR, level)
        else minOf(MAX_FLOOR, noiseFloor * (if (isActive) ACTIVE_RISE else IDLE_RISE))
        if (voice) {
            hangover = HANGOVER_FRAMES
            if (!isActive) {
                isActive = true
                val out = preRoll.toMutableList().also { it.add(frame) }
                preRoll.clear()
                return out
            }
            return listOf(frame)
        }
        if (isActive) {
            if (hangover > 0) { hangover--; return listOf(frame) }
            isActive = false
        }
        preRoll.addLast(frame)
        while (preRoll.size > PRE_ROLL_FRAMES) preRoll.removeFirst()
        return emptyList()
    }

    @Synchronized
    fun reset() { isActive = false; hangover = 0; preRoll.clear() }
}
