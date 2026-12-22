import Foundation

public enum ScheduleUnit: String, Codable, CaseIterable, Sendable {
    case minute, hour, day, week, month, year
}

public enum ScheduleKind: String, Codable, CaseIterable, Sendable {
    case once, every, cron
    /// No clock time: runs when `trigger` fires.
    case trigger
}

public enum Trigger: String, Codable, CaseIterable, Sendable {
    case login, wake, fileAppears, fileChanges, afterTask
}

/// When a task runs. Every recurrence is computed from `startAt` in `timeZone`, so monthly tasks on the 31st do not drift and wall-clock times survive daylight-saving changes.
public struct Schedule: Codable, Equatable, Sendable {
    public var kind: ScheduleKind
    public var startAt: Date?
    public var every: Int
    public var unit: ScheduleUnit
    /// Calendar weekday numbers, 1 = Sunday. Only used with `unit == .week`.
    public var weekdays: [Int]
    public var cron: String?
    public var timeZone: String
    public var endAt: Date?
    public var trigger: Trigger?
    /// Watched path for the file triggers.
    public var path: String?
    /// The task whose success fires `afterTask`.
    public var afterTaskID: String?

    public init(
        kind: ScheduleKind, startAt: Date? = nil, every: Int = 1, unit: ScheduleUnit = .day,
        weekdays: [Int] = [], cron: String? = nil, timeZone: String = TimeZone.current.identifier,
        endAt: Date? = nil, trigger: Trigger? = nil, path: String? = nil, afterTaskID: String? = nil
    ) {
        self.kind = kind
        self.startAt = startAt
        self.every = every
        self.unit = unit
        self.weekdays = weekdays
        self.cron = cron
        self.timeZone = timeZone
        self.endAt = endAt
        self.trigger = trigger
        self.path = path
        self.afterTaskID = afterTaskID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(ScheduleKind.self, forKey: .kind)
        startAt = try c.decodeIfPresent(Date.self, forKey: .startAt)
        every = try c.decodeIfPresent(Int.self, forKey: .every) ?? 1
        unit = try c.decodeIfPresent(ScheduleUnit.self, forKey: .unit) ?? .day
        weekdays = try c.decodeIfPresent([Int].self, forKey: .weekdays) ?? []
        cron = try c.decodeIfPresent(String.self, forKey: .cron)
        timeZone =
            try c.decodeIfPresent(String.self, forKey: .timeZone) ?? TimeZone.current.identifier
        endAt = try c.decodeIfPresent(Date.self, forKey: .endAt)
        trigger = try c.decodeIfPresent(Trigger.self, forKey: .trigger)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        afterTaskID = try c.decodeIfPresent(String.self, forKey: .afterTaskID)
    }

    public static func once(_ date: Date) -> Schedule { Schedule(kind: .once, startAt: date) }

    public var isRecurring: Bool { kind != .once }

    public func validate() throws {
        guard startAt?.isStorable ?? true, endAt?.isStorable ?? true else {
            throw RecallError.invalid("Dates must fall between the years 1 and 9999.")
        }
        guard TimeZone(identifier: timeZone) != nil else {
            throw RecallError.invalid("Unknown time zone '\(timeZone)'.")
        }
        guard weekdays.allSatisfy({ (1...7).contains($0) }) else {
            throw RecallError.invalid("weekdays are numbers from 1 (Sunday) to 7 (Saturday).")
        }
        switch kind {
        case .once:
            guard startAt != nil else {
                throw RecallError.invalid("A one-time schedule needs startAt.")
            }
        case .every:
            guard startAt != nil else {
                throw RecallError.invalid(
                    "A repeating schedule needs startAt, which also sets the time of day.")
            }
            guard (1...10_000).contains(every) else {
                throw RecallError.invalid("'every' must be between 1 and 10000.")
            }
            guard weekdays.isEmpty || unit == .week else {
                throw RecallError.invalid("weekdays only apply when unit is 'week'.")
            }
        case .cron:
            guard let expression = cron else {
                throw RecallError.invalid("A cron schedule needs a cron expression.")
            }
            _ = try CronExpression(expression)
        case .trigger:
            guard let trigger else {
                throw RecallError.invalid("A trigger schedule needs a trigger.")
            }
            if trigger == .fileAppears || trigger == .fileChanges {
                guard let path else { throw RecallError.invalid("File triggers need a path.") }
                try requireAbsolute(path, "The watched path")
            }
            if trigger == .afterTask, (afterTaskID ?? "").isEmpty {
                throw RecallError.invalid("The afterTask trigger needs afterTaskID.")
            }
        }
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? .current
        return calendar
    }

