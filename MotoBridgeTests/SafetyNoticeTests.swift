import XCTest
#if os(iOS)
@testable import MotoBridge
#endif

final class SafetyNoticeTests: XCTestCase {
    func testAcceptancePersists() {
        let suite = "SafetyNoticeTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertFalse(SafetyNotice.isAccepted(d))
        SafetyNotice.accept(d)
        XCTAssertTrue(SafetyNotice.isAccepted(d))
        XCTAssertTrue(SafetyNotice.isAccepted(UserDefaults(suiteName: suite)!))
    }
}
