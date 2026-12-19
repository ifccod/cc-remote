import CoreMedia
import CoreVideo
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
    var needsKeyFrame: Bool { session == nil }

    init(codec: Codec) {
        self.codec = codec
        parameterTypes = codec == .h264 ? [7, 8] : [32, 33, 34]
    }

    deinit { reset() }

    /// 丢帧后保留参数集，允许下一张关键帧不重复携带它们。
    func markFrameLost() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    /// 断开或切换流时同时清除参数集。
    func reset() {
        markFrameLost()
        parameters.removeAll()
    }

    /// 仅收到参数集或正在等待关键帧时返回 nil。解码失败后同样需要新的关键帧。
    func decode(_ annexB: Data, timestamp90k: UInt32 = 0, missingFrames: Bool = false) throws -> CVPixelBuffer? {
        if missingFrames { markFrameLost() }
        do {
            return try annexB.withUnsafeBytes { bytes -> CVPixelBuffer? in
                var next = parameters
                var slices: [Range<Int>] = []
                var keyFrame = false
                for range in try Self.units(bytes) {
                    let header = bytes[range.lowerBound]
                    guard header & 0x80 == 0, range.count > (codec == .h264 ? 1 : 2) else { throw DecodeError.malformedFrame }
                    if codec == .h265, bytes[range.lowerBound + 1] & 7 == 0 { throw DecodeError.malformedFrame }
                    let type = codec == .h264 ? header & 31 : (header >> 1) & 63
                    if parameterTypes.contains(type) {
                        guard range.count <= 65535 else { throw DecodeError.malformedFrame }
                        next[type] = Data(bytes[range])
                    } else if codec == .h264 ? (1...5).contains(type) : type <= 31 {
                        slices.append(range)
                        if codec == .h264 ? type == 5 : (16...21).contains(type) { keyFrame = true }
                    }
                }
                if next != parameters {
                    markFrameLost()
                    parameters = next
                }
                guard !slices.isEmpty else { return nil }
                if needsKeyFrame {
                    let sets = parameterTypes.compactMap { parameters[$0] }
                    guard keyFrame, sets.count == parameterTypes.count else { return nil }
                    try configure(sets)
                }
                guard let session, let format else { return nil }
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
                let sample = try CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                                                sampleTimings: [timing], sampleSizes: [size])
                // 不启用异步解码和时间重排，VideoToolbox 保证返回前已执行输出回调。
                let output = OSAllocatedUnfairLock(uncheckedState: (OSStatus(noErr), CVPixelBuffer?.none))
                var flags = VTDecodeInfoFlags()
                let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &flags) {
                    code, info, buffer, _, _ in
                    output.withLockUnchecked { $0 = (code, info.contains(.frameDropped) ? nil : buffer) }
                }
                guard status == noErr else { throw DecodeError.videoToolbox(status) }
                let (result, image) = output.withLockUnchecked { $0 }
                guard result == noErr else { throw DecodeError.videoToolbox(result) }
                guard !flags.contains(.frameDropped), let image else { markFrameLost(); return nil }
                return image
            }
        } catch {
            markFrameLost()
            throw error
        }
    }

    private func configure(_ sets: [Data]) throws {
        let description = try codec == .h264 ? CMVideoFormatDescription(h264ParameterSets: sets)
                                              : CMVideoFormatDescription(hevcParameterSets: sets)
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        var decoder: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
            decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &decoder)
        guard status == noErr, let decoder else { throw DecodeError.videoToolbox(status) }
        VTSessionSetProperty(decoder, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        session = decoder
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
        guard bytes.count <= 8 * 1024 * 1024 else { throw DecodeError.malformedFrame }
        var ranges = [Range<Int>]()
        var start = 0, zeros = 0
        for i in bytes.indices {
            if bytes[i] == 0 { zeros += 1; continue }
            if bytes[i] == 1 && zeros >= 2 {
                if start != 0 {
                    guard ranges.count < 4095, start < i - zeros else { throw DecodeError.malformedFrame }
                    ranges.append(start..<(i - zeros))
                }
                start = i + 1
            } else if start == 0 { throw DecodeError.malformedFrame }
            zeros = 0
        }
        guard start > 0, start < bytes.count - zeros else { throw DecodeError.malformedFrame }
        ranges.append(start..<(bytes.count - zeros))
        return ranges
    }
}
