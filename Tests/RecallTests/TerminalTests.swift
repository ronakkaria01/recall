import Foundation
import Testing

@testable import RecallCore
@testable import RecallMCP

@Suite struct TerminalTests {
    let store: Store
    let now = Calendar.current.date(from: DateComponents(year: 2030, month: 3, day: 5, hour: 9))!

    init() throws { store = try temporaryStore() }

    func recall(_ arguments: String...) throws -> String {
        try Terminal.run(arguments, store: store, now: now)
    }
    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        Calendar.current.date(
            from: DateComponents(year: 2030, month: 3, day: day, hour: hour, minute: minute))!
    }

    @Test func addsRemindersInPlainWords() throws {
        _ = try recall("Call", "the", "bank", "in", "10m")
        _ = try recall("Prepare Monday meeting notes", "in", "2", "hours")
        _ = try recall("remind me to water the plants in 3 days")
        let tasks = try store.tasks()
        #expect(
            tasks.map(\.title) == [
                "Call the bank", "Prepare Monday meeting notes", "Water the plants",
            ])
        #expect(tasks.map(\.nextRunAt) == [at(5, 9, 10), at(5, 11), at(8, 9)])
        #expect(tasks.allSatisfy { $0.type == .reminder && $0.createdBy == .user })
        #expect(throws: RecallError.self, "it asks instead of guessing a time") {
            try recall("Buy", "milk")
        }
        #expect(throws: RecallError.self) { try recall("--force") }
    }

    @Test func understandsOrdinaryDates() throws {
        let (title, date) = PlainText.reminder(from: "Remind me to call the bank tomorrow at 10:00")
        let found = try #require(date)
        #expect(
            title == "Call the bank" && Calendar.current.isDateInTomorrow(found)
                && Calendar.current.component(.hour, from: found) == 10)
        #expect(
            PlainText.reminder(from: "water the plants").title == "Water the plants"
                && PlainText.reminder(from: "water the plants").date == nil)
    }

    @Test func timeLeftIsRoundedToTheNearestUnit() {
        for (minutes, number) in [
            (119.0, "2"), (91, "2"), (89, "1"), (-119, "2"), (2.6, "3"), (23.9 * 60, "24"),
            (47.0 * 60, "2"),
        ] {
            let text = now.addingTimeInterval(minutes * 60).relative(to: now)
            #expect(text.filter(\.isNumber) == number, "\(minutes) minutes became \(text)")
        }
    }

    @Test func listsFinishesAndSnoozes() throws {
        #expect(try recall("list") == "Nothing scheduled.")
        _ = try recall("Call the bank in 10m")
        _ = try recall("Call mum in 2h")
        #expect(try recall("list").contains("Call the bank"))
        #expect(throws: RecallError.self, "two tasks match") { try recall("done", "call") }
        _ = try recall("snooze", "bank", "1h")
        #expect(try store.tasks().first { $0.title == "Call the bank" }?.snoozedUntil == at(5, 10))
        _ = try recall("snooze", "Call mum")
        #expect(
            try store.tasks().first { $0.title == "Call mum" }?.snoozedUntil == at(5, 10),
            "the default snooze")
        #expect(try recall("done", "BANK").hasPrefix("Done: Call the bank"))
        #expect(
            throws: RecallError.self,
            "finished tasks are out of reach, so nothing approved can be brought back"
        ) { try recall("snooze", "bank", "1m") }
    }

    @Test func printsNoControlCharacters() throws {
        try store.create(
            RecallTask(
                title: "Evil\u{1B}[2J\nname\u{202E}", schedule: .once(now.addingTimeInterval(60))),
            by: .claude, now: now)
        #expect(try recall("list").hasPrefix("Evil[2Jname\n"))
    }
}
