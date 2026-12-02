import XCTest
import CryptoKit
#if os(iOS)
@testable import MotoBridge
#endif

/// Códecs de audio: ADPCM IMA (vectores idénticos en iOS, Mac y Android), Opus a 20 ms, ReceiveDecoder.
final class CodecTests: XCTestCase {
    static let v1: [Int16] = [0, 100, -100, 1000, -1000, 32767, -32768, 0]
    static let v2: [Int16] = (0..<320).map { Int16(($0 * 997) % 8001 - 4000) }
    static let v3: [Int16] = [Int16](repeating: 0, count: 320)
    static let v4: [Int16] = (0..<320).map { Int16(abs(($0 * 400) % 16000 - 8000) - 4000) }
    static let v2Hex = "60f03a0012233224df1011119f1010119f0101118f0001118f0001118f1000010f0010100f0000010f0010000e0001100f0000010e0010000e0001100f0010000e0010100f0000010e0010100f0000010e0010100f0000010f0010000e0001100f0000010e0010000e0001100f0000010e0001100f0000010e0010100f0000010f0010000e0001100f0000010e0001000e0001100f0000010e0010100f0000010e001000"
    static let v4Hex = "a00f2a00cbcbbbcbbbbcacacbbcb33343433344343423233bccbbbbcbcbbbccbcbca33333443434232333424bbbccbcbcababbbcacac33433334343334434342bbbbbccbcbcababbbcac33344343423233342424bbcbbbbcbcbbbccbcbca33333443434232333424bbbccbcbcababbbcacac33433334343334434342bbbbbccbcbcababbbcac33344343423233342424bbcbbbbcbcbbbccbcbca33333443434232333404"

    func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
    func sha(_ b: [UInt8]) -> String { SHA256.hash(data: Data(b)).map { String(format: "%02x", $0) }.joined() }
    func pcm(_ s: [Int16]) -> Data {
        var d = Data(); for v in s { let u = UInt16(bitPattern: v); d.append(UInt8(u & 0xFF)); d.append(UInt8(u >> 8)) }; return d
    }
    /// Voz sintética (seno con armónicos), trama `n` de 20 ms.
    func voice(_ n: Int, amp: Double = 8000) -> [Int16] {
        (0..<320).map { k in
            let t = Double(n * 320 + k) / 16000
            return Int16(amp * (0.6 * sin(2 * .pi * 220 * t) + 0.3 * sin(2 * .pi * 660 * t) + 0.1 * sin(2 * .pi * 1500 * t)))
        }
    }

    func testAdpcmVectorsByteForByte() {
        XCTAssertEqual(hex(AdpcmIma.encode(Self.v1)!), "000053008080f703")
        XCTAssertEqual(AdpcmIma.decode(AdpcmIma.encode(Self.v1)!)!, [0, 2543, 231, 2333, 422, 26481, -29382, -713])
        let e2 = AdpcmIma.encode(Self.v2)!
        XCTAssertEqual(hex(e2), Self.v2Hex)
        XCTAssertEqual(sha(e2), "442f960788be43797783f3355af029b5842ec7518a98728c9ef0ac41ba350b2c")
        XCTAssertEqual(Array(AdpcmIma.decode(e2)!.prefix(8)), [-4000, -2827, -2188, -830, 51, 852, 1871, 3063])
        let e3 = AdpcmIma.encode(Self.v3)!
        XCTAssertEqual(e3, [UInt8](repeating: 0, count: 164))
        XCTAssertEqual(sha(e3), "4b22ee6807a2e4ddfd1bf16851609a7a009f4c6bd5aeb78162f121cb89492f02")
        let e4 = AdpcmIma.encode(Self.v4)!
        XCTAssertEqual(hex(e4), Self.v4Hex)
        XCTAssertEqual(sha(e4), "a7b481d6caacb9e6de38b65b438d9af36513d4d8778a274580c2f2ade53b2377")
        let d4 = AdpcmIma.decode(e4)!
        XCTAssertEqual(d4.count, 320)
        XCTAssertLessThanOrEqual(zip(Self.v4, d4).map { abs(Int($0) - Int($1)) }.max()!, 100)
    }

    func testAdpcmRejectsInvalid() {
        XCTAssertNil(AdpcmIma.encode([1]))
        XCTAssertNil(AdpcmIma.encode([1, 2, 3]))
        XCTAssertNil(AdpcmIma.decode([0, 0, 0, 0]))
        XCTAssertNil(AdpcmIma.decode([0, 0, 89, 0, 1]))
        XCTAssertNil(AdpcmIma.decode([UInt8](repeating: 0, count: 4 + 2001)))
    }

