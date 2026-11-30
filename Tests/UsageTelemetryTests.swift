// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class UsageTelemetryTests: XCTestCase {
    func testISOWeekIdentifierUsesWeekYear() throws {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = try XCTUnwrap(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(
                    timeZone: TimeZone(secondsFromGMT: 0),
                    year: 2021,
                    month: 1,
                    day: 1
                )
            )
        )

        XCTAssertEqual(UsageTelemetryWeek.identifier(for: date, calendar: calendar), "2020-W53")
    }

    func testDisabledTelemetryDoesNotCreateStateOrPayload() throws {
        let bundle = try makeTelemetryBundle()
        let result = try bundle.coordinator.recordLaunchIfEnabled(
            isEnabled: false,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )

        XCTAssertNil(result)
        XCTAssertNil(try bundle.store.loadState())
        XCTAssertNil(try bundle.store.readInspectablePayload())
    }

    func testRecordLaunchCreatesStateAndInspectablePayload() throws {
        let bundle = try makeTelemetryBundle()
        let payload = try bundle.coordinator.recordLaunchIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )

        XCTAssertEqual(
            payload,
            UsageTelemetryPayload(
                installID: "fixed-install-id",
                week: "2026-W22",
                launchCount: 1,
                locale: "ru",
                appVersion: "1.0"
            )
        )
        XCTAssertEqual(try bundle.store.loadState()?.anonymousInstallID, "fixed-install-id")
        XCTAssertEqual(try bundle.store.loadState()?.launchCount, 1)
        XCTAssertEqual(try bundle.store.readInspectablePayload(), payload)
    }

    func testDeletedInspectablePayloadIsRecreatedWithoutChangingInstallID() throws {
        let bundle = try makeTelemetryBundle()
        _ = try bundle.coordinator.recordLaunchIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )
        try bundle.store.deleteInspectablePayload()

        let payloadURL = try XCTUnwrap(
            try bundle.coordinator.ensureInspectablePayloadIfAvailable(
                isEnabled: true,
                localeIdentifier: "ru",
                appVersion: "1.0"
            )
        )

        XCTAssertEqual(payloadURL, bundle.store.payloadURL)
        let recreatedPayload = try XCTUnwrap(try bundle.store.readInspectablePayload())
        XCTAssertEqual(recreatedPayload.installID, "fixed-install-id")
        XCTAssertEqual(recreatedPayload.launchCount, 1)
    }

    func testOptOutDeletesActiveStateAndInspectablePayload() throws {
        let bundle = try makeTelemetryBundle()
        _ = try bundle.coordinator.setStatisticsEnabled(
            true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )

        _ = try bundle.coordinator.setStatisticsEnabled(
            false,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )

        XCTAssertNil(try bundle.store.loadState())
        XCTAssertNil(try bundle.store.readInspectablePayload())
    }

    func testNewWeekKeepsInstallIDAndResetsLaunchCount() throws {
        var currentDate = try date(year: 2026, month: 5, day: 29)
        let bundle = try makeTelemetryBundle(now: { currentDate })

        _ = try bundle.coordinator.recordLaunchIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )
        _ = try bundle.coordinator.recordLaunchIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )

        currentDate = try date(year: 2026, month: 6, day: 8)
        let nextWeekPayload = try bundle.coordinator.recordLaunchIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )

        XCTAssertEqual(nextWeekPayload?.installID, "fixed-install-id")
        XCTAssertEqual(nextWeekPayload?.week, "2026-W24")
        XCTAssertEqual(nextWeekPayload?.launchCount, 1)
    }

    func testCurrentWeekPayloadRollsOverWithoutCountingALaunch() throws {
        var currentDate = try date(year: 2026, month: 6, day: 3)
        let bundle = try makeTelemetryBundle(now: { currentDate })
        for _ in 0..<2 {
            _ = try bundle.coordinator.recordLaunchIfEnabled(
                isEnabled: true,
                localeIdentifier: "ru",
                appVersion: "1.0"
            )
        }

        let sameWeekPayload = try bundle.coordinator.currentWeekPayloadIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )
        XCTAssertEqual(sameWeekPayload?.week, "2026-W23")
        XCTAssertEqual(sameWeekPayload?.launchCount, 2)
        XCTAssertEqual(try bundle.store.loadState()?.launchCount, 2)

        currentDate = try date(year: 2026, month: 6, day: 10)
        let nextWeekPayload = try bundle.coordinator.currentWeekPayloadIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )
        XCTAssertEqual(
            nextWeekPayload,
            UsageTelemetryPayload(
                installID: "fixed-install-id",
                week: "2026-W24",
                launchCount: 0,
                locale: "ru",
                appVersion: "1.0"
            )
        )
        XCTAssertEqual(try bundle.store.readInspectablePayload(), nextWeekPayload)

        let launchPayload = try bundle.coordinator.recordLaunchIfEnabled(
            isEnabled: true,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )
        XCTAssertEqual(launchPayload?.week, "2026-W24")
        XCTAssertEqual(launchPayload?.launchCount, 1)
    }

    func testCurrentWeekPayloadIsNilWhenTelemetryIsDisabled() throws {
        let bundle = try makeTelemetryBundle()

        let payload = try bundle.coordinator.currentWeekPayloadIfEnabled(
            isEnabled: false,
            localeIdentifier: "ru",
            appVersion: "1.0"
        )

        XCTAssertNil(payload)
        XCTAssertNil(try bundle.store.loadState())
    }

    func testSendStatusKeepsLastSentDateWhenTelemetryIsDisabled() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try date(year: 2026, month: 5, day: 29)
        let lastSentAt = try date(year: 2026, month: 5, day: 26)

        let status = UsageTelemetrySendStatusFormatter.status(
            lastSentAt: lastSentAt,
            isEnabled: false,
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(status, .sentEarlier(age: .days(3), date: lastSentAt, showsYear: false, isEnabled: false))
    }

    /// Days up to a week, then weeks, months (half a year on its own), a
    /// year, a year and a half, years; always rounded down, months by the
    /// calendar.
    func testReportAgeTakesTheLargestWholeUnit() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try date(year: 2026, month: 11, day: 1)
        let cases: [((Int, Int, Int), UsageTelemetryReportAge)] = [
            ((2026, 10, 29), .days(3)),
            ((2026, 10, 26), .days(6)),
            ((2026, 10, 25), .weeks(1)),
            ((2026, 10, 18), .weeks(2)),
            ((2026, 10, 2), .weeks(3)),
            ((2026, 10, 1), .months(1)),
            ((2026, 9, 28), .months(1)),
            ((2026, 6, 1), .months(5)),
            ((2026, 5, 1), .halfYear),
            ((2026, 4, 1), .months(7)),
            ((2025, 11, 2), .months(11)),
            ((2025, 11, 1), .years(1)),
            ((2025, 5, 2), .years(1)),
            ((2025, 5, 1), .yearAndHalf),
            ((2024, 11, 2), .yearAndHalf),
            ((2024, 11, 1), .years(2)),
            ((2022, 1, 1), .years(4)),
        ]
        for ((year, month, day), age) in cases {
            let sentAt = try date(year: year, month: month, day: day)
            XCTAssertEqual(UsageTelemetryReportAge.age(sentAt: sentAt, now: now, calendar: calendar), age, "\(year)-\(month)-\(day)")
        }
    }

    /// The date in brackets names the year only when it is not this one.
    func testSendStatusNamesTheYearOfAnOlderReport() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try date(year: 2026, month: 1, day: 10)
        let lastYear = try date(year: 2025, month: 12, day: 20)
        let thisYear = try date(year: 2026, month: 1, day: 2)

        XCTAssertEqual(
            UsageTelemetrySendStatusFormatter.status(lastSentAt: lastYear, isEnabled: true, now: now, calendar: calendar),
            .sentEarlier(age: .weeks(3), date: lastYear, showsYear: true, isEnabled: true)
        )
        XCTAssertEqual(
            UsageTelemetrySendStatusFormatter.status(lastSentAt: thisYear, isEnabled: true, now: now, calendar: calendar),
            .sentEarlier(age: .weeks(1), date: thisYear, showsYear: false, isEnabled: true)
        )
    }

    func testRequestBuilderCreatesPostJSONRequest() throws {
        let payload = UsageTelemetryPayload(
            installID: "fixed-install-id",
            week: "2026-W22",
            launchCount: 3,
            locale: "ru",
            appVersion: "1.0"
        )
        let endpointURL = try XCTUnwrap(URL(string: "https://example.com/launch"))

        let request = try UsageTelemetryRequestBuilder.request(
            payload: payload,
            endpointURL: endpointURL
        )

        XCTAssertEqual(request.url, endpointURL)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8")
        XCTAssertEqual(
            try JSONDecoder().decode(UsageTelemetryPayload.self, from: try XCTUnwrap(request.httpBody)),
            payload
        )
    }

    @MainActor
    func testAppStoreRecordsAndSendsTelemetryOnLaunchWhenEnabled() async throws {
        let bundle = try makeTelemetryBundle()
        let sender = SpyUsageTelemetrySender()
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = true
        preferences.hasAnsweredUsageStatisticsOnboarding = true

        let storeBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: preferences,
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender
        )

        var didSend = false
        for _ in 0..<100 {
            if await sender.sentPayloadCount == 1,
               storeBundle.store.preferences.lastUsageStatisticsSentAt != nil {
                didSend = true
                break
            }

            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertTrue(didSend)
        let sentPayload = await sender.sentPayloads.first
        XCTAssertEqual(sentPayload?.installID, "fixed-install-id")
        XCTAssertEqual(sentPayload?.launchCount, 1)
    }

    /// One report per week: a later launch in the same week is counted
    /// locally but not sent.
    @MainActor
    func testSecondLaunchInSameWeekIsCountedButNotSent() async throws {
        let bundle = try makeTelemetryBundle()
        let sender = SpyUsageTelemetrySender()
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = true
        preferences.hasAnsweredUsageStatisticsOnboarding = true

        let firstLaunch = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: preferences,
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender
        )
        let didSendFirst = await waitForCondition {
            firstLaunch.store.preferences.lastUsageStatisticsSentAt != nil
        }
        XCTAssertTrue(didSendFirst)

        let secondLaunch = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: firstLaunch.store.preferences,
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender
        )
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(secondLaunch.store.preferences.lastUsageStatisticsSentAt)

        let sentPayloads = await sender.sentPayloads
        XCTAssertEqual(sentPayloads.map(\.launchCount), [1])
        XCTAssertEqual(try bundle.store.loadState()?.launchCount, 2)
    }

    /// Shatl that keeps running into a new week reports that week without a
    /// launch, once, with the same install ID.
    @MainActor
    func testRunningAppStoreReportsNewWeekOnceWithoutLaunch() async throws {
        let clock = TelemetryTestClock(date: try date(year: 2026, month: 6, day: 3))
        let bundle = try makeTelemetryBundle(now: { clock.date })
        let sender = SpyUsageTelemetrySender()
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = true
        preferences.hasAnsweredUsageStatisticsOnboarding = true

        let storeBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: preferences,
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender,
            usageTelemetryWeekCheckInterval: .milliseconds(50)
        )
        let didSendLaunch = await waitForAsyncCondition {
            await sender.sentPayloadCount == 1
        }
        XCTAssertTrue(didSendLaunch)

        // Checks within the same week send nothing more.
        try await Task.sleep(for: .milliseconds(300))
        let sameWeekCount = await sender.sentPayloadCount
        XCTAssertEqual(sameWeekCount, 1)

        clock.date = try date(year: 2026, month: 6, day: 10)
        let didSendNewWeek = await waitForAsyncCondition {
            await sender.sentPayloadCount == 2
        }
        XCTAssertTrue(didSendNewWeek)
        try await Task.sleep(for: .milliseconds(300))

        let sentPayloads = await sender.sentPayloads
        XCTAssertEqual(sentPayloads.map(\.week), ["2026-W23", "2026-W24"])
        XCTAssertEqual(sentPayloads.map(\.launchCount), [1, 0])
        XCTAssertEqual(Set(sentPayloads.map(\.installID)), ["fixed-install-id"])
        let lastSentAt = try XCTUnwrap(storeBundle.store.preferences.lastUsageStatisticsSentAt)
        XCTAssertEqual(bundle.coordinator.weekIdentifier(for: lastSentAt), "2026-W24")
    }

    @MainActor
    func testRunningAppStoreDoesNotReportNewWeekWhenStatisticsAreOff() async throws {
        let clock = TelemetryTestClock(date: try date(year: 2026, month: 6, day: 3))
        let bundle = try makeTelemetryBundle(now: { clock.date })
        let sender = SpyUsageTelemetrySender()
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = false
        preferences.hasAnsweredUsageStatisticsOnboarding = true

        let storeBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: preferences,
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender,
            usageTelemetryWeekCheckInterval: .milliseconds(50)
        )
        clock.date = try date(year: 2026, month: 6, day: 10)
        try await Task.sleep(for: .milliseconds(300))

        // Using the store after the wait keeps it running through the checks.
        XCTAssertFalse(storeBundle.store.preferences.canSendAnonymousUsageStatistics)
        let sentPayloadCount = await sender.sentPayloadCount
        XCTAssertEqual(sentPayloadCount, 0)
        XCTAssertNil(try bundle.store.loadState())
    }

    @MainActor
    func testAppStoreDoesNotRecordTelemetryBeforeOnboardingAnswer() async throws {
        let bundle = try makeTelemetryBundle()
        let sender = SpyUsageTelemetrySender()
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = true

        _ = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: preferences,
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender
        )

        XCTAssertEqual(bundle.store.payloadURL.lastPathComponent, "weekly-launch-payload.json")
        let sentPayloadCount = await sender.sentPayloadCount
        XCTAssertEqual(sentPayloadCount, 0)
        XCTAssertNil(try bundle.store.loadState())
        XCTAssertNil(try bundle.store.readInspectablePayload())
    }

    @MainActor
    func testAnswerUsageStatisticsOnboardingOptsInAndSends() async throws {
        let bundle = try makeTelemetryBundle()
        let sender = SpyUsageTelemetrySender()
        let storeBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender
        )

        storeBundle.store.answerUsageStatisticsOnboarding(allowStatistics: true)

        var didSend = false
        for _ in 0..<100 {
            if await sender.sentPayloadCount == 1,
               storeBundle.store.preferences.lastUsageStatisticsSentAt != nil {
                didSend = true
                break
            }

            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertTrue(didSend)
        XCTAssertTrue(storeBundle.store.preferences.sendsAnonymousUsageStatistics)
        XCTAssertTrue(storeBundle.store.preferences.hasAnsweredUsageStatisticsOnboarding)
        XCTAssertEqual(try bundle.store.loadState()?.anonymousInstallID, "fixed-install-id")
    }

    @MainActor
    func testAnswerUsageStatisticsOnboardingDeclinesWithoutCreatingTelemetryState() async throws {
        let bundle = try makeTelemetryBundle()
        let sender = SpyUsageTelemetrySender()
        let storeBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            usageTelemetryCoordinator: bundle.coordinator,
            usageTelemetrySender: sender
        )

        storeBundle.store.answerUsageStatisticsOnboarding(allowStatistics: false)

        XCTAssertFalse(storeBundle.store.preferences.sendsAnonymousUsageStatistics)
        XCTAssertTrue(storeBundle.store.preferences.hasAnsweredUsageStatisticsOnboarding)
        let sentPayloadCount = await sender.sentPayloadCount
        XCTAssertEqual(sentPayloadCount, 0)
        XCTAssertNil(try bundle.store.loadState())
        XCTAssertNil(try bundle.store.readInspectablePayload())
    }

    func testLateSuccessAfterOptOutDoesNotChangeLastSentDateOrRecreateFiles() async throws {
        let previousSend = try date(year: 2026, month: 5, day: 27)
        let context = try makeControlledTelemetryContext(
            now: date(year: 2026, month: 6, day: 3), lastSentAt: previousSend, lastSentWeek: "2026-W22"
        )
        let sender = context.sender
        let started = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(started)

        context.bundle.store.setSendsAnonymousUsageStatistics(false)
        let cancelled = await waitForAsyncCondition { await sender.wasCancelled(request: 0) }
        XCTAssertTrue(cancelled)
        XCTAssertNil(try context.telemetry.loadState())
        XCTAssertNil(try context.telemetry.readInspectablePayload())

        let unexpectedUpdate = expectation(description: "A cancelled response must not change the last-send date")
        unexpectedUpdate.isInverted = true
        let observation = context.bundle.store.preferenceValues.$current
            .dropFirst()
            .filter { $0.lastUsageStatisticsSentAt != previousSend }
            .sink { _ in unexpectedUpdate.fulfill() }
        defer { observation.cancel() }
        await sender.succeed(request: 0)
        await fulfillment(of: [unexpectedUpdate], timeout: 0.3)

        XCTAssertFalse(context.bundle.store.preferences.canSendAnonymousUsageStatistics)
        XCTAssertEqual(context.bundle.store.preferences.lastUsageStatisticsSentWeek, "2026-W22")
        XCTAssertNil(try context.telemetry.loadState())
        XCTAssertNil(try context.telemetry.readInspectablePayload())
    }

    func testOldResponseCannotOverwriteNewSuccessAfterOptOutAndOptIn() async throws {
        let context = try makeControlledTelemetryContext(now: date(year: 2026, month: 6, day: 3))
        let sender = context.sender
        let firstStarted = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(firstStarted)

        context.bundle.store.setSendsAnonymousUsageStatistics(false)
        let cancelled = await waitForAsyncCondition { await sender.wasCancelled(request: 0) }
        XCTAssertTrue(cancelled)
        let newSuccessDate = try date(year: 2026, month: 6, day: 4)
        context.clock.date = newSuccessDate
        context.bundle.store.setSendsAnonymousUsageStatistics(true)
        let secondStarted = await waitForAsyncCondition { await sender.sentPayloadCount == 2 }
        XCTAssertTrue(secondStarted)
        await sender.succeed(request: 1)
        let secondSucceeded = await waitForCondition {
            context.bundle.store.preferences.lastUsageStatisticsSentAt == newSuccessDate
        }
        XCTAssertTrue(secondSucceeded)

        let unexpectedUpdate = expectation(description: "An obsolete request must not overwrite the new success")
        unexpectedUpdate.isInverted = true
        let observation = context.bundle.store.preferenceValues.$current
            .dropFirst()
            .filter { $0.lastUsageStatisticsSentAt != newSuccessDate }
            .sink { _ in unexpectedUpdate.fulfill() }
        defer { observation.cancel() }
        context.clock.date = try date(year: 2026, month: 6, day: 5)
        await sender.succeed(request: 0)
        await fulfillment(of: [unexpectedUpdate], timeout: 0.3)

        XCTAssertTrue(context.bundle.store.preferences.canSendAnonymousUsageStatistics)
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 1)
    }

    func testPreviousWeekResponseDoesNotSuppressCurrentWeekAfterRelaunch() async throws {
        let context = try makeControlledTelemetryContext(
            now: date(year: 2026, month: 6, day: 7, hour: 23, minute: 59, second: 59)
        )
        let sender = context.sender
        let started = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(started)
        let initialPayload = await sender.sentPayloads.first
        XCTAssertEqual(initialPayload?.week, "2026-W23")

        context.clock.date = try date(year: 2026, month: 6, day: 8, second: 1)
        await sender.succeed(request: 0)
        let accountedFor = await waitForCondition {
            context.bundle.store.preferences.lastUsageStatisticsSentAt != nil
        }
        XCTAssertTrue(accountedFor)

        let nextLaunch = makeTestStoreBundle(
            engine: FakeTorrentEngine(), preferences: context.bundle.store.preferences,
            usageTelemetryCoordinator: context.coordinator, usageTelemetrySender: context.sender
        )
        let rootURL = nextLaunch.rootURL
        addTeardownBlock { try? FileManager.default.removeItem(at: rootURL) }
        let sentCurrentWeek = await waitForAsyncCondition {
            await sender.sentPayloadCount == 2
        }
        XCTAssertTrue(sentCurrentWeek, "Success for W23 must not mark W24 as already reported, including after relaunch")
        let payloads = await sender.sentPayloads
        XCTAssertEqual(payloads.map(\.week), ["2026-W23", "2026-W24"])
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 1)
        XCTAssertTrue(nextLaunch.store.preferences.canSendAnonymousUsageStatistics)
    }

    func testFailedSendCanRetryWithoutCountingAnotherLaunch() async throws {
        let previousSend = try date(year: 2026, month: 5, day: 27)
        let context = try makeControlledTelemetryContext(
            now: date(year: 2026, month: 6, day: 3), lastSentAt: previousSend,
            weekCheckInterval: .seconds(1)
        )
        let sender = context.sender
        let started = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(started)
        await sender.fail(request: 0)

        let retried = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
            await sender.sentPayloadCount == 2
        }
        XCTAssertTrue(retried)
        XCTAssertEqual(context.bundle.store.preferences.lastUsageStatisticsSentAt, previousSend)
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 1)
        let payloads = await sender.sentPayloads
        XCTAssertEqual(payloads.map(\.launchCount), [1, 1])
        XCTAssertEqual(payloads.map(\.week), ["2026-W23", "2026-W23"])
        await sender.succeed(request: 1)
        let succeeded = await waitForCondition {
            context.bundle.store.preferences.lastUsageStatisticsSentAt == context.clock.date
        }
        XCTAssertTrue(succeeded)
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 1)
    }

    func testRepeatingConsentDoesNotCountOrSendAnotherLaunch() async throws {
        let context = try makeControlledTelemetryContext(now: date(year: 2026, month: 6, day: 3))
        let sender = context.sender
        let started = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(started)

        context.bundle.store.setSendsAnonymousUsageStatistics(true)
        context.bundle.store.setSendsAnonymousUsageStatistics(true)
        context.bundle.store.answerUsageStatisticsOnboarding(allowStatistics: true)
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 1)
        let count = await sender.sentPayloadCount
        let cancelled = await sender.wasCancelled(request: 0)
        XCTAssertEqual(count, 1)
        XCTAssertFalse(cancelled)
        await sender.succeed(request: 0)
        let succeeded = await waitForCondition {
            context.bundle.store.preferences.lastUsageStatisticsSentAt != nil
        }
        XCTAssertTrue(succeeded)
    }

    func testOptOutCancelsPendingSendAndPreventsWeeklyRequests() async throws {
        let context = try makeControlledTelemetryContext(
            now: date(year: 2026, month: 6, day: 3), weekCheckInterval: .milliseconds(50)
        )
        let sender = context.sender
        let started = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(started)
        context.bundle.store.setSendsAnonymousUsageStatistics(false)
        let cancelled = await waitForAsyncCondition { await sender.wasCancelled(request: 0) }
        XCTAssertTrue(cancelled)

        let unexpectedSend = expectation(description: "No new request after opt-out, including in a new week")
        unexpectedSend.isInverted = true
        await sender.observeNewRequest { unexpectedSend.fulfill() }
        context.clock.date = try date(year: 2026, month: 6, day: 10)
        await fulfillment(of: [unexpectedSend], timeout: 0.3)
        let count = await sender.sentPayloadCount
        XCTAssertEqual(count, 1)
        XCTAssertFalse(context.bundle.store.preferences.canSendAnonymousUsageStatistics)
        XCTAssertNil(try context.telemetry.loadState())
        XCTAssertNil(try context.telemetry.readInspectablePayload())
    }

    func testReleasingStoreCancelsPendingTelemetrySend() async throws {
        let clock = TelemetryTestClock(date: try date(year: 2026, month: 6, day: 3))
        let telemetry = try makeTelemetryBundle(now: { clock.date })
        let sender = ControlledUsageTelemetrySender()
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = true
        preferences.hasAnsweredUsageStatisticsOnboarding = true
        var bundle: TestStoreBundle? = makeTestStoreBundle(
            engine: FakeTorrentEngine(), preferences: preferences,
            usageTelemetryCoordinator: telemetry.coordinator, usageTelemetrySender: sender
        )
        let rootURL = try XCTUnwrap(bundle?.rootURL)
        addTeardownBlock {
            await sender.finishPendingRequests()
            try? FileManager.default.removeItem(at: rootURL)
        }
        weak var store = bundle?.store
        let started = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(started)
        bundle = nil
        XCTAssertNil(store)
        let cancelled = await waitForAsyncCondition { await sender.wasCancelled(request: 0) }
        XCTAssertTrue(cancelled)
    }

    func testLegacySendDateStillSuppressesReportInSameWeek() async throws {
        let unexpectedSend = expectation(description: "A legacy receipt still suppresses this week's report")
        unexpectedSend.isInverted = true
        let sender = ControlledUsageTelemetrySender(onRequest: { unexpectedSend.fulfill() })
        let sentAt = try date(year: 2026, month: 6, day: 2)
        let context = try makeControlledTelemetryContext(
            now: date(year: 2026, month: 6, day: 3), lastSentAt: sentAt, sender: sender
        )

        await fulfillment(of: [unexpectedSend], timeout: 0.3)

        XCTAssertEqual(context.bundle.store.preferences.lastUsageStatisticsSentAt, sentAt)
        XCTAssertNil(context.bundle.store.preferences.lastUsageStatisticsSentWeek)
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 1)
    }

    func testWeeklyMonitorUsesReportedWeekRatherThanResponseDate() async throws {
        let sunday = try date(year: 2026, month: 6, day: 7)
        let monday = try date(year: 2026, month: 6, day: 8)
        let context = try makeControlledTelemetryContext(
            now: sunday, lastSentAt: sunday, lastSentWeek: "2026-W23", weekCheckInterval: .seconds(1)
        )
        let sender = context.sender
        // A W23 response can have a Monday timestamp. The monitor must still report W24.
        context.bundle.store.preferences.lastUsageStatisticsSentAt = monday
        context.clock.date = monday

        let sentNewWeek = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
            await sender.sentPayloadCount == 1
        }
        XCTAssertTrue(sentNewWeek)
        let payload = await sender.sentPayloads.first
        XCTAssertEqual(payload?.week, "2026-W24")
        XCTAssertEqual(payload?.launchCount, 0)
        await sender.succeed(request: 0)
        let recorded = await waitForCondition {
            context.bundle.store.preferences.lastUsageStatisticsSentWeek == "2026-W24"
        }
        XCTAssertTrue(recorded)
        XCTAssertEqual(context.bundle.store.preferences.lastUsageStatisticsSentAt, monday)
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 0)
    }

    func testOptOutBeforeScheduledSendDoesNotContactSender() async throws {
        let unexpectedSend = expectation(description: "A cancelled scheduled task must not begin sending")
        unexpectedSend.isInverted = true
        let sender = ControlledUsageTelemetrySender(onRequest: { unexpectedSend.fulfill() })
        let context = try makeControlledTelemetryContext(
            now: date(year: 2026, month: 6, day: 3), sender: sender
        )
        // No suspension between construction and opt-out: the initial send has not started.
        context.bundle.store.setSendsAnonymousUsageStatistics(false)
        await fulfillment(of: [unexpectedSend], timeout: 0.3)

        XCTAssertFalse(context.bundle.store.preferences.canSendAnonymousUsageStatistics)
        XCTAssertNil(try context.telemetry.loadState())
        XCTAssertNil(try context.telemetry.readInspectablePayload())
    }

    func testInspectablePayloadUsesCurrentSettingsWithoutSendingOrCountingLaunch() async throws {
        let context = try makeControlledTelemetryContext(now: date(year: 2026, month: 6, day: 3))
        let sender = context.sender
        let started = await waitForAsyncCondition { await sender.sentPayloadCount == 1 }
        XCTAssertTrue(started)
        await sender.succeed(request: 0)
        let recorded = await waitForCondition {
            context.bundle.store.preferences.lastUsageStatisticsSentWeek == "2026-W23"
        }
        XCTAssertTrue(recorded)
        let sentAt = context.bundle.store.preferences.lastUsageStatisticsSentAt

        let unexpectedSend = expectation(description: "Inspecting the report must not send another request")
        unexpectedSend.isInverted = true
        await sender.observeNewRequest { unexpectedSend.fulfill() }
        context.bundle.store.preferences.localeOverride = .english
        context.clock.date = try date(year: 2026, month: 6, day: 4)
        try FileManager.default.removeItem(at: context.telemetry.payloadURL)

        XCTAssertEqual(context.bundle.store.ensureUsageTelemetryInspectablePayload(), context.telemetry.payloadURL)
        let payload = try XCTUnwrap(context.telemetry.readInspectablePayload())
        XCTAssertEqual(payload.locale, "en")
        XCTAssertEqual(payload.launchCount, 1)
        XCTAssertEqual(try context.telemetry.loadState()?.launchCount, 1)
        XCTAssertEqual(context.bundle.store.preferences.lastUsageStatisticsSentAt, sentAt)
        XCTAssertEqual(context.bundle.store.preferences.localeOverride, .english)
        await fulfillment(of: [unexpectedSend], timeout: 0.3)
    }

    private func makeControlledTelemetryContext(
        now: Date, lastSentAt: Date? = nil, lastSentWeek: String? = nil,
        weekCheckInterval: Duration = .seconds(3600),
        sender: ControlledUsageTelemetrySender = ControlledUsageTelemetrySender()
    ) throws -> (
        bundle: TestStoreBundle, telemetry: UsageTelemetryStore,
        coordinator: UsageTelemetryLocalCoordinator, sender: ControlledUsageTelemetrySender, clock: TelemetryTestClock
    ) {
        let clock = TelemetryTestClock(date: now)
        let telemetry = try makeTelemetryBundle(now: { clock.date })
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = true
        preferences.hasAnsweredUsageStatisticsOnboarding = true
        preferences.lastUsageStatisticsSentAt = lastSentAt
        preferences.lastUsageStatisticsSentWeek = lastSentWeek
        let bundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(), preferences: preferences,
            usageTelemetryCoordinator: telemetry.coordinator, usageTelemetrySender: sender,
            usageTelemetryWeekCheckInterval: weekCheckInterval
        )
        let rootURL = bundle.rootURL
        addTeardownBlock {
            await sender.finishPendingRequests()
            try? FileManager.default.removeItem(at: rootURL)
        }
        return (bundle, telemetry.store, telemetry.coordinator, sender, clock)
    }

    private func makeTelemetryBundle(
        now: @escaping () -> Date = {
            try! date(year: 2026, month: 5, day: 29)
        }
    ) throws -> (store: UsageTelemetryStore, coordinator: UsageTelemetryLocalCoordinator) {
        let baseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageTelemetryTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(applicationSupportURL: baseURL, cachesURL: nil)
        let store = UsageTelemetryStore(directories: directories)
        let coordinator = UsageTelemetryLocalCoordinator(
            store: store,
            makeInstallID: { "fixed-install-id" },
            now: now,
            calendar: isoCalendar
        )
        return (store, coordinator)
    }

    private static var isoCalendar: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private var isoCalendar: Calendar {
        Self.isoCalendar
    }
}

