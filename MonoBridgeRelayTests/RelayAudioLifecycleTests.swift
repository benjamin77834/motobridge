import XCTest

/// Regresión del crash SIGABRT: AVAudioPlayerNode.play con el motor apagado / en carrera con start-stop.
final class RelayAudioLifecycleTests: XCTestCase {
    private func packet() -> Data {
        var d = Data([0])   // códec PCM
        d.append(Data(count: 640))
        return d
    }

    func testPlayWithEngineOffDoesNotCrash() {
        let a = RelayAudio()
        for i in 0..<20 { a.play(packet(), source: "peer\(i % 3)") }
        a.stop()
    }

    func testNewSourcesWhileTogglingVoiceDoesNotCrash() {
        let a = RelayAudio()
        let pkt = packet()
        let done = expectation(description: "done")
        done.expectedFulfillmentCount = 4
        for t in 0..<3 {
            DispatchQueue.global().async {
                for i in 0..<300 { a.play(pkt, source: "p\(t)-\(i % 12)") }
                done.fulfill()
            }
        }
        DispatchQueue.global().async {
            for _ in 0..<15 { try? a.start(); usleep(5_000); a.stop() }
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        a.stop()
    }
}
