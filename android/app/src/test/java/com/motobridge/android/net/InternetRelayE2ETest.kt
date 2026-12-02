package com.motobridge.android.net

import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * Extremo a extremo contra un relay real. Solo corre con RELAY_HOST, RELAY_PORT y
 * RELAY_GROUP en el entorno (nada se guarda en el repo); si no, se omite.
 */
class InternetRelayE2ETest {
    private fun env(k: String) = System.getenv(k)?.takeIf { it.isNotBlank() }

    @Test fun transportTalksToAnotherClientOfTheGroup() {
        val host = env("RELAY_HOST"); val group = env("RELAY_GROUP"); val port = env("RELAY_PORT")?.toIntOrNull()
        assumeTrue(host != null && group != null && port != null)

        // Cliente B crudo (mismo códec).
        val sock = DatagramSocket().apply { soTimeout = 3000; connect(InetAddress.getByName(host), port!!) }
        fun rx(): InternetRelayPacket.Message? {
            val p = DatagramPacket(ByteArray(2048), 2048)
            return try { sock.receive(p); InternetRelayPacket.decode(p.data, p.length) } catch (_: Exception) { null }
        }
        fun send(d: ByteArray) = sock.send(DatagramPacket(d, d.size))

        // Transporte Android (A).
        val connected = CountDownLatch(1)
        val peers = AtomicReference<List<String>>(emptyList())
        val got = AtomicReference<Pair<String, ByteArray>?>(null)
        val gotLatch = CountDownLatch(1)
        val a = InternetTransport(host!!, port!!, group!!, "e2e-android-uid", "E2E-Android", 0x0A0B0C0D)
        a.onState = { if (it == TransportState.CONNECTED) connected.countDown() }
        a.onPeers = { peers.set(it) }
        a.onAudio = { id, d -> got.set(id to d); gotLatch.countDown() }
        try {
            a.start()
            assertTrue("A no se registró", connected.await(10, TimeUnit.SECONDS))

            send(InternetRelayPacket.encodeRegister(group, "e2e-test-uid-b", "E2E-B"))
            var ok = false
            repeat(5) { if (!ok) ok = rx() is InternetRelayPacket.Message.RegisterOk }
            assertTrue("B no se registró", ok)

            // B → A
            val payload = "e2e-b-to-a".toByteArray()
            send(InternetRelayPacket.encodeRelay(0x11223344, 1, payload))
            assertTrue("A no recibió", gotLatch.await(5, TimeUnit.SECONDS))
            assertEquals("i:11223344", got.get()!!.first)
            assertArrayEquals(payload, got.get()!!.second)

            // A → B
            val out = "e2e-a-to-b".toByteArray()
            a.sendAudio(out)
            var relay: InternetRelayPacket.Message.Relay? = null
            repeat(10) { if (relay == null) relay = rx() as? InternetRelayPacket.Message.Relay }
            assertNotNull("B no recibió", relay)
            assertEquals(0x0A0B0C0D, relay!!.origin)
            assertEquals(1, relay!!.packet)
            assertArrayEquals(out, relay!!.data)
        } finally {
            try { send(InternetRelayPacket.encodeBye()) } catch (_: Exception) {}
            sock.close()
            a.stop()
        }
    }
}
