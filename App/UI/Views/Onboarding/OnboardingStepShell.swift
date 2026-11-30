// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct OnboardingStepShell<Presentation: View, Description: View, Actions: View>: View {
    let stepID: Int
    let title: String
    let showsCaptionTopBorder: Bool
    let presentation: () -> Presentation
    let description: () -> Description
    let actions: () -> Actions
    @Environment(\.colorScheme) private var colorScheme

    init(
        stepID: Int,
        title: String,
        showsCaptionTopBorder: Bool = false,
        @ViewBuilder presentation: @escaping () -> Presentation,
        @ViewBuilder description: @escaping () -> Description,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.stepID = stepID
        self.title = title
        self.showsCaptionTopBorder = showsCaptionTopBorder
        self.presentation = presentation
        self.description = description
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 0) {
            presentationArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(0)

            captionArea
                .zIndex(1)
        }
    }

    private var presentationArea: some View {
        Group {
            if stepID == OnboardingStep.welcome.rawValue {
                presentation()
            } else {
                ZStack {
                    // Light only: in dark the gradient is gone and the
                    // demonstration stands on the onboarding's own ground
                    // (the owner's check on macOS 26).
                    if colorScheme == .light {
                        presentationBackground
                    }

                    presentation()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .id(stepID)
                }
            }
        }
    }

    private var captionArea: some View {
        VStack(spacing: 16) {
            labelsContainer
                .id(stepID)
                .transition(.blurReplace)

            buttonContainer
                .id(stepID)
                .transition(.blurReplace)
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) {
            if showsCaptionTopBorder {
                Rectangle()
                    .fill(Colors.outlinePrimary)
                    .frame(height: 0.5)
            }
        }
    }

    private var presentationBackground: LinearGradient {
        LinearGradient(
            colors: [Colors.Extra.onboardingGradientTop, Colors.Extra.onboardingGradientBottom],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var labelsContainer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .shatlTypography(Typography.headlineSemibold)
                .foregroundStyle(Colors.typographyPrimary)
                .multilineTextAlignment(.leading)

            description()
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var buttonContainer: some View {
        HStack(spacing: 12) {
            OnboardingStepIndicator(currentStepID: stepID)

            Spacer(minLength: 0)

            actions()
        }
    }
}

struct OnboardingStepIndicator: View {
    let currentStepID: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.rawValue) { step in
                Circle()
                    .fill(
                        step.rawValue == currentStepID
                            ? Colors.typographyPrimary
                            : Colors.outlinePrimary
                    )
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.leading, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(currentStepID) / \(OnboardingStep.allCases.count)")
    }
}

struct OnboardingWelcomeCoverPresentation: View {
    var body: some View {
        // `Color.clear` keeps the presentation area flexible. The fixed-size
        // asset is an overlay, so a short window clips the cover rather than
        // pushing the caption (and its bottom padding) outside the window.
        Color.clear
            .overlay {
                Image("onboardingWelcomeCover")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: OnboardingWindowLayout.windowSize.width, height: 340)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipped()
    }
}