    /// The first occurrence strictly after `date`, or nil when the schedule has none left.
    public func next(after date: Date) -> Date? {
        let candidate: Date?
        switch kind {
        case .trigger: return nil
        case .once: candidate = startAt.flatMap { $0 > date ? $0 : nil }
        case .cron:
            candidate = cron.flatMap { try? CronExpression($0) }?.next(
                after: max(date, startAt.map { $0.addingTimeInterval(-1) } ?? date),
                calendar: calendar)
        case .every: candidate = nextInterval(after: date)
        }
        guard let candidate, candidate.isStorable, candidate <= endAt ?? .distantFuture else {
            return nil
        }
        return candidate
    }

    private func nextInterval(after date: Date) -> Date? {
        guard let anchor = startAt, every > 0 else { return nil }
        if unit == .week, !weekdays.isEmpty { return nextWeekday(after: date, anchor: anchor) }
        if anchor > date { return anchor }

        if unit == .minute || unit == .hour {
            let step = Double(every) * (unit == .minute ? 60 : 3600)
            return anchor.addingTimeInterval(
                (floor(date.timeIntervalSince(anchor) / step) + 1) * step)
        }

        let calendar = calendar
        let component: Calendar.Component =
            switch unit {
            case .year: .year
            case .month: .month
            case .week: .weekOfYear
            default: .day
            }
        let elapsed =
            calendar.dateComponents([component], from: anchor, to: date).value(for: component) ?? 0
        // Start one step early: month arithmetic clamps (31 Jan + 1 month = 28 Feb), so the estimate can be one too high.
        var step = max(0, elapsed / every - 1)
        while let candidate = calendar.date(byAdding: component, value: step * every, to: anchor) {
            if candidate > date { return candidate }
            step += 1
        }
        return nil
    }

    private func nextWeekday(after date: Date, anchor: Date) -> Date? {
        let calendar = calendar
        let from = max(date, anchor.addingTimeInterval(-1))
        let time = calendar.dateComponents([.hour, .minute, .second], from: anchor)
        guard let anchorWeek = calendar.dateInterval(of: .weekOfYear, for: anchor)?.start else {
            return nil
        }
        let firstDay = calendar.startOfDay(for: from)
        for offset in 0...(7 * every + 7) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: firstDay),
                weekdays.contains(calendar.component(.weekday, from: day)),
                let week = calendar.dateInterval(of: .weekOfYear, for: day)?.start
            else { continue }
            let weeks = Int((week.timeIntervalSince(anchorWeek) / 604_800).rounded())
            guard weeks % every == 0,
                let candidate = calendar.date(
                    bySettingHour: time.hour ?? 0, minute: time.minute ?? 0,
                    second: time.second ?? 0, of: day), candidate > from
            else { continue }
            return candidate
        }
        return nil
    }

    /// Plain-English description, e.g. "Every 2 weeks on Mon, Fri at 09:00".
    public var summary: String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = TimeZone(identifier: timeZone) ?? .current
        var timeStyle = Date.FormatStyle(date: .omitted, time: .shortened)
        timeStyle.timeZone = style.timeZone
        switch kind {
        case .once: return startAt.map { "Once, \($0.formatted(style))" } ?? "Once"
        case .cron: return "Cron: \(cron ?? "")"
        case .every:
            let interval =
                every == 1 ? "Every \(unit.rawValue)" : "Every \(every) \(unit.rawValue)s"
            if unit == .minute || unit == .hour { return interval }
            let symbols = calendar.shortWeekdaySymbols
            let days =
                weekdays.isEmpty
                ? "" : " on " + weekdays.sorted().map { symbols[$0 - 1] }.joined(separator: ", ")
            return "\(interval)\(days)" + (startAt.map { " at \($0.formatted(timeStyle))" } ?? "")
        case .trigger:
            let name = path.map { ($0 as NSString).lastPathComponent } ?? ""
            switch trigger {
            case .login: return "At login"
            case .wake: return "When the Mac wakes"
            case .fileAppears: return "When \(name) appears"
            case .fileChanges: return "When \(name) changes"
            case .afterTask: return "After another task succeeds"
            case nil: return "No trigger"
            }
        }
    }
}

extension Date {
    /// SQLite dates are text with a four-digit year. A later date could be written but never read back, which would lock up every query that touches it.
    var isStorable: Bool { (-62_135_596_800..<253_402_214_400).contains(timeIntervalSince1970) }
}

