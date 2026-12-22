// 更新时交接配对密钥的端到端测试程序，由 keychain-handoff.sh 打包、签名后在独立 HOME 里运行。
import AppKit
import CryptoKit
import Darwin
import Security
@testable import TailRemote

let args = Array(CommandLine.arguments.dropFirst())
func fail(_ message: String) -> Never { print("  失败：\(message)"); exit(1) }

// 固定的测试密钥，只存在于临时钥匙串。
let hostKey = Data(repeating: 7, count: 32).base64EncodedString()
let hostItem = KeychainHandoff.Item(service: KeychainHandoff.hostService, account: "host",
                                    data: Data(#"{"privateKey":"\#(hostKey)","devices":[]}"#.utf8))
func viewerItem(_ fingerprint: String) -> KeychainHandoff.Item {
    .init(service: KeychainHandoff.viewerService, account: fingerprint,
          data: Data(#"{"deviceID":"d","hostFingerprint":"\#(fingerprint)","trusted":true,"privateKey":"\#(hostKey)"}"#.utf8))
}
let items = [hostItem, viewerItem("aa"), viewerItem("bb")]

final class Stub: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor func install(_ scenario: String, _ zip: String, _ version: String, _ replacement: String?) async -> Never {
    let body = try! Data(contentsOf: URL(fileURLWithPath: zip))
    Stub.body = body
    let failing = scenario == "launch-failure" || scenario == "interrupted"
    let updater = AppUpdater(
        makeSessionConfiguration: { let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [Stub.self]; return c },
        // 参数过长时 /bin/sh 启动失败，用来触发替换脚本启动失败。
        relaunchExecutable: scenario == "launch-failure" ? String(repeating: "x", count: 2 << 20) : "/usr/bin/true",
        terminate: { if !failing { exit(0) } })
    if scenario == "interrupted" { updater.abandonedAfter = 1 }

    let pairing = PairingStore(storage: .init(read: { (errSecSuccess, hostItem.data) }, add: { _ in errSecSuccess }, update: { _ in errSecSuccess }))
    await pairing.load()
    let device = PairingDevice(id: "x", name: "x", publicKey: "", fingerprint: "", pairedAt: Date())
    guard pairing.add(device) else { fail("交接前应能添加设备") }
    var checkedFreeze = false
    // 系统不理会 TMPDIR，暂存目录建在用户真实的临时目录里。只认本次新建的测试包，并记下路径供脚本等待和清理。
    let temp = FileManager.default.temporaryDirectory
    func stages() -> [URL] {
        try! FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil).filter {
            $0.lastPathComponent.hasPrefix("TailRemote-Update-")
                && InstalledAppBundle.validate(appBundleURL: $0.appendingPathComponent("CC远程.app"))?.version == version
        }
    }
    let before = Set(stages())
    updater.onStateChanged = { payload in
        switch payload["state"] as? String {
        case "installing":
            guard let stage = stages().first(where: { !before.contains($0) }) else { fail("找不到暂存目录") }
            try! stage.path.write(toFile: (zip as NSString).deletingLastPathComponent + "/stage", atomically: true, encoding: .utf8)
            if let replacement {
                let target = stage.appendingPathComponent("CC远程.app/Contents/MacOS/LanRemote")
                try! FileManager.default.removeItem(at: target)
                try! FileManager.default.copyItem(at: URL(fileURLWithPath: replacement), to: target)
            }
            DispatchQueue.main.async {
                guard !pairing.add(device), !pairing.revoke(id: "x") else { fail("交接期间配对没有冻结") }
                checkedFreeze = true
            }
        case "error":
            DispatchQueue.main.async {
                guard failing else { fail("更新中断：\(payload["error"] ?? "")") }
                guard checkedFreeze, pairing.revoke(id: "x") else { fail("更新中断后没有解冻") }
                guard KeychainHandoff.readItems() == items else { fail("更新中断后旧版读不到密钥") }
                exit(0)
            }
        default: break
        }
    }
    let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    updater.install(release: UpdateRelease(version: version, notes: "", urls: [URL(string: "https://test.invalid/a.zip")!], sha256: digest))
    try? await Task.sleep(nanoseconds: 60_000_000_000)
    fail("更新超时")
}

func wait(_ pid: pid_t) -> Never {
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    exit(status & 0x7f == 0 ? (status >> 8) & 0xff : 99)
}

switch args.first {
case KeychainHandoff.argument:
    // 假装卡死的新版。
    if Bundle.main.object(forInfoDictionaryKey: "TestHang") != nil { while true { sleep(60) } }
    KeychainHandoff.adopt()
case "seed", "seed-broken":
    let broken = KeychainHandoff.Item(service: KeychainHandoff.viewerService, account: "broken", data: Data("{}".utf8))
    for item in args[0] == "seed" ? items : [broken] {
        let attributes: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: item.service,
                                         kSecAttrAccount as String: item.account, kSecValueData as String: item.data]
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { fail("写入测试条目") }
    }
case "read":
    exit(KeychainHandoff.readItems() == items ? 0 : 1)
case "count":
    // 不读数据，只数条目，确认没有新建。
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
    var result: CFTypeRef?
    SecItemCopyMatching(q as CFDictionary, &result)
    print((result as? [[String: Any]] ?? []).filter { ($0[kSecAttrService as String] as? String ?? "").hasPrefix("com.ifccod.") }.count)
case "payloads":
    // 除 good 外都应被拒绝。
    let bad: [String: [KeychainHandoff.Item]] = [
        "good": items,
        "empty": [],
        "service": [hostItem, .init(service: "other", account: "host", data: hostItem.data)],
        "account": [.init(service: hostItem.service, account: "other", data: hostItem.data)],
        "fingerprint": [.init(service: KeychainHandoff.viewerService, account: "aa", data: viewerItem("bb").data)],
        "key": [viewerItem("aa"), .init(service: hostItem.service, account: "host", data: Data(#"{"privateKey":"AAAA","devices":[]}"#.utf8))],
        "device": [.init(service: hostItem.service, account: "host", data: Data(#"{"privateKey":"\#(hostKey)","devices":[{"id":"x","name":"x","publicKey":"AAAA","fingerprint":"","pairedAt":0}]}"#.utf8))],
        "duplicate": [hostItem, hostItem],
        "missing": [viewerItem("not-there")],
    ]
    for (name, value) in bad { try! JSONEncoder().encode(value).write(to: URL(fileURLWithPath: args[1] + "/" + name)) }
    try! Data("not json".utf8).write(to: URL(fileURLWithPath: args[1] + "/garbage"))
    try! (JSONEncoder().encode(items) + Data(repeating: 32, count: KeychainHandoff.maxBytes)).write(to: URL(fileURLWithPath: args[1] + "/large"))
case "raw":
    // 真正的旧版直接启动新版，但送入指定内容。
    let child = Process()
    child.executableURL = URL(fileURLWithPath: args[1])
    child.arguments = [KeychainHandoff.argument]
    child.standardInput = FileHandle(forReadingAtPath: args[2])
    try! child.run()
    child.waitUntilExit()
    exit(child.terminationStatus)
case "disguise":
    // 攻击者先挂起启动新版并接好伪造数据，再把自己换成正版旧应用，由旧应用放行。
    var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    posix_spawn_file_actions_addopen(&actions, 0, args[2], O_RDONLY, 0)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED))
    var child: pid_t = 0
    var childArgs: [UnsafeMutablePointer<CChar>?] = [strdup(args[1]), strdup(KeychainHandoff.argument), nil]
    guard posix_spawn(&child, args[1], &actions, &attributes, &childArgs, environ) == 0 else { fail("启动新版") }
    var mine: [UnsafeMutablePointer<CChar>?] = [strdup(args[3]), strdup("resume"), strdup(String(child)), nil]
    execv(args[3], &mine)
    fail("换成旧应用")
case "resume":
    let child = pid_t(args[1])!
    kill(child, SIGCONT)
    wait(child)
case "install":
    Task { @MainActor in await install(args[1], args[2], args[3], args.count > 4 ? args[4] : nil) }
    RunLoop.main.run()
default:
    fail("未知参数")
}