private actor SpyUsageTelemetrySender: UsageTelemetrySending {
    private var payloads: [UsageTelemetryPayload] = []

    var sentPayloads: [UsageTelemetryPayload] {
        payloads
    }

    var sentPayloadCount: Int {
        payloads.count
    }

    func send(_ payload: UsageTelemetryPayload) async throws {
        payloads.append(payload)
    }
}

/// Models a response that was already accepted when cancellation arrived.
/// Cancellation is recorded but the test chooses when and how each send returns.
private actor ControlledUsageTelemetrySender {
    private enum InjectedFailure: Error { case rejected }
    private var payloads: [UsageTelemetryPayload] = []
    private var pending: [Int: CheckedContinuation<Void, Error>] = [:]
    private var cancelled: Set<Int> = []
    private var newRequest: (@Sendable () -> Void)?
    private var isFinished = false

    init(onRequest: (@Sendable () -> Void)? = nil) {
        self.newRequest = onRequest
    }

    var sentPayloadCount: Int { payloads.count }
    var sentPayloads: [UsageTelemetryPayload] { payloads }

    func wasCancelled(request: Int) -> Bool { cancelled.contains(request) }

    func observeNewRequest(_ observer: @escaping @Sendable () -> Void) {
        newRequest = observer
    }

    func send(_ payload: UsageTelemetryPayload) async throws {
        guard !isFinished else { throw CancellationError() }
        let request = payloads.count
        payloads.append(payload)
        newRequest?()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[request] = continuation
            }
        } onCancel: {
            Task { await self.recordCancellation(request) }
        }
    }

    func succeed(request: Int) {
        pending.removeValue(forKey: request)?.resume()
    }

    func fail(request: Int) {
        pending.removeValue(forKey: request)?.resume(throwing: InjectedFailure.rejected)
    }

    func finishPendingRequests() {
        isFinished = true
        let remaining = Array(pending.values)
        pending.removeAll()
        newRequest = nil
        for continuation in remaining { continuation.resume(throwing: CancellationError()) }
    }

    private func recordCancellation(_ request: Int) {
        cancelled.insert(request)
    }
}

// Keep conformance separate to avoid Swift 6.4 inferring `nonisolated` on the actor.
extension ControlledUsageTelemetrySender: UsageTelemetrySending {}

/// A clock the test moves forward while the store keeps running.
private final class TelemetryTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentDate: Date

    init(date: Date) {
        currentDate = date
    }

    var date: Date {
        get { lock.withLock { currentDate } }
        set { lock.withLock { currentDate = newValue } }
    }
}

private func date(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0) throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return try XCTUnwrap(
        calendar.date(
            from: DateComponents(
                timeZone: TimeZone(secondsFromGMT: 0),
                year: year,
                month: month,
                day: day,
                hour: hour,
                minute: minute,
                second: second
            )
        )
    )
}
