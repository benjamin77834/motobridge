package com.motobridge.android.net

import org.junit.Assert.*
import org.junit.Test

/** Mismos escenarios que InternetPathSelectorTests de iOS. */
class InternetPathSelectorTest {
    private var now = 1_000_000L
    private val sel = InternetPathSelector { now }
    private val a = 0xA1
    private fun advance(s: Double) { now += (s * 1000).toLong() }
    /** Presencia local cada 2 s durante `seconds`. */
    private fun localFor(seconds: Int, origin: Int = a) {
        var t = 0
        while (t < seconds) { sel.noteLocal(origin); sel.noteInternet(origin); advance(2.0); t += 2 }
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
        sel.noteLocal(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        assertFalse(sel.shouldSendInternet(1))
    }

    @Test fun lossGoesToInternetAfter3s() {
        localFor(12); sel.noteLocal(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        advance(2.9); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
        advance(0.2); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.INTERNET, sel.path(a))
        assertTrue(sel.shouldSendInternet(1))
    }

    @Test fun gapRestartsCount() {
        localFor(4)
        advance(5.0)   // hueco > 3 s
        sel.noteInternet(a)
        localFor(6); sel.noteLocal(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.INTERNET, sel.path(a))
        localFor(6); sel.noteLocal(a); sel.noteInternet(a)
        assertEquals(InternetPathSelector.Path.LOCAL, sel.path(a))
    }

    @Test fun oneFarMemberOpensGate() {
        localFor(12); sel.noteLocal(a)
        val b = 0xB2
        sel.noteInternet(a); sel.noteInternet(b)
        assertTrue(sel.shouldSendInternet(2))
    }

    @Test fun rosterLargerThanMembersOpensGate() {
        localFor(12); sel.noteLocal(a); sel.noteInternet(a)
        assertFalse(sel.shouldSendInternet(1))
        assertTrue(sel.shouldSendInternet(2))
    }

    @Test fun memberExpiresAt10s() {
        localFor(12); sel.noteLocal(a); sel.noteInternet(a)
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
}
