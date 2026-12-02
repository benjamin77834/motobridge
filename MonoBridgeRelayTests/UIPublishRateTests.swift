import XCTest
import Combine

/// Simula 2-6 riders a 50 eventos/s (presencia por varios caminos) y cuenta cuántas veces
/// la UI se invalida (objectWillChange) por segundo.
final class UIPublishRateTests: XCTestCase {
    func testPresenceBurstIsCoalescedIntoFewPublishes() {
        for riders in [2, 6] {
            let relay = RelaySession()
            var publishes = 0
            let sub = relay.objectWillChange.sink { publishes += 1 }
            let seconds = 3, perSecond = 50
            let t0 = Date()
            for _ in 0..<(seconds * perSecond) {
                for r in 0..<riders { relay.noteRiderSeen("rider\(r)", hops: 1) }
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / Double(perSecond)))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
            let elapsed = Date().timeIntervalSince(t0)
            let calls = seconds * perSecond * riders
            print("UIRATE riders=\(riders) calls=\(calls) publishes=\(publishes) per_s=\(Double(publishes) / elapsed)")
            XCTAssertEqual(relay.riders.count, riders)
            XCTAssertLessThanOrEqual(Double(publishes) / elapsed, 4.0)
            sub.cancel()
        }
    }
}
