import AppKit
import ImageIO
import UniformTypeIdentifiers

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
        pb.clearContents()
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
