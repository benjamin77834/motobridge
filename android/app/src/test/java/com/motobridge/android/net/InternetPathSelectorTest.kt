package com.motobridge.android.net

import org.junit.Assert.*
import org.junit.Test

/** Mismos escenarios que InternetPathSelectorTests de iOS. */
class InternetPathSelectorTest {
    private var now = 1_000_000L
    private val sel = InternetPathSelector { now }
    private val a = 0xA1
    private fun advance(s: Double) { now += (s * 1000).toLong() }
    /** Presencia local cada 1 s durante `seconds`. */
    private fun localFor(seconds: Int, origin: Int = a) {
        var t = 0
        while (t < seconds) { sel.noteLocalAudio(origin); sel.noteInternet(origin); advance(1.0); t += 1 }
    }

    @Test fun neverSeenLocalIsInternet() {
        sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.INTERNET, sel.path(a))
        assertTrue(sel.shouldSendInternet(1))
    }

    @Test fun stableLocalSwitchesToLocalAfter10s() {
        localFor(8)
        assertEquals(InternetPathSelector.Path.INTERNET, sel.path(a))
        localFor(4)
        sel.noteLocalAudio(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        assertFalse(sel.shouldSendInternet(1))
    }

    @Test fun lossGoesToInternetAfter1_5s() {
        localFor(12); sel.noteLocalAudio(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        advance(1.4); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        advance(0.2); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.INTERNET, sel.path(a))
        assertTrue(sel.shouldSendInternet(1))
    }

    @Test fun gapRestartsCount() {
        localFor(4)
        advance(5.0)   // hueco > 1.5 s
        sel.noteInternet(a)
        localFor(6); sel.noteLocalAudio(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.INTERNET, sel.path(a))
        localFor(6); sel.noteLocalAudio(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
    }

    /** El audio local llama a noteLocal igual que la presencia: sin presencia, el audio basta. */
    @Test fun localAudioAloneRefreshesProximity() {
        localFor(12); sel.noteLocalAudio(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        repeat(6) { advance(1.0); sel.noteLocalAudio(a); sel.noteInternet(a) }   // solo audio local
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        assertFalse(sel.shouldSendInternet(1))
        advance(1.6); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.INTERNET, sel.path(a))
    }
    @Test fun meshIncomingExposesOrigin() {
        val x = MeshRelay(); val y = MeshRelay()
        val pkt = x.wrapOutgoing(byteArrayOf(1, 2, 3))
        assertEquals(x.localOriginId, y.processIncoming(pkt)?.origin)
        assertEquals(x.localOriginId, y.processIncoming(pkt)?.origin)   // duplicado también
    }
    @Test fun oneFarMemberOpensGate() {
        localFor(12); sel.noteLocalAudio(a)
        val b = 0xB2
        sel.noteInternet(a); sel.noteInternet(b)
        assertTrue(sel.shouldSendInternet(2))
    }

    @Test fun rosterLargerThanMembersOpensGate() {
        localFor(12); sel.noteLocalAudio(a); sel.noteInternet(a)
        assertFalse(sel.shouldSendInternet(1))
        assertTrue(sel.shouldSendInternet(2))
    }

    @Test fun memberExpiresAt10s() {
        localFor(12); sel.noteLocalAudio(a); sel.noteInternet(a)
        advance(10.5)
        assertFalse(sel.isMember(a))
        assertFalse(sel.shouldSendInternet(0))
    }

    @Test fun receiverWindow() {
        sel.noteLocal(a)
        advance(2.9); assertTrue(sel.isActiveLocal(a))
        advance(0.2); assertFalse(sel.isActiveLocal(a))
    }

    @Test fun evictsOldestBeyond32() {
        for (i in 1..33) { sel.noteLocal(i); advance(0.01) }
        assertNull(sel.path(1))
        assertNotNull(sel.path(33))
    }

    @Test fun presenceOnlyNeverDropsInternetAudio() {
        sel.noteLocal(a); sel.noteInternet(a)
        assertTrue(sel.isActiveLocal(a))
        assertTrue(sel.acceptInternetAudio(a))
        assertEquals(InternetPathSelector.AudioStats(0, 1, 0), sel.audioStats()[a])
    }
    @Test fun realDuplicateIsDroppedAndCounted() {
        sel.noteLocalAudio(a)
        advance(1.0)
        assertFalse(sel.acceptInternetAudio(a))
        advance(3.0)
        assertTrue(sel.acceptInternetAudio(a))
        assertEquals(InternetPathSelector.AudioStats(1, 1, 1), sel.audioStats()[a])
    }
    @Test fun presenceAloneDoesNotCutInternetSending() {
        for (i in 0 until 14) { sel.noteLocal(a); sel.noteInternet(a); advance(1.0) }
        sel.noteLocal(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        assertTrue(sel.shouldSendInternet(1))
        sel.noteLocalAudio(a)
        assertFalse(sel.shouldSendInternet(1))
        advance(31.0); sel.noteLocal(a); sel.noteInternet(a)
        assertTrue(sel.shouldSendInternet(1))
    }
}
