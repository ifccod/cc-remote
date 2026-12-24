import AudioToolbox
import AVFoundation
import CCNativeRTC
import Foundation
import os

/// The decoder and the player are each confined to one per-session queue.
final class NativeOpusDecoder {
    private let converter: AudioConverterRef
    private var scratch = [Float](repeating: 0, count: AudioJitter.samples * 4)
    private static let needInput = OSStatus(0x6E6F6D6F)
    private struct Feed {
        let bytes: UnsafeMutableRawPointer
        let description: UnsafeMutablePointer<AudioStreamPacketDescription>
        var consumed = false
    }

    init?() {
        var input = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
            mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var converter: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        self.converter = converter
    }

    deinit { AudioConverterDispose(converter) }

    // The converter can trim the start of a stream. Only submit the frames it
    // actually returned, never an assumed pre-skip or a full packet of stale PCM.
    func decode(_ packet: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard (1...1275).contains(packet.count) else { return nil }
        var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        var frames = UInt32(scratch.count / 2)
        let status = packet.withUnsafeBytes { bytes -> OSStatus in
            withUnsafeMutablePointer(to: &desc) { description in
                var feed = Feed(bytes: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), description: description)
                return scratch.withUnsafeMutableBytes { raw in
                    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                    return AudioConverterFillComplexBuffer(converter, { _, number, buffers, desc, user in
                        guard let user else { return kAudio_ParamError }
                        let feed = user.assumingMemoryBound(to: Feed.self)
                        guard !feed.pointee.consumed else {
                            number.pointee = 0
                            return NativeOpusDecoder.needInput
                        }
                        feed.pointee.consumed = true
                        number.pointee = 1
                        buffers.pointee.mNumberBuffers = 1
                        buffers.pointee.mBuffers = AudioBuffer(mNumberChannels: 2,
                            mDataByteSize: feed.pointee.description.pointee.mDataByteSize, mData: feed.pointee.bytes)
                        desc?.pointee = feed.pointee.description
                        return noErr
                    }, &feed, &frames, &list, nil)
                }
            }
        }
        guard (status == noErr || status == Self.needInput), (1...960).contains(frames),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            let left = scratch[i * 2], right = scratch[i * 2 + 1]
            guard left.isFinite, right.isFinite else { return nil }
            channels[0][i] = left
            channels[1][i] = right
        }
        return buffer
    }
}

final class NativeAudio: @unchecked Sendable {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let queue = DispatchQueue(label: "cc.tailrtc.opus", qos: .userInitiated)
    private let gate = OSAllocatedUnfairLock(initialState: (stopped: false, pending: 0))
    private var jitter = AudioJitter()
    private var decoder: NativeOpusDecoder?
    private var scheduled = 0
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var observer: NSObjectProtocol?
    private var generation = 0 // 播放器重建后，旧播放器迟到的回调作废
    private var retryAt = DispatchTime(uptimeNanoseconds: 0)
    #if NATIVE_RECEIVER_TEST
    struct Probe {
        var frames = 0, buffers = 0
        var audible = false, mutedBuffers = 0
    }
    private let probe = OSAllocatedUnfairLock(initialState: Probe())
    var observed: Probe { probe.withLock { $0 } }
    // 只在 queue 上用：模拟输出设备消失、恢复，以及检查之后、播放之前引擎才停。
    var failStart = false, beforePlay: ((AVAudioEngine) -> Void)?
    func onQueue(_ body: (AVAudioEngine?) -> Void) { queue.sync { body(engine) } }
    #endif
    private var muted = false
    private let onError: () -> Void

    init(onError: @escaping () -> Void) {
        self.onError = onError
    }

    func push(_ bytes: UnsafePointer<UInt8>, count: Int, sequence: UInt16, timestamp: UInt32) {
        guard (1...1275).contains(count), gate.withLock({ state in
            guard !state.stopped, state.pending < AudioJitter.capacity else { return false }
            state.pending += 1
            return true
        }) else { return }
        let packet = AudioJitter.Packet(sequence: sequence, timestamp: timestamp, payload: Data(bytes: bytes, count: count))
        queue.async { [self] in
            defer { gate.withLock { $0.pending -= 1 } }
            guard !gate.withLock({ $0.stopped }) else { return }
            jitter.push(packet)
            pump()
        }
    }

    func setMuted(_ value: Bool) {
        queue.async { [self] in
            muted = value
            node?.volume = value ? 0 : 1
        }
    }

