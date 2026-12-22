import RecallCore
import SwiftUI

extension TaskType {
    var label: String {
        switch self {
        case .reminder: "Reminder"
        case .command: "Command"
        case .script: "Script"
        case .ai: "AI task"
        case .openApp: "Open an app"
        case .openURL: "Open a web address"
        case .file: "File operation"
        }
    }

    var symbol: String {
        switch self {
        case .reminder: "bell"
        case .command: "terminal"
        case .script: "scroll"
        case .ai: "sparkles"
        case .openApp: "macwindow"
        case .openURL: "link"
        case .file: "folder"
        }
    }
}

extension ExecutionStatus {
    var label: String {
        switch self {
        case .queued: "Queued"
        case .awaitingConfirmation: "Waiting for you"
        case .running: "Running"
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .timedOut: "Timed out"
        case .cancelled: "Stopped"
        case .interrupted: "Interrupted"
        case .skipped: "Skipped"
        case .missed: "Missed"
        }
    }

    var symbol: String {
        switch self {
        case .queued: "clock"
        case .awaitingConfirmation: "hand.raised"
        case .running: "play.circle"
        case .succeeded: "checkmark.circle"
        case .failed, .interrupted: "xmark.circle"
        case .timedOut: "clock.badge.exclamationmark"
        case .cancelled: "stop.circle"
        case .skipped: "forward.circle"
        case .missed: "moon.zzz"
        }
    }

    var colour: Color {
        switch self {
        case .succeeded: .green
        case .failed, .timedOut, .interrupted: .red
        case .awaitingConfirmation, .missed: .orange
        case .running: .accentColor
        default: .secondary
        }
    }
}

extension MissedPolicy {
    var label: String {
        switch self {
        case .run: "Run it as soon as possible"
        case .skip: "Skip it"
        case .notify: "Notify me, do not run it"
        case .ask: "Ask me before running it"
        case .withinWindow: "Run it if it is only slightly late"
        }
    }
}

extension TaskOptions {
    var missedLabel: String {
        missedPolicy == .withinWindow
            ? "Run it if less than \(durationText(Double(missedWindowMinutes) * 60)) late"
            : missedPolicy.label
    }
}

extension AIAccess {
    var label: String {
        switch self {
        case .readOnly: "Read files only"
        case .editFiles: "Read, create and edit files"
        case .custom: "Only the tools listed"
        }
    }
}

extension FileOperation {
    var label: String {
        switch self {
        case .copy: "Copy"
        case .move: "Move"
        case .trash: "Move to Trash"
        case .createFolder: "Create folder"
        case .reveal: "Show in Finder"
        }
    }

    var needsDestination: Bool { self == .copy || self == .move }
}

extension Interpreter {
    var label: String { self == .executable ? "Run the file itself" : rawValue }
}

extension Trigger {
    var label: String {
        switch self {
        case .login: "I log in"
        case .wake: "The Mac wakes"
        case .fileAppears: "A file appears"
        case .fileChanges: "A file changes"
        case .afterTask: "Another task succeeds"
        }
    }
}

extension Actor {
    var label: String { self == .claude ? "Claude" : "You" }
}

extension Execution {
    var statusLabel: String {
        taskType == .reminder && status == .succeeded ? "Shown" : status.label
    }

    var askedByClaude: Bool { trigger == "manual" && requestedBy == .claude }

    var triggerLabel: String {
        switch trigger {
        case "schedule": "On schedule"
        case "snooze": "After a snooze"
        case "followUp": "Follow-up"
        case "manual": requestedBy == .claude ? "Run by Claude" : "Run by you"
        default:
            Trigger(rawValue: trigger).map {
                "When \($0.label.prefix(1).lowercased())\($0.label.dropFirst())"
                    .replacingOccurrences(of: "When i ", with: "When I ")
            } ?? trigger
        }
    }
}

/// Coloured status text that turns plain on a selected row, where the colour would vanish into the highlight.
struct RowColour: ViewModifier {
    @Environment(\.backgroundProminence) private var prominence
    let colour: Color

    func body(content: Content) -> some View {
        content.foregroundStyle(
            prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(colour))
    }
}

extension View {
    func rowColour(_ colour: Color) -> some View { modifier(RowColour(colour: colour)) }

    /// Behind values and output that are shown exactly as they are.
    func greyBox() -> some View { background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6)) }

    /// Around a question that waits for the user.
    func questionBox() -> some View {
        padding(14).background(.orange.opacity(0.08), in: .rect(cornerRadius: 10)).overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(.orange.opacity(0.35))
        }
    }
}

/// "45 seconds", "10 minutes", "1 hour, 30 minutes".
func durationText(_ seconds: TimeInterval) -> String {
    seconds < 1
        ? "Under a second"
        : Duration.seconds(min(seconds, 1e9).rounded()).formatted(
            .units(allowed: [.days, .hours, .minutes, .seconds], width: .wide))
}

extension String {
    var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}

extension Date {
    /// A sensible first suggestion for a new task.
    static var nextFullHour: Date {
        Calendar.current.nextDate(
            after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime)
            ?? Date().addingTimeInterval(3600)
    }
}
