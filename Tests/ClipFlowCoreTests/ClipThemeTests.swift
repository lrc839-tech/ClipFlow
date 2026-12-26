import Foundation
import Testing
@testable import ClipFlowCore

@Suite struct ClipThemeTests {
    @Test func menuHasStableIdentifiersAndLabels() {
        #expect(ClipTheme.allCases.map(\.rawValue) == ["light", "dark", "gold"])
        #expect(ClipTheme.allCases.map(\.title) == ["简洁白", "简洁黑", "雾金"])
    }

    @Test func missingAndUnrecognizedPreferencesUseGold() throws {
        let suite = "ClipFlow.tests.theme.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(ClipTheme.load(from: defaults) == .gold)
        defaults.set("future-skin", forKey: "clipTheme.v1")
        #expect(ClipTheme.load(from: defaults) == .gold)
        #expect(defaults.string(forKey: "clipTheme.v1") == "future-skin")
    }

    @Test func switchingPersistsAcrossReopens() throws {
        let suite = "ClipFlow.tests.theme.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for theme in ClipTheme.allCases {
            theme.save(to: defaults)
            let reopened = try #require(UserDefaults(suiteName: suite))
            #expect(reopened.string(forKey: "clipTheme.v1") == theme.rawValue)
            #expect(ClipTheme.load(from: reopened) == theme)
        }
    }
}
