import AppKit

// 文字和图片剪贴板跟随接管切换：移入画面时把本机新复制的内容交给主机，移出时取回主机的新内容。
// 主机不推送剪贴板变化，按接管边界拉取即可覆盖「本机复制、远程粘贴」和反方向两种用法。
@MainActor final class ClipboardSync {
    nonisolated static let maxBytes = 2 * 1024 * 1024 // 与主机 PlatformTransfer.maxClipboardTextBytes 一致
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
    private var next: Int? // 待传的 changeCount，轮到时才读内容
    private enum Content { case text(String), image(Data), nothing(refused: String?) }
    private let reader: ClipboardReader
    private var slow: Int? // 这一次复制一时读不出，见 content(of:)
    private let images: Bool // 主机能收发图片
    /// 不能传的那一次复制和原因：不再重试，也不挡住取回远端内容。
    private var refused: (change: Int, reason: String)?
    private nonisolated static let tooBig = "剪贴板内容太大或打不开，没有粘贴"
    private nonisolated static let sensitive = "剪贴板内容标记为敏感或临时，不会传到对方，没有粘贴"
    private var lastRemoteChange: Int? // 主机剪贴板上的这一次不用取：已经在本机，或是移入画面前的旧内容

    convenience init(api: HostAPI, pasteboard: NSPasteboard = .general) {
        self.init(pasteboard: pasteboard, images: api.inputFeatures.contains(ClipboardImage.feature)) { path, body in
            try await api.request(path, body, timeout: path.contains("image=") || body?["image"] != nil ? 30 : 12)
        }
    }

    init(pasteboard: NSPasteboard, images: Bool = false, reader: ClipboardReader? = nil, request: @escaping Request) {
        (self.images, self.reader) = (images, reader ?? ClipboardReader())
        self.request = request
        self.pasteboard = pasteboard
    }

    // 密码管理器标记的敏感或临时内容不离开本机。
    private nonisolated static func isSensitive(_ pb: NSPasteboard) -> Bool {
        let types = pb.types ?? []
        return types.contains(.init("org.nspasteboard.ConcealedType")) || types.contains(.init("org.nspasteboard.TransientType"))
    }
    private nonisolated static func openText(_ pb: NSPasteboard) -> String? {
        guard !isSensitive(pb),
              let text = pb.string(forType: .string), !text.isEmpty else { return nil }
        return text
    }
    nonisolated static func shareableText(_ pb: NSPasteboard) -> String? {
        openText(pb).flatMap { $0.utf8.count <= maxBytes ? $0 : nil }
    }
    private nonisolated static func content(_ pb: NSPasteboard, images: Bool) -> Content {
        if let text = shareableText(pb) { return .text(text) }
        if images, let data = ClipboardImage.source(pb) { return .image(data) }
        if openText(pb) != nil { return .nothing(refused: tooBig) }
        return .nothing(refused: images && isSensitive(pb) ? sensitive : nil)
    }

    /// 读出这一次复制要传什么，没有要发的返回 nil。敏感、空或超限内容不上传，也不阻止之后的拉取。
    private func content(of change: Int) async -> Content? {
        let images = images
        let read = await reader.read(pasteboard, change: change, typesWithin: 2) { Self.content($0, images: images) }
        guard !Task.isCancelled else { return nil }
        var refusal: String?
        switch read {
        case .content(.nothing(let reason)): refusal = reason
        case .content(let content): return content
        case .remote: // 对方有自己的通用剪贴板，不用传，也不拦粘贴
            // 可能正是在主机上复制的那份：不把它记成已知，移出时照样取回。
            if lastRemoteChange != nil { (pushedChange, lastRemote) = (max(pushedChange, change), ""); return nil }
        case .slow: slow = change; return nil // 多半同上。这次不拦粘贴，下次再读
        case .changed: return nil
        }
        if let refusal { refuse(change, refusal) } else { pushedChange = max(pushedChange, change) }
        // 本机这份不传，但要记下主机现在是哪一次：移出时主机没有新复制，就不能拿旧内容盖掉它。
        return images ? .nothing(refused: refusal) : nil
    }
    /// 读的时候用户已在远端按了复制，就不再提示。
    private func refuse(_ change: Int, _ reason: String) {
        if pushedChange < change { refused = (change, reason) }
    }

    /// 画面里按了剪切、复制或粘贴：要先等传输就返回任务，结果是没传到的原因，传到了为 nil。
    func settle(pasting: Bool) -> Task<String?, Never>? {
        let change = pasteboard.changeCount
        // 在远端复制后，以远端的内容为准，本机更早的内容不再覆盖它。
        if pasting { push() } else { (pushedChange, refused) = (change, nil) }
        if uploader == nil, refused?.change != change { return nil }
        let upload = uploader
        return Task { [weak self] in
            await upload?.value
            guard let self, self.pushedChange < change, self.slow != change else { return nil }
            guard let refused = self.refused, refused.change == change else { return "剪贴板没有传到对方，请重新粘贴" }
            // 之后又在远端用菜单复制了新内容，就照常粘贴远端的。
            if self.images, let known = self.lastRemoteChange, let data = try? await self.request("api/clipboard", nil),
               let now = Self.change(data), now != known { return nil }
            return refused.reason
        }
    }

