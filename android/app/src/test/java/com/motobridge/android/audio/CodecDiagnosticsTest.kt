package com.motobridge.android.audio
import org.junit.Assert.*
import org.junit.Test

/** Camino de envio/recepcion de codec sin Android: bytes identicos a iOS (vectores de AdpcmCodecTest). */
class CodecDiagnosticsTest {
    private fun voice(n: Int) = ShortArray(320) { k ->
        val t = (n * 320 + k) / 16000.0
        (8000 * Math.sin(2 * Math.PI * 220 * t)).toInt().toShort()
    }
    private fun pcmBytes(s: ShortArray) = ByteArray(s.size * 2).also { for (i in s.indices) { it[2 * i] = s[i].toByte(); it[2 * i + 1] = (s[i].toInt() shr 8).toByte() } }
    /** Opus simulado (identidad) para probar el despacho sin MediaCodec. */
    private class FakeOpus : AudioCodec {
        override val codecId = CodecId.OPUS
        override fun encode(pcm: ByteArray) = pcm.copyOf(40)
        override fun decode(bytes: ByteArray) = ByteArray(640)
    }

    @Test fun framePcmAndAdpcmBytesMatchIos() {
        val pcm = pcmBytes(voice(0))
        val p = CodecFramer.frame(PcmCodec(), pcm)!!
        assertEquals(641, p.size); assertEquals(0x00.toByte(), p[0])
        val a = CodecFramer.frame(AdpcmCodec(), pcm)!!
        assertEquals(165, a.size); assertEquals(0x02.toByte(), a[0])
        // mismo payload que AdpcmIma (vectores byte a byte de iOS)
        assertArrayEquals(AdpcmIma.encode(voice(0))!!, a.copyOfRange(1, a.size))
    }

    /** El selector cambia mientras otro hilo arma paquetes: cada paquete debe decodificar con el codec de su propio byte. */
    @Test fun selectorChangeNeverMislabelsPackets() {
        val ref = java.util.concurrent.atomic.AtomicReference<AudioCodec>(PcmCodec())
        val t = Thread { repeat(2000) { ref.set(if (it % 2 == 0) AdpcmCodec() else PcmCodec()) } }
        val rx = ReceiveDecoder { throw IllegalStateException("sin opus") }
        t.start()
        val pcm = pcmBytes(voice(1))
        repeat(2000) {
            val pk = CodecFramer.frame(ref.get(), pcm)!!
            val out = rx.decode("a", pk)
            assertNotNull(out); assertEquals(640, out!!.size)
        }
        t.join()
        assertEquals(0L, rx.snapshot()["a"]!!.failed)
    }

    @Test fun roundTripAdpcmAndPcm() {
        val rx = ReceiveDecoder { throw IllegalStateException() }
        val s = voice(2)
        val dec = rx.decode("x", CodecFramer.frame(AdpcmCodec(), pcmBytes(s))!!)!!
        assertEquals(640, dec.size)
        val err = (0 until 320).sumOf { Math.abs(s[it] - ((dec[2 * it].toInt() and 0xFF) or (dec[2 * it + 1].toInt() shl 8)).toShort()) } / 320
        assertTrue(err < 600)
        assertArrayEquals(pcmBytes(s), rx.decode("y", CodecFramer.frame(PcmCodec(), pcmBytes(s))!!))
        assertEquals("ADPCM", rx.snapshot()["x"]!!.codecName)
        assertEquals(1L, rx.snapshot()["x"]!!.decoded)
    }

    @Test fun opusUnavailableFallsBackAndWarns() {
        val rx = ReceiveDecoder { throw IllegalStateException("sin opus") }
        assertNull(rx.decode("r", byteArrayOf(0x01, 1, 2, 3)))
        assertTrue(rx.opusUnavailable); assertTrue(rx.opusMissingHit)
        assertEquals(1L, rx.snapshot()["r"]!!.failed)
        // ADPCM y PCM siguen funcionando
        assertNotNull(rx.decode("r", CodecFramer.frame(AdpcmCodec(), pcmBytes(voice(3)))!!))
    }

    @Test fun opusDispatchWithFake() {
        val rx = ReceiveDecoder { FakeOpus() }
        val out = rx.decode("o", byteArrayOf(0x01, 9, 9, 9))
        assertEquals(640, out!!.size)
        assertFalse(rx.opusMissingHit)
        assertEquals("Opus", rx.snapshot()["o"]!!.codecName)
    }

    @Test fun unknownCodecIsFlaggedAndDropped() {
        val rx = ReceiveDecoder { FakeOpus() }
        assertNull(rx.decode("old", byteArrayOf(0x07, 1, 2, 3, 4)))
        val st = rx.snapshot()["old"]!!
        assertTrue(st.unknownCodec); assertEquals(1L, st.failed); assertEquals(0L, st.decoded)
        assertTrue(st.codecName.contains("desconocido"))
    }

    @Test fun oddPcmAndAdpcmGarbageCountAsFailures() {
        val rx = ReceiveDecoder { FakeOpus() }
        assertNull(rx.decode("p", byteArrayOf(0x00, 1, 2, 3)))
        assertNull(rx.decode("p", byteArrayOf(0x02, 0, 0, 89.toByte(), 1)))
        assertEquals(2L, rx.snapshot()["p"]!!.failed)
    }

    @Test fun downsample48kTo16k() {
        val src = ShortArray(960) { 1000 }
        val out = PcmRate.to16k(pcmBytes(src), 48000)
        assertEquals(640, out.size)
        assertEquals(1000, ((out[0].toInt() and 0xFF) or (out[1].toInt() shl 8)))
        assertEquals(960 * 2, PcmRate.to16k(pcmBytes(src), 16000).size)
    }

    @Test fun shutdownGateBlocksDeferredRestart() {
        val g = ShutdownGate()
        var starts = 0
        assertTrue(g.runIfActive { starts++ })
        g.shutDown()
        assertFalse(g.runIfActive { starts++ })
        assertEquals(1, starts); assertTrue(g.isShutDown)
        g.reopen()
        assertTrue(g.runIfActive { starts++ })
    }
}
