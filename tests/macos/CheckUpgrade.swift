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
        let staged = try AppUpdater.verifyAndStageUpdate(zipURL: zip, expectedHex: release.digest(for: zip), installedApp: installed, expectedVersion: version)
        defer { try? fm.removeItem(at: staged.stageDir) }
        let helper = try AppUpdater.launchSwapHelper(newAppURL: staged.extractedApp, targetAppURL: copy,
            stageDir: staged.stageDir, pid: Int32.max, relaunchExecutable: "/usr/bin/true")
        helper.waitUntilExit()
        precondition(helper.terminationStatus == 0 && InstalledAppBundle.validate(appBundleURL: copy)?.version == version)
        print("\(InstalledAppBundle.releaseName) \(installed.version) → \(version) \(ext) 校验和替换通过")
    }
}
