// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct OnboardingFlowView: View {
    @Environment(\.openSettings) private var openSettings

    var localeOverride: LocaleOverride = .russian
    var metricsMode: MetricsPresentationMode = .simplified
    var onClose: () -> Void = {}
    var onEnableUsageStatistics: () -> Void = {}

    @State private var step = OnboardingStep.welcome

    var body: some View {
        ZStack {
            if step == .done {
                completionStep
                    .transition(.blurReplace)
            } else {
                onboardingShell
                    .transition(.blurReplace)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Motion.onboardingStepChange, value: step)
    }

    private var onboardingShell: some View {
        OnboardingStepShell(
            stepID: step.rawValue,
            title: stepTitle,
            showsCaptionTopBorder: step == .welcome
        ) {
            onboardingPresentation
        } description: {
            onboardingDescription
        } actions: {
            onboardingActions
        }
    }

    private var completionStep: some View {
        OnboardingCompletionStep(
            title: stepTitle,
            introduction: localized(
                "onboarding.done.description",
                defaultValue: "В Настройках также доступны:"
            ),
            metricsTitle: localized(
                "settings.appearance.metrics.section",
                defaultValue: "Отображение данных"
            ),
            metricsDescription: localized(
                "onboarding.done.metrics.caption",
                defaultValue: "Выберите, как показывать числа: округлённо или точно."
            ),
            performanceTitle: localized(
                "settings.downloads.performance.section",
                defaultValue: "Режим производительности"
            ),
            performanceDescription: localized(
                "onboarding.done.performance.caption",
                defaultValue: "Выберите Halo, Orbit или Nova — от бережного до максимального режима."
            ),
            localeOverride: localeOverride
        ) {
            onboardingActions
        }
    }

    private var stepTitle: String {
        switch step {
        case .welcome:
            localized("onboarding.welcome.title", defaultValue: "Добро пожаловать.")
        case .expandedCard:
            localized(
                "onboarding.expanded_card.title",
                defaultValue: "Расширенный вид."
            )
        case .data:
            localized("onboarding.data.title", defaultValue: "Делиться анонимной статистикой?")
        case .done:
            localized("onboarding.done.title", defaultValue: "Всё готово.")
        }
    }

    @ViewBuilder
    private var onboardingPresentation: some View {
        switch step {
        case .welcome:
            OnboardingWelcomeCoverPresentation()
        case .expandedCard:
            OnboardingCardDemo(
                localeOverride: localeOverride,
                metricsMode: metricsMode
            )
        case .data:
            DataCollectionInfo(style: .onboarding)
                .padding(.horizontal, 24)
        case .done:
            EmptyView()
        }
    }

    @ViewBuilder
    private var onboardingDescription: some View {
        switch step {
        case .welcome:
            plainDescription(
                "onboarding.welcome.description",
                defaultValue: "Перед вами лёгкий торрент-клиент для Mac на базе libtorrent. Открытый исходный код, только необходимые функции и аккуратный интерфейс. Несколько коротких шагов — и всё будет готово."
            )
        case .expandedCard:
            expandedCardDescription
        case .data:
            VStack(alignment: .leading, spacing: 8) {
                plainDescription(
                    "onboarding.data.description",
                    defaultValue: "Вы можете помочь понять, насколько Shatl нужен пользователям. Отчёт отправляется не чаще раза в неделю."
                )

                plainDescription(
                    "settings.data.caption.technical",
                    defaultValue: "Технически отчёт также содержит случайный идентификатор установки и отчётную неделю. Они нужны для объединения еженедельной статистики."
                )
            }
        case .done:
            EmptyView()
        }
    }

    @ViewBuilder
    private var onboardingActions: some View {
        switch step {
        case .welcome, .expandedCard:
            HStack(spacing: 8) {
                ShatlButton(
                    title: localized("onboarding.action.close", defaultValue: "Закрыть"),
                    role: .borderedNeutral,
                    action: finish
                )

                ShatlButton(
                    title: localized("onboarding.action.next", defaultValue: "Далее"),
                    role: .borderedColored,
                    action: goNext
                )
            }
        case .data:
            HStack(spacing: 8) {
                ShatlButton(
                    title: localized("onboarding.action.not_now", defaultValue: "Не сейчас"),
                    role: .borderedNeutral,
                    action: goNext
                )

                ShatlButton(
                    title: localized("onboarding.action.help_development", defaultValue: "Помочь развитию"),
                    role: .borderedColored
                ) {
                    onEnableUsageStatistics()
                    goNext()
                }
            }
        case .done:
            HStack(spacing: 8) {
                ShatlButton(
                    title: localized("onboarding.action.settings", defaultValue: "Настройки"),
                    role: .borderedNeutral,
                    action: openSettingsAndFinish
                )

                ShatlButton(
                    title: localized("onboarding.action.get_started", defaultValue: "Начать"),
                    role: .borderedColored,
                    action: finish
                )
            }
        }
    }

    private var expandedCardDescription: some View {
        VStack(alignment: .leading, spacing: 8) {
            plainDescription(
                "onboarding.expanded_card.description.lead",
                defaultValue: "Так будут выглядеть загрузки — каждая в своей карточке."
            )

            Text("\(expandedDescriptionPrefix)\(expandedDescriptionIcon)\(expandedDescriptionSuffix)")
                .shatlTypography(Typography.bodyRegular)
                .foregroundStyle(Colors.typographySecondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var expandedDescriptionPrefix: Text {
        Text(
            localized(
                "onboarding.expanded_card.description.prefix",
                defaultValue: "Нажмите кнопку "
            )
        )
    }

    private var expandedDescriptionIcon: Text {
        Text(Image(systemName: "rectangle.expand.vertical"))
            .foregroundColor(Colors.accentColored)
    }

    private var expandedDescriptionSuffix: Text {
        Text(
            localized(
                "onboarding.expanded_card.description.suffix",
                defaultValue: " в правом верхнем углу, чтобы увидеть больше данных: сиды, пиры, размер и раздачу. Нажмите ещё раз, чтобы свернуть карточку."
            )
        )
    }

    private func plainDescription(_ key: String, defaultValue: String) -> some View {
        Text(localized(key, defaultValue: defaultValue))
            .shatlTypography(Typography.bodyRegular)
            .foregroundStyle(Colors.typographySecondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func localized(_ key: String, defaultValue: String) -> String {
        L10n.string(key, localeOverride: localeOverride, defaultValue: defaultValue)
    }

    private func goNext() {
        guard let nextStep = step.next else { return }

        withAnimation(Motion.onboardingStepChange) {
            step = nextStep
        }
    }

    private func finish() {
        onClose()
    }

    private func openSettingsAndFinish() {
        openSettings()
        finish()
    }

}

enum OnboardingStep: Int, CaseIterable {
    case welcome = 1
    case expandedCard
    case data
    case done

    var next: OnboardingStep? {
        OnboardingStep(rawValue: rawValue + 1)
    }

}

#if DEBUG
#Preview("Onboarding Flow") {
    OnboardingFlowView()
        .environmentObject(AccentState())
        .shatlTypographyProfile(localeOverride: .russian)
        .frame(width: OnboardingWindowLayout.windowSize.width, height: OnboardingWindowLayout.windowSize.height)
}
#endif
