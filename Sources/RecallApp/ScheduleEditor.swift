import RecallCore
import SwiftUI

struct ScheduleEditor: View {
    @Environment(AppModel.self) private var model
    @Binding var schedule: Schedule
    let taskID: String
    @State private var preview: [Date] = []

    var body: some View {
        Picker(
            "When",
            selection: Binding {
                schedule.kind
            } set: {
                change(to: $0)
            }
        ) {
            Text("Once").tag(ScheduleKind.once)
            Text("Repeat").tag(ScheduleKind.every)
            Text("On an event").tag(ScheduleKind.trigger)
            Text("Cron").tag(ScheduleKind.cron)
        }
        .pickerStyle(.segmented)

        switch schedule.kind {
        case .once: datePicker("Date and time", $schedule.startAt)
        case .every: interval
        case .cron: cron
        case .trigger: trigger
        }
        if schedule.kind != .trigger, schedule.timeZone != TimeZone.current.identifier {
            LabeledContent("Time zone") {
                HStack {
                    Text(schedule.timeZone)
                    Button("Use \(TimeZone.current.identifier)") {
                        schedule.timeZone = TimeZone.current.identifier
                    }
                }
            }
        }
        if schedule.kind != .trigger {
            LabeledContent(schedule.kind == .once ? "Runs" : "Next runs") {
                VStack(alignment: .trailing) {
                    if preview.isEmpty {
                        Text(problem ?? "None in the future").foregroundStyle(.orange)
                    }
                    ForEach(preview, id: \.self) { Text($0.friendly(now: model.now)) }
                }
            }
            .task(id: schedule) {
                let schedule = schedule
                // Off the main thread: a sparse cron expression can mean searching years of dates.
                preview = await Task.detached {
                    guard (try? schedule.validate()) != nil else { return [] }
                    return (0..<(schedule.kind == .once ? 1 : 3)).reduce(into: [Date]()) {
                        dates, _ in
                        if let next = schedule.next(after: dates.last ?? Date()) {
                            dates.append(next)
                        }
                    }
                }.value
            }
        }
    }

    private var problem: String? {
        do { try schedule.validate() } catch { return error.localizedDescription }
        return nil
    }

    private func change(to kind: ScheduleKind) {
        schedule.kind = kind
        switch kind {
        case .once, .every: schedule.startAt = schedule.startAt ?? Snooze.tomorrow.date()
        case .cron:
            schedule.startAt = nil
            schedule.cron = schedule.cron ?? "0 9 * * 1-5"
        case .trigger: schedule.trigger = schedule.trigger ?? .login
        }
    }

    @ViewBuilder private var interval: some View {
        LabeledContent("Every") {
            HStack(spacing: 6) {
                TextField("Every", value: $schedule.every, format: .number).labelsHidden()
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Picker("Unit", selection: $schedule.unit) {
                    ForEach(ScheduleUnit.allCases, id: \.self) {
                        Text(schedule.every == 1 ? $0.rawValue : "\($0.rawValue)s")
                    }
                }.labelsHidden().fixedSize()
            }
        }
        if schedule.unit == .week {
            LabeledContent("On") {
                HStack(spacing: 4) {
                    let calendar = Calendar.current
                    ForEach(0..<7, id: \.self) { offset in
                        let day = (calendar.firstWeekday - 1 + offset) % 7 + 1
                        Toggle(
                            calendar.shortWeekdaySymbols[day - 1],
                            isOn: Binding {
                                schedule.weekdays.contains(day)
                            } set: {
                                schedule.weekdays =
                                    $0
                                    ? (schedule.weekdays + [day]).sorted()
                                    : schedule.weekdays.filter { $0 != day }
                            }
                        )
                        .toggleStyle(.button).controlSize(.small).accessibilityLabel(
                            calendar.weekdaySymbols[day - 1])
                    }
                }
            }
        }
        datePicker("Starting", $schedule.startAt)
        end
    }

    @ViewBuilder private var cron: some View {
        LabeledContent("Expression") {
            TextField("Expression", text: $schedule.cron.orEmpty, prompt: Text("0 9 * * 1-5"))
                .labelsHidden().font(.body.monospaced())
        }
        Text(
            "Minute, hour, day of month, month, weekday. For example, 0 9 * * 1-5 is 09:00 on weekdays."
        ).font(.callout).foregroundStyle(.secondary)
        if schedule.startAt != nil { datePicker("Not before", $schedule.startAt) }
        end
    }

    @ViewBuilder private var end: some View {
        Toggle(
            "Stop on a date",
            isOn: Binding {
                schedule.endAt != nil
            } set: {
                schedule.endAt =
                    $0
                    ? Calendar.current.date(
                        byAdding: .month, value: 1, to: schedule.startAt ?? Date()) : nil
            })
        if schedule.endAt != nil { datePicker("Last run no later than", $schedule.endAt) }
    }

    @ViewBuilder private var trigger: some View {
        Picker(
            "Run when",
            selection: Binding {
                schedule.trigger ?? .login
            } set: {
                schedule.trigger = $0
            }
        ) { ForEach(Trigger.allCases, id: \.self) { Text($0.label) } }
        switch schedule.trigger {
        case .fileAppears, .fileChanges:
            PathField(title: "File or folder", path: $schedule.path.orEmpty, folders: true)
        case .afterTask:
            Picker("Task", selection: $schedule.afterTaskID) {
                Text("Choose a task").tag(String?.none)
                ForEach(
                    model.tasks.filter {
                        $0.id != taskID
                            && ($0.status != .completed || $0.id == schedule.afterTaskID)
                    }
                ) { Text($0.title).tag(String?.some($0.id)) }
            }
        default: EmptyView()
        }
    }

    /// Dates are edited in the schedule's own time zone, which is the one its times are kept in.
    private func datePicker(_ title: String, _ date: Binding<Date?>) -> some View {
        var calendar = Calendar.current
        calendar.timeZone = TimeZone(identifier: schedule.timeZone) ?? .current
        return DatePicker(
            title,
            selection: Binding {
                date.wrappedValue ?? Date()
            } set: {
                date.wrappedValue = $0
            }
        ).environment(\.calendar, calendar).environment(\.timeZone, calendar.timeZone)
    }
}

extension Schedule {
    /// Drops leftovers from kinds the user tried and left. An untouched schedule stays identical, because a changed one starts afresh.
    func tidied(from original: Schedule) -> Schedule {
        if self == original { return self }
        switch kind {
        case .once: return Schedule(kind: .once, startAt: startAt, timeZone: timeZone)
        case .every:
            return Schedule(
                kind: .every, startAt: startAt, every: every, unit: unit,
                weekdays: unit == .week ? weekdays : [], timeZone: timeZone, endAt: endAt)
        case .cron:
            return Schedule(
                kind: .cron, startAt: startAt, cron: cron?.trimmingCharacters(in: .whitespaces),
                timeZone: timeZone, endAt: endAt)
        case .trigger:
            return Schedule(
                kind: .trigger, timeZone: timeZone, trigger: trigger,
                path: trigger == .fileAppears || trigger == .fileChanges ? path : nil,
                afterTaskID: trigger == .afterTask ? afterTaskID : nil)
        }
    }
}
