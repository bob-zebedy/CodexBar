import Foundation
import Testing

struct ProtectionSettingsTests {
    @Test func protectionPreferenceFallsBackPersistsAndRefreshes() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let defaults = preferences.defaults
        #expect(ProtectionSettings(defaults: defaults).inactivityDuration == .oneHour)
        defaults.set("invalid", forKey: "Protection.inactivityDurationSeconds")
        let settings = ProtectionSettings(defaults: defaults)
        #expect(settings.inactivityDuration == .oneHour)
        settings.setInactivityDuration(.thirtyMinutes)
        #expect(defaults.integer(forKey: "Protection.inactivityDurationSeconds") == 1800)
        #expect(ProtectionSettings(defaults: defaults).inactivityDuration == .thirtyMinutes)
        for duration in [ProtectionSettings.InactivityDuration.twoHours, .fourHours] {
            defaults.set(duration.rawValue, forKey: "Protection.inactivityDurationSeconds")
            settings.refresh()
            #expect(settings.inactivityDuration == duration)
            #expect(ProtectionSettings(defaults: defaults).inactivityDuration == duration)
        }
    }
}
