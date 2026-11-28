# Карта организации SwiftUIApp и ShatlCore

Распределение кода приложения по назначению после реорганизации Styles. Исходная точка — локальный main `09706a08`; Styles, LibtorrentShim, ресурсы и расположение Tests сохраняются.

Карта охватывает 126 исходников и 465 единиц переноса в 144 файлах. Большинство файлов перемещается целиком. Из четырёх крупных UI-файлов выделяются самостоятельные компоненты и модели; AppStore, AddTorrentReviewContent и приватные группы с несколькими потребителями сохраняются целиком. Уровни доступа и тела объявлений не меняются.

## Этапы

| Этап | Область | Файлы назначения |
|---|---|---|
| platform | Запуск, интеграции macOS, локализация | 22 |
| views | Экраны, компоненты, layout и модели UI | 53 |
| core-models | Состояние, добавление, настройки, представления загрузок | 33 |
| core-services | Очередь, сессия, файловая система, сеть, телеметрия | 36 |

После каждого этапа — профильные тесты вместе с компиляцией. После полного переноса — весь XCTest suite и Release. Исходные 1070 тестов и Release уже проверены на том же коде в завершённой реорганизации Styles; результаты зафиксированы в STYLES_REORGANIZATION_RESULT.md.

## Целые файлы и владельцы

