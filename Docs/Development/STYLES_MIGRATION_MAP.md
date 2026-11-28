# Карта переносов Styles и зависимостей

Карта задаёт распределение существующего кода Styles по 47 файлам без изменения поведения приложения. Основание — направление из `REORGANIZATION_PROMPT_FOR_AGENT.md`, уточнённое по текущим исходникам. Исходный промт и `REORGANIZATION_PLAN.md` сохраняются без изменений.

Дата проверки: 2026-11-28. Исходный коммит: `88c9e6158e814c4cb1e6daef4c1b56f22d6ff139`. Все пути назначения ниже отсчитываются от `App/SwiftUIApp/Styles/`. Номера строк относятся к исходному состоянию; после первого переноса ориентироваться на имя объявления и манифест, а не на сдвинувшиеся строки.

## Границы изменения

Переносить существующие объявления, связанные комментарии и атрибуты. Имена типов и методов, уровни доступа, значения токенов, формулы, строки, SwiftUI-иерархия, порядок модификаторов, идентичность представлений и состояние остаются прежними. Сохранить `@MainActor`, `nonisolated`, `nonisolated(unsafe)` и все `#if DEBUG`, в том числе вложенные в типы. Не добавлять отсутствующие в коде компоненты ради целевого дерева.

Это распределение файлов внутри модуля `Shatl`. Папки не становятся модулями, и новых импортов вида `Styles.Components` нет. На первом переносе сохранять объединение исходных framework imports для каждого назначения; оно записано в JSON. Например, графика шрифтов сохраняет CoreText, а проигрыватель — Combine. Само изменение структуры не требует правок проекта: `App` уже подключена к target `Shatl` через `PBXFileSystemSynchronizedRootGroup` (`Shatl.xcodeproj/project.pbxproj:52–57,130–136`).

Существующий `?? Docs/` сохраняется. Реорганизацию проводить без включения посторонней работы и без автоматического коммита всех изменений. При изменении исходников после этой проверки сначала обновить соответствующие строки карты и контрольные суммы.

## Результаты проверки карты

| Проверка | Результат |
|---|---|
| Исходники | 12 файлов, 7297 строк |
| Объявления верхнего уровня | 155 блоков, включая расширения и функции; содержимое `#if` учитывается |
| Разделяемые расширения | 2: `EnvironmentValues` и `View` в `Motion.swift` |
| Единицы переноса после разделения расширений | 164; каждой назначен ровно один файл |
| Файлы назначения | 47 |
| Именованные приватные объявления | 44 блока; ссылки на них внутри исходного файла остаются в том же файле назначения |
| Планируемое расширение доступа | 0 |
| Пробная сборка текстов файлов во временной папке | 47 файлов без диагностик SwiftParser |
| Сохранение Swift-токенов | У всех 164 единиц совпала последовательность токенов, включая атрибуты, модификаторы и тела |
| Условия верхнего уровня | У всех 164 единиц сохранены исходные условия компиляции |
| Внешние потребители | Найдены синтаксические ссылки в 52 файлах App и Tests за пределами Styles |

«Проверенная карта» означает проверку полноты, синтаксиса пробной раскладки, сохранности токенов и указанных связей. Она не означает успешную компиляцию или визуальную проверку будущей реорганизации: Xcode build и тесты приложения на этапе карты не запускались. Зависимости собраны по токенам SwiftSyntax и именам квалифицированных членов, дополнены проверкой конструкторов палитры; это не семантическое разрешение перегрузок компилятором. Для `#if DEBUG` связи диагностики действуют только в Debug.

Машиночитаемая версия — `STYLES_MIGRATION_MAP.json`: хеши всех 12 исходников, 164 точных диапазона, назначения, условия, импорты, связи между файлами и внешние потребители с первыми строками ссылок. `token_sha256` — SHA-256 от UTF-8 JSON-массива текстов токенов с `ensure_ascii=False` и разделителями `,`/`:`; `source_span_sha256` — SHA-256 исходных строк диапазона с переводами строк. Хеш всего файла проверяет также комментарии вне диапазонов объявлений.

## Решения о структуре

- `DesignTokens` содержит палитру, цвета, типографику, значения анимаций, геометрию и модели теней. Применение теней вынесено в `Components/Surface`. `Typography.swift` на этом проходе переносится целиком с модификаторами и наблюдением масштаба окна: его приватные связи не разрываются.
- `Brand` объединяет вордмарк и логомарк. Обе картинки уже используют общие шрифтовые оси, проигрыватель и `ShatlTypeWordmarkArtwork`; искусственно разделять их жизненный цикл не требуется. `ShatlLogomarkFrame` остаётся рядом с Artwork как вычисление общего кадра.
- Каждый компонент переезжает вместе с приватными помощниками. Отдельных общих `Helpers.swift`, `Shapes.swift`, `Misc` и `Utilities/EnvironmentKeys.swift` нет. Ключи окружения и их аксессоры остаются рядом со своей функцией.
- Нижние чипы и их общая поверхность находятся в `Components/BottomChip`, тень и данные демо-карточки — вместе с ней, формы спидометра — в `Components/Performance`, формы оконных кнопок — в `Components/Window`.
- Маленький `ShatlMetricGroupSet` выделяется отдельно по исходному направлению. Большие палитра и набор цветов не дробятся по искусственному пределу строк.

