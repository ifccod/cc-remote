import AudioToolbox
import AVFoundation
import CoreAudio
import os

/// 控制端麦克风：采集、编码，交给 onFrame 发送。只在主线程用。没有 start 就不碰麦克风。
@MainActor final class Microphone {
    /// 一帧要发的数据。
    var onFrame: ((Data) -> Void)?
    /// 可以直接显示的原因。没有权限时已经停下；其他情况会继续重试，恢复后接着传。
    var onError: ((String) -> Void)?
    private(set) var active = false

    private let capture: MicCapture
    private var run = 0 // 停下以后，上一轮迟到的声音作废
    private var sequence = UInt16.random(in: 0...UInt16.max), sent = false
    // 测试里替换。
    var permission: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }
    var ask: (@escaping @Sendable (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) }

    init(capture: MicCapture = MicCapture()) { self.capture = capture }

    func start() {
        guard !active else { return }
        active = true
        run += 1
        sent = false
        switch permission() {
        case .authorized: begin()
        case .notDetermined:
            let run = run
            ask { [weak self] allowed in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active, self.run == run else { return }
                    if allowed { self.begin() } else { self.denied() }
                }
            }
        default: denied()
        }
    }

    func stop() {
        guard active else { return }
        active = false
        run += 1
        capture.stop()
        if sent { send(.init(sequence: sequence, end: true)) }
    }

    private func denied() {
        active = false
        onError?("没有麦克风权限。请在“系统设置 › 隐私与安全性 › 麦克风”里打开 CC 远程，再试一次。")
    }

    private func begin() {
        let run = run
        capture.start { [weak self] event in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.run == run else { return }
                switch event {
                case .packet(let data):
                    self.send(.init(sequence: self.sequence, first: !self.sent, payload: data))
                    self.sent = true
                case .problem(let text): self.onError?(text)
                }
            }
        }
    }

    private func send(_ frame: MicPacket.Frame) {
        sequence &+= 1
        if let data = MicPacket.encode(frame) { onFrame?(data) }
    }
}

/// 采集和编码都在自己的队列上，打开声音设备可能要几百毫秒，不能占主线程。
final class MicCapture: @unchecked Sendable {
    enum Event { case packet(Data), problem(String) }
    /// 打开一个声音来源，往缓冲里写；返回关闭它的方法。
    typealias Source = (MicRing) throws -> () -> Void
    struct Problem: Error { let text: String }
    struct Devices: Equatable { var input: AudioObjectID, output: AudioObjectID }

    private let voice: Source, plain: Source
    private let devices: () throws -> Devices
    private let queue = DispatchQueue(label: "cc.mic.capture", qos: .userInteractive)
    // 以下只在 queue 上用。
    private var ring = MicRing()
    private var encoder: MicOpus?
    private var emit: ((Event) -> Void)?
    private var timer: DispatchSourceTimer?
    private var close: (() -> Void)?
    private var using: Devices?
    private var skipVoice = false, heard = false
    private var written = 0, lastSound = 0.0, nextCheck = 0.0
    private var problem: String?
    private var began = 0.0, sent = 0, opened = 0, level = MicLevel()
    private let log: (String) -> Void

    init(voice: @escaping Source = VoiceSource.open, plain: @escaping Source = PlainSource.open,
         devices: @escaping () throws -> Devices = MicCapture.defaults, log: @escaping (String) -> Void = MicLog.write) {
        (self.voice, self.plain, self.devices, self.log) = (voice, plain, devices, log)
    }

