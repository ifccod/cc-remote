import CryptoKit
import Darwin
import Foundation
import Security
#if CC_UNIFIED
import CCViewer
#endif

/// 更新时由旧版把配对密钥交给新版，避免每次更新都弹出钥匙串密码框。
///
/// 自签名应用没有 Team ID，登录钥匙串按 cdhash 逐个版本授权，新版读不了旧版写的条目。
/// 但覆盖写入会把授权换成写入者，所以由旧版读出、新版覆盖。先删后加不行，删除需要授权。
/// 任何一步失败都照常更新，新版首次启动时由系统弹窗授权。
///
/// 密钥只经过父子进程间的管道，不进参数、环境变量、日志和文件。
///
/// ponytail: 新版只确认父进程是同一签名的 CC 远程。同一用户的恶意程序若先放好伪造数据，再把自己
/// exec 成正版应用，仍可能骗过这项检查。应用未启用 Hardened Runtime 时，对方直接注入正版应用更容易，
/// 单独加固这里没有意义；启用之后应改用带审计令牌的 Mach 消息确认发送方。
enum KeychainHandoff {
    static let argument = "--adopt-pairing"
    static let hostService = "com.ifccod.lanremote.pairing"
    static let hostAccount = "host"
    /// 与 viewer-macos/Connection.swift 的 ViewerPairingKeychain 一致。
    static let viewerService = "com.ifccod.lanremote.viewer-pairing"
    static let maxBytes = 1 << 20
    private static let childTimeout: UInt32 = 15

    struct Item: Codable, Equatable, Sendable {
        let service: String
        let account: String
        let data: Data
    }

    private struct ViewerRecord: Decodable {
        let deviceID: String
        let hostFingerprint: String
        let trusted: Bool
        let privateKey: String
    }

    // MARK: - 冻结

    @MainActor private(set) static var frozen = false

    /// 交接期间不接受配对增删，免得刚加的设备被旧快照覆盖。
    @MainActor static func setFrozen(_ value: Bool) {
        frozen = value
        #if CC_UNIFIED
        ViewerPairingFreeze.set(value)
        #endif
    }

    // MARK: - 钥匙串

