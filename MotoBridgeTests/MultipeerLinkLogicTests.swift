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
}
