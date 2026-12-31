import Combine
import Foundation

private enum AppLanguage: String {
    case chinese = "zh-Hans"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"

    static var systemLanguage: Self {
        for identifier in Locale.preferredLanguages {
            switch identifier.split(separator: "-").first?.lowercased() {
            case "zh": return .chinese
            case "en": return .english
            case "ja": return .japanese
            case "ko": return .korean
            default: continue
            }
        }
        return .english
    }
}

final class LocalizationManager: ObservableObject {
    static let shared = LocalizationManager()
    @Published private(set) var locale = Locale(identifier: AppLanguage.systemLanguage.rawValue)
    private var localeObserver: AnyCancellable?

    private init() {
        localeObserver = NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.locale = Locale(identifier: AppLanguage.systemLanguage.rawValue)
            }
    }
}

enum L10n {
    static func tr(_ key: String, _ arguments: CVarArg...) -> String {
        let language = AppLanguage.systemLanguage.rawValue
        let localization = Bundle.main.resourceURL?
            .appendingPathComponent("Launchpad", isDirectory: true)
            .appendingPathComponent("\(language).lproj", isDirectory: true)
        let resourceBundle = localization.flatMap(Bundle.init(url:)) ?? .main
        let format = NSLocalizedString(key, tableName: "Localizable", bundle: resourceBundle, value: key, comment: "")
        guard !arguments.isEmpty else { return format }
        return String(format: format, locale: Locale(identifier: language), arguments: arguments)
    }
}
