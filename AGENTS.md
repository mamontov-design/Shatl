# Shatl agent guide

## Scope and workflow

- These instructions apply to the whole repository.
- Start by checking `git status` and preserve all existing user changes. Do not
  discard, rewrite, or fold unrelated work into the task.
- Prefer narrow fixes backed by a focused test. For restore, filesystem,
  deletion, or lifecycle bugs, establish the event order with a trace or a
  regression test before changing core behavior.
- Before resuming the Elara disk-space or deletion work, read the
  [archived rollback handoff](Docs/Development/BehaviorGuide.md#elara-rollback).
  It distinguishes restored code, preserved menu-bar work, unresolved failures
  and the newer user-session format; the rollback is not evidence of a fix.

## Project map

- `App/Core`: domain data, AppStore, persistence, services and presentation rules;
  organize by responsibility. Views must not talk to libtorrent directly.
- `App/UI`: feature screens in `Views`, shared components in `Views/Shared`,
  appearance definitions/modifiers in `Styles`; `ApplicationCommands` owns menus.
- `App/Startup`: entry point, dependency assembly, previews and second-instance handoff.
- `App/Lifecycle`: application delegate, termination and relaunch handling.
- `App/Integrations`: Dock, menu-bar, notification, update and hardware controllers;
  their renderers live in UI.
- `App/EngineShim`: the only libtorrent/C++ boundary. Preserve concrete
  LibtorrentEngine/LibtorrentSessionBridge and Objective-C runtime names.
- `App/ExternalLinks.swift` and `App/ThirdPartyComponent.swift`: shared product metadata.
- `Tests`: XCTest regression suite for product behavior and safety rules.
- The landing page is developed outside this repository. Do not add a landing
  or Pages workflow here unless the user explicitly puts it in scope.

## Source placement and naming

- Before adding, moving, renaming or splitting source files, read
  [NamingGuide.md](Docs/Development/NamingGuide.md). It defines current placement
  and naming; earlier migration plans do not.
- Agree the creation and names of new files/folders with the user before creating them.
- Keep private helpers with their owner; do not split stateful classes or widen
  access merely to meet a file-size limit.

## Build and verification

For Pulsar, check [the current host isolation status](Docs/Development/TestingGuide.md)
before using the standard commands below. Even test enumeration can launch
the host. The shared scheme's Run action uses Release and the regular profile.
The Test action uses Debug.
The offline harness self-test is `./Scripts/release-check.sh --hosted-probe-self-test`.

For local pre-release verification, run `./Scripts/release-check.sh`. The
[testing guide](Docs/Development/TestingGuide.md) explains how to run and
extend the checks. Agree changes to the product capability map with the
owner separately from implementing the tests that cover it.

The project targets Apple Silicon and macOS 26+ and is built with Xcode 27. If
`xcode-select` points at CommandLineTools, use Xcode explicitly:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild test -project Shatl.xcodeproj -scheme Shatl \
  -destination 'platform=macOS'

DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild build -project Shatl.xcodeproj -scheme Shatl \
  -configuration Release -destination 'platform=macOS'
```

Run focused regression tests for each audit fix. Run the full suite after a
related block of audit fixes is complete and before release. For standalone
changes to core, persistence, deletion, restore, or shared UI state, run the
focused test first, then the full suite.

## Interface copy

- Russian is the source; every key exists in all seven languages
  (`LocalizationCoverageTests`). The owner's full copy guide, with the
  dictionary and approved wordings, lives outside the repository in
  `Shatl-Internal/Docs/Shatl Copy Guide.ru.md`; read it before changing any
  visible string when it is available.
- Write about the object and the result, not about the app: "Shatl" appears
  only where the reader could not tell which app is meant
  (`CopyTypographyTests` keeps the list).
- An error says what happened, the likely cause, and an action that really
  fixes it and is on screen. No bare "try again".
- Never place non-breaking spaces by hand: write plain text and run
  `Scripts/typograph.sh`, which applies the per-language rules in
  `Tests/Typography/ShatlTypograph.swift`; the tests fail on an untypeset
  string. Counts take plural keys through `L10n.pluralKey`, never "file(s)".
- A popover goes through `shatlPopover`, never a plain `.popover`: macOS
  gives a popover the system's locale, not its window's, and with the
  language chosen in Debug its texts stayed in the system's language
  (`PopoverLocaleTests`).

- Approved visible wording also follows §8 of the owner's Copy Guide.

## Invariants

- `session.json`, archived torrents, bookmarks, and fastresume data are durable
  state, not cache. A failed initial load must stay fail-closed and must not be
  overwritten until the user explicitly starts with an empty list.
- Unit tests are hosted in `Shatl.app`, so a test run also runs `DesktopApplication`.
  Under XCTest (`LaunchMode.unitTestHost`) the host must stay inert: no
  `RuntimeEnvironment.live()`, no bootstrap, no Sparkle, no telemetry. Otherwise
  every test run touches the user's real session and preferences.
- One live Shatl per data folder. `ApplicationEntryPoint` takes `Shatl.lock` (`flock`,
  close-on-exec) in the data folder root before SwiftUI starts; a second copy
  builds no store, hands its torrents to the first copy and quits. Cleanup must
  never delete the lock file or the folder root.
- Preserve manual Start/Stop semantics; do not enable libtorrent `auto_managed`
  or add fake cache controls.
- Payload deletion belongs to `TorrentPayloadDeletionService` and
  `SecureTorrentPayloadFileSystem`, never libtorrent `delete_files` or recursive
  Foundation deletion. Unsafe or partial deletion must remain visible to the
  user.
- Release builds must keep file diagnostics disabled. Debug settings and the
  Debug menu stay behind `#if DEBUG`.
- Any source change makes existing ZIP, DMG, appcast signatures, and release
  metadata stale until they are rebuilt and verified.
- Never publish the repository, landing, release assets, telemetry changes, or
  updater feed unless the user explicitly requests publication.
- Automatic termination must go through TerminationRequestDispatcher on the
  main run loop. Keep XCTest hosts disconnected from real OS quit actions.

## Runtime and interface performance

- Keep the 1 Hz runtime loop free of filesystem walks and heavy SwiftUI work.
  A card is a pure function of `TorrentRowInputs` and is rebuilt only when
  they change: anything new a card shows must enter through them, and the
  tick must not scan the list per card (look records up through the ID index).
- Keep the main list's plain VStack and its AppKit TorrentListScrollDriver;
  do not substitute List/LazyVStack or SwiftUI scrollTo without a separately
  agreed investigation. The add-window file tree has its own LazyVStack path.
- Endless motion must pause while hidden; closing a window need not destroy it.
- Preserve targeted row updates and event order. A structural refactor must not
  add broad store notifications, per-row list scans or new owners of shared state.
- Keep changes local within a card as well. Extend
  `PerformanceBenchTests.testCardUpdateMatrix` for new dynamic elements.
  Check the changed value, the independent parts that stayed idle and the
  adjacent row. Equal widths alone do not prove that bodies stayed idle.

## What shows what

Before changing a feature, read its linked section in
[BehaviorGuide.md](Docs/Development/BehaviorGuide.md). Follow related links when
the change affects those mechanisms, including AppStore, shared UI and services.
These are required behavior constraints, not optional background reading.
Update the consumer lists when a component gains a new use. Preserve the
recorded guards unless a behavior change has been agreed with the user.

| Area to change | Required section |
| --- | --- |
| Download cards, behavior/status badges, selection, arrow keys and scrolling | [Download cards and selection](Docs/Development/BehaviorGuide.md#download-cards-and-selection) |
| Metric formats/plates, rate sliders, transfer-limit notice and engine profiles | [Metrics and transfer limits](Docs/Development/BehaviorGuide.md#metrics-and-transfer-limits) |
| Dock icon appearance and menu-bar speeds | [Dock and menu bar](Docs/Development/BehaviorGuide.md#dock-and-menu-bar) |
| Settings selectors/groups, captions and activation timing | [Settings and shared controls](Docs/Development/BehaviorGuide.md#settings-and-shared-controls) |
| Queue admission, adaptive taster, probe rows and performance evidence | [Queue and adaptive taster](Docs/Development/BehaviorGuide.md#queue-and-adaptive-taster) |
| Add window, disk estimates, closing guard, seeding and sequential choices | [Add window and download choices](Docs/Development/BehaviorGuide.md#add-window-and-download-choices) |
| Original .torrent cleanup, payload deletion and private removal tracing | [Original files and payload deletion](Docs/Development/BehaviorGuide.md#original-files-and-payload-deletion) |
| User notifications, automatic quit, completed-card removal and sleep prevention | [Automatic actions and lifecycle](Docs/Development/BehaviorGuide.md#automatic-actions-and-lifecycle) |
| Shared message block, brand marks and link-button popovers | [Messages and brand marks](Docs/Development/BehaviorGuide.md#messages-and-brand-marks) |
| Figma colors, tokens, visibility and endless motion | [Colors and motion](Docs/Development/BehaviorGuide.md#colors-and-motion) |
| Telemetry consumers, privacy copy and third-party notices | [Telemetry and diagnostics](Docs/Development/BehaviorGuide.md#telemetry-and-diagnostics) |
