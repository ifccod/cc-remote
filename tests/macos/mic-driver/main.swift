// 在测试机上检查虚拟麦克风，和 MicDriver.swift 一起编译。
// 用法：present | absent | install 驱动路径 证书SHA1 | uninstall（只打印要用 sudo 执行的脚本）| certificate
import CoreAudio
import Foundation

let system = AudioObjectID(kAudioObjectSystemObject)
func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    .init(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func device(_ uid: String) -> AudioObjectID { MicDriver.device(uid) ?? 0 }
func name(_ id: AudioObjectID) -> String {
    var a = address(kAudioObjectPropertyName), size = UInt32(MemoryLayout<CFString?>.size), s: Unmanaged<CFString>?
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr ? s!.takeRetainedValue() as String : "?"
}
func streams(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var a = address(kAudioDevicePropertyStreams, scope), size = UInt32(0)
    AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size)
    return Int(size) / 4
}
func listed() -> [AudioObjectID] {
    var a = address(kAudioHardwarePropertyDevices), size = UInt32(0)
    AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids)
    return ids
}
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "通过" : "失败", what); if !ok { failures += 1 } }

let args = CommandLine.arguments
if args[1] == "install" { print(MicDriver.script(source: URL(fileURLWithPath: args[2]), certificate: args[3])); exit(0) }
if args[1] == "certificate" { do { print(try MicDriver.certificate() ?? "临时签名") } catch { print("读不到") }; exit(0) }
if args[1] == "uninstall" { print(MicDriver.script(source: nil, certificate: nil)); exit(0) }
let want = args[1] == "present"
let limit = Date() + 20
while (device(MicDriver.micUID) != 0) != want, Date() < limit { usleep(200_000) }
let mic = device(MicDriver.micUID), feed = device(MicDriver.feedUID)
print("设备列表", listed().map(name))
guard want else { check(mic == 0 && feed == 0, "卸载后设备消失"); exit(failures == 0 ? 0 : 1) }
check(mic != 0 && feed != 0, "两个设备都能按 UID 找到")
guard failures == 0 else { exit(1) }
check(name(mic) == "CC 远程麦克风", "名称 \(name(mic))")
check(listed().contains(mic) && !listed().contains(feed), "写入口不在设备列表里")
check(streams(mic, kAudioObjectPropertyScopeInput) == 1 && streams(mic, kAudioObjectPropertyScopeOutput) == 0, "麦克风只有输入")
check(streams(feed, kAudioObjectPropertyScopeOutput) == 1 && streams(feed, kAudioObjectPropertyScopeInput) == 0, "写入口只有输出")

// 往写入口播 440 Hz，再从麦克风读回来。
var phase = 0.0, heard = [Float](), lock = NSLock()
var outID: AudioDeviceIOProcID?, inID: AudioDeviceIOProcID?
AudioDeviceCreateIOProcIDWithBlock(&outID, feed, nil) { _, _, _, out, _ in
    for b in UnsafeMutableAudioBufferListPointer(out) {
        let p = b.mData!.assumingMemoryBound(to: Float.self)
        for i in 0..<Int(b.mDataByteSize) / 4 { p[i] = Float(sin(phase)) * 0.5; phase += 2 * .pi * 440 / 48000 }
    }
}
AudioDeviceCreateIOProcIDWithBlock(&inID, mic, nil) { _, input, _, _, _ in
    lock.lock(); defer { lock.unlock() }
    for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
        heard += UnsafeBufferPointer(start: b.mData!.assumingMemoryBound(to: Float.self), count: Int(b.mDataByteSize) / 4)
    }
}
func record(_ seconds: Double) -> [Float] {
    lock.lock(); heard = []; lock.unlock()
    Thread.sleep(forTimeInterval: seconds)
    lock.lock(); defer { lock.unlock() }
    return heard
}
func rms(_ x: ArraySlice<Float>) -> Float { x.isEmpty ? -1 : (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot() }
check(AudioDeviceStart(mic, inID) == noErr, "麦克风能打开")
let quiet = record(1)
check(quiet.count > 20000 && rms(quiet[...]) == 0, "没人播放时是静音，\(quiet.count) 个采样")
check(AudioDeviceStart(feed, outID) == noErr, "写入口能打开")
// 虚拟机忙时声音服务会过载，录到断点就重录，三次里要有一次完整。
var level: Float = 0, hz = 0.0, jumps = -1
for _ in 0..<3 where jumps != 0 {
    _ = record(0.5)
    let tone = record(2)
    level = rms(tone[...])
    hz = Double(zip(tone, tone.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count) / (Double(tone.count) / 48000)
    jumps = zip(tone, tone.dropFirst()).filter { abs($0 - $1) > 0.05 }.count
    print("音量 \(level)，\(hz) Hz，断点 \(jumps) 处")
}
check(abs(level - 0.3536) < 0.02 && abs(hz - 440) < 5 && jumps == 0, "播放的 440 Hz 从麦克风完整读回")
AudioDeviceStop(feed, outID)
_ = record(0.5)
check(rms(record(1)[...]) == 0, "停止播放后恢复静音")
AudioDeviceStop(mic, inID)
exit(failures == 0 ? 0 : 1)
