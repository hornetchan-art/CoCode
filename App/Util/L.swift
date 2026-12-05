import Foundation

/// UI language follows the system, like VISION-Ping and Vpin: simplified
/// Chinese for any `zh-*` preferred language, English otherwise.
enum L {
    static let isChinese: Bool = {
        let first = Locale.preferredLanguages.first?.lowercased() ?? "en"
        return first.hasPrefix("zh")
    }()

    /// Picks the Chinese or English string. Always pass both.
    static func t(_ zh: String, _ en: String) -> String { isChinese ? zh : en }
}