## Распределение по файлам

В таблицах перечислены все единицы переноса. `extension` переносится целиком с перечисленными членами, если не оговорено разделение. Указанный диапазон включает объявление; предшествующие поясняющие комментарии переносить с ним. Лицензионный заголовок нужен в каждом новом Swift-файле.

### DesignTokens

| Файл назначения | Содержимое и источник |
|---|---|
| `Colors.swift` | `extension Color (/// An sRGB colour written as Figma shows it: `Color(rgb: 0xF0F0F0)`. init(rgb: UInt32), /// An sRGB colour with its opacity in the last byte, as Radix writes /// transparent steps: `Color(rgba: 0xFFFFFF12)`. init(rgba: UInt32), /// A colour that is `light` in the light appearance and `dark` in the /// dark one. The system picks between them the way it does for an asset /// colour, so a window follows the theme set in Settings by itself. init(light: Color, dark: Color))` — `Colors.swift:9–31`<br>`extension NSColor (convenience init(rgba: UInt32))` — `Colors.swift:33–42`<br>`ShatlColor` — `Colors.swift:48–230`<br>`extension ShatlColor (Extra)` — `Colors.swift:232–281`<br>`extension ShatlColor (Wordmark)` — `Colors.swift:283–387`<br>`extension ShatlColor (InputCardActivationPulse)` — `Colors.swift:389–413`<br>`ShatlOklab` — `Colors.swift:417–427`<br>`ShatlWordmarkHue` — `Colors.swift:430–464`<br>`ShatlStatusBadgePalette` — `Colors.swift:499–575`<br>`ShatlSpeedMetricPalette` — `Colors.swift:577–598`<br>`extension ShatlColor (shadowKeyColor)` — `Colors.swift:740–743`<br>`extension ShatlColor (messageHeroBackground, statusBadgeBehaviorDefault, statusBadgeBehaviorHover, statusBadgeBehaviorDefaultMonochrome, statusBadgeBehaviorHoverMonochrome, statusTextBehaviorDefault, statusTextBehaviorHover, statusTextBehaviorDefaultMonochrome, statusTextBehaviorHoverMonochrome)` — `Colors.swift:830–841`<br>`extension ShatlColor (automaticQuitIcon)` — `Colors.swift:844–846`<br>`extension ShatlColor (statusBadgeBehaviorActiveDefault, statusBadgeBehaviorActiveHover, statusTextBehaviorActiveDefault, statusTextBehaviorActiveHover, statusBadgeBehaviorActiveDefaultMonochrome, statusBadgeBehaviorActiveHoverMonochrome, statusTextBehaviorActiveDefaultMonochrome, statusTextBehaviorActiveHoverMonochrome)` — `Colors.swift:848–857`<br>`extension ShatlColor (betaBadge, betaText, betaBadgeMonochrome, betaTextMonochrome)` — `Colors.swift:859–865` |
| `Motion.swift` | `ShatlMotion` — `Motion.swift:6–227` |
| `Palette.swift` | `ShatlPalette` — `Palette.swift:15–924`<br>`extension ShatlPalette (lime3, lime8, limeDark8, limeDark4, lime11, limeDark11, limeDark12, yellow3, yellowDark4, yellow11, yellowDark11, yellowDark12)` — `Palette.swift:927–940`<br>`extension ShatlPalette (mintDark6, mint8, mintDark9, mintDark10, mint1, mintDark1, mint2, mintDark2)` — `Palette.swift:942–951` |
| `Shadows.swift` | `ShatlShadowLayer` — `Colors.swift:600–617`<br>`ShatlShadowAppearance` — `Colors.swift:619–630`<br>`ShatlShadowToken` — `Colors.swift:632–644`<br>`ShatlShadow` — `Colors.swift:646–738` |
| `Tokens.swift` | `ShatlCornerRadius` — `Colors.swift:466–485`<br>`ShatlGlassTint` — `Colors.swift:487–495`<br>`ShatlIconSize` — `Elements.swift:24–26`<br>`ShatlSelectionMark` — `Elements.swift:41–48` |
| `Typography.swift` | `ShatlTypographyProfile` — `Typography.swift:7–10`<br>`ShatlTextStyleVariant` — `Typography.swift:12–20`<br>`ShatlTextStyle` — `Typography.swift:22–34`<br>`ShatlTypography` — `Typography.swift:36–69`<br>`extension AppLocaleOverride (shatlTypographyProfile)` — `Typography.swift:71–79`<br>`extension AppLocaleOverride (usesCJKTypographyScript, isCJKLocale)` — `Typography.swift:81–101`<br>`ShatlTypographyProfileEnvironmentKey` — `Typography.swift:103–105`<br>`extension EnvironmentValues (shatlTypographyProfile)` — `Typography.swift:107–112`<br>`ShatlTextStyleModifier` — `Typography.swift:114–123`<br>`extension View (shatlTypography, shatlTypographyProfile)` — `Typography.swift:125–133`<br>`ShatlTypographyProfileModifier` — `Typography.swift:135–151`<br>`ShatlWindowBackingScaleReader` — `Typography.swift:153–165`<br>`ShatlWindowBackingScaleView` — `Typography.swift:167–233` |

