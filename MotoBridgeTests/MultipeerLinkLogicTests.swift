import XCTest
import MultipeerConnectivity
@testable import MotoBridge

final class MultipeerLinkLogicTests: XCTestCase {

    // MARK: Decisión de invitar
    func testInviteWithUID_lowerUIDInvites() {
        XCTAssertTrue(MultipeerInvitePolicy.shouldInvite(myUID: "A", myName: "iPhone", otherName: "iPhone", otherUID: "B"))
        XCTAssertFalse(MultipeerInvitePolicy.shouldInvite(myUID: "B", myName: "iPhone", otherName: "iPhone", otherUID: "A"))
    }

    func testInviteWithUID_isSymmetric() {
        // Exactamente uno de los dos invita (nombres iguales, UIDs distintos).
        let a = MultipeerInvitePolicy.shouldInvite(myUID: "1", myName: "iPhone", otherName: "iPhone", otherUID: "2")
        let b = MultipeerInvitePolicy.shouldInvite(myUID: "2", myName: "iPhone", otherName: "iPhone", otherUID: "1")
        XCTAssertNotEqual(a, b)
    }

    func testInviteWithoutUID_fallsBackToName() {
        XCTAssertTrue(MultipeerInvitePolicy.shouldInvite(myUID: "Z", myName: "Ana", otherName: "Beto", otherUID: nil))
        XCTAssertFalse(MultipeerInvitePolicy.shouldInvite(myUID: "A", myName: "Beto", otherName: "Ana", otherUID: ""))
    }

    // MARK: Backoff y respaldo
    func testBackoffSteps() {
        XCTAssertEqual((1...6).map { MultipeerInvitePolicy.retryDelay(afterFailures: $0) }, [1, 2, 4, 5, 5, 5])
        XCTAssertEqual(MultipeerInvitePolicy.retryDelay(afterFailures: 0), 1)
    }

    func testWaiterBackup() {
        XCTAssertEqual(MultipeerInvitePolicy.firstAttemptDelay(iInvite: true), 0)
        XCTAssertEqual(MultipeerInvitePolicy.firstAttemptDelay(iInvite: false), 3)
        XCTAssertEqual(MultipeerInvitePolicy.retryDelay(afterFailures: 2, iInvite: false), 5)
        XCTAssertEqual(MultipeerInvitePolicy.retryDelay(afterFailures: 2, iInvite: true), 2)
        XCTAssertEqual(MultipeerInvitePolicy.invitationTimeout, 20)
    }

    // MARK: Invitación entrante reciente
    func testInboundBookSuppressesThenExpires() {
        var t = Date(timeIntervalSince1970: 1000)
        let book = InboundInviteBook<String>(window: 12, now: { t })
        XCTAssertFalse(book.isRecent("p"))
        book.note("p")
        XCTAssertTrue(book.isRecent("p"))
        t = t.addingTimeInterval(11)
        XCTAssertTrue(book.isRecent("p"))
        t = t.addingTimeInterval(2)
        XCTAssertFalse(book.isRecent("p"))
    }

    func testInboundBookClearedOnFailure() {
        let book = InboundInviteBook<String>()
        book.note("p")
        book.clear("p")
        XCTAssertFalse(book.isRecent("p"))
    }

    // MARK: MCPeerID persistente
    private func freshDefaults() -> UserDefaults {
        let name = "MultipeerLinkLogicTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    func testPeerIDReusedWhileNameUnchanged() {
        let d = freshDefaults()
        let first = PeerIDStore.peerID(displayName: "iPhone-AB12", defaults: d)
        let archived = d.data(forKey: PeerIDStore.key)
        XCTAssertNotNil(archived)
        let second = PeerIDStore.peerID(displayName: "iPhone-AB12", defaults: d)
        XCTAssertEqual(first, second)
        XCTAssertEqual(second.displayName, "iPhone-AB12")
        XCTAssertEqual(d.data(forKey: PeerIDStore.key), archived)   // no se re-archivó
    }

    func testPeerIDRecreatedWhenNameChanges() {
        let d = freshDefaults()
        let first = PeerIDStore.peerID(displayName: "iPhone-AB12", defaults: d)
        let second = PeerIDStore.peerID(displayName: "Daniela", defaults: d)
        XCTAssertEqual(second.displayName, "Daniela")
        XCTAssertNotEqual(first, second)
        let third = PeerIDStore.peerID(displayName: "Daniela", defaults: d)
        XCTAssertEqual(second, third)
    }

