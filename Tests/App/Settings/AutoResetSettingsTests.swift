import Foundation
import Testing

struct AutoResetSettingsTests {
    @Test func autoResetDefaultsOffAndRepairsInvalidLeadTime() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let defaults = preferences.defaults
        let initial = AutoResetSettings(defaults: defaults)
        #expect(!initial.isEnabled)
        #expect(initial.leadTime == .thirtyMinutes)
        defaults.set(123, forKey: "AutoReset.leadTimeSeconds")
        let repaired = AutoResetSettings(defaults: defaults)
        #expect(repaired.leadTime == .thirtyMinutes)
        #expect(defaults.integer(forKey: "AutoReset.leadTimeSeconds") == 1800)
        repaired.setEnabled(true)
        repaired.setLeadTime(.sixHours)
        initial.refresh()
        #expect(initial.isEnabled)
        #expect(initial.leadTime == .sixHours)
    }
}
