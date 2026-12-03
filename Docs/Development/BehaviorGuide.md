# Shatl behavior guide

This guide contains the feature-specific requirements, shared consumers and
regression evidence referenced by [AGENTS.md](../../AGENTS.md). These requirements
remain in force after being moved here; this is not an archive of discarded rules.
Before changing a feature, read its section. Follow the related links for the
mechanisms involved in the change. For source placement and names, also read
[NamingGuide.md](NamingGuide.md).

Check every consumer listed for a component. If a new screen reuses it, update
its consumer list here. Interface copy that promises behavior is also checked by
`CopyPromiseTests`; approved wording follows §8 of the owner's Copy Guide.
Measurements describe the recorded scenario, not proof about every future build.

## Contents

- [Download cards and selection](#download-cards-and-selection)
- [Metrics and transfer limits](#metrics-and-transfer-limits)
- [Dock and menu bar](#dock-and-menu-bar)
- [Settings and shared controls](#settings-and-shared-controls)
- [Queue and adaptive taster](#queue-and-adaptive-taster)
- [Add window and download choices](#add-window-and-download-choices)
- [Original files and payload deletion](#original-files-and-payload-deletion)
- [Automatic actions and lifecycle](#automatic-actions-and-lifecycle)
- [Messages and brand marks](#messages-and-brand-marks)
- [Colors and motion](#colors-and-motion)
- [Telemetry and diagnostics](#telemetry-and-diagnostics)

## Download cards and selection

Also read [queue and adaptive taster](#queue-and-adaptive-taster) for analysis badges,
[metrics](#metrics-and-transfer-limits) for plates, and [automatic actions](#automatic-actions-and-lifecycle) for pending removal.

- Download card (`TorrentCardView`): the list (`TorrentListView`), and the
  demo card (`TorrentCardPreviewView`) in Settings → Display and in the
  onboarding's expanded-card step; Figma `components / torrent-card`. Its
  corner radius also shapes the demo cards' shadow.
  Regular name rows use TorrentNameHeaderLayout: reserve the maximum controls
  budget when proposing the title width, but place an absent behavior badge
  nowhere. Its arrival moves the unchanged-width title right; unused space
  stays after the title. At 404 pt inner width the normal title gets 332 pt;
  resizing the actual card grows/shrinks it, independently of window width.
  Finished rows retain their adaptive HStack. Demos omit budgets for controls
  unavailable there. Measure actual text height/alignment for each typography
  profile; do not add a geometry-to-State feedback loop for title sizing.
  Error recovery actions fit their complete labels against the actual card
  width. When the horizontal row does not fit, show a full-width vertical
  stack with a text removal button; widening restores the row and its compact
  removal icon when there are three or more actions. Keep the existing labels,
  action order, busy states and animated button-width changes.
  Debug → Test Error Card Buttons opens the isolated, resizable
  TorrentErrorCardDebugView beside the existing card previews. It renders the
  real card with long localized recovery labels, defaults to English and
  offers all seven languages. Its buttons never reach AppStore, the engine
  or files; the scene and label override are compiled only in Debug.

- Individual behavior badge (`TorrentBehaviorPresentation`, `TorrentBehaviorBadge`):
  the download card's title row, in expanded and compact layouts. Compare current
  global defaults with explicitly overridden individual choices in either direction; show one
  badge for all qualifying differences. Each draft switch remembers its value before
  the first manual edit; returning to that value clears its override. Persist these
  three flags as explicitBehaviorChoices. Inherited values and legacy addition
  markers alone never qualify; a saved contextMenu seeding source still does.
  Automatic seeding suppression by removal is not a manual seeding choice.
  Global changes never rewrite drafts or saved choices.
  Sequential ends at completion; seeding remains only while relevant (finished cards
  must actually be seeding); removal lasts through pending deletion. Errors hide it.
  Presentation enters through `TorrentRowInputs`, never a per-card scan of the list.
  Persist provenance: addition vs context menu vs manual start of a finished download.
  Successful manual Start of finished content suppresses the seeding badge durably;
  unfinished Start, recovery and automatic session restore preserve its provenance.
  A menu round trip stays menu, unknown
  old records must not claim an origin. Consuming a stop rule clears its provenance.
  Figma behavior badge: 16 pt slot, 20 pt circle overflowing 2 pt, symbol 10 pt Bold;
  local hover and native `shatlPopover`, 4 pt between explanation paragraphs.
  Its effective palette (monochrome or system accent versus brand) animates
  with cardState independently of hover.
  The expand button uses a 16 pt layout slot with an unclipped 18 pt visual/hit
  box, so it does not raise the title row or offset the behavior badge downward.
  The badge slides in from the left with `cardControlSlide`, without rotation/bounce.
  Taster analysis adds a transient explanation with the same normal badge appearance,
  from admission preparation through the probe. Popover content is prepared in the anchor body before opening. Open popovers freeze their text;
  their anchor remains until dismissal even if analysis ends. Probe speed uses
  the normal formatter, positive values only, tertiary number/unit, no icon/ETA,
  8 pt total horizontal inset, no shadow and no numeric rolling. Progress remains live.
  The status title below the progress bar occupies a fixed 150 pt slot.
  Text keeps its intrinsic horizontal size on one line and may overflow the
  slot without truncation or clipping (owner's choice).
  Its Text updates immediately without a changing .id or content transition;
  only badge-width changes animate the slot's position. The trailing metrics
  remain right-aligned in the flexible remaining space.
  Keep the leading group at its intrinsic horizontal size so the fixed title
  cannot squeeze out the percentage. Do not clear the Text's animation
  transaction: contentTransition(.identity) keeps the letters immediate while
  preserving the animated movement following the badge.
  Queue waiting and analysis keep square.and.arrow.down.fill, like downloading,
  avoiding symbol replacement between these presentations. Waiting keeps an outline;
  analysis uses the active fill. Both show the queued title; starting/ending
  a probe must not replace the text or trigger a status transition. A new card first
  appears with its actual status after the session commit.
  Expansion, collapse and error layout changes use the row observer's own
  cardLayout transaction, including snapshots outside the click transaction,
  so sibling cards move with the changing height; the initial state is unanimated.
  Q04: pending removal uses neutral status colors in monochrome, real errors stay red.
  The seeding-conflict caption highlights with typography-primary in every theme.

- Status badges (`StatusBadgePalette`): the card's badge, on one line
  too, the demo cards and the monochrome appearance. The symbol occupies
  a centred 15 pt slot (18 pt in the larger CJK profile). The badge sizes
  to its percentage or status text. See Figma
  `components / torrent-card / statusBadge` and the `status/*` token
  descriptions.

- Selection mark (`SelectionMark`): the download card and the option
  cards (`SelectionCard`: performance modes, themes).

- The main torrent list intentionally uses stable IDs, lightweight row
  presentation, and a plain `VStack`, not `List` or `LazyVStack`. Every card is
  built once and scrolling moves finished layers; a `LazyVStack` builds and
  lays out cards as they scroll in, and on a short list every scroll started
  with a jerk (bisected in September 2026). Downloads are usually few, so the
  plain stack stays even though it tires on dozens of cards. Card guards:
  hover waits for a resting pointer (`TorrentCardHoverTiming`), the progress
  bar moves in steps (`TorrentProgressBarSteps`), speed icons change level
  with hysteresis (`TransferSpeedLevel`) and change it quietly, a badge
  loses its fill for "Простаивает" only after a spell without speed and
  takes it back on held speed (`TransferActivity`), never second by second,
  the speed set comes and goes with that fill, keeping its last speed and
  time left through the spell (`TransferSpeedLevels.shownDownload`: a
  second of zero, common with many downloads, made it leave and come back
  on several cards each second, about a third of a core with 26), and
  metric shadows sit under the plate so changing digits leave the blur alone.
  A status badge is filled only while the download works ("Скачивается",
  "Проверяется", "Раздаётся"); one that stands, has finished ("Скачана") or
  failed ("Ошибка") wears an outline without a fill, and the error's
  outline stays red in the monochrome appearance (`StatusBadgePaletteTests`).
  A card never shows a zero (the owner's product decision): a metric with
  nothing to count is hidden, not shown as "0" seeds or peers or "0 КБ/с".
  The cells follow the numbers at once; only the title over seeds and peers
  waits for a change to hold before it names "Сиды" or "Пиры" alone
  (`PeerGroupTitle`: 3 s to come, 5 s to go, as "Простаивает"). Over one
  lone cell of 1 it says "Сид" or "Пир" once the 1 has held 3 s, and goes
  back to the plural the moment the number changes; over 21 it stays plural,
  whatever a language's plural rules say.
  With many active downloads the cards leave out their costliest motion
  (`CardSimplificationLevel`: from 10, no metric shadows, a
  bar that steps 5 % and a download speed that shows its level icon alone,
  its number under the pointer, `TorrentRowState.foldsDownloadSpeed`, except
  on the expanded card, whose download is watched; from 25, digits also
  stop rolling and the bar steps 10 %); the level enters each card through
  its row inputs. Digits roll only while "Анимировать смену чисел" is on
  (`Preferences.animatesNumberChanges`, `TorrentRowState.rollsDigits`;
  the speed chips follow it too; the menu bar changes digits instantly),
  and its "i" names the count of 25
  (`CopyPromiseTests`). For 1.0.6 its switch is hidden from Settings and
  the code kept (`Preferences.showsNumberAnimationSetting`); while
  hidden, digits roll whatever was saved (`rollsNumberChanges`), so nobody
  is left with a switch they cannot see turned off. A finished
  download's card is one line, the status badge beside the title naming the
  status under the pointer (`TorrentRowState.usesFinishedLayout`). Cards
  built for finished downloads, at launch too, start on one line without
  animation; a card that finishes in view takes `TorrentCardFinishStage`
  steps one after another, and goes back in one move. Its expand button and
  selection mark stand in the middle of its row, and at the top once the
  card is open, as on a card of several lines; they move only a second
  after the click (`Motion.cardControlsSettleDelay`), once the expand
  symbol has been replaced in place: a symbol replaced while it moves draws
  artefacts. If a hang returns,
  sample it first. The large add-review file tree may use its separate
  cached/flattened `LazyVStack` path.

- The list is moved with a card that expands, and to its new end after
  cards leave, through `TorrentListScrollDriver`, which sets the scroll
  view's clip origin in AppKit. An animated SwiftUI `scrollTo` (or
  `ScrollPosition`) is lost when the next request or the 1 Hz redraw
  interrupts it (measured in October 2026). After cards leave the driver is
  given a goal, the end to stand at, never a place: it works the place out
  anew with every frame of the display and moves by the system's spring,
  keeping its speed when the goal changes. What is around the list changes
  while it moves: the selection bar under the toolbar takes the list from
  under the toolbar and back, cards leave one after another. A list the
  system has moved for that is not a list scrolled by hand; the driver gives
  way only when the list moves with nothing around it changed. Only the card
  that expands reports its frame; the driver does nothing between requests.
  A card that expands partly out of sight is brought into sight along the
  curve it grows by, from the frame it begins to grow in, never in one step
  before it. Content that shrinks under a list scrolled down pushes it there
  in one frame, so room is kept under the content while cards leave or the
  room under the speed chips goes with them, until the driver says the list
  stands at its new end. When the chips come under a list at its end, the
  driver takes it down to the new end, so the last card stays clear of them.

- From 25 active downloads (`CardSimplificationLevel.lightest`, the
  owner's decision of 2026-11-13; with fewer, every card takes its numbers
  at once) cards take their new numbers through `TorrentRowUpdateConductor`
  (in 1.0.6 as a first step, to be reworked in 1.0.7: see the type),
  never all in one frame: on five beats a second, each card on its own beat, the
  cards dealt to the beats evenly in an order that does not follow the
  list (an order down it ran like a wave). Not one card at a time with
  many cards: every separate update costs SwiftUI a pass over the whole
  window, and 46 a second fought a scroll that had just begun (the owner's
  check, 2026-11-13). Once the list rushes (`TorrentListScrollPace`: above
  1 500 points a second, read from the clip view by
  `TorrentListScrollSpeedometer`, which redraws nothing), no card starts a
  new change until it has stood still for 1.5 s; moving slowly does not
  calm it. Changes under way play to their end, and once the list is calm
  each card rolls to its newest numbers on its beat of the next second.
  Never stop a roll halfway or set held numbers at once without one: the
  owner wants the pause unseen, as the brand marks go on from where they
  stood (2026-11-13). Only numbers wait
  (`differsOnlyInNumbers`: the speed set, expanded groups, progress);
  anything else shows at once with the newest numbers. The speed chips do
  not wait: they stand still and their pause would show. Store tests build
  the conductor with `spreadsCardNumbers: false` so they read numbers right
  after a snapshot. In Debug, "Показывать скорость прокрутки списка" shows
  the speed and the waiting cards over the list.

- Arrow keys do not select cards. Every step drew the whole list anew, and
  with 15 active downloads a held arrow gave one frame of 60-70 ms per step
  (measured in October 2026; the figures are in the owner's chronicle). ⌘A,
  Esc, Space and Delete work on the list as before. Do not bring the arrows
  back before the list stops being rebuilt on every change of the store.

- From two to nine selected cards wear their numbers in place of the check
  mark, in the order they were selected; from ten the bar under the toolbar
  names the count and the cards wear check marks (`TorrentSelectionCount`).

Behavior badge rest colors follow Figma teal tokens (2026-11-24); Short Activity
is not selected in the UI. Behavior and beta badges use their monochrome palette
when shatlUsesSystemAccent is true, as well as in monochrome appearance.

## Metrics and transfer limits

Also read [Dock and menu bar](#dock-and-menu-bar) and [cards](#download-cards-and-selection)
when changing shared formats or rolling numbers.

- Metric formats (`MetricsDisplayRules`, `MetricsFormatter`): the card's speed set,
  expanded groups and speed chips; the Dock's compact speed badges
  (`DockSpeedBadgeModel`, `DockSpeedBadgeView`, layout from Figma `Иконка / app-icon-speed-badges`,
  colour tokens from `components / other / badge-speed`); the menu bar's
  one-line speeds (`MenuBarSpeedState`, `MenuBarSpeedImage`);
  the add window's file sizes, summary and
  low-space text (`AddTorrentSummaryByteFormatter`, `DiskSpaceCheck`); the
  "Точность значений" popover, whose examples must be what the formatter
  shows; README ("simplified metrics").
  Dock and menu bar always use simplified values, independently of the
  window's setting; only the menu bar shows empty speeds and faint padding bullets.
  Their shared model observes every runtime tick but publishes numeric changes
  every two seconds. Transfer starts/stops, checking activity, badge presence and locale changes remain
  immediate; Debug previews use the same two-second interval.

- Metric plates (`MetricSet`, `MetricItem`, `MetricGroup`):
  the card's speed set and expanded groups, the demo cards, and the add
  window's summary (`AddTorrentSummaryMetrics`), which also shows counts
  ("1 из 2", `of` / `total`) and a spinner (`isPending`); Figma
  `components / metric / metric-set` and `metric-item` (`Type=Value` /
  `Count`).

- Speed levels (`TransferSpeedLevel` thresholds): the card's speed icons and
  colours, the speed-colour legend in Settings (derived from the code), and
  the descriptions of Figma's `speed/badge/*` tokens, which name the
  thresholds.

- Transfer rate sliders (`TransferRateSliders`, Settings → Downloads):
  two independent saved choices 2/5/10/15 MiB/s or unlimited, default unlimited.
  Keep each native slider bound to its own local `@State`; initialize it from
  saved preferences and save through `onChange` callbacks. Do not replace those
  bindings with computed AppStore bindings. The owner confirmed smooth native
  thumb movement after persistence, engine integration and visual changes,
  separately (2026-11-26). Keep the plain NSSlider and its existing coordinator;
  do not add mouse/focus/hover subclassing for number colors. Number color stays
  primary; horizontal padding 12 pt, number 20 pt Regular with monospaced digits,
  unit 11 pt Medium. Passive 10 pt labels 2/5/10/15/∞ sit below the ticks;
  their centers follow the native thumb travel, inset by half knobThickness,
  in a wrapper view (modern AppKit's tick rect API omits that inset).
  The “5” label has a 0.5 pt optical offset to the right.
  numericText and the unit's metricResize transition are
  separate from the native thumb animation. Automated value/layout tests do not
  prove thumb smoothness: manually click separated tick marks, including quickly
  and in both directions, before declaring an animation fix. A previous attempt
  to suppress doubleValue echo writes did not fix the reported regression;
  do not document that hypothesis as an established cause.
  AppStore serializes/coalesces rate changes and applies saved settings before
  restoring transfers. Session limits include LAN peers and taster probes;
  profiles preserve them. Both taster models receive the selected ceiling.

- Transfer limit notice (`TransferRateLimitNoticeModel`, `TransferRateLimitBadge`):
  a 32 × 27 pt button centered over the bottom of the main download list,
  independently of side speed chips. Uses their 6 pt/macOS 27 and 12 pt/macOS 26
  bottom insets and reserves scrolling room for the last card. Shares their
  BottomChipSurface glass, 6 pt content padding and OS-specific corners;
  red tint, exclamationmark.brakesignal, monochrome accent in monochrome.
  It appears during any transfer activity when either direction has a limit,
  including one transfer or upload-only activity. Do not require activity in
  the limited direction: a downloading torrent can upload intermittently. The existing totals feed it without another list scan;
  five seconds of zero speed are tolerated, stopped directions clear immediately
  on the next aggregate update. Empty/search-empty/message/drop screens hide it.
  It publishes only limits/visibility changes, not individual speed ticks.
  shatlPopover shows one paragraph for download-only, upload-only, equal or
  differing limits; unlimited directions are omitted. Limits apply to all downloads
  together. Configure routes to Settings → Downloads even if Settings is open.
  There is no separate visibility preference and it does not change engine limits.

- Performance profiles (`LTMakePerformanceSettingsPack`): the speedometers;
  README. Halo retains resource tuning but has no private transfer-rate caps,
  speed warning or speed-limit caption. Orbit (500 connections,
  50 new a second, TCP before uTP) also holds each torrent to 120
  connections (`LTConnectionsPerTorrent`), which libtorrent takes per
  torrent: as each is added or restored and on every switch of profile
  (`OrbitConnectionsTests`).

## Dock and menu bar

Also read [metrics](#metrics-and-transfer-limits) for external speed formatting and update cadence.

- Dock badge appearance (`DockIconAppearance`): follows macOS icon style,
  independently of Shatl's theme. Missing `AppleIconAppearanceTheme` means
  light icons even on a dark desktop; Automatic follows `AppleInterfaceStyle`.
  Clear Light and Clear Dark both use light plates (the dark token variant),
  including Clear Automatic. Their distinct icon styles still trigger a redraw.
  The two preferences are read once a second only while badges are visible;
  an unchanged icon appearance does not redraw the Dock.
  The icon beneath them comes from `NSWorkspace.icon(forFile:)` for the app
  bundle, refreshed on icon appearance changes. `NSApp.applicationIconImage`
  is a snapshot: with a light system and dark icons it stayed light while
  the normal Dock icon was dark (owner's check, 2026-11-15).

- Menu bar speeds (`MenuBarSpeedController`): a fixed-width `NSStatusItem`.
  A single complete template image draws the two translucent halves, arrows,
  11 pt monospaced digits and units in the standard `NSStatusBarButton`.
  Symbol configurations are separate cached constants: arrows use 9 pt Bold;
  the idle moons use 9 pt Regular. The number field is 21 pt wide and the overall
  width is fixed at 119 pt across states (owner's adjustments, 2026-12-03).
  There is no hosted SwiftUI view, separate numbers model, geometry reader,
  numeric transition or animation-preference observation in this indicator.
  Digits change instantly; number rolling elsewhere remains unchanged.
  The template alpha is 0.85 for real digits,
  0.3 for one or two padding bullets and 0.4 for all three empty-value bullets.
  Each bullet uses a tabular-digit cell and SF Pro’s case-sensitive form; real
  zeroes inside nonzero values remain digits (007 → ••7, 120 → 120). Only outer
  corners are rounded, with a 1 pt gap between flat inner edges. Both fills
  stay visible while the menu is open (owner's choice after trying a hidden
  fill). Clearing `NSButtonCell.highlightsBy` did not remove the surrounding
  system highlight while the attached menu was open on the owner's Mac
  (2026-12-03); do not restore that ineffective setting as a fix.
  The standalone native-popup experiment was reverted at the owner's request
  on 2026-12-03. Keep the standard status button, template-image contrast and
  attached NSMenu;
  do not introduce a custom host, drawing loop or menu event handling for this.
  Verify the actual open-menu appearance on macOS; image-only tests cannot prove
  how the system's menu-bar presentation draws its highlight.
  Each half has 5 pt left and 6 pt right padding. At zero speed all
  three bullets are faint and the unit is a case-sensitive en dash aligned with
  the bullets and digit centres; VoiceOver still speaks
  the actual zero speed with full units. There is no hover tooltip repeating
  the visible speeds (owner's choice, 2026-11-16).
  Both arrows become `moon.fill` only when no record is downloading (including
  its idle presentation), seeding or checking. Status activity travels through the
  existing transfer aggregate and shared speed snapshot, independently of speed.
  It requires no extra list traversal, timer or store publication. Activity changes
  publish immediately; stable zero-speed ticks do not publish or redraw. Symbols,
  padding and digits all change instantly without transitions.
  Recreate and assign the image when the full displayed state (including digits),
  height, backing scale or appearance changes, or a new button needs its image.
  Equal states retain the existing image. Hiding clears its image key;
  no image cache outlives the display or retains a button.
  AppKit supplies wallpaper contrast and pressed colours,
  independently of Shatl's theme and the Dock icon style. The app owns the
  controller so closing the window keeps updates alive; only a live launch
  connects it. The simple native menu acts through AppStore without changing
  the selection. Settings → Display → Total speeds stores one
  `SpeedDisplayLocation`: window only (default, including older preferences),
  menu bar, or Dock. It supplements the window's existing chips, whose threshold
  of two moving transfers is counted per direction. Disabled Dock badges clear
  their custom tile and appearance observer; the disabled menu bar removes its
  status item entirely. Debug previews temporarily override the
  location without saving it; changing the location ends them. The precision
  popover also says external speeds are enabled separately and always simplified.

## Settings and shared controls

Also read the affected feature section: [add window](#add-window-and-download-choices),
[original files](#original-files-and-payload-deletion), [queue](#queue-and-adaptive-taster),
[automatic actions](#automatic-actions-and-lifecycle), or [metrics](#metrics-and-transfer-limits).

- Settings symbol selectors (`SelectionCard`): themes and speed location
  use one centred outline SF Symbol in a 73 pt plate, 24 pt Regular, primary typography when selected
  and secondary otherwise. Speed-location symbols render hierarchically;
  theme symbols stay monochrome. Each click, including the selected card,
  triggers the symbol's native downward bounce unless Reduce Motion is enabled.
  The symbol shares the plate's pulse state and hue: step 9
  over light step 2 / dark A3, or the macOS accent; monochrome keeps it grey.
  Shape the symbol plate's background without clipping the glyph: AppKit's
  snapshot path turns some clipped SF Symbols white (`InputCardActivationPulseTests`).
  Performance selectors keep their speedometers. Their brand scale uses solid
  violet8/violetDark8 over purpleA3/purpleDarkA4; arrows have no shadow.
  Only the filled arc shares the selector's activation pulse; the track and arrow
  retain their colors. Arrow swing and visibility guards remain unchanged.
  Theme selectors use SF Symbols. `MacDeviceSymbol` reads the
  hardware family once off the UI thread, retaining only the symbol and falling
  back to desktopcomputer; tests do not launch its hardware probe. The Display
  tab has a 485 pt scrolling viewport (owner's adjustment), reduced on smaller
  screens. A caption under the themes explains that System follows macOS and
  separates their labels from the Total speeds group.

- Settings groups (including the add window’s right-hand panel, for single and
  queued additions) share SettingsParameter and SettingsToggleRow.
  Groups own 4 pt padding; each row owns 8 pt padding and a
  continuous 16 pt highlight surface. Dividers use 8 pt horizontal / 4 pt
  vertical padding. Toggle changes do not pulse their row (owner, 2026-11-23). Selector cards retain their activation pulse.
  Standalone selectors stay outside groups and keep medium labels in both states.
  Selected standalone labels use typographyPrimary regardless of the system accent.
  Built-in selectors belong to a parent toggle: 16 pt corners, 14 pt check at
  9 pt inset, primary background, semibold metric labels with 8 pt insets / 4 pt
  gap. Disabled selectors keep the saved value but hide selection and use 50%
  opacity on icons and labels only; their plate stays opaque. The removal
  choices debounce parent-toggle changes by 500 ms, without delaying the saved
  preference; leaving cancels pending updates and reopening uses current state.

- Setting names reused elsewhere: the onboarding's last step names Settings
  sections by the same keys (`settings.appearance.metrics.section`,
  `settings.downloads.performance.section`).

Settings uses adding / downloading / after-downloading groups (Figma 5586:15346).
Removal selectors hide visible labels but retain help and accessibility names;
only the row title changes with native blurReplace. Queue has a noninteractive
beta badge (extra/beta-status-badge tokens), three 4 pt-spaced caption paragraphs,
and SF Pro monospaced digits with numericText for the chosen count. Sleep,
sequential, removal and quit details use shatlPopover; seeding-conflict and quit
consequences remain outside. Start Now is temporarily hidden in both menus through
QueueCommandPresentation; keep the command/model and old manual scenarios.
Settings title blurReplace uses onboardingStepChange (0.48 s), not the short
cardState transition. Queue-off caption says unlimited and preserves the saved
limit. Numeric selector content opts into the existing icon/plate activation
pulse through tintsContentOnActivation, including system accent and monochrome.

Queue selector availability uses the same 500 ms debounce as original-torrent
removal. Selector clicks and preferences update immediately; removal-mode and
queue-count captions follow the latest choice after 300 ms. Cancel delayed
updates on disappearance and reset from saved preferences on appearance.

## Queue and adaptive taster

Also read [cards and scrolling](#download-cards-and-selection), [add-window disk estimates](#add-window-and-download-choices),
and [automatic actions](#automatic-actions-and-lifecycle) before changing queue integration in AppStore.

- Settings → Behavior enables the download queue and adaptive taster v18 in live
  Debug and Release. Default off, saved ordinary limit 1/5/10/15, initially 5.
  Use AdaptiveDownloadTaster for probe selection and pairwise decisions, AppStore
  for serialised engine commands, FIFO admission, manual priority and recovery.
  A restored seed finishes verification outside the download limit. If the engine
  finds missing pieces, its verified progress and ordinary queue rules apply.
  Keep probes ephemeral and their original queue ranks durable. A search can use
  up to four extra handles and one wide speed measurement. Start eligible probes
  at least one second apart and choose each from the latest queue observation.
  On disable, release the probe caps immediately. Analysis-only badges leave
  in list order one second apart, with their analysis actions already inactive.
  Every probe card shows its current status as soon as analysis ends.
  A healthy full group
  scouts one candidate after 30 seconds. Slow places can open urgent parallel probes.
  Confirm a 35% advantage over one incumbent using useful payload. Candidate retries
  wait 2/4/6/8/10 minutes. Model changes and
  manual evidence live in the internal Shatl Download Taster reference.

- When one analysis badge left, AppKit remeasured the scrolling document to
  update the main window's size constraints. Only one card changed, and the
  window and list `body` counters stayed at zero (40 cards with Reduce Motion,
  2026-11-27). Let the window size `TorrentListViewport` and place
  `TorrentListView` in its overlay. In `AppStore`, refresh just the affected
  row when its probe-preparation or departing-badge flag changes. When a
  running probe becomes an ordinary download, clearing only its probe rank
  and extra-slot flag also refreshes that row. During disable, locking or
  unlocking its actions also updates its selected group, whose menus share
  those actions. Clearing the disabled probe's in-memory state needs no row
  refresh. When the only preference change disables the queue and Start Now
  is hidden, Settings observes the saved value directly. Refresh the active,
  starting and departing probe rows by ID and use their cached list positions
  for badge order. A notification to the entire store made the list evaluate
  every row observer. Re-enabling the queue, changing other preferences or
  changing the active download count and transfer totals uses the full refresh.
  During an ordinary admission after disable, the row and totals already
  publish their changes. With an empty selection and the add window closed,
  an admission that changes only status and FIFO rank can skip the separate
  window notification. Compare the live record again after the admission save.
  To check this, scroll a test queue through probe starts, then disable it
  with several analysis-only badges in view. With Reduce Motion on, match
  `Row Presentation` and `Behavior Badge` events to main-thread layout stacks
  and frame delays in Instruments (Time Profiler and Animation Hitches).
  Measure the first exit separately because disabling the queue also releases
  every probe and admits waiting downloads. Each later timer hides one
  analysis-only badge. In the 40-card replay, delaying each status label until
  its badge left increased main-thread CPU time over the full scroll by 7%.
  The initial 33 ms hitch occurred in two of four runs with either timing.
  In the 40-card replay, `canStartNow` alone changed on all 26 waiting
  cards while the Start Now command was hidden. Gate command
  availability in row inputs with the same visibility switch as the menus.
  The store still validates the action when it is invoked.

## Add window and download choices

Also read [settings groups](#settings-and-shared-controls), [original files](#original-files-and-payload-deletion),
[queue](#queue-and-adaptive-taster), [messages](#messages-and-brand-marks) and [metrics](#metrics-and-transfer-limits) when they participate in the change.

- Original-torrent removal controls:
  Original-torrent removal defaults off, mode Trash, and snapshots the
  chosen mode at Confirm. The add window uses "Удалить .torrent-файл" under its
  own key for a per-draft opt-out, shown only for file sources while global removal is on.
  Hiding it preserves that draft's choice; new drafts default to allowing removal.
  Confirm combines global enablement with the draft choice, including Save to list.
  AddTorrentOriginalRemovalRow uses the metrics' centre scale/fade and metricResize
  timing for the row and its divider. Keep its full-width, full-height drawing
  space while only the outer layout height collapses, without clipping. An empty
  conditional VStack collapsed to zero width and shifted the effect diagonally.
  This is a local exception
  to the add-window compositing restriction; do not apply effects to the panel
  or files stage. Reduce Motion uses opacity without scale.

- The add window separates path/sequential/original-file removal/alias from
  the completion group. Alias help uses shatlPopover, titled «Псевдоним».
  Completion groups say «Делиться с участниками раздачи»; context menus keep
  «Раздавать после завершения загрузки» with a separate localization key.
  The automatic-removal explanation uses the colored app accent or selected
  system accent while enabled, and secondary text while disabled; not error red.

- Downloads use gradual allocation; addition, Start, restore and taster admission
  never preallocate or zero-fill the whole selected payload. The add window's
  actual macOS free capacity refreshes once per second only while visible.
  Changing destination/item, adding drafts and reopening request a fresh reading.
  Reads are serialized/coalesced and cancelled results cannot publish.
- The native session uses libtorrent 2.1.3 with the explicit multithreaded
  `pread_disk_io_constructor`, including draft metadata and restored tasks.
  Keep sparse storage, manual Start/Stop, transfer budgets and write-error
  propagation. A file's logical length is not proof of physical reservation;
  this backend can still extend files to their final logical size. Changing
  the backend alone does not establish that HFS+/USB close delays are fixed.
  Integration tests observe the actual constructor in Debug, restore native
  2.0.14 resume data and verify partial writes through an offline recheck.
- Native draft metadata uses the 2.1 load/layout/export APIs. Keep the parsed
  tracker tiers, renamed filenames and v2 hash trees together with the shared
  info dictionary in the one per-draft cache. File enumeration uses the renamed
  filename view and preserves native indices, including padding entries.
  Export preserves the info dictionary and available piece layers; v2 magnet
  metadata may legitimately lack piece layers before downloading. A fresh add
  must not inherit runtime flags, peers or counters from its metadata-fetch
  handle. Resume fallback preserves explicitly saved empty source lists.
- `TorrentDiskSpaceEstimator` reads selected file attributes off the main actor
  on window/selection changes and immediately before addition or Start/admission.
  It never reads payload contents, creates files or recursively walks folders.
  The 1 Hz runtime/capacity loops must not trigger these file inspections.
  Existing data-fork allocation is credited once, bounded by selected file sizes;
  downloading progress is not subtracted again. HFS+/exFAT and exclusive APFS
  allocation can be assessed; shared/compressed/unsafe/unsupported/unreachable
  objects remain uncertain. An uncertain estimate warns and permits downloading,
  never makes a false hard refusal or changes the actual free-capacity display.
- `PromisedDiskSpaceScope.additionReview` includes active/checking, automatic
  waiting tasks and confirmed pending additions, once each. `activeTransfers`
  at admission excludes other waiting records. Manual stops and saved tasks
  release their estimates. Observations are scoped to attempt IDs; they are not
  reservations or another durable ledger. Confirm rechecks the current disk.
- Session format 6 remains readable along with 3–5 after the preparation
  experiment is retired. Legacy preparation bindings are validated on load;
  unfinished/failed/cancelled work is stopped and removed from automatic queue
  intent, preserving payload, archives, bookmarks and existing persistent issues.
  Prepared/finished tasks remain ordinary tasks. Loading writes nothing; the
  next accepted save retires legacy preparation metadata. No migration allocates,
  deletes or hashes payload files. Runtime-only preparation errors are not revived.
- Adaptive error-card action rows and their Debug preview remain independent of
  disk preparation. There is no live reservation button or processing gear badge.

- Seed after download (UI is the inverse of persisted `stopAfterDownload`): the add window, Settings → Behavior
  (default for new downloads), and unfinished cards’ context menus. Group menus
  show a native on/off/mixed Toggle only when all selected downloads are unfinished;
  mixed clicks enable seeding for all. Targets are captured when the menu acts,
  group changes save in one transaction before reaching the engine, and completion
  consumes the rule so manual Start can seed again. The group presentation is
  computed once per row refresh; row inputs carry it only for selected cards.

- Sequential download: Settings → Behavior and the single/batch add panel use
  the same “Скачивать последовательно” key. Off by default; copied when each
  draft is created, including before magnet metadata preparation. Changes to
  the global default never rewrite a draft or an existing download. The choice
  participates in the unsaved-changes guard and is immutable after adding.
  Session records without the optional field mean false. Save to list, Start,
  redownload and launch restoration carry the saved choice to the shim, which
  explicitly sets or clears libtorrent's sequential_download after reading
  fastresume. File selection stays unchanged; no first/last-piece priority,
  filename sorting, strict file queue, streaming deadlines or auto_managed.
  Open also permits an incomplete sequential torrent with exactly one total
  and selected file, only while its payload exists and is not a directory.
  The locator remains the source of truth and is called again on the action.
  Card navigation refreshes on the first positive progress, state changes and
  menu appearance, not on every runtime tick. A single selected file from a
  multi-file torrent does not qualify.

- Closing an edited single add draft asks through the same native window guard
  for Cancel, Escape, the close button and Command-W. Never dismiss the modal
  directly from Cancel: that skips ClosingLoss. Escape from the single draft's
  alias field requests closing too; in a batch it still only releases field focus.
  An unchanged draft (including changes restored to their original values) closes
  without a question. The close sheet ignores repeated requests while open.

- In the add window nothing is shown or hidden through an effect of its own
  over the settings plate: no opacity, scale or blur on the files stage. For
  as long as such an effect lasts, SwiftUI keeps the plate's labels in one
  AppKit view with its text field and switch, and there they are at times
  drawn upside down (the owner's recordings, September and October 2026).
  The files come out from under a cover of the window's own colour and go
  back under it, which is why the add window has a fixed background
  (`Colors.backgroundWindow`) and not the system's, tinted by the
  wallpaper. The files' half is a step darker (`backgroundAddWindow`) and
  shows from under the same cover. `AddTorrentReviewAppearanceTests`
  watches where the labels sit.
  The decorative cover must use allowsHitTesting(false): during its removal
  transition it otherwise swallows early mouse clicks on Download and Cancel,
  while Return already works. Readiness stays guarded on the review itself;
  keep the cover animation. AddTorrentReviewAppearanceTests covers an early click.

The add completion header shares settings.behavior.section.after with Settings.
The original-removal row retains its own 8 pt padding; its outer gap to selector
cards is 4 pt. The add review settings column uses 8 pt vertical stack spacing.

## Original files and payload deletion

The repository-wide deletion and durable-state invariants stay in [AGENTS.md](../../AGENTS.md#invariants).
Also read [add-window controls](#add-window-and-download-choices) and [automatic actions](#automatic-actions-and-lifecycle).
Original-file cleanup, removal of completed cards and payload deletion are distinct operations.

- Manual removal goes through `TorrentRemovalCoordinator`. Commit the group's
  intent atomically before engine work, retain its cards and hashes, confirm
  release, capture/commit immutable file evidence, remove verified payload, and
  only then commit membership removal and clear auxiliary state. A failed step
  keeps the card and proof; neither a detach deadline nor a disappeared UI row
  proves that files are no longer in use. The only in-progress caption is
  “Удаляется…”. Ordinary card, selection and queue commands cannot mutate pending
  records. Their native slot remains occupied until confirmed release publishes
  a stopped record; slow deletion must not globally suspend other queue work.
  New payload writes into the same folder or its ancestors/descendants are
  refused until removal is resolved (including aliases); Save to list remains non-writing.
  Claims resolve fresh stored bookmarks and verify the saved directory's numeric
  file ID, persistent volume UUID and birth date; a replacement at the old path
  grants no authority. Missing/unverifiable legacy proof refuses new writes
  until the pending removal is resolved. Identity stays inside existing bookmark
  data, without per-file session entries or extra sidecars; ordinary stale
  resolution cannot silently rebind already saved proof to a different folder.
  An addition already handed to the engine finishes its record handoff before
  destructive conflict inspection. Actual file overlap with another download
  refuses deletion. Failed inspection retains its source rather than claiming
  observed overlap.

  Session saves return their actual NSError alongside that same call's result;
  startup, payload and secondary persistence evidence stay separate. Error copy
  identifies confirmed sources, distinguishes app-state storage from payload,
  and uses only snapshotted cached/path folder names, never a filesystem query
  from error-row projection (including the first cold-cache presentation),
  and combines bounded known causes with an explicit unknown remainder. No raw
  diagnostic descriptions become UI text. Continue deletion, Finder, restart
  and list-only removal are dedicated actions; normal Retry never resumes a
  deletion. List-only recovery durably changes the mode before release and
  leaves payload untouched. Recovery after relaunch requires user consent,
  including a terminal membership-save retry, which never revisits payload.
  Orphan-proof cleanup runs only after a successful initial session load and
  retains referenced manifests, unknown entries, symlinks and directories.

  `TorrentRemovalCoordinator` retains `TorrentStorageReleaseFailure` from the engine
  in the durable operation's optional `releaseFailure`. New failures distinguish
  explicit shutdown, a never-started engine, and failed startup. The old
  `engineStopped` value remains readable as an ambiguous legacy value, never
  reclassified as proof of shutdown. Native removal or confirmation failures,
  unavailable confirmation, the legacy detach deadline and an unknown cause
  remain distinct. The optional `startupFailure` retains the original startup
  stage, genuine domain/code/description and bounded underlying causes; missing
  evidence stays absent. Both Boost and standard C++ system errors retain their
  actual category/code. An actual allocation exception is identified separately
  by optional `exceptionKind`, without inventing a POSIX code or parsing its text.
  Release wrappers and denied commands cannot overwrite
  that original error. Explicit shutdown takes precedence as the current state,
  while a successful startup retry clears obsolete startup evidence. Native
  startup publishes a usable session only after construction and setup both
  succeed; a failed setup cannot leave a half-created session marked ready.
  Native diagnostic descriptions
  are diagnostic evidence, never interface copy or a reason to infer a busy disk,
  missing permissions, or another app holding a file. A retry keeps the last cause
  until release succeeds; a secondary save failure must not erase it. Successful
  release or benign absence clears it before payload work. Cancellation stays an
  interruption, and permanent deletion has no detach deadline. Loading preserves
  the cause without resuming work; older operations without this field still load.
  `payloadFailure` holds at most eight validated cause groups and fixed counters,
  never paths or a per-file list in the session. Keep original syscall/NSError
  codes through proof creation, safety checks and partial deletion; access denial
  is not proof corruption or an identity change. A failed conflict inspection
  throws its real locator cause, with `relatedLocator` for another download;
  only observed path/object overlap is reported as a conflict.
  List-only release uses `removeTorrentFromList`: an authoritative never-published
  native session may prove absence of owners without booting, but shutdown or a
  published session must use actual release confirmation. Persist the immutable
  removal mode before selecting that engine command.

- Original-file identity and cleanup:
  OriginalTorrentSource captures identity, timestamps and
  SHA-256 before metadata preparation and holds scoped access with the draft.
  Cleanup runs only after archive + session commit and the last cancellation
  guard, including Save to list. OriginalTorrentRemovalService coordinates one
  regular file, rejects changed/unverifiable sources and hard links, skips app
  storage and absent files, never changes permissions or falls back from Trash
  to unlink. After content/identity checks, user immutable flags distinguish
  protected files, containing folders, and both; changed sources take priority.
  System immutable flags are access restrictions, not Finder checkbox advice.
  Notices count files once per cause and give protection advice once per batch.
  Notices aggregate remaining files by mode, retain the added download,
  stay until Close and precede Halo. Finder is available for one remaining file.
  Tests inject a temporary trash destination; they never clean the user's Trash.

- Original-file removal trace is opt-in per diagnostic Debug bundle via
  ShatlOriginalRemovalDiagnostics in Info.plist, not a persisted user preference.
  OriginalTorrentTrace writes to ~/Library/Logs/Shatl/Shatl Original Removal.log
  (256 KiB rotation), never Downloads, so logging does not influence folder TCC.
  It logs comparison booleans, flags and whitelisted error domains/codes only;
  names, paths, content hashes and NSError userInfo are prohibited. Source tokens
  use a random per-process HMAC key; XCTest and previews must never enable it.

## Automatic actions and lifecycle

Also read [queue](#queue-and-adaptive-taster), [cards](#download-cards-and-selection),
and [messages](#messages-and-brand-marks) where the operation affects them.

- Explicit restart uses ApplicationDelegate.requestRelaunch through the main
  run loop and the ordinary quit confirmation, save and engine shutdown flow.
  A cancelled quit consumes the restart request while returning held external
  opens to the current copy. Quit-without-saving suppresses explicit restart;
  external-open handoff keeps its existing semantics. Unit tests/previews have
  inert default OS actions and the store callback is connected only in live mode.
  The removal-card restart action uses this same live-only binding.

- Manual quit interrupts new removal work synchronously, waits only for short
  intent-acceptance/mode-save handoffs, and saves the durable unfinished operation;
  it does not await release or a complete external-disk deletion. A kernel call
  already in progress cannot be cancelled instantly. Returning from cancelled
  quit leaves an accepted-but-not-started operation recoverable, never an inert
  “Удаляется…” card. Automatic quit instead keeps its completion arm through
  active cleanup, then rechecks eligibility. Failed/pending removals keep it open.

- User notifications (`TorrentUserEventCoordinator` in `Core/Notifications`):
  owns duplicate suppression and unread completion, stopped-download and persistent-issue
  events. AppStore supplies events at its existing transition points and enables
  notifications after runtime restoration; the existing initialized-store behavior remains.
  Activation clears unread counts without clearing duplicate suppression. Recovery
  clears the record's persistent-issue suppression and unread events. Removal clears
  unread events only after its session commit succeeds. Locale comes from the current
  preferences for each event. The coordinator is synchronous on MainActor and adds no
  tasks or UI observation; platform delivery stays in MacTorrentUserEventNotifier.

- Automatic quit (`AutomaticQuitCoordinator`): Settings → Behavior and the main
  window's existing message block. A new download completion arms one exit;
  startup, an empty list, stopping and manual removal never do. Downloading
  (including idle), checking, errors and pending cleanup block it; stopped/saved
  downloads and seeding do not. Open windows get a cancellable ten-second countdown,
  closed windows quit directly. Closing during countdown does not shorten it.
  Entrance and cancellation reuse the main-window stage transition, retaining the
  list underneath. The countdown starts on entrance completion, guarded by a
  presentation ID; stale completion callbacks cannot resurrect a cancelled exit.
  New additions, manual activity and disabling the preference cancel the pending exit.
  Cancellation lasts until a new completion; the preference persists, the arm does not.
  Automatic requests enter NSApp.terminate through TerminationRequestDispatcher
  (RunLoop.main.perform), never directly from a Swift Task or main dispatch-queue
  callback: terminateLater's nested AppKit loop otherwise blocks the async save/reply
  job and leaves Cmd+Q disabled (live sample, 2026-11-20). Regression coverage uses
  an independent AppKit process, never terminates the XCTest host.
  Automatic termination uses the normal save/shutdown path, rechecks after saving,
  and stays open on save failure. Unit-test hosts never connect the OS quit action.
  Cancelling an idle countdown must keep its published values quiet. Queue
  changes can cancel it repeatedly, and the main window observes this coordinator.

- Sleep permission (`allowsSleepDuringDownloads`) defaults on, including old
  preferences. Only when off, downloading/checking records without errors or
  saved-for-later status hold one `PreventUserIdleSystemSleep` assertion via
  `IdleSleepController`. Zero speed does not release it; seeding does not hold.
  Only the live environment injects the system controller; tests use fake leases
  and previews have none. Hold only after runtime restoration; release at
  termination preparation, restoring it if saving fails and the app stays open.
  Window closure does not release it. Never prevent display or manual sleep.

- Automatic completed-download removal is per draft/record; its global default
  is off. It suppresses seeding while retaining the preferred seeding choice
  in preferences/drafts, and never changes sequential downloading.
  AutomaticRemovalCoordinator owns the 2.5 s delay and cancellation; AppStore
  only adapts existing session/removal operations. Persist the pending bit before
  waiting, resume after bootstrap, and never remove payload. Pending cards skip
  compact completion layout, use the error badge palette with trash.fill and
  the removing caption, and cannot start/stop or be removed manually. Group
  commands skip them. Persistence failures keep the card and restore ordinary
  actions through the existing persistence notice. Tests inject the waiting clock.

## Messages and brand marks

Also read [colors and motion](#colors-and-motion); screens own the outer stage transition.
Popover locale handling is in `App/UI/Views/Shared/LocalizedPopover.swift`;
`InfoPopoverLayout` values are in `App/UI/Styles/Popover.swift`.

- Message block (`MessageBlockPrimary` in
  `App/UI/Views/Shared/Messages/MessageBlockPrimary.swift`): session
  loading and recovery, both empty searches, the drop screen, the 1.0.6
  update message, the add window's messages and its summary. Callers supply
  content, actions, tone and width. The block owns the layout and motion:
  the native symbol replacement runs first in a fixed-height cell. A
  departing progress bar fades before the text changes. On successful
  magnet preparation it fills to 100% before fading. Each text row
  finishes its native blur replacement or numeric transition before the
  next row changes. Button changes run with the first changed text row.
  A single button fits its title and multiple buttons fill the width.
  The block uses `primaryMessageTransition` (350 ms per step).
  Debug → Test Message Block exercises these changes individually and in
  random combinations.
  Screens own the transition that brings the whole block into their layout.
  Optional hero images occupy a 132 pt edge-to-edge header; text and buttons retain
  their own insets and independent blurReplace transitions. Behavior Settings uses
  brand/monochrome hero assets (system accent also uses monochrome) until its own
  persisted acknowledgement. The 1.0.7 update notice is for older preferences only;
  Configure Behavior acknowledges that notice and routes to the Behavior tab without
  acknowledging the introduction. New installs only see the Settings introduction.
  Automatic quit supplies a custom countdown row: stable prefix, monospaced numericText
  digits and a separately replaced plural suffix. Other message rows keep their defaults.

- Brand marks (`Wordmark`: the type wordmark `TypeWordmark` and
  the logomark): the empty list, where the box follows the mark shown
  (`heightFollowsMark`) and the window's title fades with the wordmark
  (`MainWindowTitle`); Settings → About, one box for both marks; the
  onboarding, the logomark alone. Both use the single-storey SF Pro a (ss07).
  The logomark centres the typographyPrimary 100 pt glyph by its ink bounds on the 84 pt
  plate. Its weight ranges from 100 to 600. Above 460 the plate alone widens
  smoothly to 88 pt at 600 and contracts along the same curve. The same frame morphs the central star through three SVG contours.
  Below weight 300 and above width 120, the thin star extends towards the
  38 pt thinest artwork, reaching it at weight 130 or less and width 145 or more. The star follows the wordmark’s hue cycle at a fixed palette step 9 under
  the app accent, including the hue drift under Reduce Motion. A system accent
  gives the star a solid system colour, and monochrome uses a 1 pt inner outline.
  The star keeps fill and outline on the same live contour and crossfades
  their opacity with cardState; scope that animation to opacity so the
  TimelineView-driven morph is not retimed or restarted.
  In About, “Shatl” appears beside Licences under the logomark, after the choice
  has held for one second. The
  wordmark's colours (`Colors.Wordmark`: four hues, grey in monochrome, the macOS accent
  mixed by weight) and timings (`Motion.wordmark*`,
  `brandMarkChangeDuration`); under Reduce Motion both marks stand still,
  and both pause when unwatched. Each mark brakes for 600 ms if its
  window stays visible after losing focus and freezes when hidden. It
  resumes from the last rendered frame. Both marks keep separate cycle
  positions per window while their selection is shared.
  Its four hues also tint the Settings option cards' wink
  (`Colors.InputCardActivationPulse`).

- Link button (`LinkButton`): the About footer and the "Лицензии"
  button (name alone, no symbol); on a popover, `onPopover()`, Figma's
  "Contrast on Transparent" variants: the licences, monochrome and transfer-limit
  popovers. Popovers with buttons share InfoPopoverLayout from
  `App/UI/Styles/Popover.swift`:
  340 pt width, 16 pt vertical padding, 8 pt side padding and another 8 pt inset
  for text only. The button's own 8 pt label inset aligns its text with the heading
  and paragraphs.

## Colors and motion

Also read the relevant component section before changing a shared token or animation.

- Colours follow Figma. `Palette` (`App/UI/Styles/Palette.swift`)
  holds the Radix values of Figma's Palette collection,
  `Colors` (`App/UI/Styles/Colors.swift`) the
  tokens of its UI collection under their iOS code syntax names, each a
  light and dark pair. Figma's macOS, Graphics and System collections paint
  what Shatl does not draw itself (system chrome, artwork, the file) and have
  no counterpart here. Views use only `Colors`; the one colour asset is
  `AccentColor`, which the system needs. Change a colour in Figma first, then
  point the token at the same step here; `ColorTokenTests` rejects colours
  written into views.

- Endless motion runs only while it can be seen. A closed window is often
  hidden, not taken apart (Settings, the main window with an empty list),
  and motion in it went on at 60 Hz until Shatl quit: the speedometers took
  about a tenth of a core, the wordmark more (measured in November 2026).
  `WindowVisibilityReader` and, in Settings, `shatlTabIsShown` say
  whether a view is seen. A `repeatForever` goes through `EndlessSwing`,
  shown only then, since a change of state without an animation does not
  end it; a `TimelineView` is paused and a loop task keyed by it
  (`SettingsMotionVisibilityTests`).

## Telemetry and diagnostics

Original-file tracing has additional restrictions in [original files](#original-files-and-payload-deletion).

- `PerformanceFlightRecorder` and `ScrollHitchMonitor` provide an opt-in, Debug-only
  scroll recording. In Debug → Start Scroll Recording, start a short capture,
  reproduce the hitch for 15–30 seconds, then Stop and Save Recording. The main
  window shows local `HH:mm:ss.SSS` while recording; supply the JSON and the times seen
  in the screen video together. Mark This Moment (⌥⇧⌘M) adds an optional marker.
  Canceling export or a write failure retains the last capture in memory; Save Last
  Recording can export it again until the process exits or another capture replaces it.
  At two minutes recording stops and retains the capture without opening a dialog.
  Other text loggers are independent: leave them off for the first reproduction.
  Their preference flags at capture start are recorded, not changed automatically.

  The recorder keeps at most 120,000 numeric events in a preallocated ring. The hot
  path does no text formatting, JSON encoding or file I/O; contention drops an event
  instead of waiting on the recording lock. The export reports dropped/overwritten
  event counts; the dropped count is a lower bound when producers contend for its
  counter. An incomplete interval must never be presented as proof that no work
  occurred. Export reordering, encoding and writing run off the main actor,
  after capture has stopped. No torrent names, source URLs, UUIDs or paths enter
  the recording; anonymous subject IDs are valid only within one capture.

  Monotonic timestamps establish order and duration; the header and one-second
  `clockAnchor` events map them to local wall time, including the time zone. The
  fixed-width clock is an AppKit text field: the existing display callback updates
  milliseconds while the formatter's second prefix is cached once a second.
  A one-second fallback keeps time anchors alive when the list probe is absent;
  no extra high-frequency timer is added. Time must not become published SwiftUI
  state or rebuild the list. During a main-thread
  stall its text can also stop: use the surrounding anchors when matching video.

  Read evidence by boundary: runtime request → engine actor → native poll/status
  → snapshot mapping → main-actor apply → row publication. Taster observation and
  commands have their own markers. A long awaited span is elapsed time, not proof
  of main-thread CPU use; each event includes the emitting thread and main-thread
  flag. Display callback intervals, clip-view movement and main-run-loop activity
  share that timeline. A callback gap is not a direct GPU/presented-frame measure;
  coincident engine work alone does not establish causation. The numeric recorder
  does not instrument every SwiftUI body/layout pass. A separate bounded system
  stack profile supplements it as described below.

  An explicit live Debug recording schedules one `/usr/bin/sample` child for the
  app's own exact PID after eight seconds. It requests five seconds at a 10 ms
  interval, without changing animations, appearance or the hosting-view overrides.
  No profiler starts on an ordinary launch or under XCTest; Release has no runner.
  Process launch, waiting, report reading and cleanup happen off the main actor.
  Stopping before the scheduled start cancels it; stopping during profiling cancels
  the owned child. Waiting for the child is limited to about 20 seconds, followed
  by a short termination grace period. This is not a strict total-time guarantee
  for stalled OS launch or filesystem calls; those operations stay off-main.

  `sample` takes real call stacks inside AppKit/SwiftUI, including functions
  between our own probes. It samples all target threads and includes waiting
  stacks: its aggregated call tree is not an exclusive CPU profile or a per-frame
  timeline. The system sampler briefly suspends its target at sampling points and
  consumes resources itself. Compare both menu-bar controls with the same sampler
  before assigning its additional delays to the application. `stackProfiler`
  markers and supplemental monotonic start/end bounds identify the profiler's
  job lifetime, including launch, symbol processing and report redaction; they do not pretend
  to identify the exact first/last stack sample.

  Export adds optional `stackProfile` to the same JSON, keeping the numeric
  schema and old exports compatible. It retains the captured profile's task,
  never a later recording's result. The report is bounded to 4 MiB; truncation,
  cancellation, launch failures, process exit status and timeouts are explicit.
  Absolute paths and personal process-header information are removed from the
  report; function names, image names, UUIDs and offsets remain for analysis.
  The native tool uses temporary report files, cleaned up after its exit; this
  is independent of the numeric recorder's in-memory hot path. Saving awaits the
  matching result asynchronously and performs JSON encoding/writing off-main.

  Schema 2 adds comparison tables in `analysis`, computed only during export.
  Each update window begins at the first snapshot-apply start for a retained
  runtime request and ends at the next such boundary or capture end. The same
  request's engine work normally precedes that boundary: `requestIntervals` follows
  correlation IDs, while `overlappingIntervals` measures time intersections.
  Both contain inclusive elapsed time; nested totals must not be added as CPU work.
  Windows are grouped by late callbacks (more than 1.5 expected intervals),
  without late callbacks, or insufficient display evidence. A late callback
  interval crossing a boundary marks both affected windows, even though its
  arrival is counted only in the later window. A no-late control
  needs at least two callbacks and 80% interval coverage; hidden/unobserved time
  must not be described as smooth scrolling. These groups are evidence for an
  offline comparison, not a causal verdict or a count of frames shown by the GPU.

  `rowChange` classifies progress, metric values/shape/width patterns, status title,
  idle/behavior/selection/control/style and remaining row changes. It carries old
  and new row-state flags; the export includes legends. Mask 0 in the older
  `rowPublish` remains a comparison of only seven fields, not proof of a purely
  numeric update. Classification reads stored values, never formats speed or
  creates width-signature arrays. Folded speed has its own publication marker.
  `speedPublish` separates the shared external-speed model, lower chips, Dock,
  native menu-bar display. Component 9 keeps its historical `menuBarHost` name;
  IDs 8 (`menuBarNumbers`) and 15 (`menuBarContent`) remain reserved for older
  recordings, without current SwiftUI producers. Start metadata records the chosen speed
  location, effective number animation, Reduce Motion, metrics/profile/queue
  choices and card simplification; it does not change them.

  `viewBody` times existing card/list/metric/chip bodies and escaping list
  and geometry content builders. It adds no View wrappers, geometry readers,
  observation dependencies, state, layout changes or animation suppression.
  Generic MetricSet/MetricItem events identify their type but not a particular
  row: no diagnostic environment is propagated through the tree. `rowReceive`
  measures the existing row observer's state delivery. Older recordings can
  include `viewLayout` calls to the former menu-bar hosting view; an entry did
  not establish a changed frame or a rebuilt subtree. `viewDraw` measures
  the owned Dock/native speed-display paths. Body construction is not full SwiftUI layout,
  Core Animation commit, rendering, or onscreen presentation. Framework-internal
  work and background engine CPU can remain outside these spans.

  Current recordings identify the static native indicator with
  `menuBarRenderer: nativeImage`, `menuBarNumberAnimation: none`,
  `menuBarLayoutInstrumentation: none` and
  `menuBarTemplateUpdates: fullImageWhenStateChanges`. The general
  `rollsNumberChanges` preference still describes other consumers, not this item.
  The previous `contentChangesOnly` variant and `SHATL_MENU_BAR_LAYOUT_PROBE`
  flag describe historical hosting-view experiments; the flag no longer creates
  a hosting view or re-enables its probe. The absence of `viewLayout` does not
  mean there is no AppKit layout or system rendering work.
  For a control, the existing window-only speed-display preference with the
  Debug menu-bar preview disabled removes the item and retains the lower chips.

  `mainThreadCPU` samples this thread's public THREAD_BASIC_INFO cumulative
  user+system CPU time on the existing display-link callback. It creates no new
  timer or thread, does not suspend/sample stacks, and uses the current pthread's
  Mach name without obtaining extra port rights. Value 1 is CPU ns, value 2 is
  sampling cost ns, and value 3 is the kernel result (0 success). Failed/invalid
  samples are unknown, not zero CPU. Window CPU summaries expose the first/last
  successful sample bounds and their observed interval, not an estimate for the
  entire window; resets invalidate the delta, and ratios above physical bounds
  are flagged. Keep the raw counters and sampling cost for observer-effect checks.

  For the UI events, numeric values have these units:

  | Kind | `value1` | `value2` | `value3` |
  | --- | --- | --- | --- |
  | `displayCallback` | Actual callback interval, ns | Expected display interval, ns | Gap flag: more than max(50 ms, 2.5 expected intervals) |
  | `runLoop` | CFRunLoop activity mask | Active interval at beforeWaiting, ns; otherwise 0 | 0 |
  | `scroll` | Vertical origin × 1,000 points | Vertical delta × 1,000 points | 0 |
  | `clockAnchor` | Unix epoch, ms | UTC offset, seconds | 0 |
  | `visibility` | Sampling active: 1 / inactive: 0 | 0 | 0 |

  `rowRefresh` ends with evaluated/rebuilt/total row counts. `rowPublish.value1`
  is a bit mask: status 1, queue wait 2, probe 4, behavior badge 8, expanded 16,
  error 32, selection 64. `tasterAction.value1` identifies start 1, cap 2, park 3,
  keep 4; 10 records an awaited queue-worker result (`value2`: continue 1 / stop 0).
  Native poll/status events use spanID 0 and pair by thread, kind, correlation and
  subject. Missing beginnings, endings or parents can reflect start/stop boundaries,
  contention or ring wrap; treat their duration/cause as unknown.

  The probe observes the existing scroll view without a card geometry pass, using
  common run-loop modes during scrolling. It pauses while the window is hidden,
  the app is inactive or the Mac sleeps, and resets cadence on visibility/screen
  changes. No sampling runs before explicit start or after stop. XCTest hosts and
  previews cannot start the shared live recorder; Release has no probe, clock,
  native recording bridge or recording menu. Keep the plain VStack, existing
  scroll driver, row targeting and engine behavior unchanged.

- `TorrentTransitionDiagnostics` owns Debug operation contexts and the existing
  two/five-second watchdogs. AppStore supplies current state through a weak host;
  its command boundaries and the shared launch ID stay unchanged. Disk and upload
  counter diagnostics remain separate. With logging disabled and no active trace,
  action, phase and field factories must stay unevaluated and no watchdogs are created.
  Keep message ordering,
  escaping, levels and synchronous flush choices unchanged. Release creates no
  transition diagnostics object or watchdogs.

- Usage statistics (`UsageTelemetryPayload`): `DataCollectionInfo` in
  Settings → Data and in the onboarding's statistics step, the inspectable
  payload, README "Privacy", the privacy policy on the site, the Privacy
  Manifest. Any change to what is sent goes into all of them.
  Only a current, uncancelled request may record success while consent remains enabled.
  Store the response date and the acknowledged payload's week together; the local
  `lastUsageStatisticsSentWeek` preference controls weekly suppression, including
  responses across midnight and relaunches. Older preferences without that field
  retain their date-based fallback. The outgoing payload and endpoint are unchanged.
  `UsageTelemetryRuntimeCoordinator` owns sending and the weekly monitor; its weak
  host reads current preferences from AppStore and records success through the
  existing preference transaction. Consent changes remain in AppStore. The local
  coordinator, persisted telemetry files and HTTP sender retain their existing roles.

- Third-party code: `THIRD-PARTY-NOTICES.md`, `Vendor/Licenses` and
  `ThirdPartyComponent` (`ThirdPartyLicensesTests`).
