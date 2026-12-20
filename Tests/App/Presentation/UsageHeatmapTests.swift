import SwiftUI
import Testing

struct UsageHeatmapTests {
    @Test func fullWaveFinishesWithTheQuotaBars() throws {
        let duration = MenuMetrics.contentEntranceDuration
        let timings = UsageHeatmapTransition.tileTimings
        let lastTileEnd = try #require(timings.map { $0.delay + $0.duration }.max())
        #expect(abs(lastTileEnd - duration) < 1e-12)

        for mode in [UsageHeatmapMode.daily, .weekly] {
            let otherMode: UsageHeatmapMode = mode == .daily ? .weekly : .daily
            for source in [nil, otherMode] {
                let transition = UsageHeatmapTransition(to: mode, from: source, interrupting: nil, at: 0)
                #expect(transition.endsAt == duration)
                let finalFrame = transition.frameSampler(at: duration)
                #expect(timings.allSatisfy { finalFrame($0) == .resting(mode) })
            }
        }
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func tileChangesModeWhileHiddenAndRoundsAsItShrinksAndExpands(source: UsageHeatmapMode) {
        let destination: UsageHeatmapMode = source == .daily ? .weekly : .daily
        let transition = UsageHeatmapTransition(to: destination, from: source, interrupting: nil, at: 0)
        let timing = UsageHeatmapTransition.tileTimings[0]
        func frame(at fraction: Double) -> UsageHeatmapTransition.Frame {
            transition.frameSampler(at: timing.delay + timing.duration * fraction)(timing)
        }
        let shrinking = frame(at: 0.3)
        let growing = frame(at: 0.64)
        let circleRadius = UsageHeatmap.Metrics.squareSize / 2
        #expect(frame(at: 0) == .resting(source))
        #expect(shrinking.mode == source && shrinking.scale > 0 && shrinking.scale < 1)
        #expect(shrinking.cornerRadius == circleRadius)
        #expect(frame(at: 0.49).scale == 0 && frame(at: 0.51).scale == 0)
        #expect(growing.mode == destination && growing.scale > 0 && growing.scale < 1)
        #expect(growing.cornerRadius == circleRadius)
        #expect(frame(at: 0.8).scale > 1)
        #expect(frame(at: 1) == .resting(destination))
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func entranceExpandsOnceFromAnEmptyCell(mode: UsageHeatmapMode) {
        let transition = UsageHeatmapTransition(to: mode, from: nil, interrupting: nil, at: 0)
        let timing = UsageHeatmapTransition.tileTimings[0]
        let frames = (0 ... 20).map { step in
            transition.frameSampler(at: timing.duration * (Double(step) / 20))(timing)
        }
        #expect(frames[0].scale == 0)
        #expect(frames[1].mode == mode && frames[1].cornerRadius == UsageHeatmap.Metrics.squareSize / 2)
        #expect(zip(frames.prefix(16), frames.dropFirst()).allSatisfy { $0.scale < $1.scale })
        #expect(frames[16].scale > 1)
        #expect(frames[20] == .resting(mode))
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func interruptedSwitchAndSecondToggleRetraceEachTilesTimeline(source: UsageHeatmapMode) {
        let destination: UsageHeatmapMode = source == .daily ? .weekly : .daily
        let forward = UsageHeatmapTransition(to: destination, from: source, interrupting: nil, at: 0)
        let reverse = UsageHeatmapTransition(to: source, from: destination, interrupting: forward, at: 0.375)
        let resumed = UsageHeatmapTransition(to: destination, from: source, interrupting: reverse, at: 0.5)
        for delta in [0.0, 0.0625, 0.125, 0.25, 0.375] {
            let retraced = reverse.frameSampler(at: 0.375 + delta)
            let returning = forward.frameSampler(at: 0.375 - delta)
            let continued = resumed.frameSampler(at: 0.5 + delta)
            let advancing = forward.frameSampler(at: 0.25 + delta)
            for timing in UsageHeatmapTransition.tileTimings {
                #expect(retraced(timing) == returning(timing))
                #expect(continued(timing) == advancing(timing))
            }
        }
    }

    @Test func interruptedEntranceRewindsBeforeRevealingTheOtherMode() {
        let daily = UsageHeatmapTransition(to: .daily, from: nil, interrupting: nil, at: 0)
        let toWeekly = UsageHeatmapTransition(to: .weekly, from: .daily, interrupting: daily, at: 0.25)
        let weekly = UsageHeatmapTransition(to: .weekly, from: nil, interrupting: nil, at: 0.5)
        for delta in [0.0, 0.125, 0.25] {
            let retraced = toWeekly.frameSampler(at: 0.25 + delta)
            let returning = daily.frameSampler(at: 0.25 - delta)
            let continued = toWeekly.frameSampler(at: 0.5 + delta)
            let entering = weekly.frameSampler(at: 0.5 + delta)
            for timing in UsageHeatmapTransition.tileTimings {
                #expect(retraced(timing) == returning(timing))
                #expect(continued(timing) == entering(timing))
            }
        }
    }

    @Test @MainActor func reopeningPanelStartsTheSelectedEntranceFromTheBeginning() throws {
        typealias Metrics = UsageHeatmap.Metrics
        let today = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        let dates = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: Metrics.columnCount, today: today)
        let days = dates.enumerated().map { index, date in
            date.map { day($0.startDate, tokens: index.isMultiple(of: Metrics.rowCount) ? 100 : 0) }
        }
        let weeks = UsageHeatmapPeriod.weeks(in: days)
        let panel = MenuSurfaceVisibilityState()
        func grid(_ mode: UsageHeatmapMode, at time: TimeInterval) -> some View {
            UsageHeatmapGrid(
                days: days, weeks: weeks, mode: mode, selection: .constant(nil),
                peakDailyTokens: 100, peakWeeklyTokens: 100, uptime: { time }
            )
            .environment(\.isMenuHostPresented, panel.isPresented)
            .environment(\.colorScheme, .light)
        }

        let host = NSHostingView(rootView: grid(.daily, at: 0))
        host.frame = CGRect(x: 0, y: 0, width: Metrics.totalWidth, height: Metrics.gridHeight)
        func sample(_ mode: UsageHeatmapMode, at time: TimeInterval) throws -> [CGFloat] {
            host.rootView = grid(mode, at: time)
            return try edgeAlphas(in: host)
        }

        let middleRow = Metrics.rowCount / 2
        let left = UsageHeatmapTransition.tileTimings[middleRow]
        let right = UsageHeatmapTransition.tileTimings[(Metrics.columnCount - 1) * Metrics.rowCount + middleRow]
        let midWave = (left.delay + left.duration + right.delay) / 2
        let closeAt = 3 + midWave
        let reopenAt = closeAt + 0.01
        panel.prepareForPresentation()
        panel.didPresent()
        _ = try sample(.daily, at: 0)
        let daily = try sample(.daily, at: 2)
        _ = try sample(.weekly, at: 3)
        let switching = try sample(.weekly, at: closeAt)
        panel.endPresentation()
        let closing = try sample(.weekly, at: closeAt)
        panel.prepareForPresentation()
        panel.didPresent()
        let reopened = try sample(.weekly, at: reopenAt)
        let entering = try sample(.weekly, at: reopenAt + midWave)
        panel.endPresentation()
        _ = try sample(.weekly, at: reopenAt + midWave)
        let frozen = try sample(.weekly, at: 5)
        panel.prepareForPresentation()
        panel.didPresent()
        let reopenedAgain = try sample(.weekly, at: 5)
        let weekly = try sample(.weekly, at: 7)
        #expect(zip(daily, weekly).allSatisfy { day, week in day > 0 && week > 0 && day != week })
        #expect(switching == [weekly[0], daily[1]])
        #expect(closing == switching)
        #expect(reopened.allSatisfy { $0 == 0 })
        #expect(entering == [weekly[0], 0])
        #expect(frozen == entering)
        #expect(reopenedAgain == reopened)
    }

    @Test @MainActor func settledTileAnimatesUsageRefreshWhileOtherTilesAreEntering() throws {
        typealias Metrics = UsageHeatmap.Metrics
        let today = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        let dates = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: Metrics.columnCount, today: today)
        func grid(tokens: Int, time: TimeInterval, animation: Animation? = nil) -> some View {
            let days = dates.map { $0.map { day($0.startDate, tokens: tokens) } }
            return UsageHeatmapGrid(
                days: days, weeks: [], mode: .daily, selection: .constant(nil),
                peakDailyTokens: 100, peakWeeklyTokens: 1, uptime: { time }
            )
            .environment(\.isMenuHostPresented, true)
            .environment(\.colorScheme, .light)
            .animation(animation, value: days)
        }

        let host = NSHostingView(rootView: grid(tokens: 0, time: 0))
        host.frame = CGRect(x: 0, y: 0, width: Metrics.totalWidth, height: Metrics.gridHeight)
        _ = try edgeAlphas(in: host)
        let left = UsageHeatmapTransition.tileTimings[Metrics.rowCount / 2]
        let time = left.delay + left.duration
        host.rootView = grid(tokens: 0, time: time)
        let light = try edgeAlphas(in: host)
        host.rootView = grid(tokens: 100, time: time)
        let dark = try edgeAlphas(in: host)
        host.rootView = grid(tokens: 0, time: time, animation: .codexStatus)
        let fading = try edgeAlphas(in: host)
        #expect(light[0] > 0 && dark[0] > light[0])
        #expect(fading[0] > light[0])
        #expect(fading[1] == 0)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    @MainActor func emptySquaresMatchAcrossDailyAndWeeklyViews(colorScheme: ColorScheme) throws {
        typealias Metrics = UsageHeatmap.Metrics
        let today = try #require(CodexDateFormat.dayDate(from: "2026-11-01"))
        let summary = try TestFixtures.decode(UsageSummary.self, "{}")
        let usage = CodexUsageSnapshot(summary: summary, dailyBuckets: [DailyUsageBucket(startDate: "2026-10-26", tokens: 1)])
        var days = UsageHeatmapDay.grid(usage: usage, history: .empty, columnCount: 4, today: today)
        days[0] = UsageHeatmapDay(startDate: "2026-10-11", tokenState: .unavailable, activityData: .unavailable(startDate: "2026-10-11"))
        let weeks = UsageHeatmapPeriod.weeks(in: days)

        func samples(_ mode: UsageHeatmapMode, selection: UsageHeatmapSelection? = nil) throws -> [NSColor] {
            let grid = UsageHeatmapGrid(
                days: days, weeks: weeks, mode: mode, selection: .constant(selection),
                peakDailyTokens: 100, peakWeeklyTokens: 100
            )
            .environment(\.colorScheme, colorScheme)
            let host = NSHostingView(rootView: grid)
            host.frame = CGRect(x: 0, y: 0, width: Metrics.totalWidth, height: Metrics.gridHeight)
            let bitmap = try bitmap(in: host)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let center = Int(Metrics.squareSize / 2 * scale)
            // 首行依次是不可用, 零用量, 未填满的周柱和待更新, 同时检查底色与描边
            return try weeks.indices.flatMap { column in
                let x = Int(CGFloat(column) * Metrics.squarePitch * scale)
                return try [x + center, x].map { try #require(bitmap.colorAt(x: $0, y: center)) }
            }
        }

        let daily = try samples(.daily)
        let weekly = try samples(.weekly)
        #expect(daily.allSatisfy { $0.alphaComponent > 0 })
        #expect(daily == weekly)

        try #require(weekly.count == 8)
        let unavailableColor = weekly[0]
        let zeroUsageColor = weekly[2]
        let unfilledColor = weekly[4]
        let pendingColor = weekly[6]
        #expect(unavailableColor != zeroUsageColor)
        #expect(pendingColor != unavailableColor)
        #expect(pendingColor != zeroUsageColor)
        #expect(unfilledColor == zeroUsageColor)
        #expect(abs(pendingColor.alphaComponent - (colorScheme == .dark ? 0.38 : 0.12)) < 0.01)

        let selection = try #require(UsageHeatmapSelection.at(column: 3, row: 0, in: days, mode: .daily))
        let hoveredDaily = try samples(.daily, selection: selection)
        let hoveredWeekly = try samples(.weekly, selection: selection)
        var environment = EnvironmentValues()
        environment.colorScheme = colorScheme
        let tint = colorScheme == .dark ? Color(displayP3Hex: 0xCCAEFF) : Color.purple
        let expected = tint.resolve(in: environment)
        // 低透明度像素反算原色时会有舍入误差
        for color in [pendingColor, hoveredDaily[6], hoveredDaily[7], hoveredWeekly[6]] {
            let rgb = try #require(color.usingColorSpace(.sRGB))
            #expect(abs(rgb.redComponent - CGFloat(expected.red)) < 0.03)
            #expect(abs(rgb.greenComponent - CGFloat(expected.green)) < 0.03)
            #expect(abs(rgb.blueComponent - CGFloat(expected.blue)) < 0.03)
        }
        #expect(hoveredDaily[6].alphaComponent > pendingColor.alphaComponent)
        #expect(hoveredDaily[7].alphaComponent > hoveredDaily[6].alphaComponent)
        #expect(hoveredWeekly[6].alphaComponent > pendingColor.alphaComponent)
    }

    @MainActor private func bitmap(in host: NSView) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    @MainActor private func edgeAlphas(in host: NSView) throws -> [CGFloat] {
        let bitmap = try bitmap(in: host)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let center = UsageHeatmap.Metrics.squareSize / 2
        return try [center, host.bounds.width - center].map { x in
            try #require(bitmap.colorAt(x: Int(x * scale), y: bitmap.pixelsHigh / 2)).alphaComponent
        }
    }

    // MARK: - 指针定位与日期选择

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func pointerReconciliationKeepsSelectionAndFollowsAnotherCell(mode: UsageHeatmapMode) throws {
        let today = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        let days = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: 30, today: today)
        let original = try #require(UsageHeatmapSelection.at(column: 28, row: 3, in: days, mode: mode))
        let position = try #require(UsageHeatmap.Metrics.gridPosition(at: CGPoint(x: 426, y: 51)))
        #expect(UsageHeatmapSelection.at(column: position.column, row: position.row, in: days, mode: mode) == original)

        let next = try #require(UsageHeatmap.Metrics.gridPosition(at: CGPoint(x: 441, y: 96)))
        let updated = try #require(UsageHeatmapSelection.at(column: next.column, row: next.row, in: days, mode: mode))
        #expect(updated != original)
        #expect(updated.highlights(column: 29, row: 6, in: days, mode: mode))
    }

    @Test func pointerReconciliationRejectsOutsideAndInvalidCoordinates() {
        for point in [
            CGPoint(x: -1.5, y: 6), CGPoint(x: 6, y: -1.5),
            CGPoint(x: 448.5, y: 6), CGPoint(x: 6, y: 103.5)
        ] {
            #expect(UsageHeatmap.Metrics.gridPosition(at: point) == nil)
        }
        for coordinate in [CGFloat.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude] {
            #expect(UsageHeatmap.Metrics.gridPosition(at: CGPoint(x: coordinate, y: 6)) == nil)
            #expect(UsageHeatmap.Metrics.gridPosition(at: CGPoint(x: 6, y: coordinate)) == nil)
        }
    }

    @Test func pointerReconciliationPreservesEdgesAndMidpointSnapping() {
        for (point, column, row) in [
            (CGPoint(x: 0, y: 0), 0, 0),
            (CGPoint(x: 446, y: 101), 29, 6),
            (CGPoint(x: -1.499, y: -1.499), 0, 0),
            (CGPoint(x: 448.499, y: 103.499), 29, 6),
            (CGPoint(x: 13.499, y: 13.499), 0, 0),
            (CGPoint(x: 13.5, y: 13.5), 1, 1),
            (CGPoint(x: 433.499, y: 88.499), 28, 5),
            (CGPoint(x: 433.5, y: 88.5), 29, 6)
        ] {
            let position = UsageHeatmap.Metrics.gridPosition(at: point)
            #expect(position?.column == column && position?.row == row)
        }
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func stationaryPointerSelectsNewDateAfterWeekChanges(mode: UsageHeatmapMode) throws {
        let before = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        let after = try #require(CodexDateFormat.dayDate(from: "2026-10-25"))
        let oldDays = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: 30, today: before)
        let newDays = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: 30, today: after)
        let position = try #require(UsageHeatmap.Metrics.gridPosition(at: CGPoint(x: 426, y: 51)))
        let original = try #require(UsageHeatmapSelection.at(column: position.column, row: position.row, in: oldDays, mode: mode))
        let updated = try #require(UsageHeatmapSelection.at(column: position.column, row: position.row, in: newDays, mode: mode))
        let newWeeks = UsageHeatmapPeriod.weeks(in: newDays)

        #expect(original.dateID == (mode == .daily ? "2026-10-14" : "2026-10-11"))
        #expect(updated.dateID == (mode == .daily ? "2026-10-21" : "2026-10-18"))
        #expect(original.resolve(in: newDays, weeks: newWeeks, mode: mode)?.column == position.column - 1)
        #expect(!original.highlights(column: position.column, row: position.row, in: newDays, mode: mode))
        #expect(updated.highlights(column: position.column, row: position.row, in: newDays, mode: mode))
        let (column, period) = try #require(updated.resolve(in: newDays, weeks: newWeeks, mode: mode))
        #expect(column == position.column)
        #expect(period.startDate == updated.dateID)
        #expect(period.endDate == (mode == .daily ? "2026-10-21" : "2026-10-24"))
    }

