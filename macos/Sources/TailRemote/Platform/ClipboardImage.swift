import AppKit
import ImageIO
import os
import UniformTypeIdentifiers

extension NSPasteboard {
    /// 同步写入前清空。只留在本机，否则苹果的通用剪贴板会把它再传回对方。
    func clearForSync() { prepareForNewContents(with: .currentHostOnly) }
}

/// 读系统剪贴板，主机和控制端共用。内容可能还在用户的另一台苹果设备上，取类型和取内容都会等网络，
/// 所以在自己的队列上读，主线程只比 changeCount（不会等）。
@MainActor final class ClipboardReader {
    nonisolated static let remoteType = NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")
    enum Result<T> {
        case content(T)
        case remote // 内容在另一台苹果设备上，没有读
        case slow // 限定时间内连类型都没取到，多半也在另一台设备上
        case changed // 读的时候又有新复制，作废
    }
    // 同一次复制排队读；有新复制就换一条队列，不被卡住的旧读取挡住。
    private var queue = DispatchQueue(label: "cc.clipboard", qos: .userInitiated)
    private var reading: Int?
    private let log: (String) -> Void
    private nonisolated static let logger = Logger(subsystem: "com.reddawn.tailremote", category: "Clipboard")
    init(log: @escaping (String) -> Void = { ClipboardReader.logger.notice("\($0, privacy: .public)") }) { self.log = log }

    func read<T>(_ pb: NSPasteboard, change: Int, typesWithin limit: TimeInterval = .infinity, _ body: @escaping (NSPasteboard) -> T) async -> Result<T> {
        let start = ProcessInfo.processInfo.systemUptime
        let types = await run(pb, change, limit, { $0.types ?? [] })
        let took = ProcessInfo.processInfo.systemUptime - start
        // 只写耗时和结果，不写内容和类型。
        if took > 0.2, !Task.isCancelled {
            let result = types.map { $0.contains(Self.remoteType) ? "在另一台设备上" : "在本机" } ?? (pb.changeCount == change ? "超时" : "内容又变了")
            log("查剪贴板类型用了 \(Int(took * 1000)) 毫秒：\(result)")
        }
        guard let types else { return pb.changeCount == change ? .slow : .changed }
        if types.contains(Self.remoteType) { return .remote }
        guard let content = await run(pb, change, .infinity, body) else { return .changed }
        return .content(content)
    }

    /// 实测后台线程卡在读取里时，主线程照样能比 changeCount、写入，别的队列也能读新内容。
    /// 读之前和之后 changeCount 都没变才算数。超时、内容变了或任务取消时不再等，返回 nil。
    private func run<T>(_ pb: NSPasteboard, _ change: Int, _ limit: TimeInterval, _ body: @escaping (NSPasteboard) -> T) async -> T? {
        if reading != change { (queue, reading) = (DispatchQueue(label: "cc.clipboard", qos: .userInitiated), change) }
        let (results, out) = AsyncStream.makeStream(of: T?.self)
        queue.async {
            guard pb.changeCount == change else { out.yield(nil); return }
            let value = body(pb)
            out.yield(pb.changeCount == change ? value : nil)
        }
        let end = ProcessInfo.processInfo.systemUptime + limit
        let watch = Task {
            while !Task.isCancelled, pb.changeCount == change, ProcessInfo.processInfo.systemUptime < end { try? await Task.sleep(nanoseconds: 100_000_000) }
            out.yield(nil)
        }
        defer { watch.cancel() }
        for await value in results { return value }
        return nil
    }
}

/// 剪贴板里的图片，主机和控制端共用。传输用 PNG，太大时改用 JPEG。
enum ClipboardImage {
    static let feature = "clipboard-image"
    static let maxBytes = 8 * 1024 * 1024 // 转成 base64 后仍在主机 12 MB 的请求上限内
    static let maxPixels = 100_000_000

    /// 只认直接复制的图片（截图、网页或聊天里的图）。带文字的按文字处理；访达里复制的是文件，不在这里读。
    static func source(_ pb: NSPasteboard) -> Data? {
        guard let type = type(in: pb), let data = pb.data(forType: type), !data.isEmpty else { return nil }
        return data
    }

    /// 只看类型和标记，不读图片内容。
    static func type(in pb: NSPasteboard) -> NSPasteboard.PasteboardType? {
        let types = pb.types ?? []
        guard !types.contains(.init("org.nspasteboard.ConcealedType")), !types.contains(.init("org.nspasteboard.TransientType")),
              !types.contains(.fileURL) else { return nil }
        // 网页图片可能顺带一个网址，不算文字。
        if let text = pb.string(forType: .string), !text.isEmpty, text != pb.string(forType: .URL) { return nil }
        return [.png, .init("public.jpeg"), .tiff].first(where: types.contains)
    }

    /// 转成可以发送的 PNG 或 JPEG。大图要几百毫秒，不要在主线程调用。
    static func encode(_ data: Data) -> Data? {
        guard let (source, type) = open(data) else { return nil }
        if data.count <= maxBytes, type == .png || type == .jpeg { return data }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        for (type, options) in [(UTType.png, [:]), (.jpeg, [kCGImageDestinationLossyCompressionQuality: 0.9])] as [(UTType, [CFString: Any])] {
            let out = NSMutableData()
            guard let target = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(target, image, options as CFDictionary)
            if CGImageDestinationFinalize(target), out.length <= maxBytes { return out as Data }
        }
        return nil
    }

    /// 写进剪贴板。对方发来的内容先确认真是 PNG 或 JPEG。其他格式由系统按需转换。
    static func write(_ data: Data, to pb: NSPasteboard) -> Bool {
        guard data.count <= maxBytes, let (_, type) = open(data), type == .png || type == .jpeg else { return false }
        pb.clearForSync()
        return pb.setData(data, forType: .init(type.identifier))
    }

    private static func open(_ data: Data) -> (CGImageSource, UTType)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height else { return nil }
        return (source, type)
    }
}
