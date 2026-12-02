package com.motobridge.android.audio

import java.util.concurrent.ConcurrentLinkedQueue
import org.junit.Test
import org.junit.Assert.assertEquals

class PeerQueueTest {
    private fun frame(v: Int): ByteArray {
        val b = ByteArray(MIX_BLOCK * 2)
        for (i in 0 until MIX_BLOCK) { b[i * 2] = (v and 0xFF).toByte(); b[i * 2 + 1] = (v shr 8).toByte() }
        return b
    }

    @Test fun preRollBurstOf11FramesIsKeptWhole() {
        val q = ConcurrentLinkedQueue<Short>()
        for (k in 1..11) enqueuePcm(q, frame(k))
        assertEquals(11 * MIX_BLOCK, q.size)
        assertEquals(1.toShort(), q.peek()) // la primera trama del pre-roll sigue ahi
    }

    @Test fun overflowDropsOldest() {
        val q = ConcurrentLinkedQueue<Short>()
        for (k in 1..40) enqueuePcm(q, frame(k))
        org.junit.Assert.assertTrue(q.size <= (MAX_QUEUE_BLOCKS + 1) * MIX_BLOCK)
        org.junit.Assert.assertTrue(q.peek()!! > 1.toShort())
    }
}