    func start(_ emit: @escaping @Sendable (Event) -> Void) {
        queue.async { [self] in
            shut()
            self.emit = emit
            (skipVoice, problem) = (false, nil)
            (began, sent, opened, level) = (ProcessInfo.processInfo.systemUptime, 0, 0, MicLevel())
            encoder = MicOpus(encoding: true)
            open()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() { queue.async { self.shut() } }

    deinit {
        timer?.cancel()
        close?()
    }

    private func shut() {
        if emit != nil {
            log("麦克风发送 \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - began)) 秒。发出 \(sent) 帧，"
                + "\(opened == 0 ? "没有打开过麦克风" : skipVoice ? "普通采集" : "回声消除")，打开 \(opened) 次，\(level.text)")
        }
        timer?.cancel()
        (timer, emit, encoder) = (nil, nil, nil)
        closeSource()
    }

    private func closeSource() {
        close?()
        (close, using) = (nil, nil)
        ring = MicRing() // 旧设备可能还迟到一小段，不能算到新设备头上
    }

    private func open() {
        let now = ProcessInfo.processInfo.systemUptime
        (heard, lastSound, written, nextCheck) = (false, now, ring.written, now + 0.5)
        do {
            let found = try devices()
            if !skipVoice {
                do { close = try voice(ring) } catch {
                    log("麦克风：回声消除打不开，改用普通采集：\(error)")
                    skipVoice = true
                }
            }
            if close == nil { close = try plain(ring) }
            using = found
            opened += 1
            lastSound = ProcessInfo.processInfo.systemUptime // 打开设备本身可能很慢
        } catch {
            report((error as? Problem)?.text ?? "麦克风打不开，正在重试。")
        }
    }

    /// 同一个原因只说一次。
    private func report(_ text: String) {
        guard problem != text else { return }
        problem = text
        emit?(.problem(text))
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if ring.written != written { (written, lastSound, heard, problem) = (ring.written, now, true, nil) }
        while ring.count >= MicPacket.samples {
            let frame = [Float](unsafeUninitializedCapacity: MicPacket.samples) { buffer, count in
                ring.read(buffer.baseAddress!, MicPacket.samples)
                count = MicPacket.samples
            }
            level.add(frame)
            if let data = frame.withUnsafeBufferPointer({ encoder?.encode($0) }) { emit?(.packet(data)); sent += 1 } else { encoder = MicOpus(encoding: true) }
        }
        // 换了设备、拔掉、睡眠唤醒后都会停，统一在这里发现并重新打开。
        guard now >= nextCheck else { return }
        nextCheck = now + 0.5
        let changed = using == nil || (try? devices()) != using
        guard changed || now - lastSound > (heard ? 1 : 3) else { return }
        if changed { skipVoice = false } else if !heard { skipVoice = true } // 打开了却一直没声音，回声消除不适用这个设备
        closeSource()
        open()
        if close == nil { nextCheck = now + 1 }
    }

    static func defaults() throws -> Devices {
        func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: T) -> T {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<T>.size), value = value
            _ = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
            return value
        }
        let system = AudioObjectID(kAudioObjectSystemObject), unknown = AudioObjectID(kAudioObjectUnknown)
        let found = Devices(input: get(system, kAudioHardwarePropertyDefaultInputDevice, unknown),
                            output: get(system, kAudioHardwarePropertyDefaultOutputDevice, unknown))
        guard found.input != unknown else { throw Problem(text: "没有找到麦克风。接上以后会自动继续。") }
        let uid = get(found.input, kAudioDevicePropertyDeviceUID, nil as Unmanaged<CFString>?)?.takeRetainedValue() as String?
        guard uid != "CCRemoteMic_UID" else {
            throw Problem(text: "这台 Mac 的麦克风选成了“CC 远程麦克风”，它是给别人控制这台 Mac 时用的。请在“系统设置 › 声音 › 输入”里换成真正的麦克风。")
        }
        return found
    }
}