    // MARK: Invitación cruzada (FEAT-002)
    func testCrossedInvite_lowerUIDRejectsHigherWhileOwnInFlight() {
        XCTAssertFalse(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "A", otherUID: "B", myName: "x", otherName: "y", haveOutboundInFlight: true))
        XCTAssertTrue(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "B", otherUID: "A", myName: "y", otherName: "x", haveOutboundInFlight: true))
    }
    func testIncoming_withoutOwnInvite_bothAccept() {
        XCTAssertTrue(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "A", otherUID: "B", myName: "x", otherName: "y", haveOutboundInFlight: false))
        XCTAssertTrue(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "B", otherUID: "A", myName: "y", otherName: "x", haveOutboundInFlight: false))
    }
    func testIncoming_withoutUID_alwaysAccepts() {
        XCTAssertTrue(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "A", otherUID: nil, myName: "x", otherName: "y", haveOutboundInFlight: true))
        XCTAssertTrue(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "A", otherUID: "", myName: "x", otherName: "y", haveOutboundInFlight: true))
    }
    func testWaiterBackup_before24sNo_afterYes() {
        XCTAssertFalse(MultipeerInvitePolicy.waiterMayBackupInvite(secondsSinceLastInbound: 5, inboundRecent: false))
        XCTAssertFalse(MultipeerInvitePolicy.waiterMayBackupInvite(secondsSinceLastInbound: 23.9, inboundRecent: false))
        XCTAssertTrue(MultipeerInvitePolicy.waiterMayBackupInvite(secondsSinceLastInbound: 24, inboundRecent: false))
        XCTAssertFalse(MultipeerInvitePolicy.waiterMayBackupInvite(secondsSinceLastInbound: 100, inboundRecent: true))
        XCTAssertTrue(MultipeerInvitePolicy.waiterMayBackupInvite(secondsSinceLastInbound: nil, inboundRecent: false))
    }
    func testInboundWindow_iOS21s_macStays12s() {
        XCTAssertEqual(MultipeerInvitePolicy.inboundSuppressionIOS, 21)
        XCTAssertEqual(MultipeerInvitePolicy.inboundSuppression, 12)
        var t = Date(timeIntervalSince1970: 1000)
        let ios = InboundInviteBook<String>(window: MultipeerInvitePolicy.inboundSuppressionIOS, now: { t })
        let mac = InboundInviteBook<String>(now: { t })
        ios.note("p"); mac.note("p")
        t = t.addingTimeInterval(15)
        XCTAssertTrue(ios.isRecent("p"))
        XCTAssertFalse(mac.isRecent("p"))
        t = t.addingTimeInterval(7)
        XCTAssertFalse(ios.isRecent("p"))
        // lastSeen sobrevive a clear.
        ios.clear("p")
        XCTAssertNotNil(ios.lastSeen("p"))
        XCTAssertNil(ios.lastSeen("otro"))
    }
    /// Línea de tiempo del log: A (UID menor) invita a t=0 y expira a 21 s; B espera
    /// con respaldo a t=3 y a cada reintento. B nunca invita mientras A tiene la suya viva.
    func testTimeline_waiterNeverInvitesWhileInviterAliveAndCrossRejected() {
        var t = Date(timeIntervalSince1970: 0)
        let book = InboundInviteBook<String>(window: MultipeerInvitePolicy.inboundSuppressionIOS, now: { t })
        book.note("A")   // llega la invitación de A a t=0
        for sec in stride(from: 3.0, through: 20.0, by: 1.0) {
            t = Date(timeIntervalSince1970: sec)
            let since = book.lastSeen("A").map { t.timeIntervalSince($0) }
            let may = MultipeerInvitePolicy.waiterMayBackupInvite(secondsSinceLastInbound: since, inboundRecent: book.isRecent("A"))
            XCTAssertFalse(may, "B no debe invitar a t=\(sec)")
        }
        // La invitación de A falla a los 21 s (clear): B sigue sin invitar hasta 24 s.
        t = Date(timeIntervalSince1970: 21); book.clear("A")
        for sec in [21.0, 22.0, 23.9] {
            t = Date(timeIntervalSince1970: sec)
            XCTAssertFalse(MultipeerInvitePolicy.waiterMayBackupInvite(
                secondsSinceLastInbound: book.lastSeen("A").map { t.timeIntervalSince($0) }, inboundRecent: book.isRecent("A")))
        }
        t = Date(timeIntervalSince1970: 24)
        XCTAssertTrue(MultipeerInvitePolicy.waiterMayBackupInvite(
            secondsSinceLastInbound: book.lastSeen("A").map { t.timeIntervalSince($0) }, inboundRecent: book.isRecent("A")))
        // Si B invitara y A reintentara a la vez, solo A (UID menor) rechaza y B acepta.
        XCTAssertFalse(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "A", otherUID: "B", myName: "A", otherName: "B", haveOutboundInFlight: true))
        XCTAssertTrue(MultipeerInvitePolicy.shouldAcceptIncoming(myUID: "B", otherUID: "A", myName: "B", otherName: "A", haveOutboundInFlight: true))
    }
    // MARK: MainThreadWatchdog
    func testCrossedReject_doesNotSuppressOwnInvite() {
        // El UID menor rechaza la invitación cruzada sin anotarla como entrante
        // (PeerBridgeSession no llama a inbound.note en esa rama): attempt() no espera.
        let book = InboundInviteBook<String>(window: MultipeerInvitePolicy.inboundSuppressionIOS)
        let accept = MultipeerInvitePolicy.shouldAcceptIncoming(
            myUID: "AAAA", otherUID: "BBBB", myName: "a", otherName: "b", haveOutboundInFlight: true)
        XCTAssertFalse(accept)
        if accept { book.note("b") }
        XCTAssertFalse(book.isRecent("b"))
        XCTAssertNil(book.lastSeen("b"))
    }

    func testMainThreadWatchdog_logsBlockedMain() {
        let wd = MainThreadWatchdog(interval: 0.1, threshold: 0.3)
        wd.start()
        let blocked = expectation(description: "main bloqueado y liberado")
        DispatchQueue.main.async {
            Thread.sleep(forTimeInterval: 1.3)
            blocked.fulfill()
        }
        wait(for: [blocked], timeout: 5)
        // Dar tiempo al ping pendiente para recuperarse y al Logger para volcar.
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        wd.stop()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        Logger.shared.flushPending()
        let text = Logger.shared.exportText()
        XCTAssertTrue(text.contains("Hilo principal bloqueado"), "falta el aviso de bloqueo")
        XCTAssertTrue(text.contains("Hilo principal se recuperó"), "falta el aviso de recuperación")
        XCTAssertGreaterThan(wd.blockedReports, 0)
    }
}