### Accent

| Файл назначения | Содержимое и источник |
|---|---|
| `AccentState.swift` | `ShatlAccentState` — `AccentState.swift:8–98`<br>`ShatlMonochromeAppearanceKey` — `AccentState.swift:100–102`<br>`ShatlSystemAccentKey` — `AccentState.swift:104–106`<br>`extension EnvironmentValues (shatlUsesMonochromeAppearance, shatlUsesSystemAccent, shatlAccent)` — `AccentState.swift:108–129`<br>`extension View (shatlMonochromeAppearance)` — `AccentState.swift:131–138` |

### Brand

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlBrandRenderingMode.swift` | `ShatlBrandRenderingMode` — `Graphics.swift:7–10` |
| `ShatlLogomarkBackground.swift` | `ShatlLogomarkBackground` — `Graphics.swift:237–257`<br>`ShatlLogomarkAppShape` — `Graphics.swift:619–649` |
| `ShatlLogomarkStar.swift` | `ShatlMonochromeStar` — `Graphics.swift:216–224`<br>`ShatlMorphCubicSegment` — `Graphics.swift:231–235`<br>`ShatlLogomarkStar` — `Graphics.swift:259–280`<br>`ShatlLogomarkStarMorphShape` — `Graphics.swift:651–741` |
| `ShatlTypeWordmark.swift` | `ShatlTypeWordmark` — `TypeWordmark.swift:14–122`<br>`ShatlTypeWordmarkShape` — `TypeWordmark.swift:128–139` |
| `ShatlTypeWordmarkArtwork.swift` | `ShatlLogomarkFrame` — `TypeWordmark.swift:142–171`<br>`ShatlTypeWordmarkArtwork` — `TypeWordmark.swift:736–810` |
| `ShatlTypeWordmarkMotion.swift` | `ShatlTypeWordmarkMotion` — `TypeWordmark.swift:180–579` |
| `ShatlTypeWordmarkPlayer.swift` | `ShatlTypeWordmarkPlayer` — `TypeWordmark.swift:583–719`<br>`ShatlAnyRandom` — `TypeWordmark.swift:721–727` |
| `ShatlWordmark.swift` | `ShatlWordmark` — `Graphics.swift:12–210`<br>`ShatlBrandTransition` — `Graphics.swift:226–229` |

### Components/Button

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlButton.swift` | `ShatlButtonRole` — `Elements.swift:18–22`<br>`ShatlButton` — `Elements.swift:116–272`<br>`ShatlPressedButtonStyle` — `Elements.swift:2739–2744` |
| `ShatlLinkButton.swift` | `ShatlLinkButton` — `Elements.swift:283–394` |

