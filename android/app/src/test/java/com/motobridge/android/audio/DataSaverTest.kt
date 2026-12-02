package com.motobridge.android.audio

import com.motobridge.android.net.InternetPathSelector
import com.motobridge.android.net.ListenMode
import org.junit.Assert.*
import org.junit.Test

/** Mismos casos que MotoBridgeTests/DataSaverTests.swift. */
class DataSaverTest {
    private fun frame(amp: Double, n: Int = 0): ByteArray {
        val out = ByteArray(640)
        for (k in 0 until 320) {
            val t = (n * 320 + k) / 16000.0
            val v = (amp * (0.7 * Math.sin(2 * Math.PI * 300 * t) + 0.3 * Math.sin(2 * Math.PI * 900 * t))).toInt()
            out[2 * k] = (v and 0xFF).toByte(); out[2 * k + 1] = ((v shr 8) and 0xFF).toByte()
        }
        return out
    }
    private val silence get() = ByteArray(640)

    @Test fun silenceSendsNothing() {
        val g = VoiceActivityGate()
        var sent = 0
        repeat(3000) { sent += g.process(silence).size }
        assertEquals(0, sent)
        assertFalse(g.isActive)
    }

    @Test fun preRollAndHangoverDoNotCutStartOrEnd() {
        val g = VoiceActivityGate()
        val all = ArrayList<ByteArray>()
        for (i in 0 until 30) all.add(ByteArray(640).also { it[638] = i.toByte() })   // silencio distinguible por trama
        val voiceStart = all.size
        for (i in 0 until 50) all.add(frame(8000.0, i))
        val voiceEnd = all.size
        repeat(100) { all.add(silence) }
        val out = ArrayList<ByteArray>()
        var lastSent = -1
        all.forEachIndexed { i, f ->
            val r = g.process(f)
            out.addAll(r)
            if (r.isNotEmpty()) lastSent = i
        }
        fun has(f: ByteArray) = out.any { it === f }
        assertTrue(has(all[voiceStart]))
        for (i in voiceStart - VoiceActivityGate.PRE_ROLL_FRAMES until voiceStart) assertTrue("pre-roll $i", has(all[i]))
        assertEquals(VoiceActivityGate.HANGOVER_FRAMES, lastSent - (voiceEnd - 1))
        assertEquals(100, out.size)   // 10 pre-roll + 50 voz + 40 hangover
    }

    @Test fun pauseShorterThanHangoverStaysOpen() {
        val g = VoiceActivityGate()
        for (i in 0 until 20) g.process(frame(8000.0, i))
        var sent = 0
        repeat(30) { sent += g.process(silence).size }
        assertEquals(30, sent)
        assertEquals(1, g.process(frame(8000.0, 1)).size)
    }

    @Test fun stationaryWindRaisesThresholdAndStops() {
        val g = VoiceActivityGate()
        var seed = 42L
        var late = 0
        for (i in 0 until 3000) {
            val f = ByteArray(640)
            for (k in 0 until 320) {
                seed = seed * 6364136223846793005L + 1442695040888963407L
                val v = (((seed ushr 33) % 3401L) - 1700L).toInt()
                f[2 * k] = (v and 0xFF).toByte(); f[2 * k + 1] = ((v shr 8) and 0xFF).toByte()
            }
            val n = g.process(f).size
            if (i >= 1500) late += n
        }
        assertEquals(0, late)
        assertTrue(g.process(frame(30000.0, 0)).isNotEmpty())
    }

    @Test fun listenModeDeepAfter300sAndImmediateExit() {
        var now = 1_000_000L
        val lm = ListenMode { now }
        assertFalse(lm.isDeep)
        assertEquals(2000L, lm.internetPresenceIntervalMs)
        now += 299_000; assertFalse(lm.isDeep)
        now += 1_000; assertTrue(lm.isDeep)
        assertEquals(8000L, lm.internetPresenceIntervalMs)
        lm.noteVoice()
        assertFalse(lm.isDeep)
        assertEquals(2000L, lm.internetPresenceIntervalMs)
    }

    @Test fun selectorKeepsPathInDeepListen() {
        var now = 1_000_000L
        val sel = InternetPathSelector { now }
        val o = 0xAB
        for (i in 0 until 12) {
            sel.noteLocal(o)
            if (i % 2 == 0) sel.noteInternet(o)
            now += 1000
        }
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(o))
        sel.deepListen = true
        for (i in 0 until 120) {
            sel.noteLocal(o)
            if (i % 8 == 0) sel.noteInternet(o)
            now += 1000
            assertTrue("miembro caduco en $i s", sel.isMember(o))
            assertEquals("cambio de camino en $i s", InternetPathSelector.Path.LOCAL, sel.path(o))
        }
        sel.deepListen = false
        now += 9000
        assertFalse(sel.isMember(o))
    }
}
