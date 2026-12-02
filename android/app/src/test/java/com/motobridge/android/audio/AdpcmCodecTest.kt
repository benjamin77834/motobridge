package com.motobridge.android.audio

import org.junit.Assert.*
import org.junit.Test
import java.security.MessageDigest

/** Mismos vectores, byte a byte, que MotoBridgeTests/CodecTests.swift (iOS y Mac). */
class AdpcmCodecTest {
    private val v1 = shortArrayOf(0, 100, -100, 1000, -1000, 32767, -32768, 0)
    private val v2 = ShortArray(320) { (((it * 997) % 8001) - 4000).toShort() }
    private val v3 = ShortArray(320)
    private val v4 = ShortArray(320) { (Math.abs((it * 400) % 16000 - 8000) - 4000).toShort() }
    private val v2Hex = "60f03a0012233224df1011119f1010119f0101118f0001118f0001118f1000010f0010100f0000010f0010000e0001100f0000010e0010000e0001100f0010000e0010100f0000010e0010100f0000010e0010100f0000010f0010000e0001100f0000010e0010000e0001100f0000010e0001100f0000010e0010100f0000010f0010000e0001100f0000010e0001000e0001100f0000010e0010100f0000010e001000"
    private val v4Hex = "a00f2a00cbcbbbcbbbbcacacbbcb33343433344343423233bccbbbbcbcbbbccbcbca33333443434232333424bbbccbcbcababbbcacac33433334343334434342bbbbbccbcbcababbbcac33344343423233342424bbcbbbbcbcbbbccbcbca33333443434232333424bbbccbcbcababbbcacac33433334343334434342bbbbbccbcbcababbbcac33344343423233342424bbcbbbbcbcbbbccbcbca33333443434232333404"

    private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }
    private fun sha(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }
    private fun voice(n: Int) = ShortArray(320) { k ->
        val t = (n * 320 + k) / 16000.0
        (8000 * (0.6 * Math.sin(2 * Math.PI * 220 * t) + 0.3 * Math.sin(2 * Math.PI * 660 * t) + 0.1 * Math.sin(2 * Math.PI * 1500 * t))).toInt().toShort()
    }

    @Test fun vectorsByteForByte() {
        assertEquals("000053008080f703", hex(AdpcmIma.encode(v1)!!))
        assertArrayEquals(shortArrayOf(0, 2543, 231, 2333, 422, 26481, -29382, -713), AdpcmIma.decode(AdpcmIma.encode(v1)!!))
        val e2 = AdpcmIma.encode(v2)!!
        assertEquals(v2Hex, hex(e2))
        assertEquals("442f960788be43797783f3355af029b5842ec7518a98728c9ef0ac41ba350b2c", sha(e2))
        assertArrayEquals(shortArrayOf(-4000, -2827, -2188, -830, 51, 852, 1871, 3063), AdpcmIma.decode(e2)!!.copyOf(8))
        val e3 = AdpcmIma.encode(v3)!!
        assertArrayEquals(ByteArray(164), e3)
        assertEquals("4b22ee6807a2e4ddfd1bf16851609a7a009f4c6bd5aeb78162f121cb89492f02", sha(e3))
        val e4 = AdpcmIma.encode(v4)!!
        assertEquals(v4Hex, hex(e4))
        assertEquals("a7b481d6caacb9e6de38b65b438d9af36513d4d8778a274580c2f2ade53b2377", sha(e4))
        val d4 = AdpcmIma.decode(e4)!!
        assertEquals(320, d4.size)
        assertTrue((0 until 320).maxOf { Math.abs(v4[it] - d4[it]) } <= 100)
    }

    @Test fun rejectsInvalid() {
        assertNull(AdpcmIma.encode(shortArrayOf(1)))
        assertNull(AdpcmIma.encode(shortArrayOf(1, 2, 3)))
        assertNull(AdpcmIma.decode(byteArrayOf(0, 0, 0, 0)))
        assertNull(AdpcmIma.decode(byteArrayOf(0, 0, 89, 0, 1)))
        assertNull(AdpcmIma.decode(ByteArray(4 + 2001)))
    }

    /** Cada trama es autocontenida: perder o reordenar tramas no cambia como decodifican las demas. */
    @Test fun lossAndReorder() {
        val frames = (0 until 20).map { AdpcmIma.encode(voice(it))!! }
        val reference = frames.map { AdpcmIma.decode(it)!! }
        val order = (0 until 20).filter { it != 3 && it != 7 }.toMutableList()
        val a = order.indexOf(5); val b = order.indexOf(6)
        order[a] = 6; order[b] = 5
        for (i in order) assertArrayEquals("trama $i", reference[i], AdpcmIma.decode(frames[i]))
        val err = (0 until 320).sumOf { Math.abs(voice(5)[it] - reference[5][it]).toDouble() } / 320
        assertTrue(err < 600)
    }

    @Test fun codecClassAndBytesPerFrame() {
        val c = AdpcmCodec()
        val pcm = ByteArray(640) { (it * 7).toByte() }
        val enc = c.encode(pcm)!!
        assertEquals(164, enc.size)
        assertEquals(640, c.decode(enc)!!.size)
        assertEquals(0x02.toByte(), c.codecId)
        println("BYTES_POR_TRAMA ANDROID PCM=641 ADPCM=" + (1 + enc.size))
        assertEquals(165, 1 + enc.size)
    }
}
