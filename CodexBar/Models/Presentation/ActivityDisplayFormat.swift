import Foundation

nonisolated enum CodexDurationFormat {
    static func activityText(for interval: TimeInterval, locale: Locale = .current) -> String {
        let totalSeconds = max(0, Int(interval.rounded()))
        let duration = Duration.seconds(Double(totalSeconds))
        let allowedUnits: Set<Duration.UnitsFormatStyle.Unit> = if totalSeconds >= 3600 {
            [.hours, .minutes]
        } else if totalSeconds >= 60 {
            [.minutes, .seconds]
        } else {
            [.seconds]
        }
        return abbreviated(duration, allowedUnits: allowedUnits, locale: locale)
    }

    static func abbreviated(
        _ duration: Duration,
        allowedUnits: Set<Duration.UnitsFormatStyle.Unit>,
        locale: Locale = .current
    ) -> String {
        let formatted = duration.formatted(
            .units(
                allowed: allowedUnits,
                width: .abbreviated,
                zeroValueUnits: .show(length: 1),
                fractionalPart: .hide(rounded: .down)
            )
            .locale(locale)
            .attributed
        )
        var result = ""
        var previousPart: AttributeScopes.FoundationAttributes.MeasurementAttribute.Value?
        // 按系统标记的数字和单位补空格, 保留各语言原有的分隔符和单位名称
        for (part, range) in formatted.runs[\.measurement] {
            let text = String(formatted[range].characters)
            if let part, let previousPart, part != previousPart,
               result.last?.isWhitespace == false, text.first?.isWhitespace == false {
                result += " "
            }
            result += text
            previousPart = part
        }
        return result
    }
}

nonisolated enum ActivityDisplayFormat {
    static func modelMetadata(modelName: String?, effort: String?) -> String? {
        let components = [modelName, effort].compactMap(normalizedText)
        return components.isEmpty ? nil : components.joined(separator: " • ")
    }

    static func completionRelativeText(_ completedAt: Date, now: Date) -> String {
        relativeText(since: completedAt, now: now, action: .completed)
    }

    static func terminationRelativeText(_ terminatedAt: Date, now: Date) -> String {
        relativeText(since: terminatedAt, now: now, action: .terminated)
    }

    static func elapsedDurationFragment(for duration: TimeInterval) -> String {
        let durationText = CodexDurationFormat.activityText(for: duration)
        return String(localized: "activity.duration.elapsed", defaultValue: "\(durationText)")
    }

    static func historyDetailComponents(
        duration: TimeInterval?,
        relativeText: String
    ) -> [String] {
        var components = [String]()
        if let duration {
            components.append(elapsedDurationFragment(for: duration))
        }
        components.append(relativeText)
        return components
    }

    private static func relativeText(since date: Date, now: Date, action: RelativeAction) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch (action, seconds) {
        case (.completed, ..<10):
            return String(localized: "activity.relative.just-completed")
        case (.terminated, ..<10):
            return String(localized: "activity.relative.just-stopped")
        case (.completed, ..<60):
            return String(localized: "activity.relative.completed-seconds-ago", defaultValue: "\(seconds, specifier: "%lld")")
        case (.terminated, ..<60):
            return String(localized: "activity.relative.stopped-seconds-ago", defaultValue: "\(seconds, specifier: "%lld")")
        case (.completed, _):
            return String(localized: "activity.relative.completed-minutes-ago", defaultValue: "\(seconds / 60, specifier: "%lld")")
        case (.terminated, _):
            return String(localized: "activity.relative.stopped-minutes-ago", defaultValue: "\(seconds / 60, specifier: "%lld")")
        }
    }

    private static func normalizedText(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedValue.isEmpty ? nil : trimmedValue
    }

    private enum RelativeAction {
        case completed
        case terminated
    }
}