    // MARK: - 周汇总与缺失数据

    @Test(arguments: ["2026-10-18", "2026-10-20", "2026-10-24"])
    func currentWeekAlwaysHasSevenSelectableRowsWhileDailyFutureStaysEmpty(todayKey: String) throws {
        let today = try #require(CodexDateFormat.dayDate(from: todayKey))
        let days = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: 2, today: today)
        let weeks = UsageHeatmapPeriod.weeks(in: days)
        let week = try #require(weeks.last ?? nil)
        #expect(week.startDate == "2026-10-18")
        #expect(week.endDate == "2026-10-24")
        for row in 0 ..< CodexWeekGrid.rowCount {
            let selection = try #require(UsageHeatmapSelection.at(column: 1, row: row, in: days, mode: .weekly))
            #expect(selection.dateID == week.startDate)
            #expect(selection.resolve(in: days, weeks: weeks, mode: .weekly)?.period == week)
            #expect(selection.highlights(column: 1, row: row, in: days, mode: .weekly))
            #expect(!selection.highlights(column: 0, row: row, in: days, mode: .weekly))
            let dailySelection = UsageHeatmapSelection.at(column: 1, row: row, in: days, mode: .daily)
            #expect((dailySelection != nil) == (days[7 + row] != nil))
        }
    }

    @Test func weekAggregatesAllMetricsAndWeightsCacheHitRateByInputTokens() throws {
        let first = day(
            "2026-10-18",
            tokens: 100,
            count: 2,
            models: ["model-a": 5, "model-b": 4],
            usage: usage(input: 100, cached: 80, written: 10, output: 20, reasoning: 5)
        )
        let second = day(
            "2026-10-19",
            tokens: 200,
            count: 3,
            models: ["model-c": 5, "model-b": 4],
            usage: usage(input: 900, cached: 90, written: 20, output: 80, reasoning: 15)
        )
        let week = try #require(UsageHeatmapPeriod.weeks(in: [first, second, nil, nil, nil, nil, nil]).first ?? nil)
        #expect(week.tokenState == .available(300))
        #expect(week.activityData.threadCount == 5)
        #expect(week.activityData.turnCount == 10)
        #expect(week.activityData.toolCallCount == 15)
        #expect(week.activityData.approvalRequestedCount == 20)
        #expect(week.activityData.contextCompactionCount == 25)
        #expect(week.activityData.subagentCount == 30)
        #expect(week.activityData.mostUsedModel == "model-b")
        #expect(week.tokenUsage?.inputTokens == 1000)
        #expect(week.tokenUsage?.cachedInputTokens == 170)
        #expect(week.tokenUsage?.cacheWriteInputTokens == 30)
        #expect(week.tokenUsage?.outputTokens == 100)
        #expect(week.tokenUsage?.reasoningOutputTokens == 20)
        #expect(week.tokenUsage?.totalTokens == 1100)
        #expect(week.tokenUsage?.cacheHitRate == 0.17)
        #expect(week.endDate == "2026-10-24")
    }

    @Test(arguments: [(0, 0), (1, 1), (100, 1), (101, 2), (699, 7), (700, 7), (800, 7)])
    func histogramHeightUsesWeeklyTokensRelativeToPeak(tokens: Int, expectedRows: Int) throws {
        let week = try #require(UsageHeatmapPeriod.weeks(in: [day("2026-10-18", tokens: tokens)]).first ?? nil)
        #expect(week.filledRowCount(peakTokens: 700) == expectedRows)
        #expect(week.filledRowCount(peakTokens: 0) == 0)
    }

    @Test func pendingDaysPreserveAvailableTokensWhileUnavailableDataStaysUnknown() throws {
        let known = day("2026-10-18", tokens: 100, usage: usage(input: 100))
        let pending = UsageHeatmapDay(startDate: "2026-10-19", tokenState: .pending, activityData: .unavailable(startDate: "2026-10-19"))
        let unavailable = UsageHeatmapDay(startDate: "2026-10-20", tokenState: .unavailable, activityData: .empty(startDate: "2026-10-20"))
        let period = try #require(UsageHeatmapPeriod.weeks(in: [known, pending]).first ?? nil)
        #expect(period.tokenState == .available(100))
        #expect(period.activityData == known.activityData)
        #expect(period.tokenUsage == known.tokenUsage)
        #expect((UsageHeatmapPeriod.weeks(in: [pending]).first ?? nil)?.tokenState == .pending)
        #expect((UsageHeatmapPeriod.weeks(in: [pending, unavailable]).first ?? nil)?.tokenState == .unavailable)
        #expect((UsageHeatmapPeriod.weeks(in: [unavailable, known]).first ?? nil)?.tokenState == .unavailable)
        #expect((UsageHeatmapPeriod.weeks(in: [unavailable]).first ?? nil)?.tokenUsage == nil)
        #expect(UsageHeatmapPeriod.weeks(in: []).isEmpty)
        #expect(UsageHeatmapPeriod.weeks(in: Array(repeating: nil, count: CodexWeekGrid.rowCount)) == [nil])
    }

    @Test(arguments: [(100, 0), (100, 50), (0, 50)])
    func weeklyMetricsWaitForTodayAccountUsage(knownTokens: Int, todayTokens: Int) throws {
        let today = try #require(CodexDateFormat.dayDate(from: "2026-11-02"))
        let first = day("2026-11-01", tokens: knownTokens, count: 2, models: ["previous": 1], usage: usage(input: 100, cached: 50, output: 10))
        let current = day("2026-11-02", tokens: todayTokens, count: 3, models: ["current": 2], usage: usage(input: 200, cached: 190, output: 20))
        var history = HistorySnapshot(activityDataByDate: [first.startDate: first.activityData, current.startDate: current.activityData])
        history.tokenUsageByDate = try [first.startDate: #require(first.tokenUsage), current.startDate: #require(current.tokenUsage)]
        let summary = try TestFixtures.decode(UsageSummary.self, "{}")
        let buckets = [DailyUsageBucket(startDate: first.startDate, tokens: knownTokens)]
        let account = CodexUsageSnapshot(summary: summary, dailyBuckets: buckets)
        let days = UsageHeatmapDay.grid(usage: account, history: history, columnCount: 1, today: today)
        let selection = try #require(UsageHeatmapSelection.at(column: 0, row: 6, in: days, mode: .weekly))
        let (_, week) = try #require(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: .weekly))

        #expect(week.tokenState == .available(knownTokens))
        #expect(week.filledRowCount(peakTokens: 700) == (knownTokens > 0 ? 1 : 0))
        #expect(week.activityData == first.activityData)
        #expect(week.tokenUsage == first.tokenUsage)
        #expect(week.tokenUsage?.cacheHitRate == 0.5)
        #expect(week.startDate == "2026-11-01")
        #expect(week.endDate == "2026-11-07")
        let dailySelection = UsageHeatmapSelection(dateID: current.startDate)
        let (_, daily) = try #require(dailySelection.resolve(in: days, weeks: [], mode: .daily))
        #expect(daily.tokenState == .pending)
        #expect(daily.activityData == current.activityData)
        #expect(daily.tokenUsage == current.tokenUsage)

        let updatedAccount = CodexUsageSnapshot(
            summary: summary,
            dailyBuckets: buckets + [DailyUsageBucket(startDate: current.startDate, tokens: todayTokens)]
        )
        let updatedDays = UsageHeatmapDay.grid(usage: updatedAccount, history: history, columnCount: 1, today: today)
        let (_, updatedWeek) = try #require(selection.resolve(in: updatedDays, weeks: UsageHeatmapPeriod.weeks(in: updatedDays), mode: .weekly))
        #expect(updatedWeek.startDate == week.startDate)
        #expect(updatedWeek.endDate == week.endDate)
        #expect(updatedWeek.tokenState == .available(knownTokens + todayTokens))
        #expect(updatedWeek.activityData == first.activityData.adding(current.activityData))
        #expect(updatedWeek.activityData.mostUsedModel == "current")
        #expect(try updatedWeek.tokenUsage == first.tokenUsage?.adding(#require(current.tokenUsage)))
        #expect(updatedWeek.tokenUsage?.cacheHitRate == 0.8)
    }

    @Test(arguments: [true, false])
    func weekWithoutAccountUsagePreservesMetricsOnlyInDailyView(hasDailyBuckets: Bool) throws {
        let today = try #require(CodexDateFormat.dayDate(from: "2026-11-01"))
        let current = day("2026-11-01", tokens: 30, count: 4, models: ["current": 1], usage: usage(input: 30))
        var history = HistorySnapshot(activityDataByDate: [current.startDate: current.activityData])
        history.tokenUsageByDate = try [current.startDate: #require(current.tokenUsage)]
        let summary = try TestFixtures.decode(UsageSummary.self, "{}")
        let account = CodexUsageSnapshot(summary: summary, dailyBuckets: hasDailyBuckets ? [] : nil)
        let days = UsageHeatmapDay.grid(usage: account, history: history, columnCount: 1, today: today)
        let selection = UsageHeatmapSelection(dateID: current.startDate)
        let (_, week) = try #require(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: .weekly))
        #expect(week.tokenState == (hasDailyBuckets ? .pending : .unavailable))
        #expect(week.activityData == .unavailable(startDate: current.startDate))
        #expect(week.tokenUsage == nil)
        #expect(week.endDate == "2026-11-07")
        let (_, daily) = try #require(selection.resolve(in: days, weeks: [], mode: .daily))
        #expect(daily.tokenState == week.tokenState)
        #expect(daily.activityData == current.activityData)
        #expect(daily.tokenUsage == current.tokenUsage)
    }

    // MARK: - 跨周选择与边界

    @Test(arguments: [("2026-01-01", "2025-12-28", "2026-01-03"), ("2026-03-31", "2026-03-29", "2026-04-04")])
    func fullWeekRangeCrossesMonthAndYearBoundaries(todayKey: String, start: String, end: String) throws {
        let today = try #require(CodexDateFormat.dayDate(from: todayKey))
        let days = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: 1, today: today)
        let week = try #require(UsageHeatmapPeriod.weeks(in: days).first ?? nil)
        #expect(week.startDate == start)
        #expect(week.endDate == end)
    }

    @Test func selectedWeekUsesFreshDataAndDoesNotIncludeNeighboringColumns() throws {
        let first = day("2026-10-11", tokens: 900)
        let current = day("2026-10-18", tokens: 20)
        var days: [UsageHeatmapDay?] = [first, nil, nil, nil, nil, nil, nil, current, nil, nil, nil, nil, nil, nil]
        let selection = try #require(UsageHeatmapSelection.at(column: 1, row: 6, in: days, mode: .weekly))
        #expect(selection.resolve(in: days, weeks: [], mode: .weekly) == nil)
        #expect(selection.resolve(in: days, weeks: [nil, nil], mode: .weekly) == nil)
        #expect(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: .weekly)?.period.tokenState == .available(20))
        #expect(selection.highlights(column: 1, row: 6, in: days, mode: .weekly))
        days[8] = day("2026-10-19", tokens: 30)
        #expect(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: .weekly)?.period.tokenState == .available(50))
        #expect(selection.highlights(column: 1, row: 6, in: days, mode: .weekly))
        #expect(selection.resolve(in: days, weeks: [], mode: .daily)?.period.tokenState == .available(20))
        days.removeFirst(7)
        #expect(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: .weekly)?.period.tokenState == .available(50))
        #expect(selection.highlights(column: 0, row: 6, in: days, mode: .weekly))
        #expect(!selection.highlights(column: 1, row: 6, in: days, mode: .weekly))
        #expect(selection.resolve(in: [], weeks: [], mode: .weekly) == nil)
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func selectionHighlightAndDetailSideFollowDateAcrossColumns(mode: UsageHeatmapMode) throws {
        let today = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        var days = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: UsageHeatmap.Metrics.columnCount, today: today)
        let originalColumn = UsageHeatmap.Metrics.columnCount / 2
        let selectedRow = 3
        let selection = try #require(UsageHeatmapSelection.at(column: originalColumn, row: selectedRow, in: days, mode: mode))
        let (initialColumn, initialPeriod) = try #require(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: mode))
        #expect(initialColumn == originalColumn)
        #expect(UsageHeatmap.Metrics.preferredDetailSide(for: initialColumn) == .right)

        days.removeFirst(CodexWeekGrid.rowCount)

        let (currentColumn, currentPeriod) = try #require(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: mode))
        #expect(currentColumn == originalColumn - 1)
        #expect(UsageHeatmapSelection.at(column: currentColumn, row: selectedRow, in: days, mode: mode) == selection)
        #expect(UsageHeatmap.Metrics.preferredDetailSide(for: currentColumn) == .left)
        #expect(currentPeriod == initialPeriod)
        for row in 0 ..< CodexWeekGrid.rowCount {
            #expect(selection.highlights(column: currentColumn, row: row, in: days, mode: mode) == (mode == .weekly || row == selectedRow))
            #expect(!selection.highlights(column: originalColumn, row: row, in: days, mode: mode))
        }
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func selectionLeavingGridHasNoHighlightOrDetailEvenWhenColumnIsReused(mode: UsageHeatmapMode) throws {
        let today = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        var days = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: 2, today: today)
        let selection = try #require(UsageHeatmapSelection.at(column: 0, row: 3, in: days, mode: mode))
        #expect(selection.highlights(column: 0, row: 3, in: days, mode: mode))

        days.removeFirst(CodexWeekGrid.rowCount)

        #expect(selection.index(in: days) == nil)
        #expect(selection.resolve(in: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: mode) == nil)
        for row in 0 ..< CodexWeekGrid.rowCount {
            #expect(!selection.highlights(column: 0, row: row, in: days, mode: mode))
        }
        #expect(selection.resolve(in: [], weeks: [], mode: mode) == nil)
        #expect(!selection.highlights(column: 0, row: 0, in: [], mode: mode))
    }

    @Test func overflowDoesNotPublishWrappedWeeklyTotals() throws {
        let first = day("2026-10-18", tokens: Int.max, usage: usage(input: Int64.max))
        let second = day("2026-10-19", tokens: 1, usage: usage(input: 1))
        let week = try #require(UsageHeatmapPeriod.weeks(in: [first, second]).first ?? nil)
        #expect(week.tokenState == .unavailable)
        #expect(week.tokenUsage == nil)
    }

    @Test func invalidGridPositionsCannotSelectAnotherWeek() {
        let days: [UsageHeatmapDay?] = [day("2026-10-18", tokens: 1), nil, nil, nil, nil, nil, nil]
        for mode in [UsageHeatmapMode.daily, .weekly] {
            #expect(UsageHeatmapSelection.at(column: -1, row: 0, in: days, mode: mode) == nil)
            #expect(UsageHeatmapSelection.at(column: 1, row: 0, in: days, mode: mode) == nil)
            #expect(UsageHeatmapSelection.at(column: 0, row: 7, in: days, mode: mode) == nil)
            #expect(UsageHeatmapSelection.at(column: 0, row: -1, in: days, mode: mode) == nil)
            #expect(UsageHeatmapSelection.at(column: 0, row: 0, in: [], mode: mode) == nil)
        }
    }

    private func day(_ date: String, tokens: Int, count: Int = 0, models: [String: Int] = [:], usage: TokenUsage? = nil) -> UsageHeatmapDay {
        UsageHeatmapDay(
            startDate: date,
            tokenState: .available(tokens),
            activityData: ActivityDataMetrics(
                startDate: date, threadCount: count, turnCount: count * 2, toolCallCount: count * 3,
                approvalRequestedCount: count * 4, contextCompactionCount: count * 5, subagentCount: count * 6,
                modelCounts: models
            ),
            tokenUsage: usage
        )
    }

    private func usage(input: Int64, cached: Int64 = 0, written: Int64 = 0, output: Int64 = 0, reasoning: Int64 = 0) -> TokenUsage {
        TokenUsage(
            inputTokens: input,
            cachedInputTokens: cached,
            cacheWriteInputTokens: written,
            outputTokens: output,
            reasoningOutputTokens: reasoning,
            totalTokens: input + output
        )
    }

    // MARK: - 日期网格与每日数据

    @Test func weekGridStartsSundayAndLeavesFutureDaysBlankAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        calendar.firstWeekday = 2
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12)))
        let grid = CodexWeekGrid.dates(columnCount: 2, today: today, calendar: calendar)
        #expect(grid.count == 14)
        #expect(grid.compactMap(\.self).count == 10)
        #expect(try calendar.component(.weekday, from: #require(grid[0])) == 1)
        #expect(try calendar.component(.weekday, from: #require(grid[7])) == 1)
        #expect(grid.suffix(4).allSatisfy { $0 == nil })
        #expect(CodexWeekGrid.dates(columnCount: 0, today: today, calendar: calendar).isEmpty)
    }

    @Test func heatmapDistinguishesTodayPendingFromUnavailableAndHistoricalZero() throws {
        let today = try #require(CodexDateFormat.dayDate(from: "2026-09-15"))
        let summary = try TestFixtures.decode(UsageSummary.self, "{}")
        let usage = CodexUsageSnapshot(summary: summary, dailyBuckets: [])
        let grid = UsageHeatmapDay.grid(usage: usage, history: .empty, columnCount: 2, today: today).compactMap(\.self)
        #expect(grid.last?.tokenState == .pending)
        #expect(grid.first?.tokenState == .available(0))
        let unavailable = UsageHeatmapDay.grid(usage: nil, history: .empty, columnCount: 2, today: today).compactMap(\.self)
        #expect(unavailable.allSatisfy { $0.tokenState == .unavailable })
    }

    @Test func heatmapSelectionReadsLatestDayDataByDate() {
        let date = "2026-09-15"
        let selection = UsageHeatmapSelection(dateID: date)
        let initial = UsageHeatmapDay(startDate: date, tokenState: .pending, activityData: .empty(startDate: date))
        let updated = UsageHeatmapDay(
            startDate: date, tokenState: .available(120), activityData: .unavailable(startDate: date), tokenUsage: .zero
        )
        let unrelated = UsageHeatmapDay(startDate: "2026-09-14", tokenState: .available(5), activityData: .empty(startDate: "2026-09-14"))
        #expect(selection.resolve(in: [initial, unrelated], weeks: [], mode: .daily)?.period == UsageHeatmapPeriod(day: initial))
        #expect(selection.resolve(in: [nil, unrelated, updated], weeks: [], mode: .daily)?.period == UsageHeatmapPeriod(day: updated))
        #expect(selection.resolve(in: [nil, unrelated], weeks: [], mode: .daily) == nil)
        #expect(selection.index(in: []) == nil)
    }

    @Test func partialSourcesKeepKnownValuesVisible() {
        let now = Date()
        let date = HistoryStorage.dateKey(for: now)
        var aggregate = ActivityDataAggregate(date: date)
        aggregate.turnCount = 3
        var snapshot = HistorySnapshot(activityDataByDate: [date: aggregate.metrics])
        snapshot.isActivityDataComplete = false
        let day = UsageHeatmapDay.grid(usage: nil, history: snapshot, columnCount: 1, today: now).compactMap(\.self).first { $0.startDate == date }
        #expect(day?.activityData.turnCount == 3)
    }

    @Test func heatmapSeparatesAccountIntensityFromLocalDailyMetrics() throws {
        let day = HistoryStorage.dateKey(for: TestFixtures.now)
        var history = HistorySnapshot.empty
        history.tokenUsageByDate = [day: TokenUsage(
            inputTokens: 100, cachedInputTokens: 20, cacheWriteInputTokens: 5,
            outputTokens: 10, reasoningOutputTokens: 2, totalTokens: 110
        )]
        let grid = UsageHeatmapDay.grid(usage: nil, history: history, columnCount: 2, today: TestFixtures.now)
        let today = try #require(grid.compactMap(\.self).first { $0.startDate == day })
        #expect(today.tokenState == .unavailable)
        #expect(today.tokenUsage?.totalTokens == 110)
        #expect(today.activityData.turnCount == 0)
    }
}
