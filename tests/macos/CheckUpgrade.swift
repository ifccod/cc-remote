import CryptoKit
import Foundation
@testable import TailRemote

// 使用真实旧版的临时副本测试更新，绝不操作安装目录或启动主机。
@main struct CheckUpgrade {
    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 3 || (args.count == 4 && args[3] == "--xz"))
        let manifestURL = URL(fileURLWithPath: args[1])
        let manifest = try UpdateManifest(data: Data(contentsOf: manifestURL))
        let xz = args.count == 4
        guard let asset = manifest.assetForCurrentMac(), let version = manifest.version,
              let release = asset.release(version: version, notes: "", preferXZ: xz),
              let remote = release.urls.first else { throw CocoaError(.fileReadCorruptFile) }
        let ext = xz ? "tar.xz" : "zip"
        let name = "\(InstalledAppBundle.releaseName)-\(version)-arm64.\(ext)"
        precondition(remote.absoluteString == "https://github.com/ifccod/cc-remote/releases/download/lanremote-v\(version)/\(name)")
        let zip = manifestURL.deletingLastPathComponent().appendingPathComponent(name)
        if xz {
            precondition(release.urls.count == 2 && release.urls.last?.pathExtension == "zip")
            precondition(release.digest(for: release.urls.last!) == asset.sha256)
            let validZIP = release.urls.last!.absoluteString
            // 不接受其他仓库、其他标签或摘要不完整的增补包。
            for (url, digest) in [("https://example.invalid/archive.tar.xz", asset.sha256), (remote.absoluteString, "bad")] {
                let altered = UpdateManifest.PlatformAsset(dictionary: ["url": validZIP, "sha256": asset.sha256,
                                                                        "xzUrl": url, "xzSha256": digest])!
                let fallback = altered.release(version: version, notes: "", preferXZ: true)
                precondition(fallback?.urls == asset.resolvedURLs && fallback?.xzSha256 == nil)
            }
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let copy = work.appendingPathComponent("Installed.app")
        try fm.copyItem(at: URL(fileURLWithPath: args[2]), to: copy)
        guard let installed = InstalledAppBundle.validate(appBundleURL: copy) else { throw CocoaError(.fileReadCorruptFile) }
        let bad = try? AppUpdater.verifyAndStageUpdate(zipURL: zip, expectedHex: String(repeating: "0", count: 64), installedApp: installed)
        precondition(bad == nil)
        try checkZIPFallback(work: work, installed: installed, version: version, sha256: asset.sha256)
        let staged = try AppUpdater.verifyAndStageUpdate(zipURL: zip, expectedHex: release.digest(for: zip), installedApp: installed, expectedVersion: version)
        defer { try? fm.removeItem(at: staged.stageDir) }
        let helper = try AppUpdater.launchSwapHelper(newAppURL: staged.extractedApp, targetAppURL: copy,
            stageDir: staged.stageDir, pid: Int32.max, relaunchExecutable: "/usr/bin/true")
        helper.waitUntilExit()
        precondition(helper.terminationStatus == 0 && InstalledAppBundle.validate(appBundleURL: copy)?.version == version)
        print("\(InstalledAppBundle.releaseName) \(installed.version) → \(version) \(ext) 校验和替换通过")
    }

    // 摘要正确但系统解压器无法处理的 XZ 只回退一次 ZIP；摘要、签名、版本、取消等错误不回退。
    static func checkZIPFallback(work: URL, installed: InstalledAppBundle, version: String, sha256: String) throws {
        let base = "https://github.com/ifccod/cc-remote/releases/download/lanremote-v\(version)/\(InstalledAppBundle.releaseName)-\(version)-arm64"
        let zipURL = URL(string: base + ".zip")!, xzURL = URL(string: base + ".tar.xz")!
        let file = work.appendingPathComponent("unreadable.tar.xz")
        let bytes = Data("not an xz archive".utf8)
        try bytes.write(to: file)
        let hex = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let release = UpdateRelease(version: version, notes: "", urls: [xzURL, zipURL], sha256: sha256, xzSha256: hex)
        func failure(_ expectedHex: String) -> Error {
            do { _ = try AppUpdater.verifyAndStageUpdate(zipURL: file, expectedHex: expectedHex, installedApp: installed) }
            catch { return error }
            preconditionFailure("损坏的 XZ 不应通过校验")
        }
        let extractError = failure(hex)
        let fallback = release.zipFallback(after: extractError, file: file)
        precondition(fallback == UpdateRelease(version: version, notes: "", urls: [zipURL], sha256: sha256))
        precondition(fallback?.zipFallback(after: extractError, file: file) == nil)
        precondition(release.zipFallback(after: extractError, file: work.appendingPathComponent("a.zip")) == nil)
        let stop: [Error] = [failure(String(repeating: "0", count: 64)), URLError(.cancelled)]
            + [6, 7, 11, 12].map { NSError(domain: "TailRemoteUpdater", code: $0) }
            + [NSError(domain: "LanRemoteUpdater", code: 8), NSError(domain: "Other", code: UpdateRelease.extractFailedCode)]
        for error in stop { precondition(release.zipFallback(after: error, file: file) == nil) }
        print("XZ 解包失败回退 ZIP 一次，其他错误不回退")
    }
}
