import Foundation

/// Reads a reminder such as "Call the bank tomorrow at 10" without Claude or a network connection.
public enum PlainText {
    /// The text without its date, and the date, if there is one. `allowsBareDuration` also accepts "2h" without "in", for places where only a time makes sense.
    public static func reminder(
        from text: String, now: Date = Date(), allowsBareDuration: Bool = false
    ) -> (title: String, date: Date?) {
        var title = text
        var date: Date?
        // The system's detector does not know "in 10 minutes" and reads "in 3 days" as noon, so these come first.
        let relative =
            text.firstMatch(
                of: /\b(in|for)\s+(\d{1,4})\s*(minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|w)\b/
                    .ignoresCase()
            ).map { ($0.range, $0.2, $0.3) }
            ?? (allowsBareDuration
                ? text.firstMatch(
                    of: /(?:^|\s)(\d{1,4})\s*(minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|w)$/
                        .ignoresCase()
                ).map { ($0.range, $0.1, $0.2) } : nil)
        if let (range, amount, unit) = relative, let amount = Int(amount) {
            date = now.adding(amount, unit)
            title.removeSubrange(range)
        } else if let match =
            (try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue))?.matches(
                in: text, range: NSRange(text.startIndex..., in: text)
            ).last, let found = match.date, let range = Range(match.range, in: text)
        {
            // The last date is the one that says when: "Prepare Monday meeting notes tomorrow at 9". A time that has already passed today means the next one.
            date =
                found > now
                ? found
                : Calendar.current.nextDate(
                    after: now,
                    matching: Calendar.current.dateComponents([.hour, .minute], from: found),
                    matchingPolicy: .nextTime)
            title.removeSubrange(range)
        }
        title = title.replacing(
            /^\s*(please\s+)?remind me\s+(to\s+|about\s+)?/.ignoresCase(), with: "")
        if date != nil {
            title = title.replacing(/\s*\b(at|on|by|in|until)\s*$/.ignoresCase(), with: "")
        }
        title = title.replacing(/\s{2,}/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (title.prefix(1).uppercased() + title.dropFirst(), date)
    }
}

extension Date {
    /// Goes by the first letter of the unit: minutes, hours, days or weeks. Days and weeks keep the time of day.
    public func adding(_ amount: Int, _ unit: Substring) -> Date? {
        let component: Calendar.Component =
            switch unit.lowercased().first {
            case "m": .minute
            case "h": .hour
            case "d": .day
            default: .weekOfYear
            }
        return Calendar.current.date(byAdding: component, value: amount, to: self)
    }

    /// "14:00, in 20 minutes", "Tomorrow at 09:00", "Friday at 09:00", "3 Feb at 09:00".
    public func friendly(now: Date) -> String {
        let calendar = Calendar.current
        let time = formatted(date: .omitted, time: .shortened)
        let days =
            calendar.dateComponents(
                [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: self)
            ).day ?? 0
        switch days {
        case 0: return "\(time), \(relative(to: now))"
        case 1: return "Tomorrow at \(time)"
        case -1: return "Yesterday at \(time)"
        case 2...6: return "\(formatted(.dateTime.weekday(.wide))) at \(time)"
        default:
            let sameYear = calendar.isDate(self, equalTo: now, toGranularity: .year)
            return
                "\(formatted(sameYear ? .dateTime.weekday(.abbreviated).day().month(.abbreviated) : .dateTime.day().month(.abbreviated).year())) at \(time)"
        }
    }

    public func relative(to now: Date) -> String {
        let gap = timeIntervalSince(now)
        if abs(gap) < 60 { return gap > 0 ? "in under a minute" : "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        // Given two dates the formatter rounds down, so 1 hour 59 minutes would read "in 1 hour".
        let (size, unit): (Double, Calendar.Component) =
            abs(gap) < 3600 ? (60, .minute) : abs(gap) < 86_400 ? (3600, .hour) : (86_400, .day)
        var rounded = DateComponents()
        rounded.setValue(Int((gap / size).rounded()), for: unit)
        return formatter.localizedString(from: rounded)
    }
}
