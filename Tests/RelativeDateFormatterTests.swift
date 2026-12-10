// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import Shatl

final class RelativeDateFormatterTests: XCTestCase {
    func testCalendarDayBoundaryRatherThanElapsedTwentyFourHours() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 23)))
        let next = try XCTUnwrap(calendar.date(byAdding: .hour, value: 2, to: date))
        XCTAssertEqual(RelativeDateFormatter.daysAgo(date, now: next, calendar: calendar), 1)
        XCTAssertEqual(RelativeDateFormatter.daysAgo(date, now: date, calendar: calendar), 0)
        let two = try XCTUnwrap(calendar.date(byAdding: .day, value: 2, to: date))
        XCTAssertEqual(RelativeDateFormatter.daysAgo(date, now: two, calendar: calendar), 2)
    }
}