### Components/MessageBlock

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlMessageBlock.swift` | `ShatlMessageBlock` — `Elements.swift:396–479` |
| `ShatlMessageBlockDebugView.swift` | `ShatlMessageBlockDebugView` — `Elements.swift:2747–2810` **DEBUG** |
| `ShatlMessageBlockPrimary.swift` | `ShatlMessageBlockPrimaryButton` — `Elements.swift:483–504`<br>`ShatlMessageBlockPrimary` — `Elements.swift:513–783`<br>`ShatlMessageParts` — `Elements.swift:844–874` |
| `ShatlMessagePartsSequence.swift` | `ShatlMessagePartsSequence` — `Elements.swift:787–840` |

### Components/Settings

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlSettingsInputCard.swift` | `ShatlInputCardPulseColorKey` — `Elements.swift:7–9`<br>`extension EnvironmentValues (shatlInputCardPulseColor)` — `Elements.swift:11–16`<br>`ShatlSettingsInputCard` — `Elements.swift:1084–1381`<br>`extension ShatlSettingsInputCard (/// All symbol selectors share geometry, typography and pulse behaviour. /// Custom illustrations (the performance meters) keep their existing path. init( localizedTitle: String, systemImage: String, showsTitle: Bool = true, symbolRenderingMode: SymbolRenderingMode = .monochrome, isSelected: Bool, isEnabled: Bool = true, placement: ShatlSettingsInputCardPlacement = .standalone, action: @escaping () -> Void ))` — `Elements.swift:1383–1403`<br>`ShatlInputCardPulseHue` — `Elements.swift:1407–1422`<br>`ShatlSettingsInputCardButtonStyle` — `Elements.swift:1424–1428`<br>`ShatlSettingsInputCardPlacement` — `SettingsRowSurface.swift:62–72` |
| `ShatlSettingsInputCardGroup.swift` | `ShatlSettingsInputCardGroup` — `SettingsRowSurface.swift:74–81`<br>`ShatlSettingsGroupCaption` — `SettingsRowSurface.swift:83–98` |
| `ShatlSettingsParameter.swift` | `ShatlSettingsParameter` — `Elements.swift:876–888`<br>`ShatlSettingsParameterHeader` — `Elements.swift:890–911`<br>`ShatlSettingsParameterCaption` — `Elements.swift:913–971`<br>`ShatlSettingsParameterDivider` — `Elements.swift:973–981` |
| `ShatlSettingsRowSurface.swift` | `extension View (shatlSettingsRow)` — `SettingsRowSurface.swift:6–12`<br>`ShatlSettingsRowSurface` — `SettingsRowSurface.swift:14–58` |
| `ShatlSettingsToggleRow.swift` | `ShatlSettingsStatusDot` — `Elements.swift:985–993`<br>`ShatlSettingsToggleRow` — `Elements.swift:995–1082` |

### Components/Metric

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlMetricDiagnosticsContext.swift` | `MetricSetDiagnosticsContext` — `Elements.swift:69–83` **DEBUG**<br>`ShatlMetricSetDiagnosticsContextKey` — `Elements.swift:85–87` **DEBUG**<br>`extension EnvironmentValues (shatlMetricSetDiagnosticsContext)` — `Elements.swift:89–95` **DEBUG** |
| `ShatlMetricEnvironment.swift` | `ShatlMetricSetOutlinePulseEnabledKey` — `Motion.swift:231–233`<br>`ShatlMetricSetOutlineFlashTriggerKey` — `Motion.swift:235–237`<br>`ShatlDownloadSpeedOutlineFlashTriggerKey` — `Motion.swift:239–241`<br>`ShatlRollsMetricDigitsKey` — `Motion.swift:243–245`<br>`ShatlMetricSetOutlinePulseColorKey` — `Motion.swift:247–249`<br>`ShatlMetricSetOutlineFlashColorKey` — `Motion.swift:251–253`<br>`extension EnvironmentValues → shatlMetricSetOutlinePulseEnabled` — `Motion.swift:264–267`<br>`extension EnvironmentValues → shatlMetricSetOutlineFlashTrigger` — `Motion.swift:269–272`<br>`extension EnvironmentValues → shatlDownloadSpeedOutlineFlashTrigger` — `Motion.swift:274–277`<br>`extension EnvironmentValues → shatlRollsMetricDigits` — `Motion.swift:281–284`<br>`extension EnvironmentValues → shatlMetricSetOutlinePulseColor` — `Motion.swift:286–289`<br>`extension EnvironmentValues → shatlMetricSetOutlineFlashColor` — `Motion.swift:291–294` |
| `ShatlMetricGroup.swift` | `ShatlMetricGroup` — `Elements.swift:2617–2710` |
| `ShatlMetricGroupSet.swift` | `ShatlMetricGroupSet` — `Elements.swift:2712–2737` |
| `ShatlMetricItem.swift` | `FoldedSpeedAccessibility` — `Elements.swift:1811–1832`<br>`ShatlMetricItem` — `Elements.swift:1834–2028`<br>`extension ShatlTypography (metricIcon)` — `Elements.swift:2030–2042`<br>`MetricItemClip` — `Elements.swift:2046–2055` |
| `ShatlMetricLayout.swift` | `ShatlMetricLayout` — `Elements.swift:28–35` |
| `ShatlMetricSet.swift` | `MetricSetOutlineView` — `Elements.swift:2057–2090`<br>`ShatlMetricSet` — `Elements.swift:2092–2286`<br>`extension View (metricSetDiagnostics)` — `Elements.swift:2289–2301` **DEBUG**<br>`MetricSetDiagnosticsModifier` — `Elements.swift:2303–2464` **DEBUG**<br>`func hasMetricSetIconReplacement` — `Elements.swift:2468–2473`<br>`func metricSetDiagnosticsFields` — `Elements.swift:2476–2495` **DEBUG**<br>`func metricSetElapsedMilliseconds` — `Elements.swift:2497–2501` **DEBUG**<br>`func formatMetricSetNumber` — `Elements.swift:2503–2505` **DEBUG**<br>`func formatMetricSetNumber` — `Elements.swift:2507–2509` **DEBUG** |

### Components/Card

| Файл назначения | Содержимое и источник |
|---|---|
| `TorrentCardPreviewFocus.swift` | `ShatlIsCardPreviewKey` — `Motion.swift:255–257`<br>`ShatlCardPreviewFocusKey` — `Motion.swift:259–261`<br>`extension EnvironmentValues → shatlIsCardPreview` — `Motion.swift:297–300`<br>`extension EnvironmentValues → shatlCardPreviewFocus` — `Motion.swift:302–305`<br>`TorrentCardPreviewFocus` — `Motion.swift:310–329`<br>`TorrentCardPreviewElement` — `Motion.swift:332–344`<br>`TorrentCardPreviewBlur` — `Motion.swift:346–362`<br>`extension View → shatlCardPreviewBlur` — `Motion.swift:390–392`<br>`extension View → shatlFocusBlur` — `Motion.swift:395–398` |
| `TorrentCardPreviewView.swift` | `TorrentCardPreviewShadowStyle` — `Elements.swift:1430–1433`<br>`TorrentCardPreviewShadowModifier` — `Elements.swift:1437–1453`<br>`TorrentCardPreviewView` — `Elements.swift:1455–1700`<br>`extension TorrentRowState (previewDemo)` — `Elements.swift:1702–1756`<br>`extension TorrentRecord (previewDemo)` — `Elements.swift:1758–1799`<br>`TorrentCardPreviewHeightPreferenceKey` — `Elements.swift:1801–1807` |

### Components/BottomChip

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlBottomChipSurface.swift` | `ShatlBottomChipLayout` — `Elements.swift:50–66`<br>`ShatlBottomChipSurface` — `Elements.swift:2513–2525` |
| `ShatlInfoBottomSpeedChip.swift` | `ShatlInfoBottomSpeedChip` — `Elements.swift:2527–2562`<br>`ShatlInfoBottomMetricItem` — `Elements.swift:2564–2615` |

