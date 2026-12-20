import Foundation
import Combine

/// Язык интерфейса приложения: английский (по умолчанию) или русский.
/// Выбор сохраняется в UserDefaults и применяется сразу во всех окнах.
final class LanguageManager: ObservableObject {
    static let shared = LanguageManager()
    static let defaultsKey = "useEnglishV1"

    @Published var isEnglish: Bool {
        didSet {
            guard oldValue != isEnglish else { return }
            UserDefaults.standard.set(isEnglish, forKey: Self.defaultsKey)
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.defaultsKey) == nil {
            isEnglish = true
        } else {
            isEnglish = defaults.bool(forKey: Self.defaultsKey)
        }
    }
}

/// Возвращает строку на текущем языке интерфейса.
func L(_ ru: String, _ en: String) -> String {
    LanguageManager.shared.isEnglish ? en : ru
}
