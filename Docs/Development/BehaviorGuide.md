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

## Elara rollback

Storage baseline after the 2026-12-04 rollback: local `main` at `756b5e84`
restores `fa239451` for the engine, filesystem, persistence and lifecycle,
including libtorrent 2.0.14. The native menu-bar indicator from `f75cd272` and
`718a6300` remains. Later preparation, durable manual-removal and scroll-recorder
work is not active. Before resuming these tasks, read the archived handoff with
`git show 756b5e84:Docs/Development/ELARA-ROLLBACK-2026-12-04.md`.
Code supports session schemas 3–5; the schema-7
user session observed during rollback was preserved, not downgraded. An
unsupported session must remain blocked rather than be rewritten or reset.

## Contents

- [Download cards and selection](#download-cards-and-selection)
- [Session saves](#session-saves)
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

- Stop from the toolbar, row commands or menu bar owns a specific download
  attempt. `AppStore.StopFeedback` schedules one shared wakeup for the next
  outstanding deadline. Keep the current status for the first 300 ms, then
  show “Stopping…” in the status line through `TorrentRowInputs`. Show the
  final status when the transfer confirms its pause or fallback closure. Cancelling a waiting
  place only needs its saved result. The inline message takes over from the
  temporary title when the installed list is unknown.
  If neither was confirmed after the Stop was saved, `TorrentCardView` offers
  one retry for that handle. Keep the card out of selection, reserve the
  occupied queue slot and never turn this retry into Start. Preserve Stop
  across recovery of a missing folder. See [session saves](#session-saves).
  If Stop precedes the next poll during rechecking of a finished card,
  read the held handle once when no verdict is cached. Only accept a
  ready verdict for the current card, attachment, attempt and check.
  This read neither starts a transfer nor waits for the check to finish.
- Closing a retained window can deliver disappearance without subsequent
  geometry changes. Keep frames for cards still in the list. Drop them on
  removal or filtering and keep motion paused while hidden. Returning at
  the same size must restore updates without a resize or a new timer.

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

- Individual behavior badge (`TorrentBehaviorPresentation`, `TorrentBehaviorBadge`):
  the download card's title row, in expanded and compact layouts. Compare current
  global defaults with explicitly overridden individual choices in either direction; show one
  badge for all qualifying differences. Each draft switch remembers its value before
  the first manual edit; returning to that value clears its override. Persist these
  three flags as explicitBehaviorChoices. Inherited values and legacy addition
  markers alone never qualify; a saved contextMenu seeding source still does.
  Inherited seeding suppression by removal is not a manual seeding choice.
  An explicit draft edit records both members of the mutually exclusive pair
  against their initial effective choices, so switching either back clears its flag.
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
  local hover and native `shatlPopover`. The shared [InfoPopover](#messages-and-brand-marks)
  shows an individual settings title even for one override. Each section names
  the setting and describes its effect. For two or three choices made at
  addition, show one shared origin after the settings. Otherwise show each
  known origin below the corresponding explanation.
  `Shared/BehaviorBadge.swift` owns only the 20 pt artwork and animated palette;
  its consumers are the Behavior introduction (scaled to 18 × 18 pt in an 18 × 14 pt slot),
  both add layouts through `AddTorrentBehaviorHelpButton` and the card's `TorrentBehaviorBadge` wrapper in
  `TorrentCardView.swift`. The wrapper retains its 16 pt slot, interaction,
  diagnostics and popover lifetime. `SavedDownloadInfoPopover` also lives in
  that card file; its existing two-second refresh remains active only while open.
  The add-window header uses a 20 × 16 pt slot and its own explanatory popover.
  Its effective palette (monochrome or system accent versus brand) animates
  with cardState independently of hover.
  The expand button uses a 16 pt layout slot with an unclipped 18 pt visual/hit
  box, so it does not raise the title row or offset the behavior badge downward.
  The badge slides in from the left with `cardControlSlide`, without rotation/bounce.
  Individual settings alone control the name badge and its popover. The
  popover retains its snapshot until dismissal. The analysis loupe is a
  status symbol. Like other status badges, it leaves clicks to the card
  and has no tooltip or popover of its own. Probe speed uses
  the normal formatter, positive values only, no icon/ETA,
  8 pt total horizontal inset, no shadow and no numeric rolling. Progress remains live.
  Probe speed stays neutral in every appearance. Use `Colors.metricOutline`
  for the border and `Colors.typographyTertiary` for both number and unit.
  Status and individual settings use separate color tokens. Pending
  automatic removal uses the same outline as analysis without transfer.
  The status title below the progress bar occupies a fixed 150 pt slot. The
  Settings and onboarding demos use 96 pt for their single localized downloading
  status, leaving room for the speed/ETA set inside the narrower preview card.
  Text keeps its intrinsic horizontal size on one line and may overflow the
  slot without truncation or clipping (owner's choice).
  Its Text updates immediately without a changing .id or content transition;
  badge-width changes and saved-info visibility animate the slot's position.
  The saved-info button sits between the badge and status title, with 8 pt gaps;
  it uses appearFromTop and metricResize when appearing or disappearing.
  The trailing metrics
  remain right-aligned in the flexible remaining space.
  Keep the leading group at its intrinsic horizontal size so the fixed title
  cannot squeeze out the percentage. Do not clear the Text's animation
  transaction: contentTransition(.identity) keeps the letters immediate while
  preserving the animated movement following the badge.
  Waiting uses square.and.arrow.down.fill. Analysis immediately changes the
  status text and uses loupe with the standard symbol replacement. Use the
  outlined Behavior palette before transfer and at zero, filled at positive
  rates. Both are neutral for monochrome or system accent. Keep one live
  percentage, the ordinary status background and hover layer. Do not add
  an extra animated fill layer. Speed changes within a phase stay in the
  cell. For a visible card with motion enabled, reveal the speed 500 ms
  after filling the badge. On promotion change the status immediately and
  keep the live compact speed muted for 500 ms before showing the ordinary
  metrics. Never delay the queue or engine. Digit updates do not restart
  delays. Cancel stale work on a stall, stop, error or new probe.
  A new card first appears with its actual status after the session commit.
  Expansion, collapse and error layout changes use the row observer's own
  cardLayout transaction, including snapshots outside the click transaction,
  so sibling cards move with the changing height; the initial state is unanimated.
  Pending removal uses the outlined behaviorStalled palette,
  neutral in monochrome or with the system accent. Real errors stay red.

- The conductor delivers one row snapshot. `TorrentRowPresentationObserver`
  applies it in one transaction. `TorrentCardUpdates` keeps layout stable for
  local changes. Read changing values inside the child body that draws them.
  A computed property called by the card's own body subscribes the whole card.
  The bar observes its displayed step. With the 2% step, 1 → 2 updates both
  the badge and the bar, while 2 → 3 updates just the percentage.
  Metric IDs are unique within a card, including the expanded groups.
  `MetricReadings` delivers equal-width numbers to the individual cells.
  Match templates by group and cell ID when a neighbor appears or disappears.
  A template can still carry an old digit while its cell shows a newer one.
  Compare incoming details with the last live readings before revisiting the templates.
  For the one expanded row, AppStore retains the latest prepared groups even
  while the conductor holds delivery. Keep `ExpandedMetricInputs` in sync with
  `TorrentPresentation.expandedMetricGroups`, including the settled peer title,
  locale, precision and selected size. Apply the size placement flag separately.
  Each list owns one `ExpandedMetricsWidth`. Only the expanded metrics
  section in detailed mode observes it. Below 480 pt of card width, hide
  the upload speed, uploaded amount and size icons. Restore them at 480 pt.
  Crossing the threshold must leave every card body idle, including the open one.
  Opening details or switching precision must use the latest width.
  Keep width, icon and unit changes on the plate's resize path. Preserve
  the full row update for structural changes such as expansion or an error.
  `CardContextMenu` reads `TorrentCardCommandState` inside the modifier.
  It also owns Open and Show in Finder availability for the current file key.
  The file key travels with the menu commands. Reaching 100% can change
  that key without invalidating the card layout. When restore ends,
  retry an unresolved location even if the key stayed the
  same. Keep a successful lookup across that transition. Only the menu should
  update when the result arrives. Progress and speed ticks must not probe
  the disk. The main menu still uses the store's selection independently.
  Keep the Start/Stop label and symbol there too. Pending automatic removal
  changes the status and progress bar while the regular layout stays in place.
  A closed menu may defer work until AppKit requests its items. Verify the
  enabled commands on the mounted row, including a shared selection. Keep
  action-time validation in the store. Read `canExpand` in the fixed button
  slot on collapsed cards. On expanded cards it also controls the details
  below the status and must still invalidate layout.
  Extend [the mounted-card matrix](../../Tests/PerformanceBenchTests.swift)
  when adding a dependency. Check actual component evaluations and geometry
  alongside the row cache and width signature tests.

- Scope speed colors and precision in `TorrentRowInputs` before comparing
  cached inputs. A running download keeps both through a brief zero and
  drops its speed preferences on idle. Keep the role stable before the first
  reading so the conductor can still schedule that reading as a number.
  Analysis uses precision alone. Expanded details, the saved download popover
  and a named disk shortfall also need precision. A changed error message may
  update that card's layout. During a scroll, deliver a changed preference
  with the row's latest readings and leave unrelated pending rows on their beats.
  Observe speed colors inside the compact plate, including its animation key.
  Enabling monochrome clears the speed color preference. Turning speed colors
  back on in monochrome colors only the icon. Verify these paths with
  `testListMetricPreferencesAndWidthOnlyRefreshDependentParts`. Keep the
  [cold-host check](TestingGuide.md#card-metric-preferences) separate from
  the counts for each setting. Only the test sends empty notifications.

- Status badges (`StatusBadgePalette`): the card's badge, the demo cards
  and the monochrome appearance. The symbol occupies
  a centred 15 pt slot (18 pt in the larger CJK profile). The badge sizes
  to its percentage or status text. See Figma
  `components / torrent-card / statusBadge` and the `status/*` token
  descriptions. A resting pointer (80 ms) or selection highlights the
  background and stroke. Render one live foreground for text and symbol.
  Hover must leave the color and antialiased edges of both intact, including
  during a status change. `TorrentStatusBadgeOverlay` fades the hover
  and selection background under the same 8 pt clip as the resting badge.
  Use cardState (200 ms) for opacity and progressGroupResize (320 ms) for
  width. Keep the current percentage visible during the transition. Release
  the fading background only when its exit ID still matches.
  A saved card has an ordinary continuous border. Only its bookmark badge
  has a dashed stroke.
  See `StatusBadgePaletteTests` for the mounted layer and palette checks.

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
  takes it back on held speed (`TransferActivity`) or immediately when
  a downloading record makes forward progress in the same attempt.
  A speed sample alone still needs the usual sustained activity. Then
  the speed set comes and goes with that fill, keeping its last speed and
  time left through the spell (`TransferSpeedLevels.shownDownload`: a
  second of zero, common with many downloads, made it leave and come back
  on several cards each second, about a third of a core with 26), and
  metric shadows sit under the plate so changing digits leave the blur alone.
  A status badge is filled only while the download works ("Скачивается",
  "Проверяется", "Раздаётся"), or the probe has a positive rate.
  One that stands, has finished ("Скачана") or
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
  In expanded metrics, the size cell keeps its trailing position for 3 seconds
  after the last dynamic group disappears. Zero metrics still hide immediately;
  only the spacer is held. A returning group cancels the one-shot wait and keeps
  size trailing. A newly opened empty row starts leading without a hold.
  ExpandedMetricSizePlacement (beside TorrentRowPresentationModel) owns one wait
  for the expanded row; collapse, switching rows, errors and removal discard it.
  AppStore passes its flag through TorrentRowInputs into the expanded groups in
  TorrentRowState. Completion refreshes only that ID, without a store publication
  or a new list scan. Repeated empty inputs do not restart the wait; settled
  emptiness schedules nothing. The spacer's presence is part of the existing
  metricResize animation key, so the delayed move stays animated.
  Both live configurations use `CardUpdatePolicy`. Through 24 active downloads,
  cards keep the full speed and normal motion. At 25 they omit metric shadows
  and digit rolls. The collapsed card shows the speed level icon and reveals
  its number under the pointer. Expansion keeps the number visible.
  A threshold change reaches the metric sections directly. A collapsed
  finished card has no speed set or intermediate progress steps, so its row
  inputs ignore both policies until the user opens it or downloading resumes.
  The middle progress step is 2% through 25 and 5% above 25. Both the badge
  and the bar read `TorrentRowState.progressPercent`. Compute whole percentages
  once from the original fraction and apply the step only to the bar. Converting
  58% back to 0.58 and truncating again can lose a point.
  `TorrentRowInputs` carries the step and detail level
  separately. Digits roll only while "Анимировать смену чисел" is on
  (`Preferences.animatesNumberChanges`, `TorrentRowState.rollsDigits`;
  the speed chips follow it too; the menu bar changes digits instantly),
  and the direction follows the underlying speed, byte count, count or duration
  across unit changes. Its "i" names the count of 25
  (`CopyPromiseTests`). For 1.0.6 its switch is hidden from Settings and
  the code kept (`Preferences.showsNumberAnimationSetting`); while
  hidden, digits roll whatever was saved (`rollsNumberChanges`), so nobody
  is left with a switch they cannot see turned off.

- Completion keeps the header, bar and status row in place, including on
  restore and at both levels of visual detail. The compact card keeps its
  height. Expanded details remain open and can change with the available
  metrics. The badge shows just its symbol when completed, seeding or
  rechecking a full download. Hover and selection highlight the badge
  without widening it. The label beside it always uses
  `statusTextCompletedHover` for completed downloads and the matching
  seeding or stalled seeding hover token for seeds. The two seeding tones
  match. Monochrome keeps the neutral status token.
  `DownloadProgressBar` keeps the outline, clears the track and fills the
  full width with `typographyPrimary` at 8% opacity on completion. Width follows
  the progress animation while a change of tone fades between layers.
  Pending removal and message countdowns retain their own tracks.
  Verify the mounted parts, neighboring cards and document height while
  changing 99% to 100%. Measure crossings of the shared 25-download
  threshold separately from ordinary completion. If a hang returns,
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
  way only when the list moves with nothing around it changed. Only the expanding card supplies a scroll target. The numeric scheduler
  independently caches the content frames for visibility queries.
  For a single expansion, SwiftUI can report both the collapsed and final
  card frames before AppKit has drawn any growth. Use these frames only for
  the target. Start the 280 ms card curve on the first document height change.
  Interpolate from the original clip position to the latest target, then
  clamp each step to the current scroll range. Only switching directly
  between cards can start the clock after two display frames without a
  height change, since one card can take exactly the space the other gives up.
  Reduce Motion positions immediately. Collapse and native live scrolling
  cancel the follow. The deadline never forces a jump to a pending target.
  [TorrentListScrollTests](../../Tests/TorrentListScrollTests.swift) covers
  early full-size frames, last and middle rows, switching, and interruption.

  When the number of IDs falls, `minimumHeightWhileRemoving`
  holds the previous content height at the first layout. This keeps AppKit
  from clamping the clip before the driver sees the removal. The usual
  spring and temporary room then carry the viewport to the new end, even
  when all remaining cards fit. Keep one cleanup for the temporary room
  across changes of target. Finishing the move, interrupting it or reaching
  the existing deadline releases the room once.

- The scrolling document always ends with an 8 pt card gap, the 27 pt
  chip height and the platform edge inset. This totals 41 pt on macOS 27
  and 47 pt on macOS 26. The scroll driver uses this margin to bring an
  expanding card into view. The full clip still counts for visible numeric
  updates. The viewport has no subscription to speed or panel visibility.
  Showing, hiding or resizing the floating controls leaves the document
  height and reading position unchanged, including during card removal.

- In Debug and Release the list attaches `TorrentRowUpdateConductor` to
  the AppKit clip through `TorrentListScrollSpeedometer` and
  `TorrentListScrollDriver`. Cache frames in the list's content coordinates.
  Look up the clip on a numeric beat or once per direct update batch. Hidden
  cards receive numeric changes without animations, even for a short list.
  Status, errors, selection, interaction and the speed chips stay immediate.
  Count downloads and checks excluding records with a probe rank. Probes
  and seeds participate in numeric beats, and completed rows take no slots.
  Reevaluate thresholds even during a gesture or a row-only promotion. The
  last probe can become an ordinary download before its temporary engine
  cap is cleared. Use the record's role for scheduling, independently of the
  cap cleanup and departing badge. A 5 + 4 queue that is disabled must start
  pacing without waiting for a new sample. Refresh the other cards only if
  their shared appearance or progress step changed.
  Reuse the record ID index to prune row caches when membership changes.
  Numeric-only batches do not rebuild the active ID set or beat assignments.
  - Through five, publish directly. When dropping below the threshold,
    let the incoming batch supersede held values before publishing the
    remaining rows. The optional Debug override can start
    scheduling at three. Store tests can bypass pacing with
    `spreadsCardNumbers: false`.
  - From six through 24, hold numbers on the first movement. After 150 ms
    of slow motion publish at most one visible row every 500 ms, oldest wait
    first, and prepare one ahead. Above 1,500 pt/s hold until the list stops
    or stays below 700 pt/s for 150 ms. From 25, hold throughout scrolling.
  - After 500 ms of quiet, resume one visible row per 200 ms beat. At 1.5 s
    spread visible active rows over five beats and resume the five-second
    background rotation. Only the latest pending values survive. Width
    animation stays on for visible rows, including immediately after a pause.

- Arrow keys do not select cards. Every step drew the whole list anew, and
  with 15 active downloads a held arrow gave one frame of 60-70 ms per step
  (measured in October 2026; the figures are in the owner's chronicle). ⌘A,
  Esc, Space and Delete work on the list as before. Esc and Space decide
  immediately whether to consume a key. `TorrentSelectionActions` defers
  changes to the main queue in key order because SwiftUI can deliver keys
  during an update. A changed selection cancels the pending action. Space
  keeps only the original download attempts that still accept the requested
  Start or Stop. A selected neighbour finishing in between cannot be started.
  Do not bring the arrows back before the list stops being rebuilt on every
  change of the store.

- A plain click on the body of an error card clears the previous selection
  and range anchor. The error card stays unselected. A quick second click
  still gives refusal feedback. Command and Shift preserve the selection.
  Ignore stale clicks from a row that has left the list.

- From two to nine selected cards wear their numbers in place of the check
  mark, in the order they were selected; from ten the bar under the toolbar
  names the count and the cards wear check marks (`TorrentSelectionCount`).

Behavior badge rest colors follow Figma teal tokens (2026-11-24); Short Activity
is not selected in the UI. Behavior and beta badges use their monochrome palette
when shatlUsesSystemAccent is true, as well as in monochrome appearance.

### Debug list performance bench

The shared scheme uses Release for Run and Debug for Test. Run in Xcode
and direct Debug launches use the live session by default.
For an isolated run, first select Debug as the scheme's Run configuration,
then enable `SHATL_PERFORMANCE_BENCH=1`. Release ignores that variable and
opens the live session. The isolated UI test runner retains its separate
storage and preferences. Debug validates explicit test paths and settings
together before taking the live lock. An incomplete pair or unavailable
private domain ends the test launch. Reusing a runner UUID with a different
root selects a separate domain. See [launch mode tests](../../Tests/ShatlLaunchModeTests.swift).
XCTest and previews take precedence. The bench enters a separate SwiftUI App before acquiring
the live lock or assembling the live runtime. Its separate window is explicitly
presented on each launch, independently of live window restoration. It uses the real
TorrentListViewport, TorrentListView, cards, transfer chips and conductor.
Settings only exposes AppearanceSettingsTab with preferences in memory.
There is no live delegate, restore, telemetry, updater, notification prompt,
sleep lease, Dock/menu-bar integration, payload access or session saving.
Relaunching discards bench preferences and data. Never use a live store
as a fallback for the simulator.

The bench shares the live viewport and timing code. Its overrides, recording
and synthetic data are Debug-only. Keep the live store's benchPolicy nil
so admission, persistence, menus and integrations remain active.

Debug → Performance bench controls deterministic batches at 1 Hz. The
default is 100 downloads with stable rates. Static freezes the dynamic
scenario's first batch, including its speed levels, ETA and progress.
Download count offers 5, 6, 50, 75, 100 or 150 rows and two fixed compositions
(10 downloading + 25 completed and 25 downloading + 50 completed).
In the latter two, downloading rows occupy reproducibly shuffled gaps
between completed rows. Completed rows stay at 100% and receive no snapshots.
The report records cards, downloadingCards and completedCards separately.
Mixed assigns waiting, simulated analysis, idle and seeding rows without
running queue admission. It is available only for populations without completed rows.
Switching from Mixed to a fixed composition selects Stable. Changing
count, scenario or scheduling restarts with a fresh store. The conductor
switch is independent of the automatic, full, A1 and A2 detail levels.
The experimental bench defaults to «Пауза с поэтапным обновлением» (staged).
Choose the mode under «Обновление при прокрутке» or set SHATL_BENCH_SCROLL_MODE
to staged, visible, anyScroll or fastOnly. The last three preserve the earlier
comparisons and their original simplification rules. Explicit
SHATL_BENCH_ANY_SCROLL=1 or 0 still selects anyScroll or fastOnly when the
new variable is absent. Changing the mode restarts the scenario. The picker
is unavailable while measuring or when the conductor is off. summary.json
records the selection in config.scrollMode and the effective value in
config.scrollHold, including off.

Staged resolves its policy once per scenario. Count downloading and checking
rows excluding simulated probes. Up to five downloads show numbers directly.
From six, the conductor schedules active rows only, including active probes
and seeding rows. Completed and stopped rows take no slots. Automatic detail
keeps full cards through 24 downloads. At 25 it folds speeds and stops rolling
digits (A2). The middle progress step is independent of manual detail overrides,
2% through 25 and 5% above 25. The start, finish and badge are unchanged.
The staged benchmark always pauses through scrolling when pacing is enabled.
For the live 10 + 25 scheduling and appearance, use visible with full cards.
Automatic detail in the historical visible comparison still selects A1 at ten.
The bench can signal a wheel event before dispatch, while the live window
uses native phase and clip changes. Check gesture onset in the live window too.

In staged mode every scroll input immediately holds new numeric publications
through momentum. After 500 ms of quiet, publish at most one visible row per
200 ms beat, starting with the longest wait. At 1.5 s resume regular visible
batches and the five-second background rotation. Both delays start at the
last movement or native end. A new gesture restarts the hold. No lookahead
while scrolling. Existing animations can finish. Report the effective middle
step and first delay in config.progressStep and config.visibleDelay.

All list modes track card frames in the content's local coordinate space.
The driver indexes changed frames and uses a binary search to include even
partly visible cards. Offscreen numeric publications disable motion for the
whole row transaction, including metric width changes. This also applies
with five or fewer downloads and with the conductor switched off. Direct
updates share a single lazy viewport read per store batch or ordinary beat.
Status and interaction changes retain their usual behavior. The scheduling
policy alone decides when a row receives new numbers. Wheel input, clip movement
and automatic replay use the same viewport. During automatic replay only,
covering the bench window does not suspend the numeric workload. Keep the
window visible to assess rendering. In visible mode wheel input, clip movement
or native scrolling starts a 150 ms pause. Above 1,500 pt/s numbers stay
on hold until the list stops or stays below 700 pt/s for 150 ms. While the
list moves slowly, update at most one visible row every 500 ms, oldest
pending change first, and prepare one more row in the direction of travel.
After the stop, both modes wait 500 ms before updating one visible row per
200 ms beat. Both calculate normal beat capacity using active visible rows
only. Completed rows never enlarge a batch. Status changes remain immediate.
The store still prepares all row states.

Five beats per second divide the visible work. In staged and visible modes
(`config.backgroundPolicy = idleOnly`), the five-second rotation of
offscreen updates pauses throughout any scroll and for 1.5 s afterwards.
Only visible mode prepares one row ahead during slow scrolling.
Visible rows can update during the cooldown. Once idle, the rotation resumes
at the saved position, visiting one of 25 slices of the shuffled IDs per
beat. Missed beats never replay. Preparation and background updates suppress
animations. No pending numbers means no scheduled conductor wake.

timeline.csv and summary.json include viewportChecks, visibilityMS,
visibleUpdates, preparedUpdates and backgroundUpdates. visibleRows is
sampled on a viewport check (maxVisibleRows in the summary). maxPendingMS
measures the time from the first unmatched value to publication, including
any time offscreen. maxVisiblePendingMS restricts that measurement to
publications in view. Neither measures the age of the newest engine sample.

The isolated bench always shows the speed gauge in the upper right, even
outside a recording. It reads the existing clip speed in points per second
over the last 100 ms, without observing the conductor's waiting count.
The gauge returns to zero after 150 ms without movement, independently
of the hold. In timeline.csv, readoutPtPerSec captures the gauge value and
ptPerSec retains the displacement between display-link samples per second.

The anyScroll option uses the first vertical wheel delta over the bench
list (even before clip movement), the first change of clip origin or a
native interacting, decelerating or animating phase. Tracking alone does
nothing. This works outside recording too. The speedometer keeps its
existing single still check. Native movement keeps the hold until idle,
then the 1.5 s cooldown starts. For direct clip movement or wheel input
without native phases, count 1.5 s from the last movement or delta. New
activity renews the deadline. Detaching releases the hold. This policy
only changes the signal to the conductor in the bench. The five beats,
replacement of pending numbers, immediate status changes, Dock timing
and the live list's original threshold stay unchanged.

The bench-only motion switch overrides the transaction for the progress
bar, status/transfer row, expanded metrics and transfer chips. It preserves
the input snapshots, conductor, simplification and native scrolling. Turning
it on respects the usual level's restrictions (A2 still omits digit rolls).
The override is scoped to the bench list, excluding the Settings preview.
For reproducible Debug launches use SHATL_PERFORMANCE_BENCH=1 and
SHATL_BENCH_REPLAY=1. SHATL_BENCH_SCENARIO=still freezes the list,
SHATL_BENCH_ANIMATIONS=0 suppresses metric motion and
SHATL_BENCH_DETAILED=1 enables body counts. Defaults are stable, normal
motion and no body counts. Compare motion on/off with the counters in the
same state. Measure the detailed case separately to check observer cost.
In summary.json, metricAnimations records the bench switch and rolling
records the digit policy after simplification. Neither measures animation frames.

For a manual staged comparison, keep metric motion and digit rolling enabled
and use full cards. The bench has two independent switches, both off by
default. After the initial 500 ms hold, they affect visible numeric updates
until 1 s from the last movement or native end. A new gesture starts a new
hold. There is no extra timer or catch-up publication.

- «Не перекатывать цифры первую секунду после прокрутки» suppresses
  numericText on metric numbers only.
- «Менять ширину метрик без анимации первую секунду после прокрутки»
  clears the metricResize animation at the speed/ETA and expanded metric
  containers and the unfolded speed item. Keep descendant animations enabled
  so numericText and speed colors can still animate independently.

Progress, transfer chips and hover interactions retain their usual policy.
config.offscreenMotion records the common offscreen policy. config.digitRollDelay
and config.metricResizeDelay record effective delays in seconds or "-".
quietDigitUpdates and quietWidthUpdates count publications carrying each
override. suppressedResizes counts metricResize animations cleared by the
width modifiers. A publication may have no change of width or affect
several containers. These counts do not measure rendered frames.

Compare matched scenarios with the same window, display and settings.
Use manual recording for real gestures or the 75-second automatic replay
(5 s warmup, 15 s standing, 10 s slow, 10 s standing, 10 s sweeps,
5 s standing, 10 s simulated deceleration, 10 s standing). Do not touch
the list during replay. The optional body counters measure evaluations,
not draws. Stop before changing configuration. Results in Shatl Logs /
Performance include summary.json, timeline.csv and report.md. Held seconds
sample the conductor's full numeric hold. In staged and visible modes the background-only
cooldown is excluded. The waiting
count is the number of rows with a pending state at sample time. Frame intervals
are main-thread display-link samples; confirm actual missed presentation
deadlines with Animation Hitches. The generator CPU is included in process
CPU. Row build time is part of snapshot application. Each CPU peak sample
requires at least 250 ms of consecutive callbacks in the same group.
Groups without such an interval omit `peakCPU250msPercent`.
File output occurs only after collection. A run ends at 90,000 callbacks or
180,000 wheel events.

For manual runs choose the input under Start measurement each time. The
label (magicMouse, wheelFixOn, wheelFixOff or other) describes the test
setup. The bench cannot detect the device or change Mac Mouse Fix. Compare
the same card count, scenario, animation settings, display and window.
Include repeated short gestures, a long sweep, a pause over 1.5 seconds
and a restart as numbers resume. Automatic replay has its own input label.

Only the isolated Debug bench uses BenchEventApplication. During a manual
recording it times the synchronous sendEvent call for wheel events over
the list and forwards each event once. No global event tap. Check
config.wheelCapture and wheelEvents before drawing conclusions. In
timeline.csv the original phase describes list motion. inputPhase groups
native events between callbacks as direct, momentum, unphased, mixed or
none. The columns from wheelT onward contain parallel pipe-separated values
in delivery order. wheelT is seconds since start, eventPhase and
momentumPhase are raw NSEvent phase masks. Compare deltas only within
the same precise flag. ageMS uses the supplied event timestamp (NA if
unusable), which a smoothing utility may generate. dispatchMS measures wall
time and dispatchMainMS measures main-thread CPU inside sendEvent. They
exclude later layout and rendering. clipMoves counts vertical changes of
the clip origin independently of input. Neither count measures hardware
wheel detents. summary.json groups sampled intervals containing events
under inputIntervals. Events after the final callback are kept separately
and excluded from frame statistics. wheelWithPublish counts intervals
containing both wheel input and row publications, without implying causation.

## Metrics and transfer limits

Also read [Dock and menu bar](#dock-and-menu-bar) and [cards](#download-cards-and-selection)
when changing shared formats or rolling numbers.

- `TransferSpeedLevel` selects the download symbol before rounding the displayed
  number. The current levels are tortoise (any positive rate), walk (250 KiB/s),
  run (2 MiB/s) and hare (8 MiB/s and above). Rise at the threshold,
  fall strictly below 90% of it. The Settings legend uses reversed `allCases`
  and nominal decimal labels. `SpeedMetricPalette` maps the same symbols to
  colors. Folded speeds keep their symbol. Upload uses `gauge.with.needle`.
  Walk, run and hare thresholds also feed queue decisions, so changing those
  values requires reviewing the [taster](#queue-and-adaptive-taster).

- In Debug and Release, the download list settles long ETA changes in
  `TransferSpeedLevels`. When both forecasts are at least ten minutes,
  compare the values and units the selected formatter would display.
  Keep the current value until three seconds of estimates on the same
  side of it, then accept the latest estimate. Returning to the displayed
  value cancels the wait. Short forecasts and missing estimates pass
  through immediately during transfer. Existing idle grace still applies.
  Engine snapshots advance the interval without timers. Identical samples
  that confirm an estimate refresh only the affected rows. Queue decisions,
  probes and persisted records use the engine's original seconds. A capped
  probe shows speed only until its temporary cap is confirmed released,
  including retries. Promotion and readmission start with a fresh forecast.
  Switching display mode resolves the latest available estimate under the
  new rounding rules. Holding card updates during a
  scroll must not delay applying either of the user's rate limits.

- Metric formats (`MetricsDisplayRules`, `MetricsFormatter`): the card's speed set,
  expanded groups and speed chips; the Dock's compact speed badges
  (`DockSpeedBadgeModel`, `DockSpeedBadgeView`, layout from Figma `Иконка / app-icon-speed-badges`,
  colour tokens from `components / other / badge-speed`); the menu bar's
  one-line speeds (`MenuBarSpeedState`, `MenuBarSpeedImage`);
  the add window's file sizes, detailed summary, Quick Add totals and
  low-space text (`AddTorrentSummaryByteFormatter`, `DiskSpaceCheck`); the
  "Точность значений" popover, whose examples must be what the formatter
  shows; README ("simplified metrics").
  For live download and upload rates in detailed mode, `formatWindowSpeed`
  uses “<10 КБ/с” with the localized unit for 1–9,999 B/s. Apply this to
  compact and expanded rows and to totals after summing the raw rates.
  Keep zero, higher values and the Settings speed legend unchanged.
  Dock and menu bar always use simplified values, independently of the
  window's setting; both use faint leading bullets to fill three digit cells; only the menu bar shows empty speeds.
  Their shared model observes every runtime tick but publishes numeric changes
  every two seconds. Transfer starts/stops, checking activity, badge presence and locale changes remain
  immediate; Debug previews use the same two-second interval.

- Metric plates (`MetricSet`, `MetricItem`, `MetricGroup`):
  the card's speed set and expanded groups, the demo cards, Quick Add's
  total size and file count (`AddTorrentSummaryPresentation.quickMetrics`), and the add
  window's summary (`AddTorrentSummaryMetrics`), which also shows counts
  ("1 из 2", `of` / `total`) and a spinner (`isPending`); Figma
  `components / metric / metric-set` and `metric-item` (`Type=Value` /
  `Count`).

- Speed levels (`TransferSpeedLevel` thresholds): the card's speed icons and
  colours, the speed-colour legend in Settings (derived from the code), and
  the descriptions of Figma's `speed/badge/*` tokens, which name the
  thresholds.
  In the dark appearance the four active speed badges use `goldDark6`,
  `amberDark6`, `orangeDark6` and `redDark6`. The tortoise uses `goldDark10`.
  The legend lists the four cases of `TransferSpeedLevel`. The palette
  still defines a colour for the bolt, which has no level of its own.

- Transfer rate sliders (`TransferRateSliders`, Settings → Downloads):
  two independent saved choices 2/5/10/15 MiB/s or unlimited, default unlimited.
  Keep each native slider bound to its own local `@State`; initialize it from
  saved preferences and save through `onChange` callbacks. Do not replace those
  bindings with computed AppStore bindings. The owner confirmed smooth native
  thumb movement after persistence, engine integration and visual changes,
  separately (2026-11-26). Keep the plain NSSlider and its existing coordinator;
  do not add mouse/focus/hover subclassing for number colors. Both columns share one section heading. Each uses a
  primary direction label and a secondary bodyRegular limit with monospaced digits. Passive 10 pt labels 2/5/10/15/∞ sit below the ticks;
  their centers follow the native thumb travel, inset by half knobThickness,
  in a wrapper view (modern AppKit's tick rect API omits that inset).
  VoiceOver reads the same localized limit shown above each slider through
  its AXValueDescription. Its numeric AXValue remains the native tick position.
  The “5” label has a 0.5 pt optical offset to the right.
  Only the digits use numericText. Switching between a limit and unlimited
  uses native blurReplace for the label. These transitions are
  separate from the native thumb animation. Automated value/layout tests do not
  prove thumb smoothness: manually click separated tick marks, including quickly
  and in both directions, before declaring an animation fix. A previous attempt
  to suppress doubleValue echo writes did not fix the reported regression;
  do not document that hypothesis as an established cause.
  AppStore serializes/coalesces rate changes and applies saved settings before
  restoring transfers. Session limits include LAN peers and taster probes;
  profiles preserve them. Both taster models receive the selected ceiling.

- Bottom status panel (`TorrentListStatusPresentation`, `TorrentListStatusModel`,
  `BottomStatusPanel`; connected 2026-12-09) replaces the single red transfer-limit
  badge and its throughput timeout. Item order and identity are download limit /
  upload limit / automatic quit / prevent sleep. `TorrentTransferTotals` folds
  activity flags into its existing loop; no extra list scan or per-card input.
  Downloading (including idle), checking and automatic queue intent keep both
  limited directions visible regardless of throughput. Seeding alone shows only
  the upload limit. Saved, stopped, completed, error and pending-removal records
  do not themselves count as transfer work. Empty, search-empty, message, drop
  and quit-countdown screens hide all items.
  Enabled automatic quit is a reminder while there is download, queue/checking
  or seeding activity, not proof that its countdown is armed. A list containing
  only stopped, completed or saved downloads does not show the door. Only `cancelAutomaticQuitByUser` suppresses the reminder
  for the session. A successfully committed addition or manual download start
  restores it; saving for later and failed starts do not. Internal coordinator
  resets do not suppress it. Explicitly re-enabling the preference restores it.
  This does not alter the coordinator's exit policy, persistence or termination.
  Sleep input is the acquired `IdleSleepController.isPreventingSleep` lease;
  failed acquisition is false and release hides the cup. Window closure does
  not release the real lease.
  The model publishes only changed semantic targets. Settings changes coalesce
  for 500 ms, matching Settings controls; engine and sleep policy apply at once.
  Runtime facts arriving during that short settle period replace stale facts;
  the final target uses the latest activity and actual lease. Otherwise runtime
  changes are immediate. Countdown observation maps presentationID to a Boolean
  before removeDuplicates, so countdown seconds never redraw the panel.
  `BottomStatusPanel` has an Equatable parent boundary and observes only this
  model; it has no AppStore subscription, runtime timer or periodic polling.
  The central panel overlays the list. Toggling it does not change the
  viewport, padding or scroll position. It may cover part of the last card.
  Circle buttons always lay out at 24 × 24 pt inside a fixed expanded canvas.
  Their real slots form a fixed HStack at expanded positions. Render-only
  translation supplies the compact displacement and reaches identity when
  expanded. Do not overlap real buttons in a ZStack: the owner observed hover
  targeting a neighboring icon when only their artwork was moved apart.
  Expansion changes Shape contours (8 ↔ 24 pt circles and the capsule) and a
  translation-only GeometryEffect.ignoredByLayout(), in the same metricResize
  transaction. It does not scale artwork or change layout frames/positions on
  each animation frame. The former Animatable view rebuilding positions and
  parent frames was removed after the owner observed lateral jitter.
  Gaps and padding stay constant; the expanded hit region remains fixed.
  The capsule path can receive a constant-width stroke without scaling it.
  The animated capsule path also clips departing/arriving indicators; each
  indicator clips its symbol to the same animated circle contour. Clipping
  precedes the fixed expanded contentShape so the panel's hover area stays put.
  Capsule width is at least its height. On final removal, renderedItems retains
  the last circle until the whole-panel animation completion: no zero-width
  layout or independent final-circle transition. New targets reconcile after
  that completion; hidden-window cancellation clears the departing snapshot.
  Compact 8 pt dots expand to 24 pt circles in the same view identities, with
  11 pt Medium symbols, 4 pt outer padding plus 1 pt Slot padding and 4 pt
  gaps between indicators. The component's outer 8 pt slot spacing is not the
  indicator gap (Figma instance 5830:25796 is 118 × 34 pt with four icons).
  Indicators have no outline (owner revision). Colors.BottomStatus maps alpha palette tokens from Figma
  5830:25734 in both appearances; monochrome and system accent force Neutral.
  The panel uses Colors.backgroundStatusPanel (white / #333333), without glass.
  Its external 1 pt outline uses black at 4% / white at 15%, from Figma
  5830:25767. Compact dots use grayA8/grayDarkA8 and tealA8/tealDarkA8.
  The shared backgroundTertiary token is unchanged.
  A fixed expanded hit region waits 180 ms on hover; click or keyboard focus
  expands immediately. Collapse waits 1.5 s after exit and is suspended while
  a popover is open or focus stays inside. Window hiding cancels these one-shot
  tasks and settles the latest target without an animation backlog.
  Composition changes run in two serial phases: reserve an invisible slot,
  wait for geometry completion, then fade the circle in; fade a departing
  circle out in its unchanged slot, then close the slot after completion.
  Hidden slots are noninteractive and inaccessible. Item slot transitions are
  identity; both geometry and opacity phases reuse metricResize. Each phase
  reconciles the latest target at actual animation completion (no delay timer),
  so cancelled additions never flash and restored items can reveal in place.
  Stale completions are ignored after hiding the window. First/last-circle
  entrance/exit stays a single whole-panel transition using mainContentMode. Pointer events change hover
  state inside an explicit Motion.cardState animation. Do not attach an implicit
  animation to `highlighted`: expansion changes it too, retiming the circle
  ahead of the glass. Scoped foregroundStyle animation did not preserve the
  visible hover color transition and was removed. Hosted tests inject a pointer over an icon without moving
  the real cursor and check painted bounds in intermediate frames.
  Popover dismissal retains its
  anchor until the native popover has closed. Each shatlPopover has a title and
  explanation, no button; exact limits never use simplified live-speed rounding.
  Use compact InfoPopover titles and a separate settings caption, also read by
  VoiceOver. Each caption explains why the message appears. The two limit
  captions name the Downloads section and the corresponding transfer direction.
  Sleep permission is off when the cup appears. Automatic quit is
  on when the door appears. Quote the localized Behavior section and switch
  labels exactly. The battery warning stays in its own body paragraph.
  Indicator buttons use a private label-only ButtonStyle: hover colors are
  explicit, with no native pressed dimming or scaling. Button actions and
  keyboard activation remain native.
  Panel insets match the side chips (6 pt on macOS 27, 12 pt on macOS 26).
  The chip row and the interactive center panel float over the scrolling
  list. Only the panel accepts input. Chips stay visible on hover on both
  systems. The row keeps a fixed height even when empty so the centered
  scale and opacity transition stays at the same vertical position.
  The [list](#download-cards-and-selection) owns all bottom clearance.
  Tests cover semantic deduplication, real store events and lease state,
  debounce, stale animation targets, focus/hover/popover closure and hidden
  windows, exact localized limits and hosted light/dark rendering. Live visual
  smoothness and native glass compositing still require the owner's check.

- Performance profiles (`LTMakePerformanceSettingsPack`): the speedometers;
  README. Halo retains resource tuning but has no private transfer-rate caps,
  speed warning or speed-limit caption. Orbit (500 connections,
  50 new a second, TCP before uTP) also holds each torrent to 120
  connections (`LTConnectionsPerTorrent`), which libtorrent takes per
  torrent: as each is added or restored and on every switch of profile
  (`OrbitConnectionsTests`). `LTCompleteProfileSettings` fills missing
  keys owned by another profile with libtorrent defaults. A switch must
  reproduce a fresh start with the target profile. Leave unrelated settings
  alone and keep the open file budget, port preference and rate limits.

## Dock and menu bar

Also read [metrics](#metrics-and-transfer-limits) for external speed formatting and update cadence.

- While the main download list scrolls, the Dock controller keeps the latest
  speed pair. At the end of deceleration it compares that pair with the
  visible tile and displays it once if it changed. Wheel or programmatic
  clip movement without a native phase uses the speedometer’s 150 ms
  still check. Leaving the list releases the hold. Explicit display-location
  changes take effect immediately. Menu-bar speeds follow their own controller.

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

- Settings keeps a 440 pt content column, including 16 pt side insets.
  `SettingsWindowWidth` asks AppKit for the extra space the preferred
  vertical scroller needs and follows system style changes. Keep the
  window width independent of the selected tab. Apply `settingsPageWidth()`
  inside the scroll views of Downloads, Behavior, Display and About, and
  directly to Data and Debug. Pages without a visible gutter center the column.

- The port indicator tracks confirmations by local address, mapper and mapping ID.
  A refusal or withdrawal removes that rule. Another confirmed rule can keep the
  indicator green. The bridge asks for a fresh confirmation after the last known
  lease expires and resets its observations when the physical network changes.
  libtorrent reports a mapping result without the lifetime granted by the router,
  so the indicator bounds the age of each result by the requested lease duration.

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
  tab shares `SettingsPageLayout.viewportHeight` with Downloads, Behavior, Data
  and About (up to 525 pt, reduced on smaller screens). A caption under the
  themes explains that System follows macOS and separates their labels from
  the Total speeds group.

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

- Onboarding has three steps. Welcome leads to the expanded card and then
  directly to Done. Finishing releases held opens. A failed preference write
  cannot reopen onboarding on every window change during the same launch.
  Opening the guide again in Debug remains explicit.

- Setting names reused elsewhere: the onboarding's last step names Settings
  sections by the same keys (`settings.appearance.metrics.section`,
  `settings.downloads.performance.section`).

Settings uses adding / downloading / after-downloading groups (Figma 5586:15346).
All three group headings use the default `typographyPrimary` in every theme.
Quick Add and detailed review use `shatlBehaviorHeading` for Behavior.
The app accent uses `typographySecondaryBehavior`.
System accents and monochrome use `typographyPrimary`.
Removal selectors hide visible labels but retain help and accessibility names;
only the row title changes with native blurReplace. The queue row uses
`SettingsInfoToggleRow` without a beta badge. Its info button explains
prioritization and the analysis of waiting downloads in two paragraphs.
The count sits 2 pt below the title in `bodyRegular` and `typographySecondary`
with monospaced digits and numericText. Sleep, sequential, queue, removal and
quit details use shatlPopover. Seeding, completed-card removal and automatic
quit share one group with dividers. The only caption below it explains that
quitting stops sharing. The quit popover has three paragraphs covering the
trigger, excluded downloads and blockers. Start Now is temporarily hidden in both menus through
QueueCommandPresentation; keep the command/model and old manual scenarios.
Settings title blurReplace uses onboardingStepChange (0.48 s), not the short
cardState transition. Queue-off caption says unlimited and preserves the saved
limit. Numeric selector content opts into the existing icon/plate activation
pulse through tintsContentOnActivation, including system accent and monochrome.

Queue selector availability uses the same 500 ms debounce as original-torrent
removal. Show the saved queue state and limit from the first frame, without
animating from an unlimited placeholder. Selector clicks and preferences
update immediately; removal-mode and
queue-count captions follow the latest choice after 300 ms. Cancel delayed
updates on disappearance and reset from saved preferences on appearance.

Turning off original .torrent removal in Settings resets its mode to Trash
in the same preference write. Ignore selector clicks while disabled, including
during the 500 ms visual delay. The previous checkmark and outline disappear
in place. Re-enabling uses the current preference even during the delay.
Keep the 300 ms title delay. On launch, ignore
a legacy permanent choice if removal is off. Keep the saved mode when on.
Existing add-window drafts retain their own choices.

## Queue and adaptive taster

Also read [cards and scrolling](#download-cards-and-selection), [add-window disk estimates](#add-window-and-download-choices),
and [automatic actions](#automatic-actions-and-lifecycle) before changing queue integration in AppStore.

- Keep the participants of a withdrawn queue proposal together. A confirmed
  proposal can already be on disk when a newer measurement cancels it.
  `AppStore.QueueCorrection` retains those rows as preconditions and reads
  the current attempts for the correction. A failed correction still holds
  admission. Check Again and final save must account for the whole proposal.
  Never detach or confirm a winner on a partial correction. See
  [session saves](#session-saves) and
  [DownloadQueueStoreTests](../../Tests/DownloadQueueStoreTests.swift).

- Settings → Behavior enables the download queue and adaptive taster v25 in live
  Debug and Release. Default off, saved ordinary limit 1/5/10/15, initially 5.
  Use AdaptiveDownloadTaster for probe selection and pairwise decisions, AppStore
  for serialised engine commands, FIFO admission, manual priority and recovery.
  If setting a probe cap reports a missing handle, record that probe's
  error and let the same queue loop consider the next action. Keep
  the existing stop and save guards. Do not retry a missing handle.
  A restored seed finishes verification outside the download limit. If the engine
  finds missing pieces, its verified progress and ordinary queue rules apply.
  Keep probes ephemeral and their original queue ranks durable. A search can use
  up to four extra handles and one wide speed measurement. Start eligible probes
  at least one second apart and choose each from the latest queue observation.
  After the engine grants the wide cap, the first valid payload counter starts
  a 20-second comparison window. End it at most 40 seconds after first contact.
  A narrow scout measuring at least 85% of its cap over four seconds queues
  for the wide slot if the cap prevents it from demonstrating a 35% win.
  Serve the oldest request first. Stop waiting at 31 seconds from contact.
  Other narrow probes keep their 20-second contact deadline. Confirm a speed win as
  soon as eight seconds of samples qualify. If the final poll is up to five
  seconds late, compare only the bytes through the deadline.
  On disable, release the probe caps immediately. Every probe card shows
  its current status as soon as analysis ends. Individual settings badges
  are independent of probe admission and retirement.
  A healthy full group scouts periodically. Slow places can open urgent probes.
  In ordinary comparisons freeze the preceding 30 s of ordinary payload
  per target (fall back to 10 s on cold starts). Overlapping probes share the
  first reference. Require +35% against both the reference and live delivery
  in two consecutive four-second windows and the final two seconds.
  Compare remaining selected bytes pairwise. Use the higher of the frozen,
  eight-second and final two-second rates for the incumbent and the lowest
  of the three measured rates for the scout. For incumbent ETA T, use margin
  max(0.10T, min(600 s, 0.25T)). A scout finishing at least that much earlier
  wins, one finishing that much later cannot win on speed. Protect T ≤ 180 s.
  For 180 s < T ≤ 300 s keep scouting, but require a scout ETA ≤ 0.75T even
  when the incumbent stalls. Continue checking other targets if a pair fails.
  For T > 300 s a productive scout can replace an idle incumbent after eight
  seconds without ordinary payload. If the frozen rate was positive and the scout
  trails by at least the margin, require 20 continuous seconds of ordinary
  history without useful bytes through the same comparison deadline. Do not
  extend the trial to wait for this history. Saturated-cap ETA trials
  retain the pre-probe group forecast and the 25% and 30 s thresholds.
  If the incumbent rate at rejection has at least halved and the scout
  delivered at least 35% more, observe ten seconds without any probes.
  Allow one early retry for that pair if the drop persists, the finish
  comparison still permits a win and ordinary limits allow it. Recheck
  recovery through the final two seconds and do not clear other cooldowns.
  Log retryAfterDrop on actual start and report the pre-probe reference in
  affectedReferenceBytesPerSecond for ordinary pair decisions.
  Vacancy selection uses fresh useful rates and remaining selected bytes.
  When the default scout is still seeking first contact, a candidate with
  fresh measured payload can take the ordinary place while the scout continues.
  After 30 minutes waiting, the oldest eligible gets the next ordinary opening
  and two minutes of protection. Only one such turn can be protected at a time.

- After raising a previously saturated manual cap, hold new scouts for up to
  60 seconds. Compare ordinary payload rates across the first two complete
  ten-second windows from the same ordinary downloads. Growth below 5% (or
  zero traffic) releases the hold early. Ordinary queue admission continues.
- At 95% of the manual download cap over ten seconds, pause regular searches.
  Reopen after three consecutive ten-second windows below 70/75/80/85% for
  2/5/10/15 MiB/s respectively. A scout already measuring can finish its
  comparison. At saturation allow one targeted ETA trial, using a fresh rate
  or an idle place. At limit one, two minutes of useful ordinary service also
  permit an unknown challenger. The ordinary handle keeps transferring until
  proof. After failure, an untried challenger is immediately eligible once the
  place opens. Failed single-slot retries also observe a five-minute shared delay.
  With one slot, a previously productive download waiting 30 minutes can earn
  a two-minute turn even when the incumbent still has over 30 minutes left.
  Confirm delivery when restoring the interrupted owner. Finish protection,
  manual priority and ordinary vacancy admission still apply. Model details
  and the manual scenarios live in the internal Shatl Download Taster reference.

- A manual Stop and the one-shot stop after completion use a normal pause.
  Keep `auto_managed` off. Reuse the same handle only after its
  `torrent_paused_alert`, with the same attempt, verified archive, selection,
  sequential setting and physical destination. Set the current probe limit
  before resuming. An interrupted check of a completed selection needs a
  fresh verdict. Release the old writer before changing its access grant
  or parking a new attempt, even when the new attempt will wait in the queue.
  A paused handle still owns its files. Suspending the taster or parking
  an active transfer for a queue exchange retains its existing detach path.
- After detach, the bridge tracks the old libtorrent handle by the card’s record
  ID. While that handle is valid, the card keeps its queue rank and the scheduler
  can choose another eligible candidate for a probe or an ordinary vacancy.
  Waiting for the handle costs no fairness turn or retry penalty. Once it expires,
  the same card can start again under the usual admission and cooldown rules.
  This check identifies a previous attachment of the same card in the current
  engine session. The operating system controls the final writeback to the volume.

- A previous completion applies to the selected files of the same attempt. On
  restore, libtorrent may reuse a resume map that covers their pieces. An
  incomplete map triggers a local file check. The bridge holds the handle
  before transfer until AppStore receives the result for that attachment.
  A complete selection can seed outside the download limit. A partial result
  must pass ordinary queue admission before receiving payload. A check supplies
  no transfer sample to the taster. Stop or a new attempt invalidates its result.

- When a download finishes and continues seeding, the bridge requests its
  resume data asynchronously. It writes the completed piece map atomically
  for that attachment. A failed write preserves the preceding checkpoint
  and can be retried while the torrent continues seeding. Use a saved
  piece map only when the torrent matches and its nonempty save path
  equals the current normalized destination. Otherwise let the engine
  check local data using the existing invalid-checkpoint path.

- When one analysis badge left, AppKit remeasured the scrolling document to
  update the main window's size constraints. Only one card changed, and the
  window and list `body` counters stayed at zero (40 cards with Reduce Motion,
  2026-11-27). Let the window size `TorrentListViewport` and place
  `TorrentListView` in its overlay. In `AppStore`, refresh just the affected
  row when its probe-preparation flag changes. When a
  running probe becomes an ordinary download, clearing only its probe rank
  and extra-slot flag also refreshes that row. During probe admission and
  retirement on disable, locking or unlocking actions refreshes just the
  candidate and any other members of its selected group, whose menus share
  those actions. Keep the admission scope synchronous. Validation, engine
  callbacks and changes to shared inputs must retain their own refresh paths.
  Check the badge and speed separately in `testCardUpdateMatrix` and the queue sequence in
  `testMountedProbeAdmissionAndReturnToQueue`. The latter also changes commands
  and expand-button availability. Neither should rebuild the collapsed card,
  header, progress bar, outline or its unselected neighbor.
  Clearing the disabled probe's in-memory state needs no row
  refresh. When the only preference change disables the queue and Start Now
  is hidden, Settings observes the saved value directly. Refresh the active
  and starting probe rows by ID. Do not schedule badge departures. A notification to the entire store made the list evaluate
  every row observer. Re-enabling the queue, changing other preferences or
  changing the active download count and transfer totals uses the full refresh.
  During an ordinary admission after disable, the row and totals already
  publish their changes. With an empty selection and the add window closed,
  an admission that changes only status and FIFO rank can skip the separate
  window notification. Compare the live record again after the admission save.
  To check this, scroll a test queue through probe starts, then disable it
  with several analysis statuses in view. Compare row publications with
  main-thread layout stacks and frame delays in Instruments. Disabling
  the queue also releases every probe and admits waiting downloads.
  The historical name-badge experiment increased main-thread CPU time by
  7% when delaying the status itself. Keep that transition immediate.
  In the 40-card replay, `canStartNow` alone changed on all 26 waiting
  cards while the Start Now command was hidden. Gate command
  availability in row inputs with the same visibility switch as the menus.
  The store still validates the action when it is invoked.

## Add window and download choices

Also read [settings groups](#settings-and-shared-controls), [original files](#original-files-and-payload-deletion),
[queue](#queue-and-adaptive-taster), [messages](#messages-and-brand-marks) and [metrics](#metrics-and-transfer-limits) when they participate in the change.

- Quick Add («Карточка быстрого добавления») shares the detailed window,
  `AddTorrentReviewModel`, preparation tasks and source ownership. Offer it
  only for a first action with multiple distinct torrent files. Keep each
  open event, panel selection, paste and drop together through startup,
  relaunch and secondary-instance handoff. Legacy ungrouped opens are
  individual actions. A single file, any magnet or an existing detailed
  review uses the detailed layout. Never infer a group from timing.
- On opening and appending, allow up to 500 ms for file preparation and
  the combined disk check, starting both together. Present as soon as ready.
  Keep a visible card's previous totals during an append. The primary
  `ShatlButton` shows «Обработка…» while busy and ignores Return. Deduplicate
  before summing. Reopening a source already on a visible card (same path
  or matching info hash) expands it on the first item without adding a copy
  or showing a toast. Require at least two ready drafts, full selections,
  matching captured destinations and behavior, access to the folder and
  space for the group plus other promises on this volume (`.additionReview`).
  Refresh capacity while visible and check again at confirmation.
- Configure, incompatible arrivals, an error, timeout or insufficient
  space reveal the first item in the detailed window. Preserve pending
  work and the original order. Skip the card entirely if discovered before
  presentation. Keep existing per-item disk messages. Stay in detailed
  review through closing, including after a problem clears.
- The card is 280 pt wide with content-driven height and no user resizing
  or zoom. Drag it only by the transparent native title bar. Remember its
  position separately from the full frame. Expand immediately around its
  center, constrained to the visible screen, without applying the full
  window's saved origin. Restore that origin on a direct detailed opening.
  Show the folder path on hover. Fit whole names into up to three 248 pt
  lines, reserving room for punctuation, the localized conjunction for a
  pair, and the rest count. For six or more torrents with hidden names,
  replace one line every two seconds, cycling from top to bottom. Fill
  it with the next hidden titles in arrival order, wrapping at the end.
  Apply `blurReplace` only to that line. Update the hidden count without
  shifting or blurring the other titles. Pause on
  hover, during preparation or a drag, while hidden and with Reduce Motion
  or VoiceOver. Restart at the first name for a new summary. Give unused
  lines to the cover, moving its contents smoothly without moving the
  buttons. Stack metric plates vertically if needed. Show only enabled
  behavior options as full-width, read-only text. Both layouts use the same
  20 × 16 pt Behavior help button. Quick Add omits the popover title and
  uses singular or plural wording based on the number of visible settings.
  All apply to the entire batch. Only detailed review offers individual edits.
  The section has 8 pt vertical insets and 8 pt before the action group. Quick Add (Figma 6027:25697)
  uses plain folder, torrent and optional Behavior sections separated by
  1 pt dividers at half opacity. Titles use bodySemibold with a localized
  colon. Values use bodyRegular and typographySecondary.
  Use the group's Quick Add labels for original removal, seeding and
  completed cards. Each label fits in two lines at 248 pt in
  all seven languages. With no behavior rows omit the heading and its
  divider and leave 14 pt above the actions. The card closes silently
  including on Escape in its own window. Detailed review
  keeps its close guard and individual confirmation.
- Quick Add binds the button and Return to the displayed summary ID.
  Revalidate the exact selection before handing any item to the list.
  Preserve the ordinary queue, list animation and per-addition commit
  path, including original cleanup only after success. A rejected item
  returns in arrival order with its own error. Retrying a failed save
  cannot repeat its successful neighbors.

- Original-torrent removal controls:
  Original-torrent removal defaults off, mode Trash. Each review item snapshots
  enablement and removal mode when it is created, before metadata preparation.
  Confirm and Save to list use that draft choice independently of later global
  changes. A local opt-in can authorize cleanup even when the global default is off.
  Magnet drafts never enable original-file cleanup. The captured source identity
  and the archive/session-before-cleanup safety guards remain unchanged.
  The row is always visible for a file source, including when the global default
  is off, and hidden for magnets. Its divider follows it as the first Behavior row.

- The empty screen gives up magnet focus when review opens, including for
  files and links opened externally. Keep the text while dragging or reviewing.
  After confirmation, remove the native field before the list fades in, even
  if review closes before the first row commits. Restore focus only after
  the last review or error closes with no pending additions and no rows.

- The first add-window group contains only destination and alias. The two
  folder buttons share their row equally with an 8 pt gap. Either can grow
  to fit its label and padding. Stack them if both cannot fit together. Alias help uses
  shatlPopover, titled «Псевдоним». The second group is «Поведение»: original-file
  removal, sequential downloading, continued sharing, completed-card removal.
  Sharing says «Продолжать делиться с участниками раздачи после скачивания»;
  context menus retain their separate wording and localization key.
  No sleep control or sleep notice appears in this window.

- Attention indicators use the Figma behavior-highlight tokens: an 8 pt circle
  inside a 16 pt hover/click frame, with 4 pt gaps to the label area and switch.
  The optional trailing accessory in SettingsToggleRow resizes only the label
  area with metricResize and enters/exits with appearFromTop (opacity under
  Reduce Motion). Native switches stay outside that animation transaction.
  Indicator hover and palette changes use cardState, matching BehaviorBadge.
  Both system accent and monochrome use the neutral palette, as in the card.
  The header and indicators use shatlPopover; only the header popover has a title.
  Removal explanations describe the result, recovery/files left on disk, then
  the Settings origin in three paragraphs. Popover copy exists in all seven locales.

- Draft behavior choices survive metadata completion, failure presentation,
  magnet retry and navigation between batch items. Review item identity is stable
  even when the prepared draft gets another ID. First explicit interaction with
  an inherited original/card-removal switch dismisses its attention marker for
  that item, including an off/on round trip. Enabling seeding also dismisses the
  marker for the card removal it disables. These session-only markers are separate
  from `explicitBehaviorChoices` and from the close guard's choice comparison.
  Opening a popover is not an edit. Acknowledgment is immediate, while marker
  dismissal waits for the shared Settings 500 ms debounce. Every explicit click
  restarts that delay, even if the model acknowledgment is already recorded.

- In draft state, the last explicitly enabled choice wins: enabling card removal
  stops seeding, and enabling seeding disables card removal, in one publication.
  Disabling either alone does not enable the other; sequential downloading is
  independent. Confirm consumes the final pair immediately, without waiting for
  the 500 ms visual delay. Both switches remain interactive; the clicked one
  updates immediately and the dependent one follows after the debounce. Settings
  use the same rule; context-menu rules remain unchanged. Presentation
  uses SelectionChoiceAvailability, cancels on disappearance, and resets with
  the stable review item ID on batch navigation; delayed state never edits drafts.

- The file tree, counts and sizes for a torrent or magnet include only payload.
  Use libtorrent's padding flag to identify virtual alignment entries. An ordinary
  file under `.pad` remains selectable. Each payload file keeps its libtorrent
  index for file priorities, partial selections, disk estimates and restore.
  The prepared-draft and resume tests use two one-byte files at indices 0 and 2,
  with a virtual entry between them.

- “Make default” in the add window applies the current folder and its bookmark
  to every draft still in that window, including manual choices and pending
  metadata reads or retries. Changing the default in Settings applies to future
  additions.

- Add-window disk estimate (`PromisedDiskSpaceScope`): additionReview counts
  remaining selected bytes of downloading/checking records and stopped records
  with automatic queue intent, plus confirmed pending additions including queued
  ones. Saved-for-later, manual stops, finished/seeding and failed waiting records
  do not reserve space. Queue admission explicitly uses activeTransfers, excluding
  other waiting records; manual start keeps its existing rule. Do not merge the
  scopes: an overcommitted queue must not reject its first fitting download just
  because other downloads are waiting. Folder discovery and summation use the
  same scope, matching volumes across different folders. Pending IDs count once.
  Review observes queued folders as well as active ones. Probe start/return must
  not add/drop the candidate's whole estimate. The visible free-space number stays
  the system value; this estimate affects the shortfall message and Download button.

  Known unresolved Elara issue: this restored estimate can demand space again
  for bytes already allocated on HFS+. Counting queued downloads does not fix
  that physical-allocation accounting. The original false-shortfall case and
  the later generic download errors remain open; the latter's original error
  code was not captured. No app-level full-size preallocation stage is active.

- Seed after download (UI is the inverse of persisted `stopAfterDownload`): the add window, Settings → Behavior
  (default for new downloads), and unfinished cards’ context menus. An error
  hides the control and blocks changes even from a menu opened earlier.
  Recovery restores access to the saved choice. Group menus show a native
  on/off/mixed Toggle only when every selected download is eligible.
  Mixed clicks enable seeding for all. Targets are captured when the menu acts,
  group changes save in one transaction before reaching the engine, and completion
  consumes the rule so manual Start can seed again. The group presentation is
  computed once per row refresh; row inputs carry it only for selected cards.

- Sequential download: Settings → Behavior, detailed review and Quick Add use
  the same “Скачивать части последовательно” key. The download card's Behavior
  popover keeps its separate on/off headings. Off by default; copied when each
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
  Before the first start, a saved or waiting item can reveal its confirmed
  folder only. Open stays off even if a namesake file exists. Recheck the
  attempt, selection, path and bookmark of each result before handing the
  final group to Finder. Discard stale results individually.
  The locator remains the source of truth and is called again on the action.
  Even for sequential downloads a previous 100% cannot authorize Open during
  a recheck or after an interrupted check saved as stopped. A confirmed full
  Stop is completed. A verified partial file can use the usual sequential rule.
  The card and selected menu use the same navigation key on record replacement, including
  Stop and parking outside engine polls. Revoke Open immediately and recheck
  the record after asynchronous lookup. Keep Show in Finder available. Refresh
  sequential availability on the first positive progress, state changes and
  menu appearance. A single selected file from a multi-file torrent does not
  qualify. Ordinary progress ticks do not trigger new filesystem lookups.

- Closing an edited single add draft asks through the same native window guard
  for Cancel, Escape, the close button and Command-W. Never dismiss the modal
  directly from Cancel: that skips ClosingLoss. Escape from the single draft's
  alias field requests closing too; in a batch it still only releases field focus.
  An unchanged draft (including changes restored to their original values) closes
  without a question. The close sheet ignores repeated requests while open.
  Command-W and Command-Q act on the review items captured when the question
  appeared. Save uses the ready drafts and choices shown then. A later arrival
  stays in review and keeps the app open.

- In Settings and Review the shared DownloadFolderPicker keeps the old
  choice until access to the new folder can be recorded. Retry uses the
  same URL. Cancel leaves the previous choice intact. See
  [SettingsParameter](../../App/UI/Views/Shared/Parameters/SettingsParameter.swift)
  and [add queue tests](../../Tests/AddTorrentQueueTests.swift).
- When the engine refuses a changed folder, save the error card. If the
  list write also fails, retain the prepared draft and selection for the
  original action. While readback is pending, only check that write.
  A confirmed installation consumes the draft without another start.

- Keep a draft and its selection when the session cannot store the folder
  grant. Retry repeats that specific action, including the distinction
  between an explicit Save to List and deferral for lack of space. Check the
  pending session write again after measuring capacity. A second failure
  owns a new retry identity. Preserve the original torrent file on this path.
  Keep a failed archive export distinct from a failed bookmark write.
  [AddTorrentQueueTests](../../Tests/AddTorrentQueueTests.swift) exercises
  failure during export, repeated Retry and a concurrent uncertain save.

- Save to List during close or quit owns each promised review item until
  acceptance. Keep accepted rows. Refused rows retain their choices and
  original order. Restore only the affected draft, with Retry for an archive
  or confirmed list write failure. An ambiguous write must first use the
  existing readback. A new open or a returned draft cancels the current
  non-system quit. A previous answer cannot discard a later failed attempt.
  For returned drafts, Next, Previous and Escape preserve the selected files.
  Bind message actions to the displayed item, draft and failure IDs, including
  the period while the old message is still visible. The separate close
  question owns the discard decision. System shutdown adds no new dialog.

- The main window’s AppKit and SwiftUI drop handlers share the parsed offer for
  each drag pasteboard revision. Both add layouts use the same parser.
  Quick Add reuses `MainWindowDropScreen` at the card's text width with
  the main window's stage transition and motion timing.
  Both windows check
  availability on release. Repeated files and magnet links keep their first
  position. Unrelated files still contribute to the drop message.

- Return in the alias field uses native `onSubmit` and the same confirmation
  action as Download. The action checks the current draft, selected files and
  disk-review readiness again; a pending HFS+ recheck is still required.
  The field's callback captures the review item ID, so a departing batch item
  cannot confirm the next one. Return never activates Save to List, whether
  the alias field has focus or not. `AddTorrentAliasFocusTests` covers native
  Return, the last typed character, blocked actions and batch advancement.
  The Download button's identity follows the review item ID to re-register
  its default keyboard action on batch advancement. Otherwise Return can retain
  the departing item's callback while mouse clicks already use the new one.
  Within an item, replace only the label when switching between Download
  and Save to List. `ShatlButton` uses its title transition and the action row
  resizes with it. Recheck the click's original choice against current
  readiness and capacity before acting. A pending Download cannot become
  a Save to List during the transition.
  The regression also sends Return in detailed review for three dropped files without field focus
  or intervening clicks; Save to List stays excluded in both focus paths.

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
Manual removal from the list preserves the payload. The separate **Delete
with files** command permanently removes eligible selected files. Original
torrent cleanup during addition and automatic removal of a completed card
have their own rules. Neither authorizes deleting downloaded files.

- [TorrentSelectionActions](../../App/UI/Views/Torrents/Selection/TorrentSelectionActions.swift)
  binds one question to the initiating window, selection generation and
  records. Check the selection, attempts, chosen files and destinations
  again after asynchronous work. Changing away and back invalidates the
  question. A busy member cannot join later. A partial group offers only
  removal from the list or cancellation. A complete group may span folders.
  Saved and never-started rows may leave the list in a mixed group, but
  their files remain protected. An error row only supports list removal.
- Delete and the toolbar show the choice with list removal as the safe
  default when a file action is available. Both menus and ⌥⌘⌫ use the direct
  confirmation. It warns that files bypass the Trash. Return and Escape
  cancel that confirmation. A click on Delete or ⌘⌫ confirms. A response
  can be consumed once. Never repeat it after a cancellation or restart.
  Keep filesystem access out of menu validation and the per-card tick.
- Before the question, [AppStore](../../App/Core/State/AppStore.swift)
  obtains writer identities and a plan from the
  [payload service](../../App/Core/Filesystem/Payload/TorrentPayloadDeletionService.swift).
  [BookmarkStore](../../App/Core/Persistence/BookmarkStore.swift) pins the
  destination. A legitimate path-only download may have no bookmark.
  A missing required grant or an unreadable grant cannot be replaced by
  the stored path. Record the selection and size limits without inspecting
  individual payload entries. Do not pause downloads or take exclusive
  access while asking. Recheck grants and selection after the reply,
  after acquiring all intersecting folders and after writer release.
- [SessionStore](../../App/Core/Persistence/Session/SessionStore.swift)
  checks the expected records at admission. Commit membership once for
  the whole group. A failed write preserves the cards and transfers.
  A readback may confirm a list change, but cannot authorize file removal.
  Publish the committed change before detaching. Keep the hashes, access
  grants and overlapping owners reserved through the file action.
  See [session persistence tests](../../Tests/SessionPersistenceIssueTests.swift)
  and [group tests](../../Tests/TorrentMultiSelectionStoreTests.swift).
- Wait for the matching writers to release the files. Disappearance from
  the engine list alone is insufficient. After a detach request the
  [bridge](../../App/EngineShim/LibtorrentSessionBridge.mm) requires both
  the matching `torrent_removed_alert` and expiry of that handle, in either
  order. Earlier file errors and lost alerts do not override a confirmed
  close. If the close receipt itself is lost, that writer stays pending
  even after another attachment of the same download closes. See the
  [engine tests](../../Tests/LibtorrentEngineResumeDataTests.swift).
  Retain the files of any unconfirmed member, including entries shared
  with another member. A writer without a known destination can block
  the batch. Match the attempt and attachment through release. The engine
  need not report per-file byte counts for deletion. Only Shatl's payload
  service may remove selected files. Never request `delete_files`.
- The one engine cleanup allowed after a direct, confirmed removal from the
  list is `delete_partfile`. This applies to list-only, automatic and manual
  removal with files. Never run it on Stop, quit, a destination change, a
  cancelled or uncertain commit, or a later readback. Use the single native
  name in the confirmed folder. Exclude unstarted cards, shared destinations
  with conflicting owners, protected payloads and open originals. Do not
  enumerate old files or remove anything by suffix. A list-only or automatic
  removal keeps its shared access when an addition already uses the folder.
  Skip the partfile in that case. Only an exclusive grant permits cleanup.
  Never wait for a shared grant to become exclusive.
  For an existing handle bind the request to its generation. After relaunch
  the bridge can register verified metadata paused, without resume data,
  peers, discovery, trackers, web seeds or calls to Start. A duplicate
  disqualifies cleanup. This short-lived registration never enters polling.
  Correlate the disk result with the handle and the individual request.
  A partfile failure has a separate diagnostic and no additional dialog.
  A pending writer still blocks unsafe deletion even if the partfile is gone.
  See [removal tests](../../Tests/AutomaticRemovalTests.swift) and
  [engine tests](../../Tests/LibtorrentEngineResumeDataTests.swift).
- The [filesystem service](../../App/Core/Filesystem/Payload/SecureTorrentPayloadFileSystem.swift)
  acts on individual verified names relative to pinned directories. Protect
  surviving owners, open originals, pending additions and both possible
  destinations of an unresolved move. Recheck regular-file type, device,
  inode, link count, ancestors and applicable size limits. First inspect
  selected entries and ancestors for the entire released group before
  unlinking any payload. A valid file created or replaced at a selected
  path before this inspection can be deleted, including writes during
  confirmation and detach. Preserve replacements and newly appearing
  entries after this inspection. An open reader,
  changes of timestamps or metadata and writes within the size limit do
  not prevent deletion of the same object. In-place edits by another app
  can therefore be deleted. Remove only verified subdirectories emptied
  by the operation. If removing one of those directories fails
  because only Finder's regular, single-link `.DS_Store` remains, check
  ownership, remove that entry and retry the empty directory once.
  A name selected as payload by any member of the group is ineligible
  for this cleanup. Keep directories with any other entry. Never remove
  a save root, sweep hidden files, or recurse through a folder. Stop issuing actions on quit. An earlier
  replacement with identical observable properties and a change between
  the final check and unlink remain possible. See the
  [archived handoff](#elara-rollback) for the previous implementation.
- On success no further window opens. Publish at most one warning for a
  group before allowing automatic quit. Separate files protected for other
  uses from verification or deletion failures. Unconfirmed transfer
  shutdown takes priority. Do not offer Finder for that warning. Recheck
  available folders on an explicit Finder action. A warning never initiates
  another deletion. See [session saves](#session-saves) for the independent
  rule for original torrent files after an addition.

- [AppStore](../../App/Core/State/AppStore.swift) queues each removal's finished
  warning once, in readiness order. Keep the verified group wording and Finder
  destinations together. A success leaves earlier warnings intact. The
  [main window](../../App/UI/Views/Main/MainWindowView.swift) presents one NSAlert
  at a time. Input validation takes priority only between presentations.
  OK and a fresh Escape acknowledge only the visible warning. Finder uses
  that warning's destinations once and leaves focus with Finder. If Shatl
  stays active, recheck after 800 ms for that presentation only. The next
  warning still requires the main window to be key and available. Hiding or
  closing the window invalidates its presentation while retaining the result.
  The queue lives in memory for this process. See
  [removal dialog tests](../../Tests/TorrentRemovalDialogTests.swift).

- After acceptance, [SessionStore](../../App/Core/Persistence/Session/SessionStore.swift)
  inspects the direct children of Torrents, Bookmarks and ResumeData. The
  [inspection](../../App/Core/Persistence/SessionArtifactInspection.swift)
  covers at most 512 entries per directory. More entries or a failed lookup
  make the report incomplete. An accepted session can continue after a
  partial inspection. A blocked session, an overlapping pass or a pending
  quit stops this bootstrap path. The first report after an explicit reset
  remains available through the next pass. Saving progress has no pass.
  The scan never removes entries, opens a bookmark target or revokes access.
  The membership snapshot protects names and cannot prove ownership of files.
  [SessionStoreTests](../../Tests/SessionStoreTests.swift) and
  [AppStoreTests](../../Tests/AppStoreTests.swift) cover these boundaries.

- [AppStore](../../App/Core/State/AppStore.swift) keeps a pending confirmation's
  task and place while SessionStore checks the proposed UUID against records,
  actual destination keys, in-flight operations and exact filenames. A known
  collision gets a different UUID before export or engine admission. A lookup
  error is recorded separately and the existing writers handle their own
  failures. A free name at inspection time cannot guarantee exclusive
  publication. A draft without bookmark data leaves the name untouched.
  Cancellation follows the original request even after an ID change.
  While additions overlap, SessionAddOrder resolves earlier provisional IDs
  in both the in-memory list and the snapshot. Confirmation order survives
  both write orders and a cold read. This does not assign a queue rank.
  Termination waits for the same task through release of the prepared draft.

- During cold restore, cancellation stops the next disk inspection and
  prevents a queued normalization from entering the writer after cancellation
  is observed. Do not discard the result of a write already handed off.
  Keep ordinary saves, including an explicit Stop, independent of this rule.

- Cancelling an attached addition transfers its reservation to the detach
  path. A failed detach leaves it there for the retry. A removal checking
  other downloads' files holds the records it uses through the end of the
  request, including pending rollbacks. If it also uses paths from a staged
  destination, the last reader releases access even if the reservation
  ended earlier. Recheck readers after the retirement reply. Finalization
  consumes a reservation once.
  [BookmarkStore](../../App/Core/Persistence/BookmarkStore.swift) returns
  only the retired key's active access and blocks late readers of that key
  in the current process. The archive, bookmark and checkpoint stay on disk
  even after a successful detach. Their identity and the end of all native
  writes cannot be proven by that reply. Retained files may contain private
  metadata and count as recovery evidence if the session snapshot goes missing.
  [BookmarkStoreTests](../../Tests/BookmarkStoreTests.swift) and
  [TorrentMultiSelectionStoreTests](../../Tests/TorrentMultiSelectionStoreTests.swift)
  check the scope and overlap rules.

- The UUID locates an archived `.torrent`. The saved info hashes identify the
  download it belongs to. New records store the full v1 and/or v2 hashes.
  Keep the existing short `infoHash` for duplicate detection. A 1.0.6 record
  uses libtorrent's 20-byte best hash (the v2 prefix for a hybrid). For an
  older record with neither identity, use the hashes in its own fastresume.
  If neither source confirms the archive, keep the card and show the action
  to remove it from the list and add its original file or magnet again.

- File-based drafts archive the exact bytes read when Review opened, including
  v2 piece layers and top-level extensions. A magnet draft retains the info
  dictionary received from its peer, the link’s tracker tiers and its web seeds.
  Its internal archive can be saved before all v2 piece hashes are available.
  libtorrent can reopen it offline and obtain the hashes from peers when the
  download starts. The prepared magnet draft remains available after an archive error
  so the user can retry confirmation with the same selection and destination.
  A download retry rechecks the destination and available space. If the disk filled
  up or the folder went away, Review offers its usual folder and save options.
  Before starting a transfer or committing the card, reopen the staged file through
  the restore reader, check its full v1 and/or v2 identity, and atomically install it. The real-engine
  tests cover two-piece pure v2 and hybrid magnets, cold downloads from a local
  seed and reopening a saved v2 download after the seed has gone offline.
  [Magnet metadata tests](../../Tests/LibtorrentEngineMagnetMetadataTests.swift)
  and [prepared draft tests](../../Tests/LibtorrentEnginePreparedDraftTests.swift).

- A magnet may supply its only peer through `x.pe`. Retain the parsed endpoints
  in that draft and in its local session record. Immediate starts use them when
  the transfer attaches. Queue admission, manual start and cold restore merge
  them with checkpoint peers after verifying the archive identity. Closing a draft
  releases its peer list. Exported torrent metadata contains no direct peer addresses.
  [Magnet metadata tests](../../Tests/LibtorrentEngineMagnetMetadataTests.swift) compare
  the downloaded bytes in all three start paths with a loopback seed.

- Restore, file inspection and the queue's tracker lookup use the metadata
  object that passed the check. Redownload verifies the archive before
  replacing its attempt and stores the full identity with the new destination.
  The payload service refuses a confirmed archive mismatch. When the archive
  is missing, only a previously verified selection with consistent indices
  and relative paths can support deletion. List-only removal always preserves
  files. Show in Finder can still reveal a confirmed download folder.
  The local regressions in
  [LibtorrentEngineResumeDataTests](../../Tests/LibtorrentEngineResumeDataTests.swift)
  swap two archives and cover v1, v2, hybrid and legacy checkpoints.
  [TorrentPayloadDeletionServiceTests](../../Tests/TorrentPayloadDeletionServiceTests.swift)
  checks the surviving files of both downloads.

- On first restore of a legacy selection, use the matching archive to remove
  padding entries and update counts, paths and bytes together. Each bit that
  records a materialized file follows its original file index into the new
  selection. Recheck a saved missing-file error if the selection included padding.
  A complete selection resumes its previous activity. A missing real file
  retains its error. Save the corrected record before reattaching it. If the
  archive returns after startup, repeat the check on the next recovery action.
  When only padding was missing, keep the current attempt and fastresume.
  [AppStoreTests](../../Tests/AppStoreTests.swift) covers both outcomes across two launches.
  [DiskIssueDetectorTests](../../Tests/DiskIssueDetectorTests.swift) covers an archive
  that becomes available after startup.

- Save to List can hold a choice while the destination is offline. For new
  deferred entries with a bookmark, bind the digest of the saved bytes to
  the session record until first admission. Missing or changed data cannot
  fall back to the text path. Before first admission a stale bookmark may
  resolve to a different directory at the old path even when the two
  resolved URLs agree. Preserve the grant and require a fresh folder choice.
  A recheck never silently refreshes it. Legacy direct paths remain readable.
  Check the directory identity after a suspended claim or a retry as well
  as before first admission. Pass the chosen path and resolved device and inode
  through the engine boundary. The bridge checks them immediately before
  adding a new transfer. A later replacement inside libtorrent is outside
  the guarantee. A first start cannot adopt a handle based only on its ID.
  Keep the old restore path for an already started record. On a mismatch, keep the selection as a saved item with
  the folder recovery actions and leave its source torrent in place. Keep
  offline volume wording for an unavailable mount root (`/Volumes/Name`)
  and folder wording for a nested directory. A previously stopped download
  still waits for Start after a successful recheck.
  Two conflicting roots can both protect another download's files, without
  authorizing writes to either one. An unverifiable required bookmark can
  also veto deletion outside the named root.
  [TorrentPayloadLocatorTests](../../Tests/TorrentPayloadLocatorTests.swift),
  [TorrentPayloadDeletionServiceTests](../../Tests/TorrentPayloadDeletionServiceTests.swift)
  and [AppStoreTests](../../Tests/AppStoreTests.swift) cover first admission,
  lookup and overlapping deletion.

- When the user chooses another folder for a download, verify that its macOS
  bookmark reopens the chosen directory. Reserve and save a fresh bookmark
  before starting the engine or changing the saved path. Commit the path and
  bookmark ID in the same session write. Immediate starts, queued starts and
  saved downloads on a full disk follow this order. A full disk keeps the
  download saved with its current attempt and resume data. A failed write
  leaves the previous destination available. A successful commit reserves
  the previous key until AppStore publishes the new destination and all
  overlapping deletion snapshots finish reading the old one. Only then can
  finalizeReplacedBookmark retire its access. Both files survive. After an interruption,
  the accepted snapshot determines the key to use. Legacy sessions resolve
  the bookmark named after the download until the first folder change.
  [DownloadQueuePolicyTests](../../Tests/DownloadQueuePolicyTests.swift)
  checks the committed key and a separate fallback with no stored bookmark.

- One unresolved exception remains for fastresume. A successful
  `commitAttemptTransition` that actually changes `attemptID` still calls
  [removeResumeData](../../App/Core/Persistence/ResumeDataStore.swift).
  Two attempts share the same filename. Reusing the old map can restore
  the wrong attempt. The legacy removal can also delete a substituted
  directory recursively. Keep it confined to this call until the reader,
  the writer and attempt compatibility are addressed together.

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
  Notices keep the added download, stay until Close and precede Halo.
  Finder is available for one remaining file. Tests inject a temporary
  Trash destination.

- The original can itself be part of a download, including the one being
  added. AddTorrentReviewModel registers each file before joining the
  sequential read queue. AppStore takes over the claim before the review
  releases it. Closing a draft drops that claim independently of any
  presentation copy. After the commit, release the shared destination and
  prepared draft before waiting for exclusive access to the original.
  Protect records, bookmarks and archives from confirmation through the
  last overlapping check, even if someone removes the owning download
  from the list while the new addition is still being committed.
  Reuse the payload locator and filesystem protection for existing and
  incoming owners, including a second commit during inspection. Check
  folder identity, other readers and the archived bytes before cleanup.
  On an unresolved conflict keep the file without an automatic retry.

- Group kept originals separately by removal mode and cause (another
  download, the newly added download or uncertain ownership). A known
  owner takes priority over advice about an earlier file change. A kept
  file must never carry manual deletion advice from an ordinary failure.
  Both Close and Finder act only on the group the button displayed.
  A later failure can change the group before the click is delivered.
  See [automatic actions](#automatic-actions-and-lifecycle) for a completion
  during this check.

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

- A handle can finish before the first card appears or while a group rule
  is being saved. The engine attaches the attempt and observation order to
  its samples. AppStore retains an early terminal sample until the matching
  row is accepted, discards it on rejection and ignores older replies.
  Resolve a group member against its latest sample, including unchanged
  members, and persist changed statuses before releasing the transition.
  A locally verified selection can show 100% and honor the seeding choice
  without triggering an automatic removal, completion notification or quit.
  Apply the same rule to a completion held by Stop. Only a confirmed transfer
  can trigger these effects when checking goes directly to completion.
  If the first successful response after manual Start is already completed,
  confirm the owned handle's pause without waiting for another poll.
  For a fresh v1 add, require a piece accepted after local verification and
  payload beyond redundant bytes. Padding can skew the failed-byte count.
  Do not reuse a previous download timestamp as proof after a restart.
  A downloading sample can already read 100% while the last block awaits
  verification. Preserve evidence of a real transfer on the subsequent
  completion of the same attempt. A manual Stop can consume that completion
  once and must never initiate automatic quit. A Stop before the verdict
  leaves even 100% stopped. A confirmed completion on the pause receipt
  consumes the one-shot stop rule in the card and saved list, so the next
  manual Start after relaunch can seed.

- `AutomaticRemovalCoordinator` holds the affected attempt and its current
  step while a Stop or its save is unresolved. Recheck eligibility before
  removal and preserve a card whose Stop failed. Unrelated timers keep their
  deadlines. `AutomaticQuitCoordinator` can reconsider a real completion of
  another transfer after a check. Stop and Hide alone cannot start a quit.
  During original-file cleanup, defer a genuine completion until the check
  finishes. A kept-original warning cancels this exit and releases the
  completion notification once, even with the main window closed. Dismissing
  the warning cannot revive it. Successful cleanup follows the usual rules.
  During a manual quit, `TerminationFlow` waits for accepted work. When
  installation is uncertain, `TerminationAlertPresenter` offers a read,
  cancellation or exit without another save. A known failure retains the
  existing retry-save action. No new list commands begin during preparation.

- Before SwiftUI starts, a live process must acquire the data folder’s
  `Shatl.lock`. A second copy hands its launch to the owner, or waits for a
  closing owner. If macOS cannot create, open or lock the file, the process
  shows a localized notice and exits before constructing the runtime. After
  access is restored, the next launch opens the existing session.
  Finder opens received by the departing owner wait in `PendingOpens.plist`
  beside the lock. File entries carry bookmarks. A cancelled quit delivers
  them locally. A successor consumes them in order once its store is ready.
  A launch timeout or system shutdown leaves them for the next primary launch.

- At launch the primary live app presents the file-sharing notice until the
  user accepts, including on upgrades from versions without the notice.
  MainWindowView can bootstrap and restore downloads only after acceptance.
  Quit and Escape leave the notice pending. Onboarding is independent.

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
  window's existing message block. A new completion can arm one exit only when
  no downloads (including idle), checks, queued downloads or errors remain.
  Stopped/saved downloads and seeding do not block it. Pending completed-card
  cleanup or a removal in progress delays an eligible exit until cleanup finishes.
  Track accepted removal requests before their first suspension. Publish a
  warning and cancel automatic quit before releasing the cleanup barrier.
  Any unacknowledged warning blocks automatic quit, including its final check.
  Acknowledging it cannot rearm a past completion. Manual quit is unchanged.
  Startup, an empty list, stopping, manual removal and the final engine poll
  during manual/system termination cannot arm an exit on their own.
  Open windows get a cancellable ten-second countdown,
  closed windows quit directly. Closing during countdown does not shorten it.
  Entrance and cancellation reuse the main-window stage transition, retaining the
  list underneath. The countdown starts on entrance completion, guarded by a
  presentation ID; stale completion callbacks cannot resurrect a cancelled exit.
  Hovering Stay pauses both the seconds and progress. The coordinator retains
  the fractional remaining duration with ContinuousClock; resume creates one new
  deadline. Paused countdowns have no waiting task or periodic updates. Repeated
  hover and old presentation callbacks cannot restart a cancelled exit.
  Closing/minimizing the window, hiding the application or removing the view
  releases a hover pause and continues the remaining duration, never quits early.
  Debug → Test Automatic Quit uses the same presentation with an isolated
  coordinator, no AppStore or OS termination callback, and a restart action.
  The debug view stays beside its owner in AutomaticQuitPresentation.swift;
  its scene and command are compiled only in DEBUG.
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

- macOS 26 compatibility (2026-12-11): the window-only speed selector uses
  `macwindow` below macOS 27 and `interface.window` from macOS 27, retaining
  hierarchical rendering. Single/group seeding menu toggles explicitly use
  `square.and.arrow.up`; native on/off/mixed semantics remain unchanged.

- Automatic-exit feedback. Deliver the full batch of ordinary notifications,
  including the last download, without waiting for automatic quit. Never
  invent a completion for a silent check or replace a completion at exit.
  After successful automatic shutdown save the receipt and allow up to two
  seconds for outstanding notification requests to finish.
  Consume the saved ID/date once at launch, independently of session.json.
  In MainWindowView the receipt waits behind persistence, restore, removal
  and selection notices. It can appear on an empty list. Its LineMessageBar
  has no button and starts an eight-second countdown on presentation.
  Hover pauses the remaining duration. Window visibility does not gate
  the timer. Only the matching ID may dismiss the in-memory notice.
  The behavior tone uses line-message behavior tokens and a 0.5 pt bottom
  outlinePrimaryBehavior rule. Monochrome and system accent use standard
  colors without the rule. Other bars keep their existing actions and timing.

- Sleep permission (`allowsSleepDuringDownloads`) defaults on, including old
  preferences. Only when off, downloading/checking records without errors or
  saved-for-later status hold one `PreventUserIdleSystemSleep` assertion via
  `IdleSleepController`. Zero speed does not release it; seeding does not hold.
  Only the live environment injects the system controller; tests use fake leases
  and previews have none. Hold only after runtime restoration; release at
  termination preparation, restoring it if saving fails and the app stays open.
  Window closure does not release it. Never prevent display or manual sleep.

- Automatic completed-download removal is per draft/record; its global default
  is off. Settings and add drafts use the last-enabled-choice rule described
  above. Preferences publish and persist both values together, before the 500 ms
  dependent-switch presentation delay. Disabling either choice does not enable
  the other. Legacy stored combinations still decode unchanged; the next explicit
  choice normalizes the effective state. Leaving the tab cancels delayed switch updates;
  returning resets them from saved preferences. Global changes do not rewrite
  open drafts or existing records. Neither choice changes sequential downloading.
  AutomaticRemovalCoordinator owns the 2.5 s delay and cancellation; AppStore
  only adapts existing session/removal operations. Persist the pending bit before
  waiting, resume after bootstrap, and never remove payload. Once the shorter
  list is committed, relinquish the timer task before publishing that list.
  This keeps the task alive for writer retirement and native partfile cleanup.
  Pending cards keep the ordinary height and show the behaviorStalled
  outline, trash.fill and the removing caption. They cannot be started,
  stopped or removed manually. Group commands skip them. Persistence failures
  keep the card and restore ordinary actions through the existing persistence
  notice. Tests inject the waiting clock.

## Session saves

[AppStore](../../App/Core/State/AppStore.swift) and
[SessionStore](../../App/Core/Persistence/Session/SessionStore.swift) share
one atomically replaced `Session/session.json` for all downloads. Only the
store owns the accepted bytes. Keep the application on a single write mode
throughout the session. The conditional `SessionWrites` path still needs
verified ownership of the fastresume destination before live adoption.

- Apply each Stop to its own attempt on the current list. A group can have
  both saved and refused members. Keep unrelated changes and report only the
  outstanding failures. A delayed sample must reacquire live rows and respect
  transitions. Coalesce a terminal sample and a manual Stop on the same
  attachment into one pause. Missing confirmation triggers a bounded
  fallback close. Keep the queue slot if neither operation is confirmed.
- Reopen stopped and completed cards from the durable list without starting
  a transfer or registering a handle. Only an admitted Start can use a
  checkpoint to resume data. Never use the checkpoint's paused bit to decide
  whether a transfer should run. A previously active seed goes through the
  existing verification and queue admission rules.
- Take a final sample on confirmed pause, then exclude the handle from
  regular snapshots. Request an asynchronous checkpoint when the state
  can be saved. Preserve the last good map on failure. At normal termination
  retry only unfinished saves for the same paused attempt. Checkpoint
  failures do not reopen a transfer or undo the user's Stop.
- When Stop is accepted, capture the latest progress for that attachment
  before closing it to further replies. Ordinary progress can advance the
  stored maximum. Only a matching restore check can lower it. If the check
  still requires bytes, a rounded 100% does not allow opening the file.
  If queuing the repair fails, keep the matching verdict available to
  Stop during the five-second retry delay. A new check discards it.
  A later correction belongs to the exact stopped row and has its own
  readback. Its failure leaves Stop in force. If a neighbor's save awaits
  readback, retain the correction without writing. A successful retry
  must include the correction for any unchanged stopped row.
- Stop and runtime error recovery invalidate outstanding active polls
  and tracked probe limit replies for that handle, even if the attempt
  ID stays the same. After a failed detach, an error retry can reuse the
  handle. Discard old samples just before reusing that handle. A poll of
  a new handle can contain its only completion while the initial restore
  reply is still in transit. Keep that poll.
  Preserve samples for other downloads. The taster needs a complete poll
  to judge missing participants. Retrying an unconfirmed Stop only
  confirms the pause or closure and never starts a transfer.
- On an installation error, verify the directory identity and compare exact
  old and proposed bytes before reopening writes. Unknown content keeps
  writes closed. A read confirms the original command once and never repeats
  it. Only explicit empty-list recovery can verify its own pending reset.
  Protect failed initial loads as required by [AGENTS.md](../../AGENTS.md#invariants).
- `MainWindowView` shows one inline message with Check Again and Hide. Hiding
  preserves the check. `AutomaticQuitCoordinator` remembers a real close
  even if SwiftUI replaces the reader or a countdown is cancelled.
  The first key event after close (including an already key window on
  attachment) can trigger one quiet read. Mere activation, hiding and
  minimizing do not count as reopening.
  A new Stop can share that read and proceed if its targets still match.
  Do not carry that command across a failed read into a later check.
  Revalidate each independent Stop. Keep normal speed and progress changes.
  Skip changed targets and stop the others. An active skipped target gets
  one Hide-only notice after the group finishes. Already stopped or
  completed items need no notice. A storage failure takes precedence.
  This notice never blocks writes, starts a storage check, or cancels
  automatic quit after a genuine completion. An unresolved save still
  prevents automatic quit. Keep queue exchanges and other dependent
  changes atomic.
  A background read may temporarily replace a known Stop refusal. Restore
  only refusals that still refer to active or waiting attempts and were
  not already dismissed. Never repeat the command. Attribute a full disk
  only to an operation that actually received that error.
  A new irreversible command needs a fresh action. Browsing, selection,
  search and manual quit remain available. A busy check lasts at least one
  second. Announce a changed result once, and a repeated failure after an
  explicit check.
- Report confirmed session capacity errors for the volume holding the list.
  Keep errors about download payload space in the card or add window. A
  storage error on the list does not pause all transfers. A one-minute
  delay can show a disk message only while a confirmed disk read is pending.
  It never decides the result of the Stop.

See [cards](#download-cards-and-selection), [queue](#queue-and-adaptive-taster),
[removal](#original-files-and-payload-deletion) and
[lifecycle](#automatic-actions-and-lifecycle).

## Messages and brand marks

Also read [colors and motion](#colors-and-motion); screens own the outer stage transition.
Popover locale handling is in `App/UI/Views/Shared/LocalizedPopover.swift`;
`InfoPopoverLayout` values are in `App/UI/Styles/Popover.swift`.

- `App/UI/Views/Shared/InfoPopover.swift` owns the content layout inside
  `shatlPopover`. The caller keeps its anchor, presentation state and data.
  The same frame serves the card's Behavior and saved-download explanations,
  the four bottom indicators, the alias, Behavior and removal explanations
  in Add, and all the information popovers in Appearance, Behavior and About.
  Use `Typography.popoverTitle` (16 pt semibold, 20 pt in the CJK profile)
  for regular titles, bodyBold for the bottom indicators. Titles wrap.
  Each optional bodyBold heading sits 2 pt above its text. Body paragraphs
  use 4 pt gaps. Sections and shared notes have 12 pt gaps. All prose uses
  typographyPrimary, including captionRegular notes. Live content, the speed
  legend and license links remain views. Preserve the saved-space refresh
  and the custom link hover, hit area and label contrast.
- Each bottom indicator ends with a localized explanation of why it appears.
  Keep distinct download and upload limit keys pointing to Downloads.
  For Behavior, match the switch polarity. Allowing sleep is off when the
  cup appears. Automatic quit is on when the door appears.

- Message block (`MessageBlockPrimary` in
  `App/UI/Views/Shared/Messages/MessageBlockPrimary.swift`): session
  loading and recovery, both empty searches, the main and Quick Add drop screens, the 1.0.6
  update message, the launch statistics notice in Settings → Data, and the
  add window's messages and summary. Callers supply
  content, actions, tone and width. The block owns the layout and motion:
  the native symbol replacement runs first in a fixed-height cell. A
  departing progress bar fades before the text changes. On successful
  magnet preparation it fills to 100% before fading. Each text row
  finishes its native blur replacement or numeric transition before the
  next row changes. For a low-space title the missing byte count drives the
  rolling direction, including when the same title also shows promised bytes.
  Button changes run with the first changed text row.
  A single button fits its title and multiple buttons fill the width.
  The block uses `primaryMessageTransition` (350 ms per step).
  Debug → Test Message Block exercises these changes individually and in
  random combinations.
  Screens own the transition that brings the whole block into their layout.
  Optional hero images occupy a 132 pt edge-to-edge header; text and buttons retain
  their own insets and independent blurReplace transitions. Behavior Settings uses
  brand/monochrome hero assets (system accent also uses monochrome) until its own
  persisted acknowledgement. The introduction uses one localized {badge} slot.
  Only the branded inline badge uses teal5 / tealDark6. Its 90% scale and 1 pt
  downward offset leave the text baseline unchanged. Monochrome and system
  accent use the neutral copy without a color reference.
  The 1.0.7 update notice is for older preferences only. It scrolls with the
  list or in its own scroll view when the empty window is too short.
  Open Settings selects Downloads and dismisses the update notice, just like
  Close. Neither action dismisses the Behavior introduction. Got It dismisses
  only that introduction. Debug previews leave the release preference intact.
  New installs only see the Settings introduction.
  Automatic quit supplies a custom countdown row: stable prefix, monospaced numericText
  digits and a separately replaced plural suffix. Only this message uses the
  behavior tone when the app accent is active and monochrome is off. The
  door.left.hand.open icon uses statusTextBehaviorDefault, including tealDarkA11.
  The background, outline, text, countdown, progress track and its outline use
  behavior tokens. Keep the fill, button and external hint unchanged. System
  accent or monochrome restores the neutral block. Its progress is one linear animation per run or
  resume, frozen at the actual remaining fraction on pause, not retargeted by ticks.
  The pause hint sits outside the message, 12 pt below its bottom edge, aligned
  with the text's 18 pt horizontal inset. Its overlay does not contribute to the
  centred block's height: wrapping and blurReplace never move the button. It uses
  captionRegular / typographyPrimary, opacity under Reduce Motion and no reserved
  height. The hint belongs to AutomaticQuitPresentation, not the shared block.
  MessageBlockPrimary accepts optional custom progress and a button hover callback;
  automatic quit is their consumer. Other message rows keep their defaults.

- Brand marks (`Wordmark`: the type wordmark `TypeWordmark` and
  the logomark): the empty list, where the box follows the mark shown
  (`heightFollowsMark`) and the window's title fades with the wordmark
  (`MainWindowTitle`); Settings → About, one box for both marks; the
  onboarding, the logomark alone. Both use the bundled Square Bot Sans single-storey a.
  Both start at weight 400 and width 120 and spend about 40% of active playback at
  weight 350–480 and width 115–120.
  The weight spans 300–900 and width 100–120. Regular rebuilds carry the incoming velocity into a crest and a smaller recoil before the glide.
  About once every three cycles a 2.3 s wave
  sweeps through the word in either direction, raising each glyph towards
  width 120 and holding that width until weight peaks at 900 about 84 ms later. On release, each axis
  springs past its resting value and settles as the next glyph takes the crest.
  Overlapping letters share the playback clock. Each letter takes its fill from its own instantaneous weight.
  The logomark centres the 100 pt glyph on its 84 pt plate. As weight rises
  above 500 its bowl expands towards width 120 and its plate towards 88 pt.
  The flat-ended star morphs from the 34 pt wide thin SVG to the 16 pt tall black SVG.
  The previous three contours remain available as the original artwork in LogomarkStarMorphShape. Above weight 650 it shifts
  smoothly right as the bowl widens, reaching 0.75 pt at weight 900 and width 120.
  The star follows the wordmark’s hue cycle at a fixed palette step 9 under
  the app accent, including the hue drift under Reduce Motion. A system accent
  gives the star a solid system colour, and monochrome uses a 1 pt inner outline.
  The star keeps fill and outline on the same live contour and crossfades
  their opacity with cardState; scope that animation to opacity so the
  TimelineView-driven morph is not retimed or restarted.
  In About, “Shatl” appears beside Licences under the logomark, after the choice
  has held for one second. This static name uses the bundled Square Bot Sans at
  18 pt, weight 600 and width 120. The
  wordmark's colours (`Colors.Wordmark`: four hues, grey in monochrome, the macOS accent
  mixed by weight) and timings (`Motion.wordmark*`,
  `brandMarkChangeDuration`); under Reduce Motion both marks stand still,
  and both pause when unwatched. Each mark brakes for 600 ms if its
  window stays visible after losing focus and freezes when hidden. It
  resumes from the last rendered frame. Both marks keep separate cycle
  positions per window while their selection is shared.
  Its four hues also tint the Settings option cards' wink
  (`Colors.InputCardActivationPulse`).

- About places the DonatePay action below author contact. Both use the same
  settings row with a neutral ShatlButton. Match the localized version separator
  to the Pulsar update heading. The signature uses one line break before ©.
- Link button (`LinkButton`): the About footer and the "Лицензии"
  button show only their names. Footer links retain their link trait.
  Inside a popover, `onPopover()` keeps the arrow and Figma's
  "Contrast on Transparent" variants in the licences and monochrome popovers.
  InfoPopover uses a 340 pt width with 16 pt padding. InfoPopoverLink offsets
  the button's own 8 pt label inset to align it with the heading and paragraphs.

## Colors and motion

For the [status badge](#download-cards-and-selection), dark-mode seeding
text uses `mauveDarkA11` both while transferring and while idle. Completed
downloads use `slateDark11`. Keep one foreground layer for the icon and text
during hover and selection. The separate [speed palette](#metrics-and-transfer-limits)
controls the speed indicator.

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

- `TorrentTransitionDiagnostics` owns Debug operation contexts and the existing
  two/five-second watchdogs. AppStore supplies current state through a weak host;
  its command boundaries and the shared launch ID stay unchanged. Disk and upload
  counter diagnostics remain separate. With logging disabled and no active trace,
  action, phase and field factories must stay unevaluated and no watchdogs are created.
  Keep message ordering,
  escaping, levels and synchronous flush choices unchanged. Release creates no
  transition diagnostics object or watchdogs.

- From 1.0.7 there is no launch counter, report generator, weekly monitor or
  reporting endpoint. The app's privacy manifest declares no collected data.
  Keep the disk capacity and UserDefaults access reasons. The README and
  both versions of the site policy distinguish older clients.

- Only the live owner of the normal profile migrates the four legacy settings.
  `PreferencesStore` preserves unrelated fields, including unknown data, checks
  for a changed source before writing and reads the result back. Do not replace
  an unreadable profile with defaults. A test suite stays separate. Reading a
  language in a secondary process cannot start migration.

- `LegacyUsageFiles` checks two exact names in the private Telemetry folder,
  independent of the old answer and the state of the notice. Check the profile
  lock, ownership, identity, links, contents and previous encoding. Leave busy
  or unrecognized entries in place and check again on a later launch. The
  cleanup never creates or enumerates the directory. Retain it for direct
  upgrades to 1.0.8. A local check says nothing about server-side erasure.

- Only upgraded Release profiles see the Data tab. It shows the same thanks
  for either old choice. Center the checkmark, message and button in
  `SettingsPageLayout.viewportHeight` to keep the window height stable
  when switching tabs. A successful Hide selects Downloads and persists
  across launches. Do not show the deletion sentence until an actual server
  deletion day is confirmed. Treat the day as a calendar date in every locale.

- Third-party code: `THIRD-PARTY-NOTICES.md`, `Vendor/Licenses` and
  `ThirdPartyComponent` (`ThirdPartyLicensesTests`).
