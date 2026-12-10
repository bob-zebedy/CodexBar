import AppKit
import SwiftUI
import Testing

struct TaskGlowTests {
    @Test(arguments: ["#", " ", "\t\n", "中文", "😀", "éß１２", "!@#$%^&*()"])
    func nonAlphanumericInputPreservesSelectedColor(_ input: String) {
        let selection = NSRange(location: 2, length: 2)
        let edit = correctedEdit(in: "123456", selection: selection, inserting: input)
        #expect(edit.text == "123456")
        #expect(edit.selection == selection)
    }

    @Test func pastedColorFiltersNonAlphanumericCharactersBeforeApplyingLengthLimit() {
        let edit = correctedEdit(in: "", selection: NSRange(location: 0, length: 0), inserting: " #a b-1😀2\t中e_f!78 ")
        #expect(edit.text == "AB12EF")
        #expect(edit.selection == NSRange(location: 6, length: 0))
    }

    @Test(arguments: [0, 2, 6])
    func overflowPreservesColorAndSelection(_ cursor: Int) {
        let selection = NSRange(location: cursor, length: 0)
        let edit = correctedEdit(in: "123456", selection: selection, inserting: "a")
        #expect(edit.text == "123456")
        #expect(edit.selection == selection)
    }

    @Test func colorFormatterLimitsReplacementWithoutChangingSurroundingText() {
        let edit = correctedEdit(in: "123456", selection: NSRange(location: 2, length: 2), inserting: "abcdef")
        #expect(edit.text == "12AB56")
        #expect(edit.selection == NSRange(location: 4, length: 0))
    }

    private func correctedEdit(in original: String, selection: NSRange, inserting input: String, sourceLocation: SourceLocation = #_sourceLocation) -> (text: String, selection: NSRange) {
        var proposed = (original as NSString).replacingCharacters(in: selection, with: input) as NSString
        var proposedRange = NSRange(location: selection.location + (input as NSString).length, length: 0)
        let accepted = TaskGlowHexFormatter().isPartialStringValid(
            &proposed, proposedSelectedRange: &proposedRange, originalString: original,
            originalSelectedRange: selection, errorDescription: nil
        )
        #expect(!accepted, sourceLocation: sourceLocation)
        return (proposed as String, proposedRange)
    }

    @Test func colorStoragePreservesDisplayP3Components() throws {
        let color = NSColor(displayP3Red: 128.0 / 255, green: 1, blue: 0, alpha: 1)
        let hex = try #require(TaskGlowAppearance.encodeColor(color))
        #expect(hex == "80FF00")
        let restored = try #require(TaskGlowAppearance.decodeColor(hex))
        #expect(restored.colorSpace == .displayP3)
        #expect(abs(restored.redComponent - color.redComponent) < 0.0001)
        #expect(restored.greenComponent == 1)
        #expect(restored.blueComponent == 0)
    }

