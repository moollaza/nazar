import XCTest
@testable import StatusMonitor

final class IncidentTimestampTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Chicago")!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testDayAddsTheYearOnlyWhenItIsAnother() {
        let now = date(2026, 12, 23, 9, 0)
        XCTAssertEqual(incidentDay(date(2026, 9, 15, 10, 27), now: now, calendar: calendar, locale: locale), "Sep 15")
        XCTAssertEqual(incidentDay(date(2025, 9, 15, 10, 27), now: now, calendar: calendar, locale: locale), "Sep 15, 2025")
    }

    func testTodayShowsClockTimeAndElapsed() {
        let now = date(2026, 10, 22, 9, 30)
        let text = incidentTimestamp(date(2026, 10, 22, 9, 20), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(text.contains("9:20"), text)
        XCTAssertFalse(text.contains("Oct"), text)
        XCTAssertTrue(text.hasSuffix("(10 min ago)"), text)
    }

    func testEarlierDayAddsDate() {
        let now = date(2026, 10, 22, 9, 30)
        let text = incidentTimestamp(date(2026, 10, 20, 14, 5), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(text.contains("Oct 20"), text)
        XCTAssertTrue(text.contains("2:05"), text)
        XCTAssertFalse(text.contains("2026"), text)
        XCTAssertTrue(text.hasSuffix("(1d ago)"), text)
    }

    func testEarlierYearAddsYear() {
        let now = date(2026, 1, 2, 9, 0)
        let text = incidentTimestamp(date(2025, 12, 30, 23, 15), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(text.contains("Dec 30"), text)
        XCTAssertTrue(text.contains("2025"), text)
        XCTAssertTrue(text.contains("11:15"), text)

        let short = incidentTimestamp(date(2025, 12, 30, 23, 15), now: now, showsElapsed: false, calendar: calendar, locale: locale)
        XCTAssertTrue(text.hasPrefix(short), short)
        XCTAssertFalse(short.contains("("), short)
    }

    func testPlannedStartHasNoElapsedTime() {
        let now = date(2026, 10, 22, 9, 30)
        let text = incidentTimestamp(date(2026, 10, 29, 9, 0), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(text.contains("Oct 29"), text)
        XCTAssertFalse(text.contains("("), text)
        let skewed = incidentTimestamp(now.addingTimeInterval(20), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(skewed.hasSuffix("(just now)"), skewed)
    }

    func testUsesCalendarTimeZoneForDayBoundary() {
        // 00:30 in Chicago is 06:30 UTC: still "today" in the user's zone.
        let now = date(2026, 10, 22, 0, 30)
        let text = incidentTimestamp(date(2026, 10, 22, 0, 10), now: now, calendar: calendar, locale: locale)
        XCTAssertTrue(text.contains("12:10"), text)
        XCTAssertFalse(text.contains("Oct"), text)
    }
}
