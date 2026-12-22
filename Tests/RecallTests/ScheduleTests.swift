import Foundation
import Testing

@testable import RecallCore

@Suite struct ScheduleTests {
    func every(
        _ count: Int, _ unit: ScheduleUnit, from start: String, weekdays: [Int] = [],
        zone: String = "Europe/London", until end: String? = nil
    ) -> Schedule {
        Schedule(
            kind: .every, startAt: date(start, zone), every: count, unit: unit, weekdays: weekdays,
            timeZone: zone, endAt: end.map { date($0, zone) })
    }

    @Test func onceRunsOnlyInTheFuture() {
        let schedule = Schedule.once(date("2026-03-02 10:00"))
        #expect(schedule.next(after: date("2026-03-02 09:59")) == date("2026-03-02 10:00"))
        #expect(schedule.next(after: date("2026-03-02 10:00")) == nil)
    }

    @Test func minuteAndHourIntervalsStayOnTheirGrid() {
        #expect(
            every(15, .minute, from: "2026-03-02 09:00").next(after: date("2026-03-02 09:16"))
                == date("2026-03-02 09:30"))
        #expect(
            every(6, .hour, from: "2026-03-02 01:00").next(after: date("2026-03-02 13:00"))
                == date("2026-03-02 19:00"))
    }

    @Test func startInTheFutureIsTheFirstRun() {
        #expect(
            every(3, .day, from: "2026-03-10 09:00").next(after: date("2026-03-02 09:00"))
                == date("2026-03-10 09:00"))
        #expect(
            every(3, .day, from: "2026-03-10 09:00").next(after: date("2026-03-10 09:00"))
                == date("2026-03-13 09:00"))
    }

    @Test func monthEndDoesNotDrift() {
        let schedule = every(1, .month, from: "2026-01-31 09:00")
        #expect(schedule.next(after: date("2026-01-31 09:00")) == date("2026-02-28 09:00"))
        #expect(schedule.next(after: date("2026-02-28 09:00")) == date("2026-03-31 09:00"))
        #expect(schedule.next(after: date("2026-03-31 09:00")) == date("2026-04-30 09:00"))
    }

    @Test func leapDayYearly() {
        let schedule = every(1, .year, from: "2024-02-29 09:00")
        #expect(schedule.next(after: date("2026-03-01 00:00")) == date("2027-02-28 09:00"))
        #expect(schedule.next(after: date("2027-03-01 00:00")) == date("2028-02-29 09:00"))
    }

    @Test func selectedWeekdaysAndAlternateWeeks() {
        // 2 March 2026 is a Monday.
        let weekly = every(1, .week, from: "2026-03-02 09:00", weekdays: [2, 6])
        #expect(weekly.next(after: date("2026-03-02 09:00")) == date("2026-03-06 09:00"))
        #expect(weekly.next(after: date("2026-03-06 09:00")) == date("2026-03-09 09:00"))
        let alternate = every(2, .week, from: "2026-03-02 09:00", weekdays: [2])
        #expect(alternate.next(after: date("2026-03-02 09:00")) == date("2026-03-16 09:00"))
        #expect(alternate.next(after: date("2026-03-10 09:00")) == date("2026-03-16 09:00"))
    }

    @Test func dailyKeepsWallClockTimeAcrossDaylightSaving() {
        // UK clocks go forward on 29 March 2026 and back on 25 October 2026.
        let schedule = every(1, .day, from: "2026-03-28 09:00")
        #expect(schedule.next(after: date("2026-03-28 09:00")) == date("2026-03-29 09:00"))
        #expect(date("2026-03-29 09:00").timeIntervalSince(date("2026-03-28 09:00")) == 23 * 3600)
        #expect(schedule.next(after: date("2026-10-24 09:00")) == date("2026-10-25 09:00"))
    }

    @Test func aTimeSkippedByDaylightSavingStillRunsOnceThatDay() throws {
        let schedule = every(1, .day, from: "2026-03-28 01:30")
        let gap = try #require(schedule.next(after: date("2026-03-28 01:30")))
        #expect(gap >= date("2026-03-29 02:00") && gap <= date("2026-03-29 02:30"))
        #expect(schedule.next(after: gap) == date("2026-03-30 01:30"))
    }

    @Test func usesItsOwnTimeZone() {
        let schedule = every(1, .day, from: "2026-03-02 09:00", zone: "America/New_York")
        #expect(
            schedule.next(after: date("2026-03-02 15:00", "Europe/London"))
                == date("2026-03-03 14:00", "Europe/London"))
    }

    @Test func stopsAtItsEnd() {
        let schedule = every(1, .day, from: "2026-03-02 09:00", until: "2026-03-03 09:00")
        #expect(schedule.next(after: date("2026-03-02 09:00")) == date("2026-03-03 09:00"))
        #expect(schedule.next(after: date("2026-03-03 09:00")) == nil)
    }

    @Test(arguments: [
        ("0 2 * * 0", "2026-03-02 09:00", "2026-03-08 02:00"),
        ("*/15 9-17 * * mon-fri", "2026-03-06 17:45", "2026-03-09 09:00"),
        ("30 8 1,15 * *", "2026-03-02 09:00", "2026-03-15 08:30"),
        ("0 0 29 2 *", "2026-03-02 09:00", "2028-02-29 00:00"),
        ("0 9 13 * 5", "2026-03-02 09:00", "2026-03-06 09:00"),
        ("0 12 * jan sun", "2026-03-02 09:00", "2027-01-03 12:00"),
        ("5 * * * *", "2026-03-02 09:05", "2026-03-02 10:05"),
        ("0 9 * * 7", "2026-03-02 09:00", "2026-03-08 09:00"),
    ]) func cron(_ expression: String, _ after: String, _ expected: String) {
        #expect(
            Schedule(kind: .cron, cron: expression, timeZone: "Europe/London").next(
                after: date(after)) == date(expected))
    }

    @Test func cronFixedTimeRunsOnceWhenClocksGoBack() throws {
        let schedule = Schedule(kind: .cron, cron: "30 1 * * *", timeZone: "Europe/London")
        let first = try #require(schedule.next(after: date("2026-10-25 00:00")))
        #expect(schedule.next(after: first) == date("2026-10-26 01:30"))
    }

    @Test(arguments: [
        "", "* * * *", "60 * * * *", "* 24 * * *", "a * * * *", "*/0 * * * *", "5-1 * * * *",
        "1,,2 * * * *", "1/2/3 * * * *", "- * * * *",
    ]) func badCronIsRejected(_ expression: String) {
        #expect(throws: RecallError.self) { try CronExpression(expression) }
    }

    @Test func impossibleCronEndsInsteadOfHanging() {
        #expect(
            Schedule(kind: .cron, cron: "0 0 31 2 *").next(after: date("2026-03-02 09:00")) == nil)
    }

    @Test func validation() {
        #expect(throws: RecallError.self) { try Schedule(kind: .once).validate() }
        #expect(throws: RecallError.self) {
            try every(0, .day, from: "2026-03-02 09:00").validate()
        }
        #expect(throws: RecallError.self) {
            try every(1, .week, from: "2026-03-02 09:00", weekdays: [8]).validate()
        }
        #expect(throws: RecallError.self) {
            try Schedule(kind: .trigger, trigger: .fileAppears).validate()
        }
        #expect(throws: RecallError.self) {
            try Schedule(kind: .once, startAt: Date(), timeZone: "Mars/Base").validate()
        }
    }
}
