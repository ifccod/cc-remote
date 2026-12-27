import AppKit

// 单独编译两端的剪贴板代码，只用私有剪贴板。模拟苹果通用剪贴板：取类型或内容要等几秒，带远端标记。
struct HostAPI { // 这里不联网
    var inputFeatures: Set<String> = []
    func request(_ path: String, _ body: [String: Any]?, timeout: TimeInterval) async throws -> Data { throw URLError(.unknown) }
}
struct PlatformError: Error { init(_ message: String, status: Int) {} }

/// 私有剪贴板套上延迟和远端标记，记下读过几次内容、是不是在主线程上读、写入时有没有只留本机。
final class FakeBoard: NSPasteboard {
    struct State { var typesDelay = 0.0, dataDelay = 0.0, remote = false, reads = 0, onMain = 0, localOnly = false }
    private static let lock = NSLock()
    private static var stored = State()
    private static var current = "" // 只统计这一块。上一块作废的读取会晚些才醒，不能算到这一块头上
    static var state: State {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    static func make() -> NSPasteboard {
        let pb = NSPasteboard(name: .init("cc-remote-test-\(UUID().uuidString)"))
        object_setClass(pb, FakeBoard.self) // 没有新增存储，只换方法
        lock.withLock { current = pb.name.rawValue }
        return pb
    }
    private static func wait(_ delay: Double) {
        lock.withLock { if Thread.isMainThread { stored.onMain += 1 } }
        Thread.sleep(forTimeInterval: delay)
    }
    override var types: [PasteboardType]? {
        let now = Self.state
        Self.wait(now.typesDelay)
        return (super.types ?? []) + (now.remote ? [.init("com.apple.is-remote-clipboard")] : [])
    }
    private func read<T>(_ body: () -> T) -> T {
        Self.lock.withLock { if name.rawValue == Self.current { Self.stored.reads += 1 } }
        Self.wait(Self.state.dataDelay)
        return body()
    }
    override func data(forType type: PasteboardType) -> Data? { read { super.data(forType: type) } }
    override func string(forType type: PasteboardType) -> String? { read { super.string(forType: type) } }
    override func readObjects(forClasses classes: [AnyClass], options: [ReadingOptionKey: Any]?) -> [Any]? {
        read { super.readObjects(forClasses: classes, options: options) }
    }
    override func clearContents() -> Int {
        let change = super.clearContents()
        Self.state.localOnly = false
        return change
    }
    override func prepareForNewContents(with options: ContentsOptions) -> Int {
        let change = super.prepareForNewContents(with: options)
        Self.state.localOnly = options.contains(.currentHostOnly)
        return change
    }
    /// 测试自己看内容，不算读取。
    var text: String? { super.string(forType: .string) }
    var png: Data? { super.data(forType: .png) }
}

@main struct ClipboardTests {
    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// 跑的同时主线程每 10 毫秒发一次按键，返回用时。主线程读过剪贴板或停顿过久就失败。
    @MainActor static func responsive(_ what: String, _ body: @MainActor () async -> Void) async -> TimeInterval {
        FakeBoard.state.onMain = 0
        let input = RemoteInput()
        var sent = 0, gap = 0.0
        input.send = { _, _ in sent += 1 }
        let beat = Task { @MainActor in
            var last = now()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000)
                input.tap(0)
                (gap, last) = (max(gap, now() - last), now())
            }
        }
        let start = now()
        await body()
        let took = now() - start
        beat.cancel(); await beat.value
        precondition(FakeBoard.state.onMain == 0, "\(what)：在主线程上读了剪贴板")
        precondition(gap < 0.7 && sent > 0, "\(what)：主线程停了 \(gap) 秒")
        return took
    }

    static func picture() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3,
                                   hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 24, bitsPerPixel: 24)!
        memset(rep.bitmapData!, 90, 8 * 24)
        return rep.representation(using: .png, properties: [:])!
    }

    @MainActor static func viewer() async {
        let pb = FakeBoard.make(), board = pb as! FakeBoard
        defer { pb.releaseGlobally() }
        var remote = (change: 1, text: "主机旧内容"), calls = [String](), logs = [String]()
        var duringRead: (() -> Void)?
        func make() -> ClipboardSync {
            ClipboardSync(pasteboard: pb, images: true, reader: ClipboardReader { logs.append($0) }) { _, body in
                if body == nil { let action = duringRead; duringRead = nil; action?() }
                calls.append(body == nil ? "读" : "写")
                if let body { remote = (remote.change + 1, body["text"] as? String ?? "图片") }
                return try JSONSerialization.data(withJSONObject: ["text": remote.text, "change": remote.change, "image": false])
            }
        }
        func copy(_ text: String, _ state: FakeBoard.State = .init()) {
            FakeBoard.state = .init()
            pb.clearContents(); pb.setString(text, forType: .string)
            FakeBoard.state = state
        }

        // 通用剪贴板：不读内容、不上传、不提示，粘贴照常。
        var sync = make(), failure: String?
        copy("别的设备复制的", .init(remote: true))
        var took = await responsive("远端内容") { failure = await sync.settle(pasting: true)?.value }
        precondition(FakeBoard.state.reads == 0 && calls == ["读"], "远端内容不能读，也不能传")
        precondition(failure == nil && took < 1, "远端内容不能拦住粘贴")
        sync.pull(); await sync.waitForSync()
        precondition(board.text == "别的设备复制的", "主机没有新复制，不能拿旧内容盖掉")
        remote = (9, "主机新复制"); sync.pull(); await sync.waitForSync()
        precondition(board.text == "主机新复制", "主机有新复制时仍要取回")
        precondition(FakeBoard.state.localOnly, "取回的文字应当只留在本机")
        sync.stop()

        // 在主机上按 ⌘C 后，通用剪贴板先把同一份通告到本机：移出时取主机的，不留给前台应用现取。
        func copiedThere(_ text: String) async {
            copy("本机原有")
            _ = await sync.settle(pasting: true)?.value
            _ = await sync.settle(pasting: false)?.value
            remote = (remote.change + 1, text)
        }
        let announced = FakeBoard.State(remote: true)
        func leave(_ what: String) async {
            _ = await responsive(what) { sync.pull(); await sync.waitForSync() }
            precondition(FakeBoard.state.reads == 0, "\(what)：读了远端内容")
        }
        sync = make()
        await copiedThere("主机上复制的")
        copy("通告", announced)
        await leave("通告后移出")
        precondition(board.text == "主机上复制的" && FakeBoard.state.localOnly, "通告后移出，没有取回主机的内容")
        // 通告在取的时候才到。
        await copiedThere("主机上又复制")
        duringRead = { copy("通告", announced) }
        await leave("取的时候来了通告")
        precondition(board.text == "主机上又复制", "取的时候来了通告，没有再取")
        // 通告后在主机上粘贴过，不能把主机那份记成不用取。复制的文字和上次一样也要写回。
        await copiedThere("本机原有")
        copy("通告", announced)
        failure = await sync.settle(pasting: true)?.value
        await leave("通告后粘贴再移出")
        precondition(failure == nil && board.text == "本机原有", "通告后粘贴过，没有取回主机的内容")
        // 主机没有新复制：不动本机。
        copy("手机复制的", announced)
        await leave("主机没有新复制")
        precondition(board.text == "手机复制的", "主机没有新复制，不能盖掉别的设备复制的")
        // 本机自己新复制的不动。
        remote = (remote.change + 1, "主机新内容")
        copy("本机刚复制的"); calls = []
        sync.pull(); await sync.waitForSync()
        precondition(board.text == "本机刚复制的" && calls.isEmpty, "本机新复制的被盖掉了")
        // 取的时候本机新复制，也不动。
        await copiedThere("主机最新")
        duringRead = { copy("移出后复制的") }
        sync.pull(); await sync.waitForSync()
        precondition(board.text == "移出后复制的", "取的时候本机新复制的被盖掉了")
        sync.stop()
        // 还不知道主机原来是哪一次：不动本机。
        sync = make(); calls = []
        copy("手机复制的", announced)
        await leave("刚连上")
        precondition(board.text == "手机复制的" && calls.isEmpty, "刚连上就用主机旧内容盖掉了")
        sync.stop()
        precondition(logs.isEmpty, "查类型很快时不用写日志")

        // 取类型就要等几秒：最多等 2 秒，不拦粘贴；下次再读。
        sync = make(); calls = []
        copy("慢", .init(typesDelay: 4, remote: true))
        took = await responsive("取类型很慢") {
            sync.push()
            failure = await sync.settle(pasting: true)?.value
        }
        precondition(failure == nil && calls.isEmpty && FakeBoard.state.reads == 0 && took > 1.5 && took < 3.5, "取类型慢时处理不对 \(took)")
        precondition(logs.count == 1 && logs[0].hasPrefix("查剪贴板类型用了 2") && logs[0].hasSuffix("毫秒：超时"), "日志不对 \(logs)")
        // 旧的还卡着，本机新复制的不能被它挡住。
        copy("新复制")
        took = await responsive("旧读取还卡着") { failure = await sync.settle(pasting: true)?.value }
        precondition(failure == nil && remote.text == "新复制" && took < 1, "旧读取挡住了新复制 \(took)")
        sync.stop()

        // 本机内容读得慢（大图、应用临时生成）：仍要先传完再粘贴，主线程不等。
        sync = make(); calls = []
        copy("读得慢", .init(dataDelay: 1.2))
        took = await responsive("取内容很慢") {
            sync.push()
            failure = await sync.settle(pasting: true)?.value
        }
        precondition(failure == nil && calls == ["写"] && remote.text == "读得慢" && took > 1, "应当传完再粘贴")
        sync.push(); await sync.waitForSync()
        precondition(calls == ["写"] && sync.settle(pasting: true) == nil, "没有新复制，不能重传")

        // 读到一半又有新复制：旧的作废，正在读的时候新的照样排上。
        calls = []
        copy("一", .init(dataDelay: 4)); sync.push()
        try? await Task.sleep(nanoseconds: 200_000_000)
        copy("二")
        took = await responsive("读到一半换了内容") { sync.push(); await sync.waitForSync() }
        precondition(calls == ["写"] && remote.text == "二" && took < 2, "读到一半变了，旧内容要作废，也不用等它读完 \(took)")

        // 读的时候在远端按了复制：以远端为准，不提示本机内容的问题。
        copy("密码", .init(typesDelay: 0.3))
        pb.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        sync.push()
        failure = await sync.settle(pasting: false)?.value
        precondition(failure == nil && sync.settle(pasting: true) == nil, "已在远端复制，不能再提示本机的敏感内容")

        // 停止后读完的内容不能再发。
        calls = []
        copy("停止前", .init(dataDelay: 0.5)); sync.push()
        try? await Task.sleep(nanoseconds: 100_000_000)
        sync.stop()
        try? await Task.sleep(nanoseconds: 900_000_000)
        precondition(calls.isEmpty, "停止后仍上传")

        FakeBoard.state = .init()
        precondition(ClipboardImage.write(picture(), to: pb) && board.png == picture() && FakeBoard.state.localOnly, "写入的图片应当只留在本机")
        print("控制端：剪贴板读得慢时主线程照常，远端内容不读不传不拦粘贴，写入只留本机")
    }

    @MainActor static func host() async throws {
        let pb = FakeBoard.make(), board = pb as! FakeBoard
        defer { pb.releaseGlobally() }
        let transfer = PlatformTransfer()
        transfer.pasteboard = pb
        var events = [String]()
        transfer.onClipboardEvent = { events.append($0) }
        func copy(_ text: String, _ state: FakeBoard.State) {
            FakeBoard.state = .init()
            pb.clearContents(); pb.setString(text, forType: .string)
            FakeBoard.state = state
        }
        @Sendable @MainActor func get() async -> (content: String?, change: Int) { await transfer.readClipboard { PlatformTransfer.clipboardText($0) } }

        copy("别的设备复制的", .init(remote: true))
        var got = await get()
        await transfer.pollPasteboard()
        precondition(got.content == nil && got.change == pb.changeCount && FakeBoard.state.reads == 0 && events.isEmpty, "远端内容不能读，也不能通知")

        copy("慢", .init(typesDelay: 3, remote: true))
        var took = await responsive("主机取类型很慢") { got = await get() }
        precondition(got.content == nil && got.change == pb.changeCount && took < 2.5, "主机应当先回复 \(took)")

        copy("读得慢", .init(dataDelay: 0.6))
        took = await responsive("主机轮询和读取") {
            async let poll: Void = transfer.pollPasteboard()
            got = await get()
            await poll
        }
        precondition(got.content == "读得慢" && events.count == 1 && events[0].contains("读得慢") && took > 1, "本机内容仍要读出并通知")

        // 读到一半换了内容：读取改给新的，通知只发新的。
        events = []
        copy("旧", .init(dataDelay: 0.8))
        async let poll: Void = transfer.pollPasteboard()
        async let reply = get()
        try? await Task.sleep(nanoseconds: 200_000_000)
        copy("新", .init())
        await poll; got = await reply
        precondition(got.content == "新" && got.change == pb.changeCount && events.isEmpty, "旧内容要作废")
        await transfer.pollPasteboard()
        precondition(events.count == 1 && events[0].contains("新"))

        try transfer.setClipboardContent(text: "控制端发来", html: nil)
        precondition(board.text == "控制端发来" && FakeBoard.state.localOnly, "控制端发来的文字应当只留在本机")
        copy("", .init())
        transfer.writeClipboardFiles([.init(url: URL(fileURLWithPath: "/tmp/a.txt"), isRegularFile: true)])
        precondition(FakeBoard.state.localOnly, "控制端发来的文件应当只留在本机")
        events = []; await transfer.pollPasteboard()
        precondition(events.isEmpty, "控制端写入的不能再通知回去")
        print("主机：剪贴板读得慢时主线程照常，远端内容不读不通知，写入只留本机")
    }

    @MainActor static func main() async throws {
        await viewer()
        try await host()
    }
}