    func push(enabled: Bool = true) {
        Self.pending?.cancelPull()
        guard enabled else { return }
        let change = pasteboard.changeCount
        guard change != pushedChange, change != refused?.change, change != uploading, change != next else { return }
        // 只按 changeCount 判断新复制：远端可能已改，重复制相同文本也要上传。
        (next, slow) = (change, nil) // 只保留最新一次复制，旧的待传内容直接丢弃
        guard uploader == nil else { return }
        let request = request
        uploader = Task { [weak self] in
            while let change = self?.takeNext() {
                let content = await self?.content(of: change)
                guard !Task.isCancelled else { return }
                let body: [String: Any]?
                switch content {
                case nil: self?.uploading = nil; continue
                case .nothing: body = nil
                case .text(let text): body = ["text": text]
                case .image(let data):
                    body = await Task.detached { ClipboardImage.encode(data)?.base64EncodedString() }.value.map { ["image": $0] }
                }
                var reply: Data?
                if !Task.isCancelled { reply = try? await request("api/clipboard", body) }
                guard let self, !Task.isCancelled else { return }
                self.uploading = nil
                if body == nil, case .image = content { self.refuse(change, Self.tooBig) }
                guard let reply else { continue }
                self.lastRemoteChange = Self.change(reply)
                guard body != nil else { continue }
                // 上传期间剪贴板又变化时只记到本次内容，新内容仍待上传。
                self.pushedChange = max(self.pushedChange, change)
                if case .text(let text) = content { self.lastRemote = text } else { self.lastRemote = "" }
            }
        }
    }

    private static func change(_ reply: Data) -> Int? { (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["change"] as? Int }

    private func takeNext() -> Int? {
        guard !Task.isCancelled else { return nil }
        guard let change = next else { uploader = nil; return nil }
        (next, uploading) = (nil, change)
        return change
    }

    func pull() {
        Self.pending?.cancelPull()
        Self.pending = self
        let upload = uploader
        pulling = Task { [weak self] in
            // 先等本窗口的上传结束，否则会读到主机上传前的旧内容。
            await upload?.value
            // 给远端应用一点时间完成 ⌘C 写入。
            try? await Task.sleep(nanoseconds: 150_000_000)
            // 在远端复制后，苹果通用剪贴板的通告常在取的时候才到，本机变了就再看一次。
            for _ in 0..<2 { guard !Task.isCancelled, await self?.fetch() == true else { return } }
        }
    }

    /// 取回主机的新内容。取的时候本机剪贴板又变了，没有写入，返回 true。
    private func fetch() async -> Bool {
        let change = pasteboard.changeCount
        var elsewhere = false
        if pushedChange != change, refused?.change != change {
            // 本机新复制的不能盖掉。只有通用剪贴板通告的内容才换成主机的，免得粘贴时现取。
            // 已知取舍：主机不在同一个 Apple 账号时，先在主机复制、后在手机复制，取回的是主机那份。
            guard lastRemoteChange != nil, case .remote = await reader.read(pasteboard, change: change, typesWithin: 2, { _ in }) else { return false }
            elsewhere = true
            lastRemote = "" // 本机已经没有那份文字了，相同也要写
        }
        guard !Task.isCancelled, let data = try? await request("api/clipboard", nil),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String, !Task.isCancelled else { return false }
        var remote = json["change"] as? Int
        guard remote == nil ? !elsewhere : remote != lastRemoteChange else { return false }
        var image: Data?
        if images, json["image"] as? Bool == true {
            guard let data = try? await request("api/clipboard?image=1", nil),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let found = (json["image"] as? String).flatMap({ Data(base64Encoded: $0) }), !Task.isCancelled else { return false }
            (image, remote) = (found, json["change"] as? Int)
        }
        guard pasteboard.changeCount == change else { return true }
        if let image { accept(image, ifUnchanged: change, remote: remote) } else { accept(text, ifUnchanged: change, remote: remote) }
        return false
    }

    func accept(_ text: String, ifUnchanged change: Int, remote: Int? = nil) {
        guard Self.pending === self, pasteboard.changeCount == change,
              !text.isEmpty, text.utf8.count <= Self.maxBytes, text != lastRemote else { return }
        (lastRemote, lastRemoteChange) = (text, remote)
        pasteboard.clearForSync()
        pasteboard.setString(text, forType: .string)
        pushedChange = pasteboard.changeCount
    }

    func accept(_ image: Data, ifUnchanged change: Int, remote: Int?) {
        guard Self.pending === self, pasteboard.changeCount == change, ClipboardImage.write(image, to: pasteboard) else { return }
        (lastRemote, lastRemoteChange, pushedChange) = ("", remote, pasteboard.changeCount)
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
