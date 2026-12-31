import Foundation

/// Centralised access to user-tunable preferences, persisted via UserDefaults.
enum Prefs {
    /// Language to dictate in. `"auto"` means "detect the spoken language on
    /// each utterance, among `supportedLanguages`"; any other value pins
    /// decoding to that language.
    static var language: String {
        get { UserDefaults.standard.string(forKey: "language") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "language") }
    }

    /// Languages exposed in the menu picker. TinyASR has models for 75 —
    /// to add one, list it here and its file in `ModelManager.recognizers`.
    static let supportedLanguages: [(code: String, label: String)] = [
        ("auto", "Automatic"),
        ("en", "English"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German"),
        ("it", "Italian"),
        ("pt", "Portuguese"),
        ("nl", "Dutch"),
        ("he", "Hebrew"),
        ("ar", "Arabic"),
        ("ru", "Russian"),
        ("zh", "Mandarin"),
        ("ja", "Japanese"),
        ("ko", "Korean"),
        ("hi", "Hindi"),
    ]
}