### Components/Motion

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlEndlessSwing.swift` | `ShatlEndlessSwing` — `EndlessMotion.swift:21–40` |
| `ShatlSelectionRefusalShake.swift` | `SelectionRefusalShake` — `Motion.swift:364–385`<br>`extension View → shatlSelectionRefusalShake` — `Motion.swift:402–404` |
| `ShatlWindowActivityStyle.swift` | `ShatlWindowActivityStyle` — `WindowActivityStyle.swift:11–28` |
| `ShatlWindowVisibilityReader.swift` | `ShatlTabIsShownKey` — `EndlessMotion.swift:42–44`<br>`extension EnvironmentValues (shatlTabIsShown)` — `EndlessMotion.swift:46–53`<br>`ShatlWindowVisibilityReader` — `EndlessMotion.swift:58–70`<br>`ShatlWindowVisibilityView` — `EndlessMotion.swift:72–134` |

### Components/Surface

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlShadow.swift` | `ShatlShadowModifier` — `Colors.swift:745–781`<br>`ShatlOutsideShadowModifier` — `Colors.swift:787–810`<br>`extension View (shatlShadow, shatlOutsideShadow)` — `Colors.swift:812–827` |

### Components/Performance

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlPerformanceSpeedometerShapes.swift` | `ShatlPerformanceSpeedometerLevel` — `Graphics.swift:282–286`<br>`ShatlPerformanceSpeedometerTrackShape` — `Graphics.swift:288–323`<br>`ShatlPerformanceSpeedometerProgressShape` — `Graphics.swift:325–389`<br>`ShatlPerformanceSpeedometerArrowShape` — `Graphics.swift:391–491`<br>`ShatlPerformanceSpeedometerCompactArrowShape` — `Graphics.swift:496–590`<br>`PerformanceSpeedometerPointMapper` — `Graphics.swift:743–752` |

### Components/Window

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlWindowButtonShapes.swift` | `ShatlWindowButtonCloseShape` — `Graphics.swift:592–599`<br>`ShatlWindowButtonMinimizeShape` — `Graphics.swift:601–608`<br>`ShatlWindowButtonExpandShape` — `Graphics.swift:610–617`<br>`WindowButtonPointMapper` — `Graphics.swift:754–765` |

### Components/Popover

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlPopover.swift` | `ShatlInfoPopoverLayout` — `Popover.swift:10–15`<br>`extension View (shatlPopover)` — `Popover.swift:17–28`<br>`ShatlLocalePopover` — `Popover.swift:30–41` |

### Components/Badge

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlBetaBadge.swift` | `ShatlBetaBadge` — `Elements.swift:2815–2829` |

### Components/Text

| Файл назначения | Содержимое и источник |
|---|---|
| `ShatlTextContent.swift` | `ShatlTextContent` — `Elements.swift:98–110` |