| Исходник относительно App | Основное назначение относительно App |
|---|---|
| `ShatlCore/Models/AddTorrentDraft.swift` | `ShatlCore/Addition/Models/AddTorrentDraft.swift` |
| `ShatlCore/Models/AddTorrentSource.swift` | `ShatlCore/Addition/Models/AddTorrentSource.swift` |
| `ShatlCore/Models/AppPreferences.swift` | `ShatlCore/Preferences/AppPreferences.swift` |
| `ShatlCore/Models/MaterializedSelectionFootprint.swift` | `ShatlCore/Filesystem/Payload/MaterializedSelectionFootprint.swift` |
| `ShatlCore/Models/Metrics.swift` | `ShatlCore/Transfers/Metrics/Metrics.swift` |
| `ShatlCore/Models/MetricsDisplayRules.swift` | `ShatlCore/Transfers/Metrics/MetricsDisplayRules.swift` |
| `ShatlCore/Models/SessionPersistenceIssue.swift` | `ShatlCore/Persistence/Session/SessionPersistenceIssue.swift` |
| `ShatlCore/Models/SessionRestoreEntry.swift` | `ShatlCore/Persistence/Session/SessionRestoreEntry.swift` |
| `ShatlCore/Models/SessionSnapshot.swift` | `ShatlCore/Persistence/Session/SessionSnapshot.swift` |
| `ShatlCore/Models/TorrentErrorState.swift` | `ShatlCore/Errors/TorrentErrorState.swift` |
| `ShatlCore/Models/TorrentMetrics.swift` | `ShatlCore/Torrents/Models/TorrentMetrics.swift` |
| `ShatlCore/Models/TorrentPersistentIssue.swift` | `ShatlCore/Errors/TorrentPersistentIssue.swift` |
| `ShatlCore/Models/TorrentProgressBarSteps.swift` | `ShatlCore/Torrents/Presentation/TorrentProgressBarSteps.swift` |
| `ShatlCore/Models/TorrentRecord.swift` | `ShatlCore/Torrents/Models/TorrentRecord.swift` |
| `ShatlCore/Models/TorrentRemovalPolicy.swift` | `ShatlCore/Torrents/Removal/TorrentRemovalPolicy.swift` |
| `ShatlCore/Models/TorrentStatus.swift` | `ShatlCore/Torrents/Models/TorrentStatus.swift` |
| `ShatlCore/Models/UsageTelemetry.swift` | `ShatlCore/Telemetry/UsageTelemetry.swift` |
| `ShatlCore/Services/AdaptiveDownloadTaster.swift` | `ShatlCore/Queue/AdaptiveDownloadTaster.swift` |
| `ShatlCore/Services/AppPreferencesStore.swift` | `ShatlCore/Preferences/AppPreferencesStore.swift` |
| `ShatlCore/Services/AutomaticQuitCoordinator.swift` | `ShatlCore/Lifecycle/Termination/AutomaticQuitCoordinator.swift` |
| `ShatlCore/Services/AutomaticRemovalCoordinator.swift` | `ShatlCore/Torrents/Removal/AutomaticRemovalCoordinator.swift` |
| `ShatlCore/Services/BookmarkStore.swift` | `ShatlCore/Persistence/Bookmarks/BookmarkStore.swift` |
| `ShatlCore/Services/DiskIssueDetector.swift` | `ShatlCore/Filesystem/Payload/DiskIssueDetector.swift` |
| `ShatlCore/Services/DiskSpaceReader.swift` | `ShatlCore/Filesystem/Space/DiskSpaceReader.swift` |
| `ShatlCore/Services/DownloadQueuePolicy.swift` | `ShatlCore/Queue/DownloadQueuePolicy.swift` |
| `ShatlCore/Services/DownloadTasterModel.swift` | `ShatlCore/Queue/DownloadTasterModel.swift` |
| `ShatlCore/Services/ExternalOpenRouter.swift` | `ShatlCore/Addition/Opening/ExternalOpenRouter.swift` |
| `ShatlCore/Services/IdleSleepController.swift` | `ShatlCore/Lifecycle/Sleep/IdleSleepController.swift` |
| `ShatlCore/Services/NetworkReachability.swift` | `ShatlCore/Networking/NetworkReachability.swift` |
| `ShatlCore/Services/OriginalTorrentRemoval.swift` | `ShatlCore/Filesystem/OriginalTorrent/OriginalTorrentRemoval.swift` |
| `ShatlCore/Services/PhysicalNetworkMonitor.swift` | `ShatlCore/Networking/PhysicalNetworkMonitor.swift` |
| `ShatlCore/Services/ResumeDataStore.swift` | `ShatlCore/Persistence/Resume/ResumeDataStore.swift` |
| `ShatlCore/Services/SecureTorrentPayloadFileSystem.swift` | `ShatlCore/Filesystem/Payload/SecureTorrentPayloadFileSystem.swift` |
| `ShatlCore/Services/SessionRestoreCoordinator.swift` | `ShatlCore/Persistence/Session/SessionRestoreCoordinator.swift` |
| `ShatlCore/Services/SessionStore.swift` | `ShatlCore/Persistence/Session/SessionStore.swift` |
| `ShatlCore/Services/ShatlDirectories.swift` | `ShatlCore/Persistence/ShatlDirectories.swift` |
| `ShatlCore/Services/SingleInstanceLock.swift` | `ShatlCore/Lifecycle/SingleInstance/SingleInstanceLock.swift` |
| `ShatlCore/Services/TorrentArchiveStore.swift` | `ShatlCore/Persistence/Archives/TorrentArchiveStore.swift` |
| `ShatlCore/Services/TorrentEngine.swift` | `ShatlCore/Engine/TorrentEngine.swift` |
| `ShatlCore/Services/TorrentPayloadDeletionService.swift` | `ShatlCore/Filesystem/Payload/TorrentPayloadDeletionService.swift` |
| `ShatlCore/Services/TorrentPayloadLocator.swift` | `ShatlCore/Filesystem/Payload/TorrentPayloadLocator.swift` |
| `ShatlCore/Services/UsageTelemetrySender.swift` | `ShatlCore/Telemetry/UsageTelemetrySender.swift` |
| `ShatlCore/Services/UsageTelemetryStore.swift` | `ShatlCore/Telemetry/UsageTelemetryStore.swift` |
| `ShatlCore/Store/AddTorrentReviewModel.swift` | `ShatlCore/Addition/Review/AddTorrentReviewModel.swift` |
| `ShatlCore/Store/AppStore.swift` | `ShatlCore/State/AppStore.swift` |
| `ShatlCore/Support/AddTorrentReviewStage.swift` | `ShatlCore/Addition/Review/AddTorrentReviewStage.swift` |
| `ShatlCore/Support/AppUIState.swift` | `ShatlCore/State/AppUIState.swift` |
| `ShatlCore/Support/CardSimplificationLevel.swift` | `ShatlCore/Torrents/Presentation/CardSimplificationLevel.swift` |
| `ShatlCore/Support/DiskSpaceCheck.swift` | `ShatlCore/Filesystem/Space/DiskSpaceCheck.swift` |
| `ShatlCore/Support/DockSpeedBadgeModel.swift` | `ShatlCore/Transfers/Dock/DockSpeedBadgeModel.swift` |
| `ShatlCore/Support/DownloadQueueJournal.swift` | `ShatlCore/Queue/Diagnostics/DownloadQueueJournal.swift` |
| `ShatlCore/Support/DraggedDownload.swift` | `ShatlCore/Addition/Opening/DraggedDownload.swift` |
| `ShatlCore/Support/MenuBarSpeedState.swift` | `ShatlCore/Transfers/MenuBar/MenuBarSpeedState.swift` |
| `ShatlCore/Support/OriginalTorrentRemovalNotice.swift` | `ShatlCore/Filesystem/OriginalTorrent/OriginalTorrentRemovalNotice.swift` |
| `ShatlCore/Support/OriginalTorrentTrace.swift` | `ShatlCore/Filesystem/OriginalTorrent/OriginalTorrentTrace.swift` |
| `ShatlCore/Support/PortForwardingIndicator.swift` | `ShatlCore/Networking/PortForwardingIndicator.swift` |
| `ShatlCore/Support/ShatlErrorCatalog.swift` | `ShatlCore/Errors/ShatlErrorCatalog.swift` |
| `ShatlCore/Support/ShatlLog.swift` | `ShatlCore/Diagnostics/ShatlLog.swift` |
| `ShatlCore/Support/ShatlTerminationPreparing.swift` | `ShatlCore/Lifecycle/Termination/ShatlTerminationPreparing.swift` |
| `ShatlCore/Support/TorrentBehaviorPresentation.swift` | `ShatlCore/Torrents/Presentation/TorrentBehaviorPresentation.swift` |
| `ShatlCore/Support/TorrentListScrollPace.swift` | `ShatlCore/Torrents/List/TorrentListScrollPace.swift` |
| `ShatlCore/Support/TorrentListSelection.swift` | `ShatlCore/Torrents/Selection/TorrentListSelection.swift` |
| `ShatlCore/Support/TorrentPathSafety.swift` | `ShatlCore/Filesystem/Payload/TorrentPathSafety.swift` |
| `ShatlCore/Support/TorrentPresentation.swift` | `ShatlCore/Torrents/Presentation/TorrentPresentation.swift` |
| `ShatlCore/Support/TorrentRowState.swift` | `ShatlCore/Torrents/Presentation/TorrentRowState.swift` |
| `ShatlCore/Support/TorrentRowUpdateConductor.swift` | `ShatlCore/Torrents/Presentation/TorrentRowUpdateConductor.swift` |
| `ShatlCore/Support/TorrentTransferTotals.swift` | `ShatlCore/Transfers/Metrics/TorrentTransferTotals.swift` |
| `ShatlCore/Support/TorrentUserNotification.swift` | `ShatlCore/Notifications/TorrentUserNotification.swift` |
| `ShatlCore/Support/TransferRateLimitNotice.swift` | `ShatlCore/Transfers/Limits/TransferRateLimitNotice.swift` |
| `SwiftUIApp/Bootstrap/AppEnvironment.swift` | `SwiftUIApp/Bootstrap/AppEnvironment.swift` |
| `SwiftUIApp/Bootstrap/DockIconAppearance.swift` | `SwiftUIApp/Integrations/Dock/DockIconAppearance.swift` |
| `SwiftUIApp/Bootstrap/L10n.swift` | `SwiftUIApp/Localization/L10n.swift` |
| `SwiftUIApp/Bootstrap/MacTorrentUserEventNotifier.swift` | `SwiftUIApp/Integrations/Notifications/MacTorrentUserEventNotifier.swift` |
| `SwiftUIApp/Bootstrap/ShatlApp.swift` | `SwiftUIApp/Bootstrap/ShatlApp.swift` |
| `SwiftUIApp/Bootstrap/ShatlAppDelegate.swift` | `SwiftUIApp/Bootstrap/Lifecycle/ShatlAppDelegate.swift` |
| `SwiftUIApp/Bootstrap/ShatlCommands.swift` | `SwiftUIApp/Bootstrap/Commands/ShatlCommands.swift` |
| `SwiftUIApp/Bootstrap/ShatlDockSpeedBadges.swift` | `SwiftUIApp/Integrations/Dock/ShatlDockSpeedBadges.swift` |
| `SwiftUIApp/Bootstrap/ShatlMain.swift` | `SwiftUIApp/Bootstrap/ShatlMain.swift` |
| `SwiftUIApp/Bootstrap/ShatlMenuBarSpeeds.swift` | `SwiftUIApp/Integrations/MenuBar/ShatlMenuBarSpeeds.swift` |
| `SwiftUIApp/Bootstrap/ShatlSecondaryInstance.swift` | `SwiftUIApp/Bootstrap/SingleInstance/ShatlSecondaryInstance.swift` |
| `SwiftUIApp/Bootstrap/ShatlTerminationFlow.swift` | `SwiftUIApp/Bootstrap/Lifecycle/ShatlTerminationFlow.swift` |
| `SwiftUIApp/Bootstrap/ShatlTerminationRequestDispatcher.swift` | `SwiftUIApp/Bootstrap/Lifecycle/ShatlTerminationRequestDispatcher.swift` |
| `SwiftUIApp/Bootstrap/ShatlUpdaterController.swift` | `SwiftUIApp/Integrations/Updates/ShatlUpdaterController.swift` |
| `SwiftUIApp/Components/DockSpeedBadgeView.swift` | `SwiftUIApp/Integrations/Dock/DockSpeedBadgeView.swift` |
| `SwiftUIApp/Components/MenuBarSpeedImage.swift` | `SwiftUIApp/Integrations/MenuBar/MenuBarSpeedImage.swift` |
| `SwiftUIApp/Components/MenuBarSpeedNumbersView.swift` | `SwiftUIApp/Integrations/MenuBar/MenuBarSpeedNumbersView.swift` |
| `SwiftUIApp/Support/MacDeviceSymbol.swift` | `SwiftUIApp/Support/MacDeviceSymbol.swift` |
| `SwiftUIApp/Support/MacNotificationAuthorizationRequester.swift` | `SwiftUIApp/Integrations/Notifications/MacNotificationAuthorizationRequester.swift` |
| `SwiftUIApp/Support/ShatlLinks.swift` | `SwiftUIApp/Support/ShatlLinks.swift` |
| `SwiftUIApp/Support/ShatlSearchQueryDisplay.swift` | `SwiftUIApp/Localization/ShatlSearchQueryDisplay.swift` |
| `SwiftUIApp/Support/ShatlThirdPartyComponent.swift` | `SwiftUIApp/Views/Settings/About/ShatlThirdPartyComponent.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentAliasLabel.swift` | `SwiftUIApp/Views/AddTorrent/Review/Parameters/AddTorrentAliasLabel.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentCloseQuestion.swift` | `SwiftUIApp/Views/AddTorrent/Dialogs/AddTorrentCloseQuestion.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentEntryView.swift` | `SwiftUIApp/Views/AddTorrent/Entry/AddTorrentEntryView.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentOriginalRemovalRow.swift` | `SwiftUIApp/Views/AddTorrent/Review/Parameters/AddTorrentOriginalRemovalRow.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentQuitQuestion.swift` | `SwiftUIApp/Views/AddTorrent/Dialogs/AddTorrentQuitQuestion.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentReviewView.swift` | `SwiftUIApp/Views/AddTorrent/Review/AddTorrentReviewView.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentReviewWindowCloseGuard.swift` | `SwiftUIApp/Views/AddTorrent/Review/Window/AddTorrentReviewWindowCloseGuard.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentSkipQuestion.swift` | `SwiftUIApp/Views/AddTorrent/Dialogs/AddTorrentSkipQuestion.swift` |
| `SwiftUIApp/Views/AddTorrent/AddTorrentSummary.swift` | `SwiftUIApp/Views/AddTorrent/Review/Summary/AddTorrentSummary.swift` |
| `SwiftUIApp/Views/Main/AutomaticQuitPresentation.swift` | `SwiftUIApp/Views/Main/AutomaticQuit/AutomaticQuitPresentation.swift` |
| `SwiftUIApp/Views/Main/EmptyStateView.swift` | `SwiftUIApp/Views/Main/Empty/EmptyStateView.swift` |
| `SwiftUIApp/Views/Main/MainWindowDropScreen.swift` | `SwiftUIApp/Views/Main/Drop/MainWindowDropScreen.swift` |
| `SwiftUIApp/Views/Main/MainWindowStage.swift` | `SwiftUIApp/Views/Main/MainWindowStage.swift` |
| `SwiftUIApp/Views/Main/MainWindowView.swift` | `SwiftUIApp/Views/Main/MainWindowView.swift` |
| `SwiftUIApp/Views/Main/TransferRateLimitBadge.swift` | `SwiftUIApp/Views/Main/Transfers/TransferRateLimitBadge.swift` |
| `SwiftUIApp/Views/Onboarding/OnboardingExpandedCardStepView.swift` | `SwiftUIApp/Views/Onboarding/OnboardingExpandedCardStepView.swift` |
| `SwiftUIApp/Views/Onboarding/OnboardingFlowView.swift` | `SwiftUIApp/Views/Onboarding/OnboardingFlowView.swift` |
| `SwiftUIApp/Views/Onboarding/OnboardingWindowSizeLock.swift` | `SwiftUIApp/Views/Onboarding/Window/OnboardingWindowSizeLock.swift` |
| `SwiftUIApp/Views/Settings/OriginalTorrentRemovalOptions.swift` | `SwiftUIApp/Views/Shared/Removal/OriginalTorrentRemovalOptions.swift` |
| `SwiftUIApp/Views/Settings/SettingsWindowCloseReader.swift` | `SwiftUIApp/Views/Settings/Window/SettingsWindowCloseReader.swift` |
| `SwiftUIApp/Views/Settings/ShatlSettingsView.swift` | `SwiftUIApp/Views/Settings/ShatlSettingsView.swift` |
| `SwiftUIApp/Views/Settings/TrackerProbeSettingsSection.swift` | `SwiftUIApp/Views/Settings/Downloads/TrackerProbeSettingsSection.swift` |
| `SwiftUIApp/Views/Settings/TransferRateSliders.swift` | `SwiftUIApp/Views/Settings/Downloads/TransferRateSliders.swift` |
| `SwiftUIApp/Views/Shared/AutomaticRemovalCaption.swift` | `SwiftUIApp/Views/Shared/Removal/AutomaticRemovalCaption.swift` |
| `SwiftUIApp/Views/Shared/TorrentFileNavigationPresenter.swift` | `SwiftUIApp/Views/Torrents/Navigation/TorrentFileNavigationPresenter.swift` |
| `SwiftUIApp/Views/Shared/TorrentRemovalDialogPresenter.swift` | `SwiftUIApp/Views/Torrents/Removal/TorrentRemovalDialogPresenter.swift` |
| `SwiftUIApp/Views/Shared/TorrentSelectionActions.swift` | `SwiftUIApp/Views/Torrents/Selection/TorrentSelectionActions.swift` |
| `SwiftUIApp/Views/Torrents/BadgeSlotExperiment.swift` | `SwiftUIApp/Views/Torrents/Experiments/BadgeSlotExperiment.swift` |
| `SwiftUIApp/Views/Torrents/SavedDownloadInfoPopover.swift` | `SwiftUIApp/Views/Torrents/Card/SavedDownloadInfoPopover.swift` |
| `SwiftUIApp/Views/Torrents/TorrentBehaviorBadge.swift` | `SwiftUIApp/Views/Torrents/Card/TorrentBehaviorBadge.swift` |
| `SwiftUIApp/Views/Torrents/TorrentCardHoverIntent.swift` | `SwiftUIApp/Views/Torrents/Card/TorrentCardHoverIntent.swift` |
| `SwiftUIApp/Views/Torrents/TorrentCardView.swift` | `SwiftUIApp/Views/Torrents/Card/TorrentCardView.swift` |
| `SwiftUIApp/Views/Torrents/TorrentListScrollDriver.swift` | `SwiftUIApp/Views/Torrents/List/TorrentListScrollDriver.swift` |
| `SwiftUIApp/Views/Torrents/TorrentListScrollSpeedometer.swift` | `SwiftUIApp/Views/Torrents/List/TorrentListScrollSpeedometer.swift` |
| `SwiftUIApp/Views/Torrents/TorrentListView.swift` | `SwiftUIApp/Views/Torrents/List/TorrentListView.swift` |

