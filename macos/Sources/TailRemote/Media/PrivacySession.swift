import CoreGraphics
import Foundation

/// 编号只在当前媒体连接内有效。关闭先到时也记住编号，防止排队的旧请求重新遮屏。
struct PrivacyCommands {
    enum Action { case on, off, ping }
    private(set) var number: UInt64 = 0
    private var open = false

    mutating func accept(_ message: String) -> Action? {
        let parts = message.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "privacy", let n = UInt64(parts[2]), n > 0,
              String(n) == parts[2] else { return nil }
        switch parts[1] {
        case "on" where n > number:
            number = n
            open = true
            return .on
        case "off" where n > number || (n == number && open):
            number = n
            open = false
            return .off
        case "ping" where n == number && open: return .ping
        default: return nil
        }
    }
}

/// 仅由已出画的媒体会话申请。准备期间窗口透明，关闭和超时不等待采集队列。
@MainActor
final class PrivacySession {
    private(set) var owner: String?
    private(set) var active = false
    private var generation: UInt64 = 0
    private var timeout: Task<Void, Never>?
    private var cleanup: (() -> Void)?
    private var report: ((String) -> Void)?
    var lease: Duration = .seconds(10)

    func start(id: String, permitted: Bool, ready: Bool, sessions: Int,
               prepare: () throws -> Set<CGWindowID>,
               exclude: (Set<CGWindowID>) async throws -> Void,
               reveal: () throws -> Void, cleanup: @escaping () -> Void,
               report: @escaping (String) -> Void) async {
        guard permitted else { report("privacy:denied"); return }
        guard ready, sessions == 1, owner == nil else { report("privacy:busy"); return }
        generation &+= 1
        let token = generation
        owner = id
        self.cleanup = cleanup
        self.report = report
        renew()
        do {
            let ids = try prepare()
            guard !ids.isEmpty else { throw CancellationError() }
            try await exclude(ids)
            guard generation == token, owner == id else { return }
            try reveal()
            active = true
            renew()
            report("privacy:on")
        } catch {
            if generation == token { stop(reason: "privacy:failed") }
        }
    }

    func heartbeat(id: String) {
        guard owner == id, active else { return }
        renew()
        report?("privacy:on")
    }

    private func renew() {
        timeout?.cancel()
        timeout = Task { @MainActor [weak self, lease] in
            do { try await Task.sleep(for: lease) } catch { return }
            guard !Task.isCancelled else { return }
            self?.stop(reason: "privacy:expired")
        }
    }

    func stop(id: String? = nil, reason: String = "privacy:off") {
        guard let owner, id == nil || owner == id else { return }
        generation &+= 1
        self.owner = nil
        active = false
        timeout?.cancel()
        timeout = nil
        let notify = report
        report = nil
        let close = cleanup
        cleanup = nil
        close?()
        notify?(reason)
    }
}