    /// Cada trama es autocontenida: perder o reordenar tramas no cambia cómo decodifican las demás.
    func testAdpcmLossAndReorder() {
        let frames = (0..<20).map { AdpcmIma.encode(voice($0))! }
        let reference = frames.map { AdpcmIma.decode($0)! }
        var order = Array(0..<20).filter { $0 != 3 && $0 != 7 }
        order.swapAt(order.firstIndex(of: 5)!, order.firstIndex(of: 6)!)
        for i in order { XCTAssertEqual(AdpcmIma.decode(frames[i])!, reference[i], "trama \(i)") }
        // La calidad es razonable: error medio bajo frente al original.
        let orig = voice(5), dec = reference[5]
        let err = zip(orig, dec).map { abs(Double($0) - Double($1)) }.reduce(0, +) / 320
        XCTAssertLessThan(err, 600)
    }

    func testAdpcmCodecClass() {
        let c = AdpcmCodec()
        let enc = c.encode(pcm(Self.v4))!
        XCTAssertEqual(enc.count, 164)
        XCTAssertEqual(c.decode(enc)!.count, 640)
        XCTAssertEqual(c.codecId, 0x02)
    }

    func testOpusRoundTrip20msAndGaps() throws {
        let enc = OpusCodec(), dec = OpusCodec()
        try XCTSkipUnless(enc.isReady && dec.isReady, "Opus no disponible")
        var sizes: [Int] = []
        for n in 0..<30 {
            guard let p = enc.encode(pcm(voice(n))) else { return XCTFail("encode \(n)") }
            sizes.append(p.count)
            if n >= 10 && n < 15 { continue }   // 5 tramas perdidas
            XCTAssertEqual(dec.decode(p)?.count, 640, "trama \(n)")
        }
        XCTAssertTrue(sizes.allSatisfy { $0 > 1 })
    }

    func testReceiveDecoderDispatchByCodecByte() {
        let rd = ReceiveDecoder()
        let p = pcm(voice(0))
        XCTAssertEqual(rd.decode(packet: Data([0x00]) + p, source: "a"), p)
        XCTAssertNil(rd.decode(packet: Data([0x00]) + p + Data([1]), source: "a"), "PCM impar")
        let a = AdpcmCodec().encode(p)!
        XCTAssertEqual(rd.decode(packet: Data([0x02]) + a, source: "a")?.count, 640)
        XCTAssertNil(rd.decode(packet: Data([0x7F]) + p, source: "a"), "códec desconocido nunca se trata como PCM")
        XCTAssertNil(rd.decode(packet: Data([0x01]), source: "a"))
    }

    func testReceiveDecoderConcurrentOpus() throws {
        let enc = OpusCodec()
        try XCTSkipUnless(enc.isReady, "Opus no disponible")
        let packets = (0..<20).map { Data([0x01]) + enc.encode(pcm(voice($0)))! }
        let rd = ReceiveDecoder()
        let failures = NSLock(); var bad = 0
        DispatchQueue.concurrentPerform(iterations: 4) { t in
            for p in packets + packets { if rd.decode(packet: p, source: "src\(t % 2)")?.count != 640 { failures.lock(); bad += 1; failures.unlock() } }
        }
        XCTAssertEqual(bad, 0)
    }

    /// Mide y muestra los bytes por trama de 20 ms (con el byte de códec) de cada códec.
    func testMeasureBytesPerFrame() {
        let frames = (0..<50).map { voice($0) }
        let pcmBytes = frames.map { 1 + pcm($0).count }
        let adpcmBytes = frames.map { 1 + AdpcmCodec().encode(pcm($0))!.count }
        print("BYTES_POR_TRAMA PCM=\(pcmBytes.min()!)..\(pcmBytes.max()!) ADPCM=\(adpcmBytes.min()!)..\(adpcmBytes.max()!)")
        XCTAssertEqual(pcmBytes.first, 641)
        XCTAssertEqual(adpcmBytes.first, 165)
        let enc = OpusCodec()
        if enc.isReady {
            let o = frames.map { 1 + enc.encode(pcm($0))!.count }
            let silence = (0..<50).map { _ in 1 + enc.encode(pcm(Self.v3))!.count }
            print("BYTES_POR_TRAMA OPUS voz min=\(o.min()!) max=\(o.max()!) media=\(Double(o.reduce(0, +)) / 50) silencio_media=\(Double(silence.reduce(0, +)) / 50)")
        }
    }
}
