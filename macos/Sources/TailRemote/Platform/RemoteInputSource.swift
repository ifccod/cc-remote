import AppKit
import Carbon

/// Select an already enabled input source in the logged-in GUI session.
/// Keep the last Chinese mode so a third installed layout does not take over.
@MainActor enum RemoteInputSource {
    nonisolated static let request = Data("switch-input-source".utf8)

    struct Source {
        let id: String
        let languages: [String]
        let ascii: Bool

        private static func base(_ tag: String) -> String {
            tag.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        }
        func supports(_ language: String) -> Bool { languages.contains { Self.base($0) == language } }
        // The first language is the intended one. Unicode Hex Input also lists zh, but is not a Chinese input method.
        var chinese: Bool { ["zh", "yue"].contains(languages.first.map(Self.base) ?? "") }
    }

    private static var previousChinese: String?

    static func target(from current: Source, enabled: [Source], lastChinese: String?,
                       preferredLatin: String?) -> String? {
        let others = enabled.filter { $0.id != current.id }
        if current.chinese || !current.ascii {
            let latin = others.filter { $0.ascii && !$0.chinese }
            return (latin.first { $0.id == preferredLatin } ?? latin.first { $0.supports("en") } ?? latin.first)?.id
        }
        let chinese = others.filter(\.chinese)
        return (chinese.first { $0.id == lastChinese } ?? chinese.first)?.id
    }

    private static func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
    }

    private static func describe(_ source: TISInputSource) -> Source? {
        guard let id = property(source, kTISPropertyInputSourceID) as? String else { return nil }
        return Source(id: id, languages: property(source, kTISPropertyInputSourceLanguages) as? [String] ?? [],
                      ascii: property(source, kTISPropertyInputSourceIsASCIICapable) as? Bool ?? false)
    }

    private static func enabledSources() -> [TISInputSource] {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsEnabled: true,
            kTISPropertyInputSourceIsSelectCapable: true
        ]
        return TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    }

    static func canToggle(among sources: [Source]) -> Bool {
        sources.contains(where: \.chinese) && sources.contains { $0.ascii && !$0.chinese }
    }
    /// Without both kinds of source the viewer keeps forwarding Caps Lock.
    static var canToggle: Bool { canToggle(among: enabledSources().compactMap(describe)) }

    @discardableResult static func toggle() -> Bool {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let active = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let current = describe(active) else { return false }
        let available = enabledSources()
        let latin = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue()
        let preferred = latin.flatMap { describe($0)?.id }
        guard let id = target(from: current, enabled: available.compactMap(describe),
                              lastChinese: previousChinese, preferredLatin: preferred),
              let next = available.first(where: { describe($0)?.id == id }),
              TISSelectInputSource(next) == noErr else { return false }
        if current.chinese { previousChinese = current.id }
        return true
    }
}
