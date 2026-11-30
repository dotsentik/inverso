import AppKit

/// `WordValidating` through the system spell checker and its installed dictionaries.
@MainActor
final class SpellCheckerWordValidator: WordValidating {

    private let checker: NSSpellChecker
    /// How long the list of installed dictionaries is reused: the greedy mode checks every word
    /// of a line, and a dictionary added in System Settings still shows up within a minute.
    static let languagesLifetime: TimeInterval = 60
    private var cachedLanguages: (list: [String], readAt: Date)?

    init(checker: NSSpellChecker = .shared) {
        self.checker = checker
    }

    func isWord(_ word: String, languageCode: String) -> Bool? {
        guard let language = dictionaryLanguage(for: languageCode) else { return nil }
        let misspelled = checker.checkSpelling(
            of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0,
            wordCount: nil)
        return misspelled.location == NSNotFound
    }

    private func availableLanguages(now: Date = Date()) -> [String] {
        if let cachedLanguages, now.timeIntervalSince(cachedLanguages.readAt) < Self.languagesLifetime {
            return cachedLanguages.list
        }
        let list = checker.availableLanguages
        cachedLanguages = (list, now)
        return list
    }

    /// The installed dictionary for a language code: "en" matches "en" or "en_US".
    private func dictionaryLanguage(for languageCode: String) -> String? {
        let available = availableLanguages()
        if available.contains(languageCode) { return languageCode }
        return available.first { $0.hasPrefix(languageCode + "_") }
    }
}
