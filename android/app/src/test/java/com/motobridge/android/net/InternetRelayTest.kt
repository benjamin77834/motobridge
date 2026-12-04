package com.motobridge.android.net

import org.junit.Assert.*
import org.junit.Test

/** Mismos vectores que MotoBridgeTests/InternetRelayTests.swift. */
class InternetRelayTest {
    private fun b(vararg v: Int) = ByteArray(v.size) { v[it].toByte() }
    private fun dec(vararg v: Int) = InternetRelayPacket.decode(b(*v))

    @Test fun defaultServerFallbackAndMigration() {
        assertEquals("monogateway.monkeyfon.com", InternetEndpoint.resolve("")?.host)
        assertEquals(47800, InternetEndpoint.resolve("  ")?.port)
        assertEquals(1234, InternetEndpoint.resolve("relay.example.com:1234")?.port)
        assertNull(InternetEndpoint.resolve("basura"))
        assertEquals("", InternetEndpoint.migratedSaved("1.2.3.4:47800"))
        assertEquals("relay.example.com:47800", InternetEndpoint.migratedSaved("relay.example.com:47800"))
    }
    @Test fun shareTextAndExtractCode() {
        val t = InternetEndpoint.shareText("", " NrFepuDKN4Wtkvrx ")
        assertTrue(t.contains("Servidor: monogateway.monkeyfon.com:47800"))
        assertTrue(t.contains("Código: NrFepuDKN4Wtkvrx"))
        assertEquals("NrFepuDKN4Wtkvrx", InternetEndpoint.extractCode(t))
        assertEquals("abc", InternetEndpoint.extractCode("abc"))
    }
    @Test fun registerVector() {
        val d = InternetRelayPacket.encodeRegister("g", "u1", "Ana")
        assertArrayEquals(b(0x4D, 1, 0x20, 0, 1, 0x67, 2, 0x75, 0x31, 3, 0x41, 0x6E, 0x61), d)
    }

    @Test fun registerTruncatesFieldsTo64Bytes() {
        val d = InternetRelayPacket.encodeRegister("g".repeat(70), "u", "n")
        assertEquals(64, d[4].toInt())
        assertEquals(4 + 1 + 64 + 2 + 2, d.size)
    }

    @Test fun pingByeVectors() {
        assertArrayEquals(b(0x4D, 1, 0x23, 0, 0, 0, 0, 0, 0, 0, 0, 42), InternetRelayPacket.encodePing(42))
        assertArrayEquals(b(0x4D, 1, 0x26, 0), InternetRelayPacket.encodeBye())
    }

    @Test fun relayVectorAndRoundTrip() {
        val d = InternetRelayPacket.encodeRelay(0x01020304, 5, "hola".toByteArray())
        assertArrayEquals(b(0x4D, 1, 0x02, 0, 1, 2, 3, 4, 0, 0, 0, 5, 0x68, 0x6F, 0x6C, 0x61), d)
        assertEquals(InternetRelayPacket.Message.Relay(0x01020304, 5, "hola".toByteArray()), InternetRelayPacket.decode(d))
    }

    @Test fun relayWithHighBitOriginId() {
        val d = InternetRelayPacket.encodeRelay(-1, Int.MIN_VALUE, ByteArray(0))
        assertArrayEquals(b(0x4D, 1, 0x02, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0x80, 0, 0, 0), d)
        val m = InternetRelayPacket.decode(d) as InternetRelayPacket.Message.Relay
        assertEquals(-1, m.origin)
        assertEquals("FFFFFFFF", InternetRelayPacket.idString(m.origin))
    }

    @Test fun decodeControl() {
        assertEquals(InternetRelayPacket.Message.RegisterOk(3), dec(0x4D, 1, 0x21, 0, 3))
        assertEquals(InternetRelayPacket.Message.Reject(1), dec(0x4D, 1, 0x22, 0, 1))
        assertEquals(InternetRelayPacket.Message.Pong(42, listOf("Beto")),
            dec(0x4D, 1, 0x24, 0, 0, 0, 0, 0, 0, 0, 0, 42, 1, 4, 0x42, 0x65, 0x74, 0x6F))
        assertEquals(InternetRelayPacket.Message.Roster(listOf("A", "B")),
            dec(0x4D, 1, 0x25, 0, 2, 1, 0x41, 1, 0x42))
    }

    @Test fun truncatedAndForeign() {
        assertNull(InternetRelayPacket.decode(ByteArray(0)))
        assertNull(dec(0x4D, 1, 0x21, 0))
        assertNull(dec(0x4D, 1, 0x24, 0, 0, 0, 0, 0))
        assertNull(dec(0x4D, 1, 0x24, 0, 0, 0, 0, 0, 0, 0, 0, 42, 1, 9, 0x42))
        assertNull(dec(0x4D, 1, 0x25, 0, 2, 1, 0x41))
        assertNull(dec(0x4D, 1, 0x02, 0, 0, 0, 0, 1, 0, 0))
        assertNull(dec(0x58, 1, 0x21, 0, 1))
        assertNull(dec(0x4D, 2, 0x21, 0, 1))
        assertNull(dec(0x4D, 1, 0x7F, 0, 1))
    }

    @Test fun decodeHonorsLength() {
        val buf = b(0x4D, 1, 0x02, 0, 0, 0, 0, 1, 0, 0, 0, 2, 9, 9, 9, 9)
        val m = InternetRelayPacket.decode(buf, 13) as InternetRelayPacket.Message.Relay
        assertArrayEquals(b(9), m.data)
    }

    @Test fun endpointParse() {
        assertEquals("relay.example.com", InternetEndpoint.parse("relay.example.com:47800")?.host)
        assertEquals(47800, InternetEndpoint.parse(" 1.2.3.4:47800 ")?.port)
        assertEquals("monogateway.monkeyfon.com", InternetEndpoint.parse("monogateway.monkeyfon.com:47800")?.host)
        assertEquals(47800, InternetEndpoint.parse("monogateway.monkeyfon.com:47800")?.port)
        assertNull(InternetEndpoint.parse("1.2.3.4"))
        assertNull(InternetEndpoint.parse(":47800"))
        assertNull(InternetEndpoint.parse("h:0"))
        assertNull(InternetEndpoint.parse("h:65536"))
        assertNull(InternetEndpoint.parse("h:"))
        assertNull(InternetEndpoint.parse("h:80a"))
        assertEquals(65535, InternetEndpoint.parse("h:65535")?.port)
    }
}