## Разделение общих расширений

Только два исходных блока делятся по членам. Для каждой группы создать обычный `extension EnvironmentValues` или `extension View`, не изменяя тела членов и не добавляя уровень доступа. Приватные ключи/модификаторы остаются в файле соответствующей группы.

| Источник | Члены | Назначение |
|---|---|---|
| `Motion.swift:263–306`, `EnvironmentValues` | `shatlMetricSetOutlinePulseEnabled`, `shatlMetricSetOutlineFlashTrigger`, `shatlDownloadSpeedOutlineFlashTrigger`, `shatlRollsMetricDigits`, `shatlMetricSetOutlinePulseColor`, `shatlMetricSetOutlineFlashColor` | `Components/Metric/ShatlMetricEnvironment.swift` |
| Тот же блок | `shatlIsCardPreview`, `shatlCardPreviewFocus` | `Components/Card/TorrentCardPreviewFocus.swift` |
| `Motion.swift:387–405`, `View` | `shatlCardPreviewBlur`, `shatlFocusBlur` | `Components/Card/TorrentCardPreviewFocus.swift` |
| Тот же блок | `shatlSelectionRefusalShake` | `Components/Motion/ShatlSelectionRefusalShake.swift` |

## Связи которые определяют границы файлов

| Группа | Обязательная совместность и зависимости |
|---|---|
| Вордмарк | `ShatlWordmark` и приватный `ShatlBrandTransition` — один файл. Wordmark вызывает Artwork и читает видимость окна/вкладки. |
| Шрифтовая геометрия | `ShatlTypeWordmarkShape` использует `ShatlTypeWordmark`; оба обслуживают два знака и остаются вместе. `ShatlTypeWordmark` зависит от сохранённого `ShatlBrandMark` из ShatlCore. |
| Проигрывание | `ShatlTypeWordmarkPlayer` и приватный `ShatlAnyRandom` — один файл. Player использует Motion, Motion использует оси/стиль TypeWordmark и параметры ShatlMotion; Artwork читает Player. |
| Кадр логомарка | `ShatlLogomarkFrame` вычисляет оси, ширину пластины и морфинг из одного кадра. С Artwork он остаётся в одном файле; отдельный новый `ShatlLogomark` не создаётся. |
| Звезда | `ShatlLogomarkStar`, `ShatlMonochromeStar`, `ShatlLogomarkStarMorphShape`, `ShatlMorphCubicSegment` — один файл. Сегменты относятся к звезде. Цвет передаётся в Star из Artwork. |
| Пластина | `ShatlLogomarkBackground` и приватный `ShatlLogomarkAppShape` — один файл; контур использует размеры TypeWordmark. |
| Сообщение | `ShatlMessageBlockPrimary`, PrimaryButton и приватный `ShatlMessageParts` — один файл. Ссылки на `ShatlMessagePartsSequence` становятся межфайловыми без изменения доступа. |
| Демо-карточка | View, ShadowStyle, приватный ShadowModifier, обе приватные `previewDemo`-реализации и `TorrentCardPreviewHeightPreferenceKey` — один файл. HeightPreferenceKey остаётся PreferenceKey. |
| Ячейка метрики | Item, FoldedSpeedAccessibility с вложенным ValueView, приватный MetricItemClip и `ShatlTypography.metricIcon` — один файл. Метод metricIcon также используется нижним чипом и легендой скорости. |
| Набор метрик | Set, приватный OutlineView, приватное расширение `View.metricSetDiagnostics`, DiagnosticsModifier и все пять вспомогательных функций — один файл. `hasMetricSetIconReplacement` остаётся вне DEBUG, как в исходнике; остальные диагностические функции сохраняют DEBUG. |
| Контекст диагностики | Context, приватный ContextKey и его EnvironmentValues — один файл целиком под DEBUG. Контекст читают Set/Group и передаёт TorrentCardView. |
| Селекторы | InputCard, его constrained extension, приватный ButtonStyle, PulseHue, PulseColorKey с аксессором и Placement — один файл. PulseHue остаётся internal: его уже использует RowSurface и тесты. |
| Поверхности | Приватные модификаторы теней вместе с обоими методами View. Они используют модели из DesignTokens/Shadows и `ShatlColor.shadowKeyColor` из Colors. `View.shatlSettingsRow` остаётся вместе со своим приватным модификатором. |
| Окно | VisibilityReader, его NSView, ключ вкладки и аксессор окружения — один файл. EndlessSwing отдельно сохраняет свою прежнюю структуру. |
| Формы | Все четыре формы спидометра остаются с Level и приватным PerformanceSpeedometerPointMapper. Три формы оконных кнопок остаются с приватным WindowButtonPointMapper. |
| Акцент и типографика | Их приватные ключи, расширения и вспомогательные AppKit-типы не разрываются: эти два исходника переезжают целиком. Приватное расширение AppLocaleOverride остаётся с shatlTypographyProfile. |

