import Foundation

public enum AppLanguage: String, CaseIterable, Codable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    private final class Selection: @unchecked Sendable {
        let lock = NSLock()
        var value = (try? LibraryStore().loadSettings().language)
            ?? (Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true ? .simplifiedChinese : .english)
    }

    private static let selection = Selection()

    public static var current: Self {
        selection.lock.lock()
        defer { selection.lock.unlock() }
        return selection.value
    }

    public static func select(_ language: Self) {
        selection.lock.lock()
        selection.value = language
        selection.lock.unlock()
    }

    public var name: String { self == .simplifiedChinese ? "简体中文" : "English" }
    public var locale: Locale { Locale(identifier: rawValue) }

    public static func text(_ simplifiedChinese: String, _ english: String) -> String {
        current == .simplifiedChinese ? simplifiedChinese : english
    }
}
