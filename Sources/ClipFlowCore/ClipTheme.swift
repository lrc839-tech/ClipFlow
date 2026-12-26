import Foundation

public enum ClipTheme: String, CaseIterable, Sendable {
    case light, dark, gold

    public var title: String {
        switch self {
        case .light: return "简洁白"
        case .dark: return "简洁黑"
        case .gold: return "雾金"
        }
    }

    private static let preferenceKey = "clipTheme.v1"

    public static func load(from defaults: UserDefaults = .standard) -> ClipTheme {
        guard let key = defaults.string(forKey: preferenceKey) else { return .gold }
        return ClipTheme(rawValue: key) ?? .gold
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }
}