В исходниках есть связи, которые сохраняются при этой реорганизации:

- `Palette → Colors`: конструкторы `Color(rgb:)` / `Color(rgba:)` объявлены в Colors. `Colors → Palette`: семантические цвета берут значения палитры. Это взаимная связь файлов одного модуля; новые Swift-модули здесь не создаются.
- `Colors → ShatlTypeWordmark`: интерполяция `ShatlWordmarkHue` читает веса шрифта (`Colors.swift:448–449`). Поэтому папка DesignTokens после переноса не является отдельным независимым архитектурным слоем.
- `ShatlMetricGroup → TorrentCardPreviewFocus`: модификатор фокуса нужен демо. `TorrentCardPreviewView → TorrentCardView → ShatlMetricGroup/Set`: демо использует обычную карточку. Эти существующие связи через Views сохраняются.
- `ShatlMessageBlockPrimary → ShatlDownloadProgressBar` из TorrentCardView; `ShatlMetricSet → TorrentCardHoverIntent`; `TorrentCardPreviewView → TorrentCardLayout`. Перемещение этих внешних типов в Styles не входит в карту.

Список найденных межфайловых связей внутри Styles записан в `dependencies` JSON с именами символов, на которых основано каждое ребро. Наличие пути в обе стороны не требует нового Utilities-файла или исправления импортов.

## Потребители вне Styles

| Семейство | Основные поверхности и внешние зависимости |
|---|---|
| Brand | Пустой список через MainWindowView; AddTorrentEntryView; Settings About; OnboardingFlowView. Зависимости: ShatlBrandMark, акцент, окружение видимости. |
| MessageBlock | Загрузка/ошибки сессии и список; drop screen; add entry/review; AutomaticQuitPresentation; Settings; Debug-окно из ShatlApp. Не менять этапы замены содержимого и callback завершения. |
| Settings | ShatlSettingsView; OriginalTorrentRemovalOptions; TrackerProbeSettingsSection; AddTorrentReviewView и AddTorrentOriginalRemovalRow. Общие элементы используются и при добавлении. |
| Metric | TorrentCardView; AddTorrentSummary; OnboardingFlowView. Модели MetricItemPresentation/MetricGroupPresentation находятся в `ShatlCore/Support/TorrentPresentation.swift`, FoldedDownloadSpeed — в `ShatlCore/Support/TorrentRowState.swift`. |
| Card preview | Settings Display; OnboardingExpandedCardStepView. Приватные demo-расширения используют TorrentRowState, TorrentRecord, TorrentMetrics и TorrentPresentation; они не переходят в ShatlCore. |
| BottomChip | MainWindowView и TransferRateLimitBadge; общие отступы использует список и его тесты. Скорости и значок лимита сохраняют общую поверхность. |
| Performance и Window | Формы использует ShatlSettingsView; рендеринг этих представлений остаётся на текущем месте. |
| Цвета и анимации | Обычные Views, DockSpeedBadgeView, MenuBarSpeedNumbersView и root-окружение ShatlApp. Не ограничивать проверку главной карточкой. |

JSON `external_consumers` перечисляет все найденные 52 файла и первые строки ссылок по именованным API карты. Это набор синтаксических ссылок, а не полный граф исполняемых вызовов; внешние вызовы стандартных расширений вроде `Color.init` дополнительно проверяются профильными тестами.

## Порядок реорганизации и проверки

Каждый этап завершать компиляцией, прежде чем переходить к следующему. Порядок ниже сохраняет возможность собирать промежуточное состояние в одном модуле; он не утверждает независимость папок. Исходный диапазон вырезать в том же шаге, в котором появляется новое объявление.

1. Проверить git status, хеши и текущий состав Styles; сохранить посторонние изменения. До переносов получить базовый результат профильных тестов и Release-сборки. При исходном падении записать его и отделить от результата реорганизации.
2. Переместить целиком Palette, Typography, AccentState, Popover и WindowActivityStyle. Отдельно переносить простые целые файлы безопаснее, чем одновременно дробить монолиты.
3. Выделить Tokens, Shadows и ShatlShadow из Colors/Elements; переместить остаток Colors. Методы применения теней и их приватные модификаторы переносить одновременно. Оставить Color/NSColor-конструкторы и shadowKeyColor в Colors.
4. Разобрать Motion/EndlessMotion: значения ShatlMotion, MetricEnvironment, CardPreviewFocus, SelectionRefusalShake, EndlessSwing, WindowVisibilityReader. При разделении двух расширений применять таблицу членов выше. Перенести все ключи и приватных владельцев в одном этапе.
5. Разобрать Graphics/TypeWordmark по восьми файлам Brand и двум файлам форм Performance/Window. Для каждой приватной группы переносить все её объявления вместе. Удалить исходники только после проверки нулевого остатка.
6. Разобрать Elements по Text, Button, MessageBlock, Settings, Metric, Card, BottomChip и Badge. Переносить семейства по одному; не оставлять второй экземпляр типа в старом файле. Контекст диагностики и private diagnostic extension — разные владельцы, указанные в карте.
7. Проверить покрытие объявлений и нулевой остаток; удалить опустевший Elements. Сверить 47 назначений с манифестом, проверить отсутствие старых файлов в корне Styles и случайных изменений тел. Обновить фактические ссылки в AGENTS.md, включая MessageBlock и Popover. Исходные промт/план остаются историческим предложением.
8. Выполнить профильные тесты, затем полный suite из-за общих UI-компонентов, затем Release-сборку. Отдельно провести визуальные проверки перечисленных поверхностей. Автоматическое прохождение тестов не заменяет проверку движения и компоновки.

