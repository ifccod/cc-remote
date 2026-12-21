import Foundation
import XCTest
@testable import TailRemote

final class OpusPacketTests: XCTestCase {
    func testOpusStartupAndToneChangesFitTransport() throws {
        let encoder = try XCTUnwrap(AudioToolboxOpusEncoder())
        let frames = AudioToolboxOpusEncoder.frameCountPerPacket
        var pcm = [Int16](repeating: 0, count: frames * 2)
        var lengths = [Int]()
        for packet in 0..<100 {
            let hz = [2000.0, 1000.0, 3000.0][packet % 3]
            for i in 0..<frames {
                let phase = 2 * Double.pi * Double(i) / 48_000
                pcm[i * 2] = Int16(16_383 * sin(hz * phase))
                pcm[i * 2 + 1] = Int16(16_383 * sin(1500 * phase))
            }
            pcm.withUnsafeBufferPointer { buf in
                encoder.pushPCM(buf) { _, length in lengths.append(length) }
            }
        }
        XCTAssertEqual(lengths.count, 100)
        XCTAssertTrue(lengths.allSatisfy { (1...480).contains($0) })
        // 把 480 字节误写成 480 比特时，虽然不溢出，码率却只剩 24 kbps。
        XCTAssertGreaterThan(lengths.reduce(0, +), 100 * 200)
    }
}
