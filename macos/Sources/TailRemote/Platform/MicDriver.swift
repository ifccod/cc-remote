import CoreAudio
import CryptoKit
import Foundation
import Security

/// 被控 Mac 上的“CC 远程麦克风”：虚拟声卡的安装、移除和查找。驱动源码在 macos/MicDriver。
enum MicDriver {
    /// 其他应用看到的麦克风。
    static let micUID = "CCRemoteMic_UID"
    /// 隐藏的输出设备，往它播放，麦克风里就有声音。
    static let feedUID = "CCRemoteMic_2_UID"
    /// 主机声明的能力：装好了，或者自带驱动但还没装。
    static let ready = "mic", missing = "mic-setup"

    static func device(_ uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size), uid = uid as CFString
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static var installed: Bool { device(feedUID) != nil }
    static var bundled: URL? { Bundle.main.url(forResource: "CCRemoteMic", withExtension: "driver") }
    static var feature: String? { installed ? ready : bundled != nil ? missing : nil }

    private static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// 以管理员身份执行的命令。直接作为文本交给系统，不落成用户可改的文件。
    /// 先复制到只有管理员能写的目录再验签，验过的就是最后装上的那一份。
    /// source 为 nil 时移除；certificate 是本应用签名证书的 SHA-1，本地临时签名的调试版没有。
    static func script(source: URL?, certificate: String?) -> String {
        let dir = "/Library/Audio/Plug-Ins/HAL", target = "\(dir)/CCRemoteMic.driver", temporary = "\(dir)/.CCRemoteMic.new"
        var lines = ["set -eu", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "chflags -R nouchg,noschg \(temporary) 2>/dev/null || true", "rm -rf \(temporary)"]
        if let source {
            var requirement = "identifier \"com.ifccod.lanremote.mic\""
            if let certificate { requirement += " and certificate leaf = H\"\(certificate)\"" }
            lines += ["mkdir -p \(dir)", "trap 'rm -rf \(temporary)' EXIT", "mkdir -m 700 \(temporary)",
                      "ditto --noqtn --norsrc --noextattr \(quoted(source.path)) \(temporary)/d", "chflags -R nouchg \(temporary)/d",
                      "chown -R root:wheel \(temporary)/d", "chmod -R u=rwX,go=rX \(temporary)/d",
                      "codesign --verify --strict -R=\(quoted(requirement)) \(temporary)/d",
                      "rm -rf \(target)", "mv \(temporary)/d \(target)"]
        } else {
            lines.append("rm -rf \(target)")
        }
        // 声音服务重启后才认新驱动，系统会自动拉起它。
        lines.append("killall coreaudiod || true")
        return lines.joined(separator: "\n")
    }

    /// 本应用签名证书的 SHA-1，和 codesign 要求里的写法一致。只有临时签名的调试版可以没有，读不到就不装。
    static func certificate() throws -> String? {
        var me: SecCode?, onDisk: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCheckValidity(me, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(me, [], &onDisk) == errSecSuccess, let onDisk,
              SecCodeCopySigningInformation(onDisk, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any], let flags = info[kSecCodeInfoFlags as String] as? UInt32 else { throw Failure.failed("codesign") }
        if flags & 0x2 != 0 { return nil } // kSecCodeSignatureAdhoc
        guard let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first else { throw Failure.failed("codesign") }
        return Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
    }

    enum Failure: Error { case cancelled, notLoaded, failed(String) }

    /// 弹出系统的管理员密码框，装好或移除后等设备出现或消失。
    static func change(install: Bool, prompt: String) async throws {
        if install, bundled == nil { throw Failure.failed("CCRemoteMic.driver") }
        let command = try script(source: install ? bundled : nil, certificate: install ? certificate() : nil)
        try await Task.detached {
            let process = Process(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", "on run argv", "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
                                 "-e", "end run", command, prompt]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw text.contains("(-128)") ? Failure.cancelled : .failed(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
        for _ in 0..<50 {
            if installed == install { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw Failure.notLoaded
    }
}