Команды выполнять из корня проекта. После этапа использовать Debug build с теми же `-project`, `-scheme`, `-destination` и явным DEVELOPER_DIR; для финальной Release-сборки:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild build -project Shatl.xcodeproj -scheme Shatl \
  -configuration Release -destination 'platform=macOS'
```

Для полного набора:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild test -project Shatl.xcodeproj -scheme Shatl \
  -destination 'platform=macOS'
```

Профильные тесты выбирать через повторяемый `-only-testing:ShatlTests/ИмяКласса` к той же команде. Сохранять полный лог и код завершения xcodebuild; при использовании pipeline включать `pipefail`. `head` не использовать как проверку успешности.

| Изменяемое семейство | Существующие профильные тесты |
|---|---|
| Цвета, токены, геометрия | ColorTokenTests, StatusBadgePaletteTests, SelectionMarkTests, AccentStateTests |
| Brand и видимость | ShatlTypeWordmarkTests, SettingsMotionVisibilityTests, WindowActivityStyleTests |
| Сообщения и кнопки | MessagePartsSequenceTests, MessageBlockLayoutTests, ShatlMessageTextTests, AboutLinksTests |
| Settings и демо | InputCardActivationPulseTests, SettingsBuiltInCardTests, CardPreviewFocusTests, SettingsMotionVisibilityTests |
| Метрики и нижние чипы | SpeedMetricLayoutTests, AddTorrentSummaryTests, TorrentCardFinishedLayoutTests, TorrentRowCacheTests, TransferRateLimitNoticeTests, TorrentPresentationTests, TorrentListScrollTests |
| Поповеры, строки, охват локализаций | PopoverLocaleTests, LocalizationCoverageTests, CopyTypographyTests |

ColorTokenTests рекурсивно сканирует App и разрешает цветовые литералы по именам `Colors.swift` и `Palette.swift` (`Tests/ColorTokenTests.swift:44–63`). Оба имени сохраняются; литералы из них не переносятся в новые файлы. Расширение `ShatlColor.shadowKeyColor` именно поэтому остаётся в Colors. Тесты перемещать или ослаблять под новую структуру не требуется.

Ручная проверка: главная и демо-карточки в компактном/расширенном виде; сообщение с заменой символа, текста, прогресса и кнопок; акцент приложения/системный/монохром и обе темы; CJK-профиль; поповер при Debug-локали; оба знака при переключении, потере фокуса, скрытии окна и Reduce Motion; Settings и add review; скорости и значок лимита внизу списка. XCTest-host остаётся инертным по AGENTS.md.

## Отличия от исходного промта

| Пункт предложения | Решение карты |
|---|---|
| 60+ файлов и заготовки Helpers/Shapes/Misc | 47 содержательных файлов; все существующие объявления распределены |
| WordmarkLogomark с отдельным новым ShatlLogomark | Общая папка Brand; отсутствующие типы не создаются |
| Копирование всего TypeWordmark под именем Motion | Отдельно шрифтовая геометрия, Motion, Player и Artwork; приватный генератор остаётся с Player |
| ShatlMorphCubicSegment у вордмарка | Вместе со звездой логомарка, которая его использует |
| Все Key в Utilities | Ключи по владельцам; PreferenceKey остаётся в демо-карточке |
| Повторное извлечение групп из уже целиком скопированного SettingsRowSurface | Исходник разделён ровно один раз, без дублей |
| Удаление старых файлов по заранее заданному списку | Удаление после проверки полного переноса и нулевого остатка |
| Добавление папок/ссылок в Xcode вручную | Сохранить существующую синхронизацию App с target Shatl |
| Исправление импортов по путям папок | Framework imports сохраняются; перенос остаётся внутри Shatl |

Карта готова как основание для реорганизации. Сам перенос исходников, Xcode-проверки и ручная проверка поведения являются следующим этапом работы.