    private static func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }

    /// 只在这段调用内禁止系统弹窗。这个开关对整个进程有效，用完恢复。
    static func withoutPrompts<T>(_ body: () -> T) -> T {
        var previous = DarwinBoolean(true)
        SecKeychainGetUserInteractionAllowed(&previous)
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return body()
    }

    private static func read(_ service: String, _ account: String) -> Data? {
        var q = query(service, account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// 读出本版本有权读取的配对条目。读不到的跳过，不弹窗。
    static func readItems() -> [Item] {
        withoutPrompts {
            let list: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: viewerService,
                                       kSecAttrSynchronizable as String: false, kSecReturnAttributes as String: true,
                                       kSecMatchLimit as String: kSecMatchLimitAll]
            var result: CFTypeRef?
            SecItemCopyMatching(list as CFDictionary, &result)
            let viewers = (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
            return ([(hostService, hostAccount)] + viewers.map { (viewerService, $0) }).compactMap { service, account in
                read(service, account).map { Item(service: service, account: account, data: $0) }
            }
        }
    }

    /// 只覆盖已有条目，不新建；写完读回比对。
    static func overwrite(_ items: [Item]) -> Bool {
        withoutPrompts {
            var ok = true
            for item in items {
                let status = SecItemUpdate(query(item.service, item.account) as CFDictionary,
                                           [kSecValueData as String: item.data] as CFDictionary)
                if status != errSecSuccess || read(item.service, item.account) != item.data { ok = false }
            }
            return ok
        }
    }

    static func isValid(_ item: Item) -> Bool {
        switch item.service {
        case hostService:
            return item.account == hostAccount && PairingStore.isValidState(item.data)
        case viewerService:
            guard let record = try? JSONDecoder().decode(ViewerRecord.self, from: item.data),
                  let raw = Data(base64Encoded: record.privateKey) else { return false }
            return record.hostFingerprint == item.account && !record.deviceID.isEmpty
                && (try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)) != nil
        default:
            return false
        }
    }

    static func decode(_ payload: Data) -> [Item]? {
        guard payload.count <= maxBytes, let items = try? JSONDecoder().decode([Item].self, from: payload),
              !items.isEmpty, items.allSatisfy(isValid),
              Set(items.map { $0.service + "\n" + $0.account }).count == items.count else { return nil }
        return items
    }

    // MARK: - 进程身份

    /// 正在运行的进程是否满足本应用自己的签名要求（bundle id 加固定证书）。
    private static func isSameApp(_ pid: pid_t) -> Bool {
        var me: SecCode?, onDisk: SecStaticCode?, requirement: SecRequirement?, code: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &onDisk) == errSecSuccess, let onDisk,
              SecCodeCopyDesignatedRequirement(onDisk, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// 内核的进程映像序号，每次 fork 和 exec 都会递增。
    private static func imageVersion(_ pid: pid_t) -> Int32? {
        var info = [UInt8](repeating: 0, count: 56) // proc_uniqidentifierinfo，p_idversion 在第 32 字节
        guard proc_pidinfo(pid, 17, 0, &info, 56) == 56 else { return nil }
        return info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: Int32.self) }
    }

    /// 父进程是同一签名的 CC 远程，且启动本进程之后没有换过程序。
    private static func parentIsTrusted() -> Bool {
        let parent = getppid()
        guard parent > 1, let before = imageVersion(parent), let mine = imageVersion(getpid()), before < mine,
              isSameApp(parent) else { return false }
        return getppid() == parent && imageVersion(parent) == before
    }

    // MARK: - 新版：接收

    /// `LanRemote --adopt-pairing` 的入口。不启动界面，用退出码报告结果。
    static func adopt() -> Never {
        alarm(childTimeout)
        SecKeychainSetUserInteractionAllowed(false)
        guard parentIsTrusted() else { exit(10) }
        var payload = Data()
        while payload.count <= maxBytes, let chunk = try? FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
            payload.append(chunk)
        }
        guard parentIsTrusted() else { exit(10) }
        guard let items = decode(payload) else { exit(11) }
        exit(overwrite(items) ? 0 : 12)
    }

    // MARK: - 旧版：发送

    /// 交给已验签的新版。子进程以挂起状态启动，对运行中的映像验签通过后才放行并写入密钥，
    /// 因此暂存目录里的程序即使被换掉，也不会执行任何代码。
    static func send(_ items: [Item], to app: URL, timeout: TimeInterval = 10) -> Bool {
        guard !items.isEmpty, items.allSatisfy(isValid), let payload = try? JSONEncoder().encode(items), payload.count <= maxBytes,
              let executable = InstalledAppBundle.validate(appBundleURL: app)?.executableURL.path else { return false }
        var pipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipe) == 0 else { return false }
        let output = pipe[1]
        defer { close(output) }
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        _ = fcntl(output, F_SETFL, O_NONBLOCK)

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, pipe[0], 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT))
        // 只带必要的环境变量，不把 DYLD_* 之类传给新版。
        let environment = ProcessInfo.processInfo.environment
        let keep = ["HOME", "USER", "LOGNAME", "TMPDIR"].compactMap { key in environment[key].map { "\(key)=\($0)" } }
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), strdup(argument), nil]
        var envp: [UnsafeMutablePointer<CChar>?] = keep.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var child: pid_t = 0
        let spawned = posix_spawn(&child, executable, &actions, &attributes, &argv, &envp)
        close(pipe[0])
        guard spawned == 0 else { return false }

        var status: Int32 = 0
        func fail() -> Bool {
            kill(child, SIGKILL)
            while waitpid(child, &status, 0) == -1, errno == EINTR {}
            return false
        }
        guard isSameApp(child) else { return fail() }
        kill(child, SIGCONT)

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var sent = 0
        while sent < payload.count {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return fail() }
            let n = payload.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + sent, payload.count - sent) }
            if n > 0 { sent += n; continue }
            guard errno == EAGAIN || errno == EINTR else { return fail() }
            var ready = pollfd(fd: output, events: Int16(POLLOUT), revents: 0)
            poll(&ready, 1, Int32(min(left, 1) * 1000))
        }
        // 关闭写端让新版读到结尾；换成 /dev/null，defer 里的 close 仍对应同一个描述符。
        let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard null >= 0 else { return fail() }
        dup2(null, output)
        close(null)

        while true {
            let done = waitpid(child, &status, WNOHANG)
            if done == child { return status == 0 }
            if done == -1, errno != EINTR { return false }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return fail() }
            usleep(20_000)
        }
    }
}
