import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox
#if NATIVE_FACTORY_TEST
import WebRTC
#endif

// 独立回环只使用内存中的合成 NV12 图像，不采集屏幕或摄像头。
@main private struct NativeVideo {
    struct Frame {
        let sets: Data
        let picture: Data
        let key: Bool
        let width: Int
        let height: Int
        let index: Int
    }

    static func check(_ status: OSStatus) {
        precondition(status == noErr, "VideoToolbox 错误 \(status)")
    }

    static func pattern(_ width: Int, _ height: Int, _ index: Int) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
        check(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &buffer))
        let image = buffer!
        check(CVPixelBufferLockBaseAddress(image, []))
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(image, 0)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        for row in 0..<height {
            memset(y + row * stride, 48, width)
            memset(y + row * stride + index % 8 * (width / 8), 208, width / 8)
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(image, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * height / 2)
        return image
    }

    static func encode(_ codec: NativeVideoDecoder.Codec, width: Int, height: Int) throws -> [Frame] {
        var encoder: VTCompressionSession?
        check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &encoder))
        let session = encoder!
        defer { VTCompressionSessionInvalidate(session) }
        check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue))
        check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse))
        check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 120 as CFNumber))
        var frames = [Frame]()
        for index in 0..<8 {
            let force = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            let output = OSAllocatedUnfairLock(uncheckedState: CMSampleBuffer?.none)
            check(VTCompressionSessionEncodeFrame(session, imageBuffer: pattern(width, height, index),
                presentationTimeStamp: CMTime(value: Int64(index), timescale: 30), duration: CMTime(value: 1, timescale: 30),
                frameProperties: index == 5 ? force : nil, infoFlagsOut: nil) { status, _, result in
                check(status)
                output.withLockUnchecked { $0 = result }
            })
            check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
            let sample = output.withLockUnchecked { $0 }
            guard let format = sample?.formatDescription, let block = sample?.dataBuffer else { fatalError("未收到编码帧") }
            precondition(format.nalUnitHeaderLength == 4)
            var sets = Data(), picture = Data(), key = false
            for nal in format.parameterSets {
                sets.append(contentsOf: [0, 0, 0, 1])
                sets.append(nal)
            }
            try block.withContiguousStorage { raw in
                var pos = 0
                while pos < raw.count {
                    let size = Int(raw.loadUnaligned(fromByteOffset: pos, as: UInt32.self).bigEndian)
                    pos += 4
                    precondition(size > 0 && size <= raw.count - pos)
                    let type = codec == .h264 ? raw[pos] & 31 : (raw[pos] >> 1) & 63
                    if codec == .h264 ? type == 5 : (16...21).contains(type) { key = true }
                    picture.append(contentsOf: [0, 0, 1])
                    picture.append(contentsOf: raw[pos..<(pos + size)])
                    pos += size
                }
            }
            frames.append(Frame(sets: sets, picture: picture, key: key, width: width, height: height, index: index))
        }
        precondition(frames[0].key && frames[5].key && !frames[1].key && !frames[4].key && !frames[6].key)
        return frames
    }

    static func verify(_ output: CVPixelBuffer?, _ frame: Frame, allowFullRange: Bool = false) {
        guard let output else { fatalError("第 \(frame.index) 帧没有图像") }
        precondition(CVPixelBufferGetWidth(output) == frame.width && CVPixelBufferGetHeight(output) == frame.height)
        let format = CVPixelBufferGetPixelFormatType(output)
        let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        precondition(format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || (allowFullRange && fullRange), "意外的像素格式 \(format)")
        check(CVPixelBufferLockBaseAddress(output, .readOnly))
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        let row = CVPixelBufferGetBaseAddressOfPlane(output, 0)!.assumingMemoryBound(to: UInt8.self)
            + CVPixelBufferGetBytesPerRowOfPlane(output, 0) * (frame.height / 2)
        for column in 0..<8 {
            let luma = Int(row[(2 * column + 1) * frame.width / 16])
            let expected = column == frame.index ? 208 : 48
            precondition(abs(luma - (fullRange ? (expected - 16) * 255 / 219 : expected)) <= 16,
                         "合成画面亮度错误，帧 \(frame.index) 列 \(column)")
        }
    }

    #if NATIVE_RTP_TEST
    static func roundTrip(_ frames: [Frame], codec: NativeVideoDecoder.Codec) throws {
        var config = tailrtc_vdep_config_t()
        config.codec = codec == .h264 ? TAILRTC_CODEC_H264 : TAILRTC_CODEC_H265
        config.expected_pt = 96
        config.expected_ssrc = 17
        guard let receiver = tailrtc_vdep_create(&config) else { fatalError("无法创建重组器") }
        defer { tailrtc_vdep_destroy(receiver) }
        let decoder = NativeVideoDecoder(codec: codec)
        var seq: UInt16 = 65534
        var packetCount = 0
        for (i, frame) in frames.enumerated() {
            let input = (frame.key ? frame.sets : Data()) + frame.picture
            let timestamp = UInt32(i * 3000)
            let count = input.withUnsafeBytes {
                cc_packetize(receiver, config.codec, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, timestamp, &seq)
            }
            precondition(count > 0)
            packetCount += Int(count)
            var unit = tailrtc_vdep_frame_t()
            precondition(tailrtc_vdep_pop_frame(receiver, &unit) == 1)
            precondition(unit.rtp_timestamp == timestamp && unit.discontinuous == 0 && unit.ssrc == 17)
            let output = Data(bytes: unit.data, count: unit.len)
            verify(try decoder.decode(output, timestamp90k: timestamp), frame)
            precondition(tailrtc_vdep_pop_frame(receiver, &unit) == 0)
        }
        precondition(packetCount > frames.count && seq < 65534)
        print("\(codec) 原生 RTP 回环：\(packetCount) 个包，\(frames.count) 帧图案和序号回绕通过")
    }
    #endif

    #if NATIVE_FACTORY_TEST
    static func checkFactory(_ frames: [Frame], _ resized: [Frame], codec: NativeVideoDecoder.Codec) {
        let factory = ReceiverVideoDecoderFactory(nativeH264: true)
        let name = codec == .h264 ? "H264" : "H265"
        let info = factory.supportedCodecs().first { $0.name.uppercased() == name }!
        let standard = ReceiverVideoDecoderFactory().createDecoder(info)!
        let a = factory.createDecoder(info)!, b = factory.createDecoder(info)!
        precondition(a !== b)
        if codec == .h264 {
            let original = RTCDefaultVideoDecoderFactory().createDecoder(info)!
            precondition(type(of: standard) == type(of: original) && type(of: a) != type(of: standard))
        } else { precondition(type(of: standard) == type(of: a)) }
        var outputA = [RTCVideoFrame](), outputB = [RTCVideoFrame]()
        a.setCallback { outputA.append($0) }
        precondition(a.startDecode(withNumberOfCores: 2) == 0)
        precondition(b.startDecode(withNumberOfCores: 2) == 0)
        b.setCallback { outputB.append($0) }
        func push(_ decoder: RTCVideoDecoder, _ frame: Frame, sets: Bool = false, lost: Bool = false) -> Int {
            let image = RTCEncodedImage()
            image.buffer = (sets ? frame.sets : Data()) + frame.picture
            image.frameType = frame.key ? .videoFrameKey : .videoFrameDelta
            image.timeStamp = UInt32.max &+ UInt32(frame.index * 3000)
            return decoder.decode(image, missingFrames: lost, codecSpecificInfo: nil, renderTimeMs: 0)
        }
        if codec == .h264 {
            let received = DispatchSemaphore(value: 0)
            precondition(standard.startDecode(withNumberOfCores: 2) == 0)
            standard.setCallback { output in
                verify((output.buffer as? RTCCVPixelBuffer)?.pixelBuffer, frames[0], allowFullRange: true)
                received.signal()
            }
            let image = RTCEncodedImage()
            image.buffer = try! NativeVideoDecoder.fourByteAnnexB(frames[0].sets + frames[0].picture)
            image.frameType = .videoFrameKey
            image.timeStamp = 3000
            precondition(standard.decode(image, missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0) == 0)
            precondition(received.wait(timeout: .now() + 5) == .success)
            precondition(standard.release() == 0)
        }
        precondition(push(a, frames[0], sets: true) == 0 && outputA[0].timeStamp == -1)
        precondition(push(b, frames[0]) < 0 && outputB.isEmpty)
        precondition(push(b, resized[0], sets: true) == 0)
        precondition(push(a, frames[1], lost: true) < 0 && push(a, frames[2]) < 0 && outputA.count == 1)
        precondition(push(b, resized[1]) == 0 && outputB.count == 2)
        verify((outputB.last?.buffer as? RTCCVPixelBuffer)?.pixelBuffer, resized[1])
        precondition(push(a, frames[5]) == 0 && outputA.count == 2 && outputA.last?.timeStamp == 14999)
        verify((outputA.last?.buffer as? RTCCVPixelBuffer)?.pixelBuffer, frames[5])
        precondition(a.startDecode(withNumberOfCores: 1) == 0 && push(a, frames[5]) < 0)
        precondition(push(a, resized[0], sets: true) == 0 && outputA.count == 3)
        precondition(a.release() == 0 && a.release() == 0 && push(a, frames[0], sets: true) < 0)
        precondition(outputA.count == 3 && push(b, resized[2]) == 0 && outputB.count == 3)
        precondition(b.release() == 0)
        print("\(name) 工厂通过，默认选择、双实例隔离、丢帧恢复、时间戳回绕和重启释放均已验证")
    }
    #endif

    static func main() throws {
        for codec in [NativeVideoDecoder.Codec.h264, .h265] {
            let frames = try encode(codec, width: 640, height: 360)
            let resized = try encode(codec, width: 960, height: 540)
            #if NATIVE_FACTORY_TEST
            checkFactory(frames, resized, codec: codec)
            #endif
            #if NATIVE_RTP_TEST
            try roundTrip(frames + resized, codec: codec)
            #endif
            let decoder = NativeVideoDecoder(codec: codec)
            func skip(_ bytes: Data, lost: Bool = false) throws {
                let result = try decoder.decode(bytes, missingFrames: lost)
                precondition(result == nil && decoder.needsKeyFrame)
            }
            try skip(frames[1].picture)
            try skip(frames[0].picture)
            try skip(frames[0].sets)
            for i in 0..<3 {
                verify(try decoder.decode(frames[i].picture, timestamp90k: UInt32(i * 3000)), frames[i])
            }
            precondition(decoder.sessionCreateCount == 1, "首次解码应只创建 1 次硬件会话")
            // 第 3 帧丢失，第 4 帧不可用，第 5 帧只带关键帧图像，复用缓存参数集和已有解码会话。
            try skip(frames[4].picture, lost: true)
            for i in 5..<8 { verify(try decoder.decode(frames[i].picture), frames[i]) }
            precondition(decoder.sessionCreateCount == 1, "同参数集丢帧恢复不应重建解码会话")
            try skip(resized[0].sets)
            try skip(resized[1].picture)
            for frame in resized {
                let packet = (frame.key ? frame.sets : Data()) + frame.picture
                verify(try decoder.decode(packet, timestamp90k: UInt32(frame.index * 3000)), frame)
            }
            precondition(decoder.sessionCreateCount == 2, "参数集变化后应重建解码会话")
            do {
                _ = try decoder.decode(Data([0, 0, 1]))
                preconditionFailure("空 NAL 未被拒绝")
            } catch NativeVideoDecoder.DecodeError.malformedFrame {}
            try skip(resized[6].picture)
            verify(try decoder.decode(resized[5].picture, missingFrames: true), resized[5])
            precondition(decoder.sessionCreateCount == 2, "坏帧与同参数集关键帧恢复不应重建解码会话")
            decoder.reset()
            decoder.reset()
            try skip(resized[5].picture)
            verify(try decoder.decode(frames[0].sets + frames[0].picture), frames[0])
            precondition(decoder.sessionCreateCount == 3, "reset 后应重新创建解码会话")
            let epbInput = Data([0, 0, 1, 0x65, 0x00, 0x00, 0x03, 0xAA, 0, 0, 1, 0x41, 0xBB, 0x00, 0x00])
            let epbOut = try NativeVideoDecoder.fourByteAnnexB(epbInput)
            precondition(epbOut == Data([0, 0, 0, 1, 0x65, 0x00, 0x00, 0x03, 0xAA, 0, 0, 0, 1, 0x41, 0xBB]),
                         "Annex B 扫描未正确保留防竞争字节或剥离尾零")
            print("\(codec) 回环通过，640×360 和 960×540，关键帧、帧间预测、图案、参数集切换、免重建丢帧恢复和重置均已验证")
        }
    }
}
