import Darwin
import Foundation
import XCTest

/// Keeps host/network tests from reading or writing the user's installed app settings.
class SettingsIsolatedTestCase: XCTestCase {
    private var previousSettingsPath: String?
    private var settingsRoot: URL?

    override func setUp() {
        super.setUp()
        previousSettingsPath = getenv("TAILREMOTE_SETTINGS_PATH").map { String(cString: $0) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TailRemote-test-settings-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        settingsRoot = root
        setenv("TAILREMOTE_SETTINGS_PATH", root.appendingPathComponent("settings.json").path, 1)
    }

    override func tearDown() {
        if let previousSettingsPath {
            setenv("TAILREMOTE_SETTINGS_PATH", previousSettingsPath, 1)
        } else {
            unsetenv("TAILREMOTE_SETTINGS_PATH")
        }
        if let settingsRoot { try? FileManager.default.removeItem(at: settingsRoot) }
        super.tearDown()
    }
}