/// 系统的语音处理：消掉扬声器里远端播放的声音，不会又被录回去。
private final class VoiceSource {
    private var unit: AudioUnit?
    private let ring: MicRing
    private static let room = 8_192
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: room)

    static func open(_ ring: MicRing) throws -> () -> Void {
        let source = VoiceSource(ring)
        try source.start()
        return { source.stop() }
    }

    private init(_ ring: MicRing) { self.ring = ring }
    deinit {
        stop()
        samples.deallocate()
    }

    private func start() throws {
        func check(_ status: OSStatus, _ step: String) throws {
            guard status == noErr else { throw MicCapture.Problem(text: "麦克风打不开（\(step) \(status)），正在重试。") }
        }
        var wanted = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_VoiceProcessingIO,
                                               componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &wanted) else { throw MicCapture.Problem(text: "系统没有语音处理组件。") }
        try check(AudioComponentInstanceNew(component, &unit), "创建")
        guard let unit else { return }
        func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: T) -> OSStatus {
            var value = value
            return withUnsafePointer(to: &value) { AudioUnitSetProperty(unit, property, scope, element, $0, UInt32(MemoryLayout<T>.size)) }
        }
        try check(set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, MicOpus.pcm), "格式")
        try check(set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, MicOpus.pcm), "格式")
        if #available(macOS 14, *) {
            // 默认会明显压低其他声音，设成最低一档。macOS 13 没有这个设置。
            _ = set(kAUVoiceIOProperty_OtherAudioDuckingConfiguration, kAudioUnitScope_Global, 0,
                    AUVoiceIOOtherAudioDuckingConfiguration(mEnableAdvancedDucking: false, mDuckingLevel: .min))
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        try check(set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, AURenderCallbackStruct(inputProc: { user, flags, time, _, count, _ in
            Unmanaged<VoiceSource>.fromOpaque(user).takeUnretainedValue().pull(flags, time, count)
        }, inputProcRefCon: me)), "回调")
        // 这个组件连着扬声器，我们不播放，只给静音。
        try check(set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, AURenderCallbackStruct(inputProc: { _, flags, _, _, _, list in
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            if let list { for buffer in UnsafeMutableAudioBufferListPointer(list) { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } } }
            return noErr
        }, inputProcRefCon: nil)), "回调")
        try check(AudioUnitInitialize(unit), "初始化")
        try check(AudioOutputUnitStart(unit), "启动")
        var gain = UInt32.max, size = UInt32(MemoryLayout<UInt32>.size) // 系统默认打开，我们不改，只记下来
        AudioUnitGetProperty(unit, kAUVoiceIOProperty_VoiceProcessingEnableAGC, kAudioUnitScope_Global, 0, &gain, &size)
        MicLog.write("麦克风：回声消除已打开，自动增益 \(gain == 1 ? "开" : gain == 0 ? "关" : "读不到")")
    }

    private func pull(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>, _ count: UInt32) -> OSStatus {
        guard let unit, count <= Self.room else { return kAudio_ParamError }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: count * 4, mData: samples))
        let status = AudioUnitRender(unit, flags, time, 1, count, &list)
        if status == noErr { ring.write(samples, Int(count)) }
        return status
    }

    private func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }
}

/// 普通采集，没有回声消除。回声消除在某些声音设备上打不开时用。
private final class PlainSource: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession(), queue = DispatchQueue(label: "cc.mic.plain", qos: .userInteractive)
    private let ring: MicRing

    static func open(_ ring: MicRing) throws -> () -> Void {
        let source = PlainSource(ring)
        try source.start()
        return { source.session.stopRunning() }
    }

    private init(_ ring: MicRing) { self.ring = ring }

    private func start() throws {
        guard let device = AVCaptureDevice.default(for: .audio) else { throw MicCapture.Problem(text: "没有找到麦克风。接上以后会自动继续。") }
        let input = try AVCaptureDeviceInput(device: device), output = AVCaptureAudioDataOutput()
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        guard session.canAddInput(input), session.canAddOutput(output) else { throw MicCapture.Problem(text: "麦克风打不开，正在重试。") }
        output.setSampleBufferDelegate(self, queue: queue)
        session.addInput(input)
        session.addOutput(output)
        session.startRunning()
        guard session.isRunning else { throw MicCapture.Problem(text: "麦克风打不开，正在重试。") }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        try? sampleBuffer.withAudioBufferList { list, _ in
            guard let buffer = list.first, buffer.mNumberChannels == 1, let data = buffer.mData else { return }
            ring.write(data.assumingMemoryBound(to: Float.self), Int(buffer.mDataByteSize) / 4)
        }
    }
}
