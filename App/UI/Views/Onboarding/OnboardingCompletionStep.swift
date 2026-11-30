// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct OnboardingCompletionStep<Actions: View>: View {
    let title: String
    let introduction: String
    let metricsTitle: String
    let metricsDescription: String
    let performanceTitle: String
    let performanceDescription: String
    let localeOverride: LocaleOverride
    let actions: () -> Actions

    init(
        title: String,
        introduction: String,
        metricsTitle: String,
        metricsDescription: String,
        performanceTitle: String,
        performanceDescription: String,
        localeOverride: LocaleOverride,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.title = title
        self.introduction = introduction
        self.metricsTitle = metricsTitle
        self.metricsDescription = metricsDescription
        self.performanceTitle = performanceTitle
        self.performanceDescription = performanceDescription
        self.localeOverride = localeOverride
        self.actions = actions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                labelsContainer

                settingsCards
            }

            Spacer(minLength: 0)

            HStack(spacing: 12) {
                OnboardingStepIndicator(currentStepID: OnboardingStep.done.rawValue)

                Spacer(minLength: 0)

                actions()
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var labelsContainer: some View {
        VStack(alignment: .leading, spacing: 16) {
            Wordmark(
                initialSelection: .logomark,
                artworkAlignment: .leading,
                isInteractive: false
            )
                .frame(width: 84, height: 84, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .shatlTypography(Typography.headlineSemibold)
                    .foregroundStyle(Colors.typographyPrimary)

                Text(introduction)
                    .shatlTypography(Typography.bodyRegular)
                    .foregroundStyle(Colors.typographySecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settingsCards: some View {
        VStack(spacing: 8) {
            OnboardingSettingsCard(
                title: metricsTitle,
                description: metricsDescription
            ) {
                OnboardingMetricsModeIllustration(localeOverride: localeOverride)
            }

            OnboardingSettingsCard(
                title: performanceTitle,
                description: performanceDescription
            ) {
                HStack(spacing: 12) {
                    ForEach(PerformanceProfile.allCases) { profile in
                        PerformanceProfileSpeedometer(profile: profile)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct OnboardingSettingsCard<Illustration: View>: View {
    let title: String
    let description: String
    let illustration: () -> Illustration

    init(
        title: String,
        description: String,
        @ViewBuilder illustration: @escaping () -> Illustration
    ) {
        self.title = title
        self.description = description
        self.illustration = illustration
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .shatlTypography(Typography.bodySemibold)
                    .foregroundStyle(Colors.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(description)
                    .shatlTypography(Typography.captionRegular)
                    .foregroundStyle(Colors.typographySecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)

            illustration()
                .frame(maxWidth: .infinity)
                .padding(12)
        }
        .background {
            GeometryReader { proxy in
                ZStack(alignment: .trailing) {
                    Colors.backgroundPrimary
                    Colors.backgroundSecondary
                        .frame(width: proxy.size.width / 2)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct OnboardingMetricsModeIllustration: View {
    private struct Sample {
        let downloadSpeedBytesPerSecond: Int64
        let etaSeconds: Int
    }

    private static let samples = [
        Sample(downloadSpeedBytesPerSecond: 9_750_000, etaSeconds: 2_280),
        Sample(downloadSpeedBytesPerSecond: 13_400_000, etaSeconds: 1_020),
        Sample(downloadSpeedBytesPerSecond: 18_650_000, etaSeconds: 3_180),
    ]

    let localeOverride: LocaleOverride

    @State private var sampleIndex = 0

    var body: some View {
        VStack(spacing: 12) {
            MetricSet(items: metricSet(for: .detailed))
            MetricSet(items: metricSet(for: .simplified))
        }
        .frame(maxWidth: .infinity)
        .task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }

                guard !Task.isCancelled else { return }

                withAnimation(Motion.metricResize) {
                    sampleIndex = (sampleIndex + 1) % Self.samples.count
                }
            }
        }
    }

    private func metricSet(for mode: MetricsPresentationMode) -> [MetricItemPresentation] {
        var record = TorrentDemoData.records[0]
        let sample = Self.samples[sampleIndex]
        record.metrics.downloadSpeedBytesPerSecond = sample.downloadSpeedBytesPerSecond
        record.metrics.etaSeconds = sample.etaSeconds

        return TorrentPresentation.compactTransferMetricSet(
            for: record,
            mode: mode,
            localeOverride: localeOverride
        )?.items ?? []
    }
}