/// Standard five-field cron: minute, hour, day of month, month, day of week. Supports `*`, lists, ranges, steps and three-letter names.
public struct CronExpression: Sendable {
    let minutes: Set<Int>, hours: Set<Int>, days: Set<Int>, months: Set<Int>, weekdays: Set<Int>
    let anyHour: Bool, anyDay: Bool, anyWeekday: Bool

    public init(_ expression: String) throws {
        let fields = expression.lowercased().split(separator: " ").map(String.init)
        guard fields.count == 5 else {
            throw RecallError.invalid(
                "Cron expressions have five fields: minute hour day month weekday.")
        }
        minutes = try Self.parse(fields[0], 0...59)
        hours = try Self.parse(fields[1], 0...23)
        days = try Self.parse(fields[2], 1...31)
        months = try Self.parse(
            fields[3], 1...12,
            names: [
                "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
            ], firstName: 1)
        weekdays = Set(
            try Self.parse(
                fields[4], 0...7, names: ["sun", "mon", "tue", "wed", "thu", "fri", "sat"],
                firstName: 0
            ).map { $0 % 7 })
        anyHour = fields[1].hasPrefix("*")
        anyDay = fields[2].hasPrefix("*")
        anyWeekday = fields[4].hasPrefix("*")
    }

    private static func parse(
        _ field: String, _ range: ClosedRange<Int>, names: [String] = [], firstName: Int = 0
    ) throws -> Set<Int> {
        func number(_ text: Substring) throws -> Int {
            if let index = names.firstIndex(of: String(text)) { return index + firstName }
            guard let value = Int(text), range.contains(value) else {
                throw RecallError.invalid("'\(text)' is not valid in the cron field '\(field)'.")
            }
            return value
        }
        var result = Set<Int>()
        for part in field.split(separator: ",", omittingEmptySubsequences: false) {
            let pieces = part.split(separator: "/", omittingEmptySubsequences: false)
            guard let base = pieces.first, pieces.count <= 2,
                let step = pieces.count == 2 ? Int(pieces[1]) : 1, step > 0
            else { throw RecallError.invalid("Invalid cron field '\(field)'.") }
            let bounds = base.split(separator: "-", omittingEmptySubsequences: false)
            let lower = base == "*" ? range.lowerBound : try number(bounds[0])
            let upper =
                base == "*"
                ? range.upperBound
                : bounds.count == 2
                    ? try number(bounds[1]) : pieces.count == 2 ? range.upperBound : lower
            guard bounds.count <= 2, lower <= upper else {
                throw RecallError.invalid("Invalid cron field '\(field)'.")
            }
            result.formUnion(stride(from: lower, through: upper, by: step))
        }
        return result
    }

    func next(after date: Date, calendar: Calendar) -> Date? {
        var day = calendar.startOfDay(for: date)
        // Nine years covers the longest possible gap, 29 February across a skipped century leap year.
        for _ in 0..<(366 * 9) {
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
            if matches(day, calendar),
                let found = times(on: day, until: nextDay, calendar).first(where: { $0 > date })
            {
                return found
            }
            day = calendar.startOfDay(for: nextDay)
        }
        return nil
    }

    private func matches(_ day: Date, _ calendar: Calendar) -> Bool {
        let c = calendar.dateComponents([.month, .day, .weekday], from: day)
        guard let month = c.month, let dayOfMonth = c.day, let weekday = c.weekday,
            months.contains(month)
        else { return false }
        let dayMatches = days.contains(dayOfMonth)
        let weekdayMatches = weekdays.contains(weekday - 1)
        // Cron rule: when both day fields are restricted, either one matching is enough.
        return anyDay || anyWeekday ? dayMatches && weekdayMatches : dayMatches || weekdayMatches
    }

    private func times(on day: Date, until end: Date, _ calendar: Calendar) -> [Date] {
        if anyHour {
            // Wildcard hours follow elapsed time, so an hourly job still runs in both copies of a repeated hour.
            return stride(
                from: day.timeIntervalSinceReferenceDate, to: end.timeIntervalSinceReferenceDate,
                by: 60
            ).map(Date.init(timeIntervalSinceReferenceDate:)).filter {
                let c = calendar.dateComponents([.hour, .minute], from: $0)
                return minutes.contains(c.minute ?? -1) && hours.contains(c.hour ?? -1)
            }
        }
        // Fixed hours run once a day: a time skipped by daylight saving moves forward, a repeated time uses the first copy.
        return hours.flatMap { hour in
            minutes.compactMap {
                calendar.date(bySettingHour: hour, minute: $0, second: 0, of: day)
            }
        }.sorted()
    }
}