    /// 起不来（例如正在换输出设备）就先不出声，一秒后再试，不影响画面。
    private func start() -> Bool {
        if engine != nil { return true }
        guard DispatchTime.now() >= retryAt else { return false }
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        #if NATIVE_RECEIVER_TEST
        try! engine.enableManualRenderingMode(.offline, format: Self.format, maximumFrameCount: 960)
        let started = !failStart && CCAudioStart(engine, node, Self.format)
        #else
        let started = CCAudioStart(engine, node, Self.format)
        #endif
        guard started else { retryAt = .now() + 1; return false }
        node.volume = muted ? 0 : 1
        (self.engine, self.node) = (engine, node)
        // 插拔耳机、切换输出设备时系统会停掉引擎，要重新建一个。通知里不能直接释放引擎，转到自己的队列。
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
            self?.queue.async { [weak self, weak engine] in
                guard let self, let engine, self.engine === engine, !engine.isRunning, !self.gate.withLock({ $0.stopped }) else { return }
                self.reset()
                self.pump()
            }
        }
        return true
    }

    private func reset() {
        generation += 1
        if let observer { NotificationCenter.default.removeObserver(observer) }
        node?.stop()
        engine?.stop()
        (observer, node, engine, scheduled) = (nil, nil, nil, 0)
    }

    /// 打包后自检：确认正式版里也接得住系统抛的异常。没有接上引擎的播放器一定会抛，不碰声音设备。
    static func checkCatching() { precondition(!CCAudioPlay(AVAudioPlayerNode()), "接不住声音异常") }

    static func silence() -> AVAudioPCMBuffer? {
        let length = AVAudioFrameCount(AudioJitter.samples)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = length
        for channel in 0..<2 { channels[channel].update(repeating: 0, count: Int(length)) }
        return buffer
    }

    // Bound outstanding PCM and let actual playback completions drive demand.
    // Underflow schedules nothing. No wall-clock timer fabricates extra packets.
    private func pump() {
        if let engine, !engine.isRunning { reset() }
        while scheduled < 2, !gate.withLock({ $0.stopped }) {
            var pcm: AVAudioPCMBuffer?
            switch jitter.pop(queuedPCM: scheduled > 0) {
            case .buffering: return
            case .silence: break
            case .packet(let packet, let discontinuity, _):
                if discontinuity || decoder == nil { decoder = NativeOpusDecoder() }
                guard let decoder else { stop(); onError(); return }
                pcm = decoder.decode(packet.payload, format: Self.format)
                if pcm == nil { self.decoder = nil }
            }
            guard let buffer = pcm ?? Self.silence() else { stop(); onError(); return }
            // 没有输出设备时照样取走声音，免得恢复后放出一段旧的。
            guard start(), let node, !gate.withLock({ $0.stopped }) else { return }
            #if NATIVE_RECEIVER_TEST
            // In tests the engine never opens the sound device. Pull exactly
            // one decoded buffer and check the actual samples after the mixer.
            guard let engine, let out = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 960) else {
                preconditionFailure("无法创建离线音频缓冲")
            }
            beforePlay?(engine)
            node.scheduleBuffer(buffer)
            guard play(node) else { return }
            let result = try? engine.renderOffline(buffer.frameLength, to: out)
            if result != .success || out.frameLength != buffer.frameLength {
                print("离线渲染失败：状态 \(result?.rawValue ?? -99)，\(out.frameLength)/\(buffer.frameLength) 帧，引擎在跑=\(engine.isRunning)")
                preconditionFailure()
            }
            let samples = UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
            let frameCount = samples.count
            probe.withLock { state in
                state.frames += frameCount
                state.buffers += 1
                state.audible = state.audible || peak > 0.05
                if muted && peak < 0.0001 { state.mutedBuffers += 1 }
            }
            #else
            scheduled += 1
            let current = generation
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, current == self.generation, !self.gate.withLock({ $0.stopped }) else { return }
                    self.scheduled -= 1
                    self.pump()
                }
            }
            guard play(node) else { return }
            #endif
        }
    }

    /// 引擎可能在检查之后才停下，这时不能让应用退出。
    /// macOS 14 会抛异常，macOS 15 不抛也不出声，所以最后以引擎是否在跑为准。
    private func play(_ node: AVAudioPlayerNode) -> Bool {
        if node.isPlaying || CCAudioPlay(node), engine?.isRunning == true { return true }
        reset()
        retryAt = .now() + 1
        return false
    }

    func stop() { gate.withLock { $0.stopped = true } }

    func finish() {
        queue.sync {
            reset()
            decoder = nil
            jitter = AudioJitter()
        }
    }
}
