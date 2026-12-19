import Foundation

@MainActor
final class AppLanguage {
    static let shared = AppLanguage()
    static let didChangeNotification = Notification.Name("TailRemoteAppLanguageDidChange")

    var overrideCode: String? {
        didSet {
            guard overrideCode != oldValue else { return }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    private static let preferenceKey = "TailRemote.uiLanguage"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.string(forKey: Self.preferenceKey)
        overrideCode = saved == "system" ? nil : (saved == "en" ? "en" : "zh-Hans")
    }

    // 只保存菜单选择，临时切换语言的界面测试不会修改用户偏好。
    func selectLanguage(_ code: String) {
        guard ["zh-Hans", "en", "system"].contains(code) else { return }
        defaults.set(code, forKey: Self.preferenceKey)
        overrideCode = code == "system" ? nil : code
    }

    nonisolated static func resolveSystem(_ preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        for raw in preferredLanguages {
            if let matched = matchSupported(raw) {
                return matched
            }
        }
        return "en"
    }

    nonisolated static func matchSupported(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("zh") {
            if lower.contains("hant") || lower.contains("-tw") || lower.contains("_tw")
                || lower.contains("-hk") || lower.contains("_hk")
                || lower.contains("-mo") || lower.contains("_mo") {
                return "zh-Hant"
            }
            return "zh-Hans"
        }
        let base = lower.replacingOccurrences(of: "_", with: "-").split(separator: "-").first.map(String.init) ?? lower
        switch base {
        case "en", "ja", "ko", "de", "fr", "es", "pt":
            return base
        default:
            return nil
        }
    }

    var resolvedCode: String {
        overrideCode ?? Self.resolveSystem()
    }

    func t(_ key: String, _ args: [String: String] = [:]) -> String {
        let code = resolvedCode
        let raw = Self.strings[code]?[key] ?? Self.strings["en"]?[key] ?? key
        guard !args.isEmpty else { return raw }
        var out = raw
        for (k, v) in args {
            out = out.replacingOccurrences(of: "{\(k)}", with: v)
        }
        return out
    }

    func relativeTime(from date: Date, now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 60 { return t("time.justNow") }
        if elapsed < 3600 { return t("time.minAgo", ["n": "\(elapsed / 60)"]) }
        if elapsed < 86400 { return t("time.hourAgo", ["n": "\(elapsed / 3600)"]) }
        return t("time.dayAgo", ["n": "\(elapsed / 86400)"])
    }

    static func t(_ key: String, _ args: [String: String] = [:]) -> String {
        shared.t(key, args)
    }
}
