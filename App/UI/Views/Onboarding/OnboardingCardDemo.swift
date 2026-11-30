// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct OnboardingCardDemo: View {
    var localeOverride: LocaleOverride = .russian
    var metricsMode: MetricsPresentationMode = .simplified
    var initiallyExpanded = false
    var centersExpandedCard = false
    var allowsExpansionToggle = true
    var pulsesMetricSetOutlines = false

    init(
        localeOverride: LocaleOverride = .russian,
        metricsMode: MetricsPresentationMode = .simplified,
        initiallyExpanded: Bool = false,
        centersExpandedCard: Bool = false,
        allowsExpansionToggle: Bool = true,
        pulsesMetricSetOutlines: Bool = false
    ) {
        self.localeOverride = localeOverride
        self.metricsMode = metricsMode
        self.initiallyExpanded = initiallyExpanded
        self.centersExpandedCard = centersExpandedCard
        self.allowsExpansionToggle = allowsExpansionToggle
        self.pulsesMetricSetOutlines = pulsesMetricSetOutlines
    }

    var body: some View {
        TorrentCardPreviewView(
            localeOverride: localeOverride,
            metricsMode: metricsMode,
            initiallyExpanded: initiallyExpanded,
            centersExpandedCard: centersExpandedCard,
            allowsExpansionToggle: allowsExpansionToggle,
            showsExpansionToggle: true,
            pulsesMetricSetOutlines: pulsesMetricSetOutlines,
            cardOutlineColorOverride: .clear
        )
    }
}

#if DEBUG
#Preview("Expanded Card Step") {
    OnboardingCardDemo()
        .frame(width: 440, height: 300)
        .background(Colors.onboardingBackground)
        .shatlTypographyProfile(localeOverride: .russian)
}
#endif