    @Test func existingEnabledPreferenceKeepsOriginalAppearance() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        preferences.defaults.set(true, forKey: "TaskGlow.isEnabled")
        let settings = TaskGlowSettings(defaults: preferences.defaults)
        #expect(settings.isEnabled)
        #expect(settings.appearance == TaskGlowAppearance())
        #expect(settings.appearance.position == .top)
        #expect(settings.appearance.color(for: .running) == .systemCyan)
        #expect(settings.appearance.color(for: .waiting) == .systemOrange)
        #expect(settings.appearance.color(for: .completed) == .systemGreen)
        #expect(settings.appearance.color(for: .terminated) == .systemRed)
    }

    @Test func appearancePersistsAndRefreshesWithoutChangingEnabledPreference() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let settings = TaskGlowSettings(defaults: preferences.defaults)
        let observer = TaskGlowSettings(defaults: preferences.defaults)
        for (role, hex) in zip(TaskGlowColorRole.allCases, ["123456", "ABCDEF", "00FF00", "FF0000"]) {
            settings.setColorHex(hex, for: role)
            #expect(settings.appearance.colors[role] == hex)
        }
        settings.setPosition(.bottom)
        #expect(settings.appearance.position == .bottom)
        settings.setAnimationSpeed(.slow)
        settings.setTerminalDuration(15)
        settings.setBrightness(0.45)
        observer.refresh()
        #expect(observer.appearance == settings.appearance)
        #expect(TaskGlowSettings(defaults: preferences.defaults).appearance == settings.appearance)
        #expect(!observer.isEnabled)
        #expect(preferences.defaults.object(forKey: "TaskGlow.isEnabled") == nil)
        settings.setPosition(.top)
        observer.refresh()
        #expect(observer.appearance.position == .top)
    }

    @Test func hexInputNormalizesValidColorsAndPreservesSavedColorWhileEditing() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let settings = TaskGlowSettings(defaults: preferences.defaults)
        settings.setColorHex("  #ab12ef\n", for: .running)
        #expect(settings.appearance.colors[.running] == "AB12EF")
        #expect(preferences.defaults.string(forKey: "TaskGlow.color.running") == "AB12EF")
        for invalid in ["#", "#abc", "12345", "1234567", "#12345678", "GGGGGG", "##123456", "12 3456"] {
            settings.setColorHex(invalid, for: .running)
            #expect(settings.appearance.colors[.running] == "AB12EF")
            #expect(preferences.defaults.string(forKey: "TaskGlow.color.running") == "AB12EF")
        }
        settings.setColorHex("12abef", for: .running)
        #expect(TaskGlowSettings(defaults: preferences.defaults).appearance.colors[.running] == "12ABEF")
        settings.setColorHex(" \n", for: .running)
        #expect(settings.appearance.colors[.running] == nil)
        #expect(preferences.defaults.object(forKey: "TaskGlow.color.running") == nil)
        #expect(TaskGlowSettings(defaults: preferences.defaults).appearance.color(for: .running) == .systemCyan)
    }

    @Test func endingIncompleteColorEditRestoresSavedColorAndClearingResetsIt() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let settings = TaskGlowSettings(defaults: preferences.defaults)
        settings.setColorHex("AB12EF", for: .running)
        let host = NSHostingView(rootView: TaskGlowOptionsView(settings: settings))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        func runningField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.stringValue == "AB12EF" {
                return field
            }
            return view.subviews.lazy.compactMap { runningField(in: $0) }.first
        }
        let field = try #require(runningField(in: host))
        let delegate = try #require(field.delegate)
        func edit(_ drafts: [String]) {
            delegate.controlTextDidBeginEditing?(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
            for draft in drafts {
                field.stringValue = draft
                delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            }
            delegate.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        }

        edit(["", "AB12E"])
        #expect(field.stringValue == "AB12EF")
        #expect(TaskGlowSettings(defaults: preferences.defaults).appearance.colors[.running] == "AB12EF")
        edit([""])
        #expect(field.stringValue.isEmpty)
        #expect(TaskGlowSettings(defaults: preferences.defaults).appearance.colors[.running] == nil)
    }

    @Test func invalidAppearanceValuesFallBackAndInvalidWritesAreIgnored() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        preferences.defaults.set("invalid", forKey: "TaskGlow.color.running")
        preferences.defaults.set("FFFFFFF", forKey: "TaskGlow.color.waiting")
        preferences.defaults.set("future", forKey: "TaskGlow.position")
        preferences.defaults.set("future", forKey: "TaskGlow.animationSpeed")
        preferences.defaults.set(-2, forKey: "TaskGlow.terminalDurationSeconds")
        preferences.defaults.set(4, forKey: "TaskGlow.brightness")
        let settings = TaskGlowSettings(defaults: preferences.defaults)
        #expect(settings.appearance == TaskGlowAppearance())
        settings.setTerminalDuration(.infinity)
        settings.setTerminalDuration(0)
        settings.setBrightness(.nan)
        #expect(settings.appearance == TaskGlowAppearance())
        settings.setBrightness(-1)
        #expect(settings.appearance.brightness == 0.2)
        settings.setBrightness(2)
        #expect(settings.appearance.brightness == 1)
        #expect(TaskGlowAppearance.decodeColor("-12345") == nil)
        #expect(TaskGlowAppearance.decodeColor("GGGGGG") == nil)
    }

    @Test(arguments: TaskGlowPosition.allCases)
    func glowStrokeTouchesSelectedScreenEdge(_ position: TaskGlowPosition) {
        let screen = NSRect(x: -1920, y: -270, width: 1920, height: 1080)
        let geometry = TaskGlowGeometry(screenFrame: screen, position: position)
        let path = geometry.path.boundingBoxOfPath
        #expect(geometry.frame.minX == screen.minX)
        #expect(geometry.frame.width == screen.width)
        #expect(path.minX == 0)
        #expect(path.maxX == screen.width)
        #expect(path.height == 0)
        let centerY = geometry.frame.minY + path.midY
        switch position {
        case .top:
            #expect(geometry.frame.maxY == screen.maxY)
            #expect(centerY + TaskGlowGeometry.lineWidth / 2 == screen.maxY)
        case .bottom:
            #expect(geometry.frame.minY == screen.minY)
            #expect(centerY - TaskGlowGeometry.lineWidth / 2 == screen.minY)
        }
    }

    @Test(arguments: TaskGlowSettings.terminalDurationOptions)
    func terminalDurationControlsGlowExpiration(_ duration: TimeInterval) {
        let snapshot = completedSnapshot()
        var presentation = TaskGlowPresentationState()
        presentation.update(snapshot: snapshot, terminalEvents: [], isEnabled: true, acceptsBriefEvents: true, now: TestFixtures.now)
        presentation.refresh(now: TestFixtures.now, terminalDuration: duration)
        #expect(presentation.state == .completed)
        #expect(presentation.terminal?.expiresAt == TestFixtures.now.addingTimeInterval(duration))
        presentation.refresh(now: TestFixtures.now.addingTimeInterval(duration), terminalDuration: duration)
        #expect(presentation.state == .hidden)
        #expect(presentation.terminal == nil)
    }

    @Test func changingDurationPreservesEntranceAndWakeDoesNotReplayExpiredGlow() {
        var presentation = TaskGlowPresentationState()
        presentation.update(snapshot: completedSnapshot(), terminalEvents: [], isEnabled: true, acceptsBriefEvents: true, now: TestFixtures.now)
        presentation.refresh(now: TestFixtures.now, terminalDuration: 10)
        presentation.refresh(now: TestFixtures.now.addingTimeInterval(2), terminalDuration: 15)
        #expect(presentation.terminal?.startedAt == TestFixtures.now)
        #expect(presentation.terminal?.expiresAt == TestFixtures.now.addingTimeInterval(15))
        presentation.refresh(now: TestFixtures.now.addingTimeInterval(16), terminalDuration: 15)
        #expect(presentation.state == .hidden)
    }

    @Test func repeatedTerminalRefreshPreservesPresentationAndNewEventRestartsEntrance() throws {
        let snapshot = completedSnapshot()
        var presentation = TaskGlowPresentationState()
        presentation.update(snapshot: snapshot, terminalEvents: [], isEnabled: true, acceptsBriefEvents: true, now: TestFixtures.now)
        presentation.refresh(now: TestFixtures.now, terminalDuration: 10)
        let original = try #require(presentation.terminal)
        presentation.refresh(now: TestFixtures.now.addingTimeInterval(2), terminalDuration: 10)
        #expect(presentation.terminal == original)

        let nextSnapshot = completedSnapshot()
        let nextPresentationTime = TestFixtures.now.addingTimeInterval(3)
        presentation.update(snapshot: nextSnapshot, terminalEvents: [], isEnabled: true, acceptsBriefEvents: true, now: nextPresentationTime)
        presentation.refresh(now: nextPresentationTime, terminalDuration: 10)
        #expect(presentation.terminal?.eventID == nextSnapshot.latestTerminalEvent?.id)
        #expect(presentation.terminal?.eventID != original.eventID)
        #expect(presentation.terminal?.startedAt == nextPresentationTime)
    }

    @Test func liveInputWaitMatchesPanelAndReturnsToRunningAfterResponse() {
        var task = ActivityTaskSnapshot(
            id: UUID(), projectName: nil, modelName: nil, effort: nil, startedAt: TestFixtures.now,
            stateChangedAt: TestFixtures.now, activeSubagentCount: nil, threadID: "input-thread"
        )
        var presentation = TaskGlowPresentationState()
        for waiting in [false, true, false] {
            task.presentation = ActivityLiveSummary(
                current: ActivityLiveLabel(waiting ? "waiting-input" : "replying"),
                waiting: waiting ? ActivityLiveWait(label: ActivityLiveLabel("waiting-input"), since: TestFixtures.now) : nil
            )
            let snapshot = ActivitySnapshot(approvalWaitingTasks: [], runningTasks: [task], recentCompletions: [], recentTerminations: [])
            presentation.update(snapshot: snapshot, terminalEvents: [], isEnabled: true, acceptsBriefEvents: true, now: TestFixtures.now)
            presentation.refresh(now: TestFixtures.now, terminalDuration: 10)
            #expect(snapshot.approvalWaitingTaskCount == 0)
            #expect(snapshot.runningCount == 1)
            #expect(snapshot.panelWaitingTasks.isEmpty == !waiting)
            #expect(presentation.state == (waiting ? .waiting : .running))
        }
    }

    @Test(arguments: [false, true])
    func concurrentTaskCompletionStillShowsBrieflyThenRestoresActiveState(waiting: Bool) throws {
        var presentation = TaskGlowPresentationState()
        var running = ActivityTaskSnapshot(
            id: UUID(), projectName: nil,
            modelName: nil, effort: nil, startedAt: TestFixtures.now,
            stateChangedAt: TestFixtures.now, activeSubagentCount: nil, threadID: "running-thread"
        )
        if waiting {
            running.presentation = ActivityLiveSummary(
                current: ActivityLiveLabel("waiting-input"),
                waiting: ActivityLiveWait(label: ActivityLiveLabel("waiting-input"), since: TestFixtures.now)
            )
        }
        let snapshot = ActivitySnapshot(
            approvalWaitingTasks: [], runningTasks: [running],
            recentCompletions: completedSnapshot().recentCompletions, recentTerminations: []
        )
        presentation.update(snapshot: snapshot, terminalEvents: [], isEnabled: true, acceptsBriefEvents: true, now: TestFixtures.now)
        try presentation.update(
            snapshot: snapshot, terminalEvents: [#require(snapshot.latestTerminalEvent)],
            isEnabled: true, acceptsBriefEvents: true, now: TestFixtures.now
        )
        presentation.refresh(now: TestFixtures.now, terminalDuration: 15)
        #expect(presentation.state == .completed)
        #expect(presentation.terminal?.expiresAt == TestFixtures.now.addingTimeInterval(3))
        presentation.refresh(now: TestFixtures.now.addingTimeInterval(3), terminalDuration: 15)
        #expect(presentation.state == (waiting ? .waiting : .running))
    }

    private func completedSnapshot() -> ActivitySnapshot {
        let completion = ActivityCompletion(
            id: UUID(), projectName: nil, modelName: nil,
            effort: nil, completedAt: TestFixtures.now, duration: 60, threadID: "completed-thread"
        )
        return ActivitySnapshot(approvalWaitingTasks: [], runningTasks: [], recentCompletions: [completion], recentTerminations: [])
    }
}
