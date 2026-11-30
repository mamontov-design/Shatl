// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

@MainActor
protocol UsageTelemetryRuntimeHost: AnyObject {
    var usageTelemetryPreferences: Preferences { get }
    var usageTelemetryAppVersion: String { get }
    func recordUsageTelemetrySuccess(at date: Date, week: String)
}

/// Owns telemetry tasks and runtime decisions. Preferences remain in the host;
/// the existing local coordinator owns files and the sender owns HTTP transport.
@MainActor
final class UsageTelemetryRuntimeCoordinator {
    weak var host: (any UsageTelemetryRuntimeHost)?
    private static var logger: DiagnosticLogger { .appStore }
    private let usageTelemetryCoordinator: UsageTelemetryLocalCoordinator?
    private let usageTelemetrySender: (any UsageTelemetrySending)?
    private let usageTelemetryWeekCheckInterval: Duration
    private var usageTelemetrySendTask: Task<Void, Never>?
    private var usageTelemetrySendID: UUID?
    private var usageTelemetryWeekMonitorTask: Task<Void, Never>?

    init(
        localCoordinator: UsageTelemetryLocalCoordinator?,
        sender: (any UsageTelemetrySending)?,
        weekCheckInterval: Duration
    ) {
        usageTelemetryCoordinator = localCoordinator
        usageTelemetrySender = sender
        usageTelemetryWeekCheckInterval = weekCheckInterval
    }

    deinit {
        usageTelemetrySendTask?.cancel()
        usageTelemetryWeekMonitorTask?.cancel()
    }

    private var preferences: Preferences {
        host?.usageTelemetryPreferences ?? .defaultValue
    }

    private var appVersion: String {
        host?.usageTelemetryAppVersion ?? "1.0"
    }

    func clearActiveState() {
        cancelUsageTelemetrySend()

        do {
            _ = try usageTelemetryCoordinator?.setStatisticsEnabled(
                false,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            )
        } catch {
            Self.logger.error("Failed to clear usage telemetry state: \(error.localizedDescription)")
        }
    }

    private func cancelUsageTelemetrySend() {
        usageTelemetrySendID = nil
        usageTelemetrySendTask?.cancel()
        usageTelemetrySendTask = nil
    }

    /// Prepare local state before AppStore publishes the new consent, preserving
    /// its existing event order. Sending follows only after those settings commit.
    func prepareConsentChange(isEnabled: Bool) -> UsageTelemetryPayload? {
        do {
            return try usageTelemetryCoordinator?.setStatisticsEnabled(
                isEnabled,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            )
        } catch {
            Self.logger.error("Failed to update usage telemetry state: \(error.localizedDescription)")
            return nil
        }
    }

    func applyConsentChange(_ payload: UsageTelemetryPayload?) {
        if preferences.canSendAnonymousUsageStatistics, let payload {
            sendUsageTelemetryIfNeeded(payload)
        } else {
            cancelUsageTelemetrySend()
        }
    }

    func ensureInspectablePayload() -> URL? {
        do {
            return try usageTelemetryCoordinator?.ensureInspectablePayloadIfAvailable(
                isEnabled: preferences.canSendAnonymousUsageStatistics,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            )
        } catch {
            Self.logger.error("Failed to prepare usage telemetry payload: \(error.localizedDescription)")
            return nil
        }
    }

    private var usageTelemetryLocaleIdentifier: String {
        preferences.localeOverride.localeIdentifier
            ?? Locale.current.language.languageCode?.identifier
            ?? Locale.current.identifier
    }

    func recordLaunchIfNeeded() {
        guard preferences.canSendAnonymousUsageStatistics else { return }

        do {
            guard let payload = try usageTelemetryCoordinator?.recordLaunchIfEnabled(
                isEnabled: true,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            ) else {
                return
            }

            sendUsageTelemetryIfNeeded(payload)
        } catch {
            Self.logger.error("Failed to record usage telemetry launch: \(error.localizedDescription)")
        }
    }

    private func sendUsageTelemetryIfNeeded(_ payload: UsageTelemetryPayload) {
        guard preferences.canSendAnonymousUsageStatistics else { return }
        guard shouldSendUsageTelemetry(payload) else { return }
        guard let usageTelemetrySender else { return }

        cancelUsageTelemetrySend()
        let sendID = UUID()
        usageTelemetrySendID = sendID
        usageTelemetrySendTask = Task { [weak self, usageTelemetrySender] in
            do {
                try Task.checkCancellation()
                try await usageTelemetrySender.send(payload)
                try Task.checkCancellation()
                await MainActor.run {
                    guard let self, !Task.isCancelled,
                          self.usageTelemetrySendID == sendID,
                          self.preferences.canSendAnonymousUsageStatistics else { return }
                    self.host?.recordUsageTelemetrySuccess(
                        at: self.usageTelemetryCoordinator?.currentDate ?? Date(), week: payload.week
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard let self, !Task.isCancelled,
                          self.usageTelemetrySendID == sendID,
                          self.preferences.canSendAnonymousUsageStatistics else { return }
                    Self.logger.error("Failed to send usage telemetry: \(error.localizedDescription)")
                }
            }
        }
    }

    private func shouldSendUsageTelemetry(_ payload: UsageTelemetryPayload) -> Bool {
        lastReportedUsageTelemetryWeek != payload.week
    }

    private var lastReportedUsageTelemetryWeek: String? {
        if let week = preferences.lastUsageStatisticsSentWeek {
            return week
        }
        // Older preferences have only the date; retain their existing weekly rule.
        guard let lastSentAt = preferences.lastUsageStatisticsSentAt else {
            return nil
        }

        return usageTelemetryCoordinator?.weekIdentifier(for: lastSentAt)
            ?? UsageTelemetryWeek.identifier(for: lastSentAt)
    }

    /// Shatl often keeps running for weeks, so a new week is reported even
    /// without a launch. The check runs apart from the 1 Hz loop, and its
    /// continuous-clock sleep fires right away when the Mac wakes after the
    /// deadline.
    func startWeekMonitor() {
        guard usageTelemetryCoordinator != nil, usageTelemetrySender != nil else { return }

        let interval = usageTelemetryWeekCheckInterval
        usageTelemetryWeekMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval, tolerance: interval / 6)
                guard !Task.isCancelled, let self else { return }
                self.sendUsageTelemetryForNewWeekIfNeeded()
            }
        }
    }

    private func sendUsageTelemetryForNewWeekIfNeeded() {
        guard preferences.canSendAnonymousUsageStatistics,
              let usageTelemetryCoordinator else { return }

        // Already reported this week: nothing to read or send.
        if lastReportedUsageTelemetryWeek
            == usageTelemetryCoordinator.weekIdentifier(for: usageTelemetryCoordinator.currentDate) {
            return
        }

        do {
            guard let payload = try usageTelemetryCoordinator.currentWeekPayloadIfEnabled(
                isEnabled: true,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            ) else {
                return
            }

            sendUsageTelemetryIfNeeded(payload)
        } catch {
            Self.logger.error("Failed to prepare weekly usage telemetry: \(error.localizedDescription)")
        }
    }
}
