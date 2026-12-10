import Testing

struct RebuildDateRangeTests {
    @Test func rebuildRangeIncludesDatesWithoutActivityEvents() {
        let range = RebuildDateRange.starting(at: "2026-09-15").completing(with: "2026-09-17")
        #expect(range.dateKeys == ["2026-09-15", "2026-09-16", "2026-09-17"])
        #expect(RebuildDateRange.starting(at: "2026-09-15").dateKeys.isEmpty)
        #expect(RebuildDateRange.starting(at: "2026-09-15").completing(with: "2026-09-15").dateKeys == ["2026-09-15"])
    }
}
