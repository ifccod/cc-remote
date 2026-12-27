import AppKit
import Foundation
import XCTest
@testable import TailRemote

@MainActor
final class PlatformTransferTests: SettingsIsolatedTestCase {
    private var savedItems: [[NSPasteboard.PasteboardType: Data]] = []

    override func setUp() async throws {
        let pb = NSPasteboard.general
        savedItems = (pb.pasteboardItems ?? []).map { item in
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    map[type] = data
                }
            }
            return map
        }
    }

    override func tearDown() async throws {
        let pb = NSPasteboard.general
        pb.clearContents()
        if !savedItems.isEmpty {
            let restored = savedItems.map { map -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in map {
                    item.setData(data, forType: type)
                }
                return item
            }
            pb.writeObjects(restored)
        }
        savedItems = []
    }

    private func decodeEvent(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPollEmitsClipboardRichForImagePasteboard() async throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        // Minimal 1x1 PNG header bytes
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        XCTAssertTrue(pb.setData(png, forType: .png))

        await transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-rich")
    }

    func testPollEmitsClipboardRichForHtmlWithImageAndFallbackText() async throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        let html = #"hello<b>rich</b><img src="data:image/png;base64,iVBORw0KGgo=">"#
        XCTAssertTrue(pb.setString(html, forType: .html))
        XCTAssertTrue(pb.setString("hellorich", forType: .string))

        await transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-rich")
        XCTAssertNil(payload["text"])
    }

    func testPollEmitsClipboardTextForPlainHtmlWithoutMedia() async throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        XCTAssertTrue(pb.setString("<b>hello</b>", forType: .html))
        XCTAssertTrue(pb.setString("hello", forType: .string))

        await transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-text")
        XCTAssertEqual(payload["text"] as? String, "hello")
    }

    func testSetClipboardContentPreservesHtmlAndTextViaController() async throws {
        let controller = HostController()
        var events: [String] = []
        controller.transfer.onClipboardEvent = { events.append($0) }

        let html = #"hello<b>rich</b><img src="data:image/png;base64,iVBORw0KGgo=">"#
        let body = try JSONSerialization.data(withJSONObject: ["html": html, "text": "hellorich"])
        let req = HostRequest(
            method: "POST",
            path: "/api/clipboard",
            body: body,
            local: true,
            direct: false,
            directToken: nil,
            clientIP: "127.0.0.1",
            hostHeader: "127.0.0.1"
        )
        let res = await controller.handle(req)
        XCTAssertEqual(res.status, 200)

        let pb = NSPasteboard.general
        XCTAssertEqual(pb.string(forType: .html), html)
        XCTAssertEqual(pb.string(forType: .string), "hellorich")

        // Polling emits no event for the preceding API write.
        await controller.transfer.pollPasteboard()
        XCTAssertTrue(events.isEmpty)
    }

    func testClipboardImageRoundTripViaController() async throws {
        let controller = HostController()
        let pb = NSPasteboard(name: .init("cc-remote-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        controller.transfer.pasteboard = pb
        var events: [String] = []
        controller.transfer.onClipboardEvent = { events.append($0) }
        func send(_ body: [String: Any]?, query: [String: String] = [:]) async throws -> (Int, [String: Any]) {
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            let res = await controller.handle(HostRequest(method: body == nil ? "GET" : "POST", path: "/api/clipboard", body: data, local: true,
                                                          direct: false, directToken: nil, clientIP: "127.0.0.1", hostHeader: "127.0.0.1", query: query))
            return (res.status, try JSONSerialization.jsonObject(with: res.body) as? [String: Any] ?? [:])
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))

        let written = try await send(["image": png.base64EncodedString()])
        XCTAssertEqual(written.0, 200)
        XCTAssertEqual(written.1["change"] as? Int, pb.changeCount)
        XCTAssertEqual(pb.data(forType: .png), png)
        XCTAssertNotNil(NSImage(pasteboard: pb))
        await controller.transfer.pollPasteboard()
        XCTAssertTrue(events.isEmpty)

        let summary = try await send(nil)
        XCTAssertEqual(summary.1["image"] as? Bool, true)
        XCTAssertEqual(summary.1["text"] as? String, "")
        let read = try await send(nil, query: ["image": "1"])
        XCTAssertEqual((read.1["image"] as? String).flatMap { Data(base64Encoded: $0) }, png)

        // 不是图片的内容不能写进剪贴板，也不能清掉原来的。
        for bad in ["%%%", Data("plain".utf8).base64EncodedString()] {
            let refused = try await send(["image": bad])
            XCTAssertEqual(refused.0, 400)
        }
        XCTAssertEqual(pb.data(forType: .png), png)

        // 内容在另一台苹果设备上时当作没有可取的，change 照常返回。
        pb.setData(Data(), forType: ClipboardReader.remoteType)
        let away = try await send(nil)
        XCTAssertEqual(away.1["image"] as? Bool, false)
        XCTAssertEqual(away.1["change"] as? Int, pb.changeCount)
        let awayImage = try await send(nil, query: ["image": "1"])
        XCTAssertEqual(awayImage.0, 404)
        _ = try await send(["image": png.base64EncodedString()])

        // 标为敏感的图片不外传。
        pb.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        let hidden = try await send(nil)
        XCTAssertEqual(hidden.1["image"] as? Bool, false)
        let refused = try await send(nil, query: ["image": "1"])
        XCTAssertEqual(refused.0, 404)
    }

    func testPollEmitsMultiFileClipboardBatchAndSkipsDirsAndEmptyFiles() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailremote-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dirURL = tmp.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let emptyURL = tmp.appendingPathComponent("empty.txt")
        try Data().write(to: emptyURL)
        let file1 = tmp.appendingPathComponent("one.txt")
        try Data("alpha".utf8).write(to: file1)
        let file2 = tmp.appendingPathComponent("two.bin")
        try Data("beta123".utf8).write(to: file2)

        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([dirURL as NSURL, emptyURL as NSURL, file1 as NSURL, file2 as NSURL]))

        await transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-file")
        XCTAssertEqual(payload["name"] as? String, "one.txt")
        let files = try XCTUnwrap(payload["files"] as? [[String: Any]])
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(files[0]["name"] as? String, "one.txt")
        XCTAssertEqual(files[1]["name"] as? String, "two.bin")

        for item in files {
            let token = try XCTUnwrap(item["token"] as? String)
            let entry = try XCTUnwrap(transfer.download(for: token))
            XCTAssertEqual(entry.name, item["name"] as? String)
        }
    }

    func testPollAndClipboardTextSkipConcealedAndTransientPasteboard() async throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString("super-secret-password", forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
            XCTAssertTrue(pb.writeObjects([item]))

            await transfer.pollPasteboard()
            XCTAssertTrue(events.isEmpty, "expected \(marker) pasteboard to be skipped")
            XCTAssertEqual(PlatformTransfer.clipboardText(pb), "")
        }

        // Normal text copied immediately afterward syncs cleanly.
        pb.clearContents()
        XCTAssertTrue(pb.setString("plain-after-secret", forType: .string))
        await transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-text")
        XCTAssertEqual(payload["text"] as? String, "plain-after-secret")
        XCTAssertEqual(PlatformTransfer.clipboardText(pb), "plain-after-secret")
    }

    func testSanitizeFilenameStripsBidiControlsAndPreservesUnicode() throws {
        XCTAssertEqual(PlatformTransfer.sanitizeFilename("invoice_\u{202E}gpj.exe"), "invoice_gpj.exe")

        let allBidi = "\u{061C}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"
        XCTAssertEqual(PlatformTransfer.sanitizeFilename("a\(allBidi)b.txt"), "ab.txt")
        XCTAssertTrue(PlatformTransfer.sanitizeFilename("\u{202E}").hasPrefix("file-"))

        XCTAssertEqual(PlatformTransfer.sanitizeFilename("测试_ملف.txt"), "测试_ملف.txt")
        XCTAssertEqual(PlatformTransfer.sanitizeFilename("photo_🎉_café.png"), "photo_🎉_café.png")

        XCTAssertEqual(
            PlatformTransfer.parseSafeRelativePath("dir/invoice_\u{202E}gpj.exe", percentDecode: false),
            ["dir", "invoice_gpj.exe"]
        )
        XCTAssertEqual(
            PlatformTransfer.parseSafeRelativePath("dir/测试_ملف.txt", percentDecode: false),
            ["dir", "测试_ملف.txt"]
        )
        XCTAssertNil(PlatformTransfer.parseSafeRelativePath("dir/.\u{202E}.", percentDecode: false))
        XCTAssertNil(PlatformTransfer.parseSafeRelativePath("dir/\u{202E}", percentDecode: false))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailremote-bidi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let transfer = PlatformTransfer()
        let r1 = try transfer.createUploadFile(
            filename: "invoice_\u{202E}gpj.exe",
            destination: "downloads",
            baseDirectoryOverride: tmp
        )
        try r1.handle?.close()
        XCTAssertEqual(r1.url.lastPathComponent, "invoice_gpj.exe")

        let r2 = try transfer.createUploadFile(
            filename: "测试_ملف.txt",
            destination: "downloads",
            baseDirectoryOverride: tmp
        )
        try r2.handle?.close()
        XCTAssertEqual(r2.url.lastPathComponent, "测试_ملف.txt")
    }
}
