import AppKit

// 文本剪贴板跟随接管切换：移入画面时把本机新复制的内容交给主机，移出时取回主机的新内容。
// 主机不推送剪贴板变化，按接管边界拉取即可覆盖「本机复制、远程粘贴」和反方向两种用法。
@MainActor final class ClipboardSync {
    static let maxBytes = 2 * 1024 * 1024 // 与主机 PlatformTransfer.maxClipboardTextBytes 一致
    typealias Request = @MainActor (_ path: String, _ body: [String: Any]?) async throws -> Data
    private let request: Request
    private let pasteboard: NSPasteboard
    private var pushedChange = -1 // 已成功交给主机（或无需上传）的本机 changeCount；连接前已复制的内容也要能粘到远端
    private var lastRemote = "" // 最近一次确认的主机文本：上传成功或拉取写入
    // 所有连接窗口共用本机剪贴板，只有最近释放控制的窗口可以写回。
    private static weak var pending: ClipboardSync?
    private var pulling: Task<Void, Never>?
    // 同时最多一份在发，一份待发。
    private var uploader: Task<Void, Never>?
    private var uploading: Int? // 正在上传的 changeCount
    private var next: (change: Int, text: String)?

    convenience init(api: HostAPI, pasteboard: NSPasteboard = .general) {
        self.init(pasteboard: pasteboard) { try await api.request($0, $1) }
    }

    init(pasteboard: NSPasteboard, request: @escaping Request) {
        self.request = request
        self.pasteboard = pasteboard
    }

    // 密码管理器标记的敏感或临时内容不离开本机。
    static func shareableText(_ pb: NSPasteboard) -> String? {
        let types = pb.types ?? []
        guard !types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")),
              !types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")),
              let text = pb.string(forType: .string), !text.isEmpty, text.utf8.count <= maxBytes else { return nil }
        return text
    }

    func push(enabled: Bool = true) {
        Self.pending?.cancelPull()
        guard enabled else { return }
        let change = pasteboard.changeCount
        guard change != pushedChange, change != uploading, change != next?.change else { return }
        // 敏感、空或超限内容不上传，也不阻止之后的拉取。
        guard let text = Self.shareableText(pasteboard) else {
            pushedChange = change
            next = nil
            return
        }
        // 只按 changeCount 判断新复制：远端可能已改，重复制相同文本也要上传。
        next = (change, text) // 只保留最新一次复制，旧的待传内容直接丢弃
        guard uploader == nil else { return }
        let request = request
        uploader = Task { [weak self] in
            while let job = self?.takeNext() {
                let ok = (try? await request("api/clipboard", ["text": job.text])) != nil
                guard let self, !Task.isCancelled else { return }
                self.uploading = nil
                if ok {
                    // 上传期间剪贴板又变化时只记到本次内容，新内容仍待上传。
                    self.pushedChange = max(self.pushedChange, job.change)
                    self.lastRemote = job.text
                }
            }
        }
    }

    private func takeNext() -> (change: Int, text: String)? {
        guard !Task.isCancelled else { return nil }
        guard let job = next else { uploader = nil; return nil }
        next = nil
        uploading = job.change
        return job
    }

    func pull() {
        Self.pending?.cancelPull()
        Self.pending = self
        let change = pasteboard.changeCount
        let request = request
        let upload = uploader
        pulling = Task { [weak self] in
            // 先等本窗口的上传结束，否则会读到主机上传前的旧内容。
            await upload?.value
            // 给远端应用一点时间完成 ⌘C 写入。
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, self?.pasteboard.changeCount == change, self?.pushedChange == change,
                  let data = try? await request("api/clipboard", nil),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = json["text"] as? String, !Task.isCancelled else { return }
            self?.accept(text, ifUnchanged: change)
        }
    }

    func accept(_ text: String, ifUnchanged change: Int) {
        guard Self.pending === self, pasteboard.changeCount == change,
              !text.isEmpty, text.utf8.count <= Self.maxBytes, text != lastRemote else { return }
        lastRemote = text
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pushedChange = pasteboard.changeCount
    }

    // 其他窗口接管时只取消本窗口的拉取，不打断本窗口仍在进行的上传。
    private func cancelPull() {
        if Self.pending === self { Self.pending = nil }
        pulling?.cancel()
        pulling = nil
    }

    #if LOOPBACK_TEST
    func waitForSync() async {
        await uploader?.value
        await pulling?.value
    }
    #endif

    func stop() {
        cancelPull()
        // 取消正在发的请求，并清掉待传内容，停止后不再发出任何上传。
        uploader?.cancel()
        uploader = nil
        uploading = nil
        next = nil
    }
}
