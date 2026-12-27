import AppKit
import AVFoundation

final class Desktop: NSView, NSTextInputClient {
    let input = RemoteInput()
    var captureChanged: ((String) -> Void)?
    var controlChanged: ((Bool) -> Void)?
    /// 画面里按了 ⌘X、⌘C、⌘V（参数为是否粘贴），返回要先等的剪贴板传输，结果是没传到的原因。
    var clipboardKey: ((Bool) -> Task<String?, Never>?)?
    private var noticeID = 0, noticing = false
    var toolbar: NSView?
    /// 画面上的提示卡片，鼠标在上面时不控制远端。
    weak var tip: NSView?
    /// 浮条停在默认的顶部居中位置。拖走后改为在浮条附近唤出。
    var toolbarDocked = true
    var draggingToolbar = false
    var systemKeys = false {
        didSet {
            guard oldValue != systemKeys, controlling else { return }
            releaseControl()
            enter()
        }
    }
    var forwardGestures = true {
        didSet { if !forwardGestures { input.cancelGestures() } }
    }
    var autoCapture = true {
        didSet {
            guard oldValue != autoCapture, active else { return }
            releaseControl()
            enter()
        }
    }
    var fill = false { didSet { needsLayout = true } }
    private let video = AVSampleBufferDisplayLayer()
    private var size = CGSize.zero
    private var tracking: NSTrackingArea?
    private var monitor: Any?
    var tap: CFMachPort? // 测试会放一个假的
    private var active = false
    private var paused = false
    private var controlling = false
    private var format: CMVideoFormatDescription?
    // 远端光标不画进视频，接管时用本机硬件光标显示远端形状，零延迟跟手。
    var remoteCursor = "default" { didSet { if controlling { Self.cursor(remoteCursor).set() } } }
    static func cursor(_ name: String) -> NSCursor {
        switch name {
        case "text": return .iBeam
        case "pointer": return .pointingHand
        case "grab": return .openHand
        case "grabbing": return .closedHand
        case "ew-resize": return .resizeLeftRight
        case "ns-resize": return .resizeUpDown
        case "crosshair": return .crosshair
        case "not-allowed": return .operationNotAllowed
        default: return .arrow
        }
    }
    var resolution: String { "\(Int(size.width))×\(Int(size.height))" }
    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        video.videoGravity = .resize
        layer?.addSublayer(video)
    }
    required init?(coder: NSCoder) { fatalError() }

    static func fitted(_ source: CGSize, in bounds: CGRect, fill: Bool) -> CGRect {
        guard source.width > 0 && source.height > 0 else { return .zero }
        let sx = bounds.width / source.width, sy = bounds.height / source.height
        let scale = fill ? max(sx, sy) : min(sx, sy)
        let w = source.width * scale, h = source.height * scale
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = Self.fitted(size, in: bounds, fill: fill)
        CATransaction.commit()
        if controlling && !inside { releaseControl() }
    }

    func updateSize(_ image: CVPixelBuffer) {
        let next = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        if size != next { size = next; needsLayout = true }
    }

    private nonisolated static func sample(_ image: CVPixelBuffer, format: inout CMVideoFormatDescription?) -> CMSampleBuffer? {
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: image) {
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format) == noErr else { return nil }
        }
        guard let format else { return nil }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format,
                sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sample
    }

    enum EnqueueOutcome: Sendable {
        case enqueued
        case rendererBusy
        case sampleFailed
    }

    // 只捕获线程安全的渲染器，每个会话独享格式缓存，由 Receiver 串行调用。
    // 注意：离屏 AVSampleBufferDisplayLayer 无物理显示扫描，成功入队只表示渲染器接收，不代表物理上屏。
    func backgroundPresenter() -> ((CVPixelBuffer) -> EnqueueOutcome)? {
        guard #available(macOS 14, *) else { return nil }
        let renderer = video.sampleBufferRenderer
        var cached: CMVideoFormatDescription?
        return { image in
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
            guard renderer.isReadyForMoreMediaData else { return .rendererBusy }
            guard let sample = Desktop.sample(image, format: &cached) else { return .sampleFailed }
            renderer.enqueue(sample)
            return .enqueued
        }
    }

    func show(_ image: CVPixelBuffer) {
        updateSize(image)
        if #available(macOS 14, *) {
            let renderer = video.sampleBufferRenderer
            if renderer.isReadyForMoreMediaData, let sample = Self.sample(image, format: &format) { renderer.enqueue(sample) }
        } else {
            if video.status == .failed { video.flush() }
            if video.isReadyForMoreMediaData, let sample = Self.sample(image, format: &format) { video.enqueue(sample) }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    func start() {
        guard !active else { return }
        active = true
        window?.makeFirstResponder(self)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp, .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
                guard event.window === self.window else { return event }
                // 浮条子控件会直接接收点击，先松开远端按键。
                if self.controlling && !self.inside { self.releaseControl() }
                return event
            }
            return self.handleLocalKey(event) ? nil : event
        }
        if requiresClick { releaseControl() } else { enter() }
    }

    /// keepPicture：重连或换设置时留着最后一帧，新画面来了直接接上。
    func stop(keepPause: Bool = false, keepPicture: Bool = false) {
        active = false
        if !keepPause { paused = false }
        releaseControl()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        remoteCursor = "default"
        format = nil
        if keepPicture { return }
        if #available(macOS 14, *) {
            video.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            video.flushAndRemoveImage()
        }
        size = .zero
        needsLayout = true
    }

    private var focused: Bool {
        guard active, let window else { return false }
        return window.isKeyWindow && window.attachedSheet == nil && NSApp.isActive && !isHiddenOrHasHiddenAncestor
    }

    func performRemoteAction(_ action: RemoteAction) {
        guard focused else { return }
        releaseControl()
        input.perform(action)
    }

    private var inside: Bool {
        guard !draggingToolbar, focused, let window else { return false }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if let toolbar, !toolbar.isHidden, toolbar.frame.contains(p) { return false }
        if let tip, tip.frame.contains(p) { return false }
        return bounds.contains(p) && video.frame.contains(p)
    }

    var requiresClick: Bool { !controlling && (paused || !autoCapture) }

    private func enter(clicked: Bool = false) {
        guard !controlling, clicked || !requiresClick, inside else { return }
        paused = false
        controlling = true
        if window?.firstResponder !== self { window?.makeFirstResponder(self) } // 听写只送给当前焦点
        controlChanged?(true)
        Self.cursor(remoteCursor).set()
        if systemKeys && AXIsProcessTrusted() { installTap() }
        captureChanged?(controlText)
    }
    private var controlText: String { tap != nil ? "远程控制 · 系统快捷键" : "远程控制 · 窗口快捷键" }

    /// 接管时浮条是藏着的，剪贴板有事要说就先露出来；nil 表示说完了。
    private func notice(_ text: String?) {
        guard controlling, noticing || text != nil else { return }
        noticing = text != nil
        noticeID += 1
        captureChanged?(text ?? controlText)
        if let window { showToolbar(at: convert(window.mouseLocationOutsideOfEventStream, from: nil)) }
    }
    private func showToolbar(at p: CGPoint) {
        guard let toolbar else { return }
        toolbar.isHidden = controlling && !noticing && !Self.revealsToolbar(at: p, toolbar: toolbar.frame, in: bounds, docked: toolbarDocked)
    }
    private func finishPaste(_ id: Int, failure: String?) {
        guard input.resume(id, paste: failure == nil) else { return }
        if let failure { flash(failure) } else { notice(nil) }
    }
    /// 接管时露出浮条说一句话，几秒后收起。
    func flash(_ text: String) {
        notice(text)
        let shown = noticeID
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in if self?.noticeID == shown { self?.notice(nil) } }
    }

    func releaseControl(pause: Bool = false) {
        if pause { paused = true }
        let was = controlling
        if controlling { NSCursor.arrow.set() }
        endText()
        controlling = false
        noticing = false
        if was { controlChanged?(false) }
        if let tap { CFMachPortInvalidate(tap); self.tap = nil }
        let dropped = input.abandon()
        input.release()
        captureChanged?(dropped ? "本机已接管，刚才的粘贴没有完成" : paused ? "本机控制 · 点击画面恢复" : active && !autoCapture ? "本机控制 · 点击画面接管" : "本机控制")
    }

    func handleLocalKey(_ event: NSEvent) -> Bool {
        // 截取点处理过的按键到不了这里；还能到的是绕过它直接送进本应用的，例如有的语音工具模拟的 ⌘V。
        guard let window else { return false }
        if event.window !== window {
            // Modifier changes can be windowless. Route only the language key
            // to the focused Mac session. handleKey still enforces capture.
            guard event.window == nil, event.type == .flagsChanged, input.macOSHost,
                  event.keyCode == RemoteInput.languageKeyCode, focused else { return false }
        }
        return handleKey(event)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard controlling else { return false }
        guard inside else { releaseControl(); return false }
        if event.type == .keyDown && event.keyCode == 53 && event.modifierFlags.contains([.control, .option]) {
            releaseControl(pause: true)
            return true
        }
        if let text = Self.typed(event) { insertText(text, replacementRange: Self.nowhere); return true }
        if event.type == .keyDown {
            endText()
            let flags = event.modifierFlags.intersection([.command, .control, .option])
            if flags == .command, [7, 8, 9].contains(event.keyCode), !event.isARepeat, !input.holding,
               let sent = clipboardKey?(event.keyCode == 9) {
                let id = input.hold()
                Task { [weak self] in
                    let failure = await sent.value
                    self?.finishPaste(id, failure: failure)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    if self?.input.holding(id) == true { self?.notice("正在传剪贴板…") }
                }
                // 最多等 30 秒，到时按没传到处理。
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                    self?.finishPaste(id, failure: "剪贴板没有传到对方，请重新粘贴")
                }
            }
        }
        return input.keyboard(event)
    }

    // MARK: 语音听写

    private static let nowhere = NSRange(location: NSNotFound, length: 0)
    private var marked = "" // 听写还没确定的文字，先不发
    private var spoken = "" // 这一段已经发出的文字，供听写回头修改
    /// 按键、点击或离开画面时这一段结束，已经说出的字照样发出去。
    private func endText() {
        if !marked.isEmpty {
            unmarkText()
            inputContext?.discardMarkedText()
        }
        spoken = ""
    }

    /// 有的语音工具用模拟按键直接送文字：由别的程序发出，键码恒为 0（A 键），文字另带。
    static func typed(_ event: NSEvent) -> String? {
        guard event.type == .keyDown, event.keyCode == 0, event.modifierFlags.intersection([.command, .control]).isEmpty,
              let source = event.cgEvent, source.getIntegerValueField(.eventSourceUnixProcessID) != 0,
              let text = event.characters, !text.isEmpty, text.lowercased() != "a" else { return nil }
        return text
    }

    private static func plain(_ string: Any) -> String { (string as? NSAttributedString)?.string ?? string as? String ?? "" }

    func insertText(_ string: Any, replacementRange range: NSRange) {
        marked = ""
        guard controlling else { return }
        let text = Self.plain(string), old = spoken as NSString
        var new = spoken + text
        if range.location != NSNotFound, NSMaxRange(range) <= old.length { new = old.replacingCharacters(in: range, with: text) }
        // 听写会改前面说过的字：退格到第一处不同，再重发后面的。
        let keep = zip(spoken, new).prefix { $0 == $1 }.count
        for _ in 0..<(spoken.count - keep) { input.tap(51) }
        input.text(String(new.dropFirst(keep)))
        spoken = new
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange range: NSRange) {
        guard controlling else { marked = ""; return }
        if range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= spoken.utf16.count { insertText("", replacementRange: range) }
        marked = Self.plain(string)
    }
    func unmarkText() { if !marked.isEmpty { insertText(marked, replacementRange: Self.nowhere) } }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange { marked.isEmpty ? Self.nowhere : NSRange(location: spoken.utf16.count, length: marked.utf16.count) }
    func selectedRange() -> NSRange { NSRange(location: (spoken + marked).utf16.count, length: 0) }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let text = (spoken + marked) as NSString
        guard range.location != NSNotFound, range.location <= text.length else { return nil }
        let part = NSRange(location: range.location, length: min(range.length, text.length - range.location))
        actualRange?.pointee = part
        return NSAttributedString(string: text.substring(with: part))
    }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    /// 听写的麦克风图标显示在鼠标旁边。
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        NSRect(origin: NSEvent.mouseLocation, size: CGSize(width: 1, height: 18))
    }
    override func doCommand(by selector: Selector) {}

    /// 主线程卡久了系统会停掉截取点，通知却要等下次按键才来，卡住时的松开也丢了。
    /// 恢复后总会补来一个按键，趁这时查一次，停了就松开远端按着的键。
    func handleTap(_ event: NSEvent) -> Bool {
        let handled = handleKey(event)
        if let tap, !CGEvent.tapIsEnabled(tap: tap) { releaseControl(pause: true) }
        return handled
    }

    private func installTap() {
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let view = Unmanaged<Desktop>.fromOpaque(context).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                view.releaseControl(pause: true)
            } else if let key = NSEvent(cgEvent: event), view.handleTap(key) { return nil }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func point(_ event: NSEvent) -> CGPoint? {
        normalizedPoint(event.locationInWindow)
    }

    // 间接触点的位置属于触控板，远端缩放中心取画面中的鼠标位置。
    private var gesturePoint: CGPoint? {
        guard forwardGestures, let window else { return nil }
        return normalizedPoint(window.mouseLocationOutsideOfEventStream)
    }

    private func normalizedPoint(_ location: NSPoint) -> CGPoint? {
        let p = convert(location, from: nil), rect = video.frame
        if !inside || !rect.contains(p) { if controlling { releaseControl() }; return nil }
        enter()
        guard controlling else { return nil }
        return CGPoint(x: (p.x - rect.minX) / rect.width, y: (rect.maxY - p.y) / rect.height)
    }

    /// 接管期间浮条自动隐藏。默认位置沿用整条顶边（距顶 65pt）唤出；
    /// 拖到别处后，鼠标回到浮条四周 48pt 内即重新出现，不会在画面中部大面积误触。
    static func revealsToolbar(at p: CGPoint, toolbar: CGRect, in bounds: CGRect, docked: Bool) -> Bool {
        docked ? p.y >= bounds.maxY - 65 : toolbar.insetBy(dx: -48, dy: -48).contains(p)
    }

    override func mouseEntered(with event: NSEvent) { enter() }
    override func mouseExited(with event: NSEvent) { releaseControl() }
    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        showToolbar(at: local)
        // AppKit 会在跨越子视图时把光标重置为箭头，接管期间每次移动重新设置。
        if controlling {
            let overBar = toolbar.map { !$0.isHidden && $0.frame.contains(local) } == true
            (overBar || !video.frame.contains(local) ? NSCursor.arrow : Self.cursor(remoteCursor)).set()
        }
        if let p = point(event) { input.pointer(p, mods: RemoteInput.modifiers(event.modifierFlags)) }
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    private func click(_ event: NSEvent, down: Bool) {
        if down { endText() }
        if down && requiresClick {
            if event.buttonNumber == 0 { enter(clicked: true) }
            return
        }
        guard (0...4).contains(event.buttonNumber), let p = point(event) else { return }
        let button = [UInt8(0), 2, 1, 3, 4][event.buttonNumber]
        input.pointer(p, mods: RemoteInput.modifiers(event.modifierFlags), button: button, down: down)
    }
    override func mouseDown(with event: NSEvent) { click(event, down: true) }
    override func mouseUp(with event: NSEvent) { click(event, down: false) }
    override func rightMouseDown(with event: NSEvent) { click(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { click(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { click(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { click(event, down: false) }
    override func magnify(with event: NSEvent) {
        guard let p = gesturePoint else { return }
        input.magnify(at: p, amount: event.magnification, phase: event.phase)
    }
    override func smartMagnify(with event: NSEvent) {
        guard let p = gesturePoint else { return }
        input.smartZoom(at: p)
    }
    override func rotate(with event: NSEvent) {
        guard let p = gesturePoint else { return }
        input.rotate(at: p, amount: CGFloat(event.rotation), phase: event.phase)
    }
    override func endGesture(with event: NSEvent) {
        input.endMagnify()
        input.endRotation()
    }

    override func scrollWheel(with event: NSEvent) {
        guard let p = point(event) else { return }
        let mods = RemoteInput.modifiers(event.modifierFlags)
        input.updatePointer(p)
        func scrollPhase(_ phase: NSEvent.Phase) -> UInt8 {
            if phase.contains(.mayBegin) { return 128 }
            if phase.contains(.began) { return 1 }
            if phase.contains(.changed) { return 2 }
            if phase.contains(.ended) { return 4 }
            if phase.contains(.cancelled) { return 8 }
            if phase.contains(.stationary) { return 16 }
            return 0
        }
        func momentumPhase(_ phase: NSEvent.Phase) -> UInt8 {
            if phase.contains(.began) { return 1 }
            if phase.contains(.changed) { return 2 }
            if phase.contains(.ended) { return 3 }
            if phase.contains(.cancelled) { return 3 }
            return 0
        }
        input.scroll(dx: Float(event.scrollingDeltaX), dy: Float(event.scrollingDeltaY),
                     pixels: event.hasPreciseScrollingDeltas, mods: mods,
                     phase: scrollPhase(event.phase), momentum: momentumPhase(event.momentumPhase),
                     continuous: event.hasPreciseScrollingDeltas)
    }
}
