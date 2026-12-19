import Foundation
#if !LANREMOTE_VIEWER
@testable import TailRemote
#endif

// 使用真实旧版的临时副本测试更新，绝不操作安装目录或启动主机。
@main struct CheckUpgrade {
    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 3)
        let manifestURL = URL(fileURLWithPath: args[1])
        let manifest = try UpdateManifest(data: Data(contentsOf: manifestURL))
        guard let asset = manifest.assetForCurrentMac(), let remote = asset.resolvedURLs.first,
              let version = manifest.version else { throw CocoaError(.fileReadCorruptFile) }
        let name = "\(InstalledAppBundle.releaseName)-\(version)-arm64.zip"
        precondition(remote.absoluteString == "https://github.com/ifccod/tailremote/releases/download/lanremote-v\(version)/\(name)")
        let zip = manifestURL.deletingLastPathComponent().appendingPathComponent(name)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let copy = work.appendingPathComponent("Installed.app")
        try fm.copyItem(at: URL(fileURLWithPath: args[2]), to: copy)
        guard let installed = InstalledAppBundle.validate(appBundleURL: copy) else { throw CocoaError(.fileReadCorruptFile) }
        let bad = try? AppUpdater.verifyAndStageUpdate(zipURL: zip, expectedHex: String(repeating: "0", count: 64), installedApp: installed)
        precondition(bad == nil)
        let staged = try AppUpdater.verifyAndStageUpdate(zipURL: zip, expectedHex: asset.sha256, installedApp: installed, expectedVersion: version)
        defer { try? fm.removeItem(at: staged.stageDir) }
        let helper = try AppUpdater.launchSwapHelper(newAppURL: staged.extractedApp, targetAppURL: copy,
            stageDir: staged.stageDir, pid: Int32.max, relaunchExecutable: "/usr/bin/true")
        helper.waitUntilExit()
        precondition(helper.terminationStatus == 0 && InstalledAppBundle.validate(appBundleURL: copy)?.version == version)
        print("\(InstalledAppBundle.releaseName) \(installed.version) → \(version) 校验和替换通过")
    }
}
