import Foundation
import VideoToolbox
import WebRTC
#if SWIFT_PACKAGE
@testable import TailRemote
#endif

// 工厂可跨会话共享，参数集、参考帧、回调和后备解码器只属于当前解码实例。
private final class ReceiverVideoDecoder: NSObject, RTCVideoDecoder {
    private let decoder: NativeVideoDecoder
    private let name: String
    private let makeFallback: (() -> RTCVideoDecoder?)?
    private var fallback: RTCVideoDecoder?
    private var callback: RTCVideoDecoderCallback?
    private var cores: Int32 = 1

    init(_ codec: NativeVideoDecoder.Codec, makeFallback: (() -> RTCVideoDecoder?)? = nil) {
        decoder = NativeVideoDecoder(codec: codec)
        name = codec == .h264 ? "VideoToolbox H264 Decoder" : "VideoToolbox HEVC Decoder"
        self.makeFallback = makeFallback
    }

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) {
        self.callback = callback
        fallback?.setCallback(callback)
    }
    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int {
        reset()
        cores = numberOfCores
        return 0
    }
    func implementationName() -> String { fallback?.implementationName() ?? name }
    private func reset() {
        decoder.reset()
        _ = fallback?.release()
        fallback = nil
    }
    func release() -> Int {
        reset()
        callback = nil
        return 0
    }

    func decode(_ image: RTCEncodedImage, missingFrames: Bool, codecSpecificInfo info: RTCCodecSpecificInfo?, renderTimeMs: Int64) -> Int {
        guard let callback else { return -1 }
        func decodeFallback(_ fallback: RTCVideoDecoder, lost: Bool) -> Int {
            // 默认 H264 解码器可能静默丢弃三字节前缀。保留原始输入给上层。
            guard let bytes = try? NativeVideoDecoder.fourByteAnnexB(image.buffer) else { return -1 }
            let frame = RTCEncodedImage()
            frame.buffer = bytes
            frame.timeStamp = image.timeStamp
            frame.frameType = image.frameType
            frame.rotation = image.rotation
            frame.encodedWidth = image.encodedWidth
            frame.encodedHeight = image.encodedHeight
            frame.captureTimeMs = image.captureTimeMs
            frame.ntpTimeMs = image.ntpTimeMs
            return fallback.decode(frame, missingFrames: lost, codecSpecificInfo: info, renderTimeMs: renderTimeMs)
        }
        if let fallback { return decodeFallback(fallback, lost: missingFrames) }
        do {
            guard let buffer = try decoder.decode(image.buffer, timestamp90k: image.timeStamp, missingFrames: missingFrames) else {
                return decoder.needsKeyFrame ? -1 : 0
            }
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: image.rotation,
                                      timeStampNs: Int64(image.timeStamp) * 1_000_000 / 90)
            frame.timeStamp = Int32(bitPattern: image.timeStamp)
            #if DECODER_PROBE
            if makeFallback != nil { ReceiverVideoDecoderFactory.recordNativeH264() }
            #endif
            callback(frame)
            return 0
        } catch NativeVideoDecoder.DecodeError.videoToolbox(let status) {
            // 丢包和坏帧仅请求关键帧。系统解码器不可用时才切换，后备从关键帧开始。
            guard image.frameType == .videoFrameKey,
                  [kVTCouldNotFindVideoDecoderErr, kVTVideoDecoderNotAvailableNowErr,
                   kVTVideoDecoderMalfunctionErr, kVTVideoDecoderUnsupportedDataFormatErr].contains(status),
                  let replacement = makeFallback?() else { return -1 }
            guard replacement.startDecode(withNumberOfCores: cores) == 0 else {
                _ = replacement.release()
                return -1
            }
            replacement.setCallback(callback)
            decoder.reset()
            fallback = replacement
            return decodeFallback(replacement, lost: false)
        } catch { return -1 }
    }
}

final class ReceiverVideoDecoderFactory: NSObject, RTCVideoDecoderFactory {
    #if DECODER_PROBE
    // 仅测试进程计数，区分成功解码和协商后回退。
    private static let lock = NSLock()
    private static var count = 0
    fileprivate static func recordNativeH264() { lock.withLock { count += 1 } }
    static var nativeH264Frames: Int { lock.withLock { count } }
    #endif
    private let base = RTCDefaultVideoDecoderFactory()
    private let nativeH264: Bool

    init(nativeH264: Bool = false) {
        self.nativeH264 = nativeH264
    }

    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
        switch info.name.uppercased() {
        case "H265": return ReceiverVideoDecoder(.h265)
        case "H264" where nativeH264:
            return ReceiverVideoDecoder(.h264) { [base] in base.createDecoder(info) }
        default: return base.createDecoder(info)
        }
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        var codecs = base.supportedCodecs()
        let highProfile = RTCVideoCodecInfo(name: "H264", parameters: [
            "profile-level-id": "640034",
            "packetization-mode": "1",
            "level-asymmetry-allowed": "1"
        ])
        if !codecs.contains(where: {
            $0.name.uppercased() == "H264" &&
            $0.parameters["profile-level-id"]?.lowercased() == "640034" &&
            $0.parameters["packetization-mode"] == "1"
        }) {
            codecs.insert(highProfile, at: 0)
        }
        if !codecs.contains(where: { $0.name.uppercased() == "H265" }) {
            codecs.append(RTCVideoCodecInfo(name: "H265", parameters: [
                "profile-id": "1",
                "level-id": "156",
                "tier-flag": "0",
                "tx-mode": "SRST"
            ]))
        }
        return codecs
    }
}
