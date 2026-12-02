package com.motobridge.android.audio

import java.util.concurrent.ConcurrentLinkedQueue

/** Bloque de 20 ms a 16 kHz. */
const val MIX_BLOCK = 320

/**
 * Tope de la cola por peer: pre-roll del VAD (10 tramas) + la trama actual + 3 de colchon.
 * Una rafaga de pre-roll entra entera; solo se descarta lo viejo si se supera este tope.
 */
const val MAX_QUEUE_BLOCKS = 14

/** Anade `n` muestras Int16 LE de `bytes` a la cola, recortando lo mas viejo si pasa del tope. */
fun enqueuePcm(q: ConcurrentLinkedQueue<Short>, bytes: ByteArray, maxBlocks: Int = MAX_QUEUE_BLOCKS) {
    val n = bytes.size / 2
    if (n == 0) return
    val maxQueue = MIX_BLOCK * maxBlocks
    while (q.size > maxQueue) q.poll()
    for (i in 0 until n) {
        val lo = bytes[i * 2].toInt() and 0xFF
        val hi = bytes[i * 2 + 1].toInt()
        q.add(((hi shl 8) or lo).toShort())
    }
}
