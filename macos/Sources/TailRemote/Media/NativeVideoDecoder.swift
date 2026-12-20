import CoreMedia
import CoreVideo
import Darwin
import Foundation
import os
import VideoToolbox

/// 每路流在同一串行队列使用一个实例。每次传入一个完整的 Annex B 访问单元。
final class NativeVideoDecoder {
    enum Codec { case h264, h265 }
    enum DecodeError: Error { case malformedFrame, videoToolbox(OSStatus) }

    private let codec: Codec
    private let parameterTypes: [UInt8]
    private var parameters = [UInt8: Data]()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var waitingForKeyFrame = true
    private let outputBox = OSAllocatedUnfairLock(uncheckedState: (OSStatus(noErr), CVPixelBuffer?.none))
    private(set) var sessionCreateCount = 0
    var needsKeyFrame: Bool { session == nil || waitingForKeyFrame }

    init(codec: Codec) {
        self.codec = codec
        parameterTypes = codec == .h264 ? [7, 8] : [32, 33, 34]
    }

    deinit { reset() }

    private func invalidateSession() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        waitingForKeyFrame = true
    }

    /// 丢帧后保留参数集与已有解码会话，仅等待下一张关键帧恢复，避免每次丢包重建硬件解码器。
    func markFrameLost() {
        waitingForKeyFrame = true
    }

    /// 断开或切换流时销毁解码会话并清除参数集。
    func reset() {
        invalidateSession()
        parameters.removeAll()
    }

    /// 仅收到参数集或正在等待关键帧时返回 nil。解码失败后同样需要新的关键帧。
    func decode(_ annexB: Data, timestamp90k: UInt32 = 0, missingFrames: Bool = false) throws -> CVPixelBuffer? {
        if missingFrames { markFrameLost() }
        do {
            return try annexB.withUnsafeBytes { bytes -> CVPixelBuffer? in
                var next: [UInt8: Data]? = nil
                var slices = [Range<Int>]()
                var keyFrame = false
                for range in try Self.units(bytes) {
                    let header = bytes[range.lowerBound]
                    guard header & 0x80 == 0, range.count > (codec == .h264 ? 1 : 2) else { throw DecodeError.malformedFrame }
                    if codec == .h265, bytes[range.lowerBound + 1] & 7 == 0 { throw DecodeError.malformedFrame }
                    let type = codec == .h264 ? header & 31 : (header >> 1) & 63
                    if parameterTypes.contains(type) {
                        guard range.count <= 65535 else { throw DecodeError.malformedFrame }
                        if next == nil { next = parameters }
                        next![type] = Data(bytes[range])
                    } else if codec == .h264 ? (1...5).contains(type) : type <= 31 {
                        slices.append(range)
                        if codec == .h264 ? type == 5 : (16...21).contains(type) { keyFrame = true }
                    }
                }
                if let next, next != parameters {
                    invalidateSession()
                    parameters = next
                }
                guard !slices.isEmpty else { return nil }
                if needsKeyFrame {
                    guard keyFrame else { return nil }
                    if session == nil {
                        let sets = parameterTypes.compactMap { parameters[$0] }
                        guard sets.count == parameterTypes.count else { return nil }
                        try configure(sets)
                    }
                }
                guard let activeSession = session, let activeFormat = format else { return nil }
                let size = slices.reduce(0) { $0 + 4 + $1.count }
                let block = try CMBlockBuffer(length: size, flags: .assureMemoryNow)
                try block.withUnsafeMutableBytes { output in
                    var offset = 0
                    for range in slices {
                        guard let length = UInt32(exactly: range.count) else { throw DecodeError.malformedFrame }
                        output.storeBytes(of: length.bigEndian, toByteOffset: offset, as: UInt32.self)
                        offset += 4
                        output[offset..<(offset + range.count)].copyBytes(from: bytes[range])
                        offset += range.count
                    }
                }
                let pts = CMTime(value: Int64(timestamp90k), timescale: 90_000)
                let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
                let box = self.outputBox
                func runDecode(_ decoderSession: VTDecompressionSession, formatDescription: CMVideoFormatDescription) throws -> (OSStatus, VTDecodeInfoFlags, OSStatus, CVPixelBuffer?) {
                    let sample = try CMSampleBuffer(dataBuffer: block, formatDescription: formatDescription, numSamples: 1,
                                                    sampleTimings: [timing], sampleSizes: [size])
                    box.withLockUnchecked { $0 = (noErr, nil) }
                    var flags = VTDecodeInfoFlags()
                    let status = VTDecompressionSessionDecodeFrame(decoderSession, sampleBuffer: sample, flags: [], infoFlagsOut: &flags) {
                        code, info, buffer, _, _ in
                        box.withLockUnchecked { $0 = (code, info.contains(.frameDropped) ? nil : buffer) }
                    }
                    let (result, image) = box.withLockUnchecked { state -> (OSStatus, CVPixelBuffer?) in
                        let value = state
                        state = (noErr, nil)
                        return value
                    }
                    return (status, flags, result, image)
                }
                // 不启用异步解码和时间重排，VideoToolbox 保证返回前已执行输出回调。
                var (status, flags, result, image) = try runDecode(activeSession, formatDescription: activeFormat)
                let firstErr = status != noErr ? status : result
                if firstErr != noErr, keyFrame,
                   [kVTInvalidSessionErr, kVTVideoDecoderMalfunctionErr].contains(firstErr) {
                    let sets = parameterTypes.compactMap { parameters[$0] }
                    if sets.count == parameterTypes.count {
                        invalidateSession()
                        try configure(sets)
                        if let recreated = session, let recreatedFormat = format {
                            (status, flags, result, image) = try runDecode(recreated, formatDescription: recreatedFormat)
                        }
                    }
                }
                guard status == noErr else { throw DecodeError.videoToolbox(status) }
                guard result == noErr else { throw DecodeError.videoToolbox(result) }
                guard !flags.contains(.frameDropped), let image else { markFrameLost(); return nil }
                waitingForKeyFrame = false
                return image
            }
        } catch let error as DecodeError {
            if case .videoToolbox = error {
                invalidateSession()
            } else {
                markFrameLost()
            }
            throw error
        } catch {
            invalidateSession()
            throw error
        }
    }

    private func configure(_ sets: [Data]) throws {
        let description = try codec == .h264 ? CMVideoFormatDescription(h264ParameterSets: sets)
                                              : CMVideoFormatDescription(hevcParameterSets: sets)
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        var decoder: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
            decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &decoder)
        guard status == noErr, let decoder else { throw DecodeError.videoToolbox(status) }
        VTSessionSetProperty(decoder, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        session = decoder
        sessionCreateCount += 1
    }

    // 部分解码器只接受四字节起始码。已有四字节前缀时无需重写。
    static func fourByteAnnexB(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { bytes in
            let ranges = try units(bytes)
            guard ranges.contains(where: { $0.lowerBound < 4 || bytes[$0.lowerBound - 4] != 0 }) else { return data }
            var result = Data(capacity: data.count + ranges.count)
            for range in ranges {
                result.append(contentsOf: [0, 0, 0, 1])
                result.append(contentsOf: bytes[range])
            }
            return result
        }
    }

    // 识别三、四字节起始码和填充零，保留 NAL 内的防竞争字节。只记录范围，不复制整帧。
    private static func units(_ bytes: UnsafeRawBufferPointer) throws -> [Range<Int>] {
        let count = bytes.count
        guard count > 0, count <= 8 * 1024 * 1024,
              let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            throw DecodeError.malformedFrame
        }
        var ranges = [Range<Int>]()
        var i = 0
        var zeros = 0
        while i < count && base[i] == 0 {
            zeros += 1
            i += 1
        }
        guard i < count, base[i] == 1, zeros >= 2 else { throw DecodeError.malformedFrame }
        var start = i + 1
        i = start
        zeros = 0
        let rawBase = UnsafeRawPointer(base)
        while i < count {
            guard let zeroPtr = Darwin.memchr(rawBase.advanced(by: i), 0, count - i) else {
                zeros = 0
                break
            }
            let zeroStart = rawBase.distance(to: UnsafeRawPointer(zeroPtr))
            var j = zeroStart + 1
            while j < count && base[j] == 0 { j += 1 }
            let z = j - zeroStart
            if j == count {
                zeros = z
                break
            }
            if base[j] == 1 && z >= 2 {
                guard ranges.count < 4095, start < zeroStart else { throw DecodeError.malformedFrame }
                ranges.append(start..<zeroStart)
                start = j + 1
                i = start
                zeros = 0
            } else {
                i = j + 1
                zeros = 0
            }
        }
        guard start < count - zeros else { throw DecodeError.malformedFrame }
        ranges.append(start..<(count - zeros))
        return ranges
    }
}