## Выделяемые компоненты

| Назначение | Объявления из исходника |
|---|---|
| `SwiftUIApp/Views/AddTorrent/Review/Layout/AddTorrentReviewLayout.swift` | `AddTorrentReviewRowLookup` (AddTorrentReviewView.swift:118–140)<br>`AddTorrentInitialFolderExpansion` (AddTorrentReviewView.swift:142–146)<br>`AddTorrentReviewLayout` (AddTorrentReviewView.swift:449–575)<br>`AddTorrentReviewSelectionIndicator` (AddTorrentReviewView.swift:577–588) |
| `SwiftUIApp/Views/AddTorrent/Review/Search/AddTorrentFileSearchProjection.swift` | `AddTorrentFileSearchProjection` (AddTorrentReviewView.swift:148–192)<br>`AddTorrentSearchFolderExpansion` (AddTorrentReviewView.swift:194–208) |
| `SwiftUIApp/Views/AddTorrent/Review/Summary/AddTorrentTextSegment.swift` | `AddTorrentTextSegment` (AddTorrentReviewView.swift:210–220)<br>`AddTorrentTextSegmentSpacing` (AddTorrentReviewView.swift:222–262) |
| `SwiftUIApp/Views/Main/Session/SessionLoadBlockingView.swift` | `SessionRestoreStatusTiming` (MainWindowView.swift:11–18)<br>`SessionLoadBlockingView` (MainWindowView.swift:1053–1179) |
| `SwiftUIApp/Views/Main/Selection/ShatlSelectionCountBar.swift` | `ShatlSelectionCountBar` (MainWindowView.swift:909–955) |
| `SwiftUIApp/Views/Main/Messages/ShatlLineMessageBar.swift` | `ShatlLineMessageBarButton` (MainWindowView.swift:958–966)<br>`ShatlLineMessageBar` (MainWindowView.swift:970–1023) |
| `SwiftUIApp/Views/Main/Messages/ShatlUpdateMessageView.swift` | `ShatlUpdateMessageView` (MainWindowView.swift:1025–1051) |
| `SwiftUIApp/Views/Settings/Navigation/ShatlSettingsNavigation.swift` | `ShatlSettingsNavigation` (ShatlSettingsView.swift:8–13) |
| `SwiftUIApp/Views/Shared/Telemetry/DataCollectionInfo.swift` | `DataCollectionInfoStyle` (ShatlSettingsView.swift:837–840)<br>`DataCollectionInfo` (ShatlSettingsView.swift:842–881)<br>`DataCollectionCard` (ShatlSettingsView.swift:883–905)<br>`DataCollectionChecklistItem` (ShatlSettingsView.swift:907–925)<br>`DataCollectionGroup` (ShatlSettingsView.swift:927–958)<br>`DataCollectionItem` (ShatlSettingsView.swift:962–997) |
| `SwiftUIApp/Views/Settings/About/AboutSettingsFooter.swift` | `AboutLink` (ShatlSettingsView.swift:1172–1200)<br>`AboutSettingsFooter` (ShatlSettingsView.swift:1203–1236) |
| `SwiftUIApp/Views/Settings/Downloads/ShatlPerformanceProfileSpeedometer.swift` | `extension AppPerformanceProfile.speedometerLevel` (ShatlSettingsView.swift:1250–1259)<br>`ShatlPerformanceProfileSpeedometer` (ShatlSettingsView.swift:1262–1351) |
| `SwiftUIApp/Views/Settings/Behavior/BehaviorIntroductionMessage.swift` | `BehaviorIntroductionMessage` (ShatlSettingsView.swift:2025–2041) |
| `SwiftUIApp/Views/Torrents/Card/TorrentCardLayout.swift` | `TorrentCardLayout` (TorrentCardView.swift:6–26) |
| `SwiftUIApp/Views/Torrents/Card/TorrentNameHeaderLayout.swift` | `TorrentNameHeaderLayout` (TorrentCardView.swift:30–90) |
| `SwiftUIApp/Views/Shared/Progress/ShatlDownloadProgressBar.swift` | `TorrentProgressFillShape` (TorrentCardView.swift:111–135)<br>`ShatlDownloadProgressBar` (TorrentCardView.swift:1754–1782) |
| `SwiftUIApp/Views/Torrents/Card/TorrentStatusBadgeContent.swift` | `TorrentStatusBadgeContent` (TorrentCardView.swift:212–238) |
| `SwiftUIApp/Views/Torrents/Experiments/BehaviorBadgeExperimentSlot.swift` | `BehaviorBadgeExperimentSlot` (TorrentCardView.swift:1610–1635) |
| `SwiftUIApp/Views/Torrents/Selection/ShatlGroupSeedingMenuToggle.swift` | `ShatlGroupSeedingMenuToggle` (TorrentCardView.swift:1785–1805) |

## Частные зависимости

- Ключи окружения и приватные помощники сохраняются с владельцами; 77 именованных приватных групп проверены по ссылкам внутри исходника.
- Приватное расширение AppPerformanceProfile разделяется по двум членам: settingsTitleKey остаётся с Settings, speedometerLevel — со спидометром. Оба расширения остаются private.
- TorrentProgressFillShape переносится вместе с ShatlDownloadProgressBar. Форма не используется основной карточкой напрямую.
- DataCollectionInfo переносится вместе со своими карточками, checklist и моделями. Им пользуются Settings и onboarding.
- AppStore сохраняет все свои расширения в одном файле: его методы и доступ к состоянию не перераспределяются.
- Граница libtorrent сохраняется: движок/шим не переносится в UI. Все новые папки остаются частями модуля Shatl.
- В ShatlTerminationRequestDispatcherTests меняется только прямая ссылка на перенесённый Swift-файл; сам тест остаётся на месте.

APP_MIGRATION_MAP.json содержит точные диапазоны и хеши токенов для каждой единицы, хеши исходников и назначения. Данные относятся к исходному состоянию до переноса.
