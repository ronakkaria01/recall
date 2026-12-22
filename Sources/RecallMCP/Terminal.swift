import Foundation
import RecallCore

/// The `recall` command: reminders from the terminal, without Claude or a network connection.
/// It can only add reminders and act on active tasks. Claude can use a terminal too, so nothing here may start, approve or bring back something that runs.
enum Terminal {
    static let usage = """
        recall Call the bank tomorrow at 10     add a reminder
        recall "Call the bank" in 10m           quotes keep the title exactly as written
        recall list                             show active tasks
        recall done bank                        finish a task, found by part of its title
        recall snooze bank 1h                   remind again later (also: tomorrow at 9)

        For repeating tasks, commands and scripts, use the Recall app or ask Claude Code.
        """

    static func main() {
        do {
            print(try run(Array(CommandLine.arguments.dropFirst()), store: try Store.open()))
        } catch {
            FileHandle.standardError.write(Data("recall: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run(
        _ arguments: [String], store: @autoclosure () throws -> Store, now: Date = Date()
    ) throws -> String {
        guard let first = arguments.first, !["help", "--help", "-h"].contains(first) else {
            return usage
        }
        guard !first.hasPrefix("-") else {
            throw RecallError.invalid("Unknown option \(first).\n\n\(usage)")
        }
        let store = try store()
        let rest = Array(arguments.dropFirst())
        switch first {
        case "list" where rest.isEmpty: return try list(store, now)
        case "done" where !rest.isEmpty:
            let task = try store.complete(try find(rest.joined(separator: " "), store).id, now: now)
            return "Done: \(clean(task.title))"
                + (task.status == .active
                    ? task.dueAt.map { ". Next: \($0.friendly(now: now))" } ?? "" : "")
        case "snooze" where !rest.isEmpty:
            let (words, date) = when(rest, now, allowsBareDuration: true)
            let task = try store.snooze(
                try find(words, store).id,
                until: try date
                    ?? now.addingTimeInterval(Double(store.settings().defaultSnoozeMinutes) * 60),
                by: .user, now: now)
            return
                "Snoozed: \(clean(task.title)), until \(task.snoozedUntil?.friendly(now: now) ?? "later")"
        default:
            let (title, date) = when(arguments, now)
            guard let date else {
                throw RecallError.invalid(
                    "When? Add a time, for example: recall \(clean(title)) tomorrow at 10")
            }
            let task = try store.create(
                RecallTask(title: title, schedule: .once(date)), by: .user, now: now)
            return "Reminder set: \(clean(task.title)), \(date.friendly(now: now))"
                + (try store.status(now: now).warning.map { "\nWarning: \($0)" } ?? "")
        }
    }

    /// Splits the words into a title and a time. A quoted title followed by nothing but a time is kept exactly as written, even if it contains a date itself.
    private static func when(_ words: [String], _ now: Date, allowsBareDuration: Bool = false) -> (
        title: String, date: Date?
    ) {
        if words.count > 1, words[0].contains(" ") {
            let rest = PlainText.reminder(
                from: words.dropFirst().joined(separator: " "), now: now,
                allowsBareDuration: allowsBareDuration)
            if rest.date != nil, rest.title.isEmpty { return (words[0], rest.date) }
        }
        return PlainText.reminder(
            from: words.joined(separator: " "), now: now, allowsBareDuration: allowsBareDuration)
    }

    private static func find(_ words: String, _ store: Store) throws -> RecallTask {
        let active = try store.tasks().filter { $0.status == .active }
        let exact = active.filter { $0.title.caseInsensitiveCompare(words) == .orderedSame }
        let matches =
            exact.isEmpty
            ? active.filter { $0.title.localizedCaseInsensitiveContains(words) } : exact
        guard let match = matches.first else {
            throw RecallError.invalid("No active task matches '\(words)'. See: recall list")
        }
        guard matches.count == 1 else {
            throw RecallError.invalid(
                "Several tasks match '\(words)'. Use more of the title:\n"
                    + matches.map { "  \(clean($0.title))" }.joined(separator: "\n"))
        }
        return match
    }

    private static func list(_ store: Store, _ now: Date) throws -> String {
        let tasks = try store.tasks().filter { $0.status == .active }
        guard !tasks.isEmpty else { return "Nothing scheduled." }
        return tasks.map { task in
            let due =
                task.isOverdue(at: now)
                ? "overdue, was due \((task.awaitingSince ?? task.dueAt ?? now).friendly(now: now))"
                : task.dueAt?.friendly(now: now)
            return "\(clean(task.title))\n    "
                + [
                    due, task.schedule.isRecurring ? task.schedule.summary : nil,
                    task.needsApproval ? "needs your approval in the app" : nil,
                    due == nil && !task.schedule.isRecurring ? "no next run" : nil,
                ].compactMap { $0 }.joined(separator: " · ")
        }.joined(separator: "\n")
    }

    /// Titles can come from anywhere, and a terminal obeys control characters it is asked to print.
    private static func clean(_ text: String) -> String {
        String(
            String.UnicodeScalarView(
                text.unicodeScalars.filter {
                    $0.properties.generalCategory != .control
                        && $0.properties.generalCategory != .format
                }))
    }
}
