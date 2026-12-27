import CoreAudio
import Foundation
import os

/// 主机：把控制端麦克风的声音放进“CC 远程麦克风”。每个会话一个，收到声音才打开设备。
final class MicPlayer: @unchecked Sendable {
    /// 打开写入口，从缓冲里取声音；返回关闭它的方法。打不开返回 nil。
    typealias Open = (MicRing) -> (() -> Void)?

    private let open: Open, log: (String) -> Void
    private let queue = DispatchQueue(label: "cc.tailremote.mic", qos: .userInteractive)
    // 网络线程先在这里限速，超出的连排队都不进。
    private let rate = OSAllocatedUnfairLock(initialState: MicRate())
    // 以下只在 queue 上用。
    private var closed = false
    private var ring = MicRing()
    private var jitter = MicJitter()
    private var decoder: MicOpus?
    private var closeDevice: (() -> Void)?
    private var timer: DispatchSourceTimer?
    private var lastFrame = 0.0, retryAt = 0.0
    private var progress = (taken: 0, at: 0.0)
    private var finished: (sequence: UInt16, at: Double)?
    private var began = 0.0, received = 0, shortened = 0, gaps = 0, level = MicLevel()

    init(open: @escaping Open = MicPlayer.openDriver, log: @escaping (String) -> Void = MicLog.write) { (self.open, self.log) = (open, log) }

    deinit {
        timer?.cancel()
        closeDevice?()
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    /// 网络线程调用，内容不可信。
    func receive(_ raw: UnsafeRawBufferPointer) {
        guard let frame = MicPacket.parse(raw), rate.withLock({ $0.allow(at: Self.now) }) else { return }
        queue.async { self.handle(frame) }
    }

    /// 会话断开或失去控制权。
    func close() {
        queue.async {
            self.closed = true
            self.stop("断开")
        }
    }

    private func handle(_ frame: MicPacket.Frame) {
        guard !closed else { return }
        let now = Self.now
        if frame.end {
            finished = (frame.sequence, now)
            jitter.ended = true // 剩下的几十毫秒放完再停
            return
        }
        // 结束帧之后才到的旧帧，不能又响起来。
        if let finished, !frame.first, now - finished.at < 1, MicPacket.distance(frame.sequence, finished.sequence) < 0,
           closeDevice == nil { return }
        if closeDevice == nil {
            guard now >= retryAt else { return }
            guard let close = open(ring) else { retryAt = now + 1; return }
            closeDevice = close
            progress = (ring.taken, now)
            (began, received, shortened, gaps, level) = (now, 0, 0, 0, MicLevel())
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
        if frame.first { jitter.ended = false }
        lastFrame = now
        received += 1
        jitter.push(frame)
    }

    private func tick() {
        let now = Self.now
        if ring.gaps.count != gaps {
            gaps = ring.gaps.count
            jitter.deepen()
        }
        // 至少留 25 ms 给声音设备，其余留在抖动缓冲里，好排序和追赶。
        fill: while ring.count < 1_200 {
            switch jitter.pop(queued: ring.count) {
            case .wait: break fill
            case .lost: silence()
            case .packet(let data):
                if decoder == nil { decoder = MicOpus(encoding: false) }
                if let samples = decoder?.decode(data) {
                    let pause = level.add(samples)
                    if pause, jitter.excess { // 在停顿里少放一帧，听不出来
                        jitter.excess = false
                        shortened += 1
                        continue
                    }
                    ring.write(samples, samples.count)
                } else {
                    decoder = nil
                    silence()
                }
            }
        }
        if ring.taken != progress.taken || ring.count == 0 { progress = (ring.taken, now) }
        // 声音服务重启后设备不再取声音，关掉，下一帧到了重新打开。
        if jitter.ended && jitter.isEmpty && ring.count == 0 { stop("说完") }
        else if now - lastFrame > 0.3 { stop("300 毫秒没有新帧") }
        else if now - progress.at > 0.5 { stop("声音设备停了") }
    }

    private func silence() {
        let zeros = [Float](repeating: 0, count: MicPacket.samples)
        ring.write(zeros, zeros.count)
    }

    private func stop(_ reason: String) {
        guard let close = closeDevice else { return }
        timer?.cancel()
        timer = nil
        close()
        closeDevice = nil
        decoder = nil
        let gaps = ring.gaps, stats = jitter.stats
        log("麦克风接收 \(String(format: "%.1f", Self.now - began)) 秒，停止原因：\(reason)。收到 \(received) 帧，丢失补静音 \(stats.lost) 帧，"
            + "断粮 \(gaps.count) 次共 \(gaps.samples / 48) 毫秒，迟到丢弃 \(stats.late) 帧，追赶丢弃 \(stats.skipped) 帧，停顿里缩短 \(shortened) 帧，"
            + "缓冲目标 \(jitter.target * 20) 毫秒，\(level.text)")
        jitter = jitter.following()
        ring = MicRing()
    }

    /// 直接用声音设备接口：驱动固定为单声道 48 kHz 浮点，不需要转换，也不会抛异常。
    static func openDriver(_ ring: MicRing) -> (() -> Void)? {
        guard let device = MicDriver.device(MicDriver.feedUID) else { return nil }
        var id: AudioDeviceIOProcID?
        guard AudioDeviceCreateIOProcIDWithBlock(&id, device, nil, { _, _, _, output, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) where buffer.mNumberChannels == 1 {
                guard let data = buffer.mData else { continue }
                ring.read(data.assumingMemoryBound(to: Float.self), Int(buffer.mDataByteSize) / 4)
            }
        }) == noErr, let id else { return nil }
        guard AudioDeviceStart(device, id) == noErr else {
            AudioDeviceDestroyIOProcID(device, id)
            return nil
        }
        return {
            AudioDeviceStop(device, id)
            AudioDeviceDestroyIOProcID(device, id)
        }
    }
}
