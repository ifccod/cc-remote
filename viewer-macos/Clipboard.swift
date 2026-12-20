import AppKit

// 文本剪贴板跟随接管切换：移入画面时把本机新复制的内容交给主机，移出时取回主机的新内容。
// 主机不推送剪贴板变化，按接管边界拉取即可覆盖「本机复制、远程粘贴」和反方向两种用法。
@MainActor final class ClipboardSync {
    static let maxBytes = 2 * 1024 * 1024 // 与主机 PlatformTransfer.maxClipboardTextBytes 一致
    private let api: HostAPI
    private let pasteboard: NSPasteboard
    private var pushedChange = -1 // 连接前已复制的内容也要能粘到远端
    private var lastRemote = ""
    // 所有连接窗口共用本机剪贴板，只有最近释放控制的窗口可以写回。
    private static weak var pending: ClipboardSync?
    private var pulling: Task<Void, Never>?

    init(api: HostAPI, pasteboard: NSPasteboard = .general) {
        self.api = api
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
        Self.pending?.stop()
        guard enabled else { return }
        guard pasteboard.changeCount != pushedChange else { return }
        pushedChange = pasteboard.changeCount
        guard let text = Self.shareableText(pasteboard), text != lastRemote else { return }
        lastRemote = text
        let api = api
        Task { _ = try? await api.request("api/clipboard", ["text": text]) }
    }

    func pull() {
        Self.pending?.stop()
        Self.pending = self
        let change = pasteboard.changeCount
        let api = api
        pulling = Task { [weak self] in
            // 给远端应用一点时间完成 ⌘C 写入。
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, self?.pasteboard.changeCount == change,
                  let data = try? await api.request("api/clipboard"),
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

    func stop() {
        if Self.pending === self { Self.pending = nil }
        pulling?.cancel()
        pulling = nil
    }
}
