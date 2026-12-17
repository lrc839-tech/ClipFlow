import Foundation

public enum ClipTheme: String, CaseIterable, Sendable {
    case light, dark

    public var title: String {
        switch self {
        case .light: return "简洁白"
        case .dark: return "简洁黑"
        }
    }

    private static let preferenceKey = "clipTheme.v1"

    public static func load(from defaults: UserDefaults = .standard) -> ClipTheme {
        guard let key = defaults.string(forKey: preferenceKey) else { return .light }
        return ClipTheme(rawValue: key) ?? .light
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }
}
