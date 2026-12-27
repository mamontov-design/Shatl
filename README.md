<div align="center">

<img src=".github/assets/shatl-logomark-new.png" alt="Shatl app icon" width="128">

# Shatl

**A lightweight, open-source BitTorrent client built for Apple Silicon Macs.**

Choose files before a download begins, tune performance without touching engine
settings, and follow progress without unnecessary visual noise.

[Download the latest release](https://github.com/mamontov-design/Shatl/releases/latest)
·
[View update history](https://github.com/mamontov-design/Shatl/releases)

![macOS 26 or later](https://img.shields.io/badge/macOS-26%2B-111111?logo=apple)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-required-111111)
![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white)
![GPL-3.0-only](https://img.shields.io/badge/license-GPL--3.0--only-6E56CF)
[![Listed on OpenMacApps](https://openmacapps.com/badge.svg)](https://openmacapps.com/apps/shatl/)

<img src=".github/assets/shatl-hero.png" alt="Shatl showing active downloads on macOS" width="760">

<br><br>

<img src=".github/assets/shatl-capabilities.png" alt="Shatl capabilities: Liquid Glass, macOS 26 and 27 support, performance modes, metrics, and accent colors" width="760">

</div>

## Made for clear, intentional downloads

- **Choose before downloading.** Open a `.torrent` file or magnet link, inspect
  its contents, select only the files you need, and choose where to save them.
- **Add several torrents together.** In Pulsar (1.0.7), Quick Add shows the
  destination, torrent names and enabled actions for compatible files opened
  together. Choose Configure to review each download separately.
- **Let shorter downloads finish sooner.** In Settings → Behavior, enable
  automatic queue management and choose 1, 5, 10 or 15 simultaneous downloads.
  Shatl checks waiting downloads and can pause a slower download to let a
  faster one finish sooner. The paused download keeps its progress.
- **Keep your place in the list.** Finished cards keep their height and show
  a muted full progress bar. Expanded details stay open when a download finishes.
- **See the right amount of detail.** Use simplified metrics for an at-a-glance
  view or switch to detailed values when precision matters. Settings → Display
  also lets you show total speeds in the Dock or menu bar, always in simplified
  form. By default, total speeds appear only in the main window.
- Four symbols indicate download speed, from a tortoise to a hare.
  The Behavior badge explains per-download choices. The bottom panel
  explains active speed limits, sleep prevention and automatic quit.
- **Tune performance in one step.** Pick Halo, Orbit, or Nova instead of editing
  low-level libtorrent settings by hand.
- **Make downloads recognizable.** Give a torrent a clear alias while keeping
  its original name available when needed.
- **Feel at home on macOS.** Shatl uses SwiftUI, Liquid Glass, the system
  accent color, notifications, and Reduce Motion support.
- **Use it in your language.** The interface is available in English, German,
  Spanish, French, Russian, Japanese, and Simplified Chinese.

Shatl is built on [libtorrent](https://www.libtorrent.org/) and restores your
session between launches, including downloads that need attention.

### Removing a download in 1.0.7

Choose **Remove from List** to keep the downloaded files. **Delete with Files**
permanently deletes the selected files after confirmation, bypassing the Trash.
If you edited a downloaded file in place, choose **Remove from List** to keep
your edits. Shatl leaves files needed by other downloads in place and reports
any incomplete removal. Removing a completed download automatically keeps its
files.

## Download

Download the disk image from the
[latest release](https://github.com/mamontov-design/Shatl/releases/latest),
open it, and drag Shatl to the Applications folder.

### Homebrew

Install from the [Shatl tap](https://github.com/mamontov-design/homebrew-shatl):

```sh
brew install --cask mamontov-design/shatl/shatl
```

To update through Homebrew:

```sh
brew upgrade --cask --greedy mamontov-design/shatl/shatl
```

### First launch

Shatl is not signed with an Apple Developer ID or notarized, so macOS blocks
the first launch. Click **Done** in the warning, open
**System Settings → Privacy & Security**, choose **Open Anyway** for Shatl, and
confirm. The disk image includes a step-by-step guide, and Homebrew prints
the instructions in the terminal. In-app updates are available through
[Sparkle](https://sparkle-project.org/).

## Requirements

- Apple Silicon Mac
- macOS 26 or later

Building from source additionally requires Xcode 27 or later.

## Building from source

1. Clone the repository.
2. Open `Shatl.xcodeproj` in Xcode 27 or later.
3. Select the `Shatl` scheme and build for **My Mac**.

Prebuilt arm64 dependencies are stored in `Vendor/Artifacts`. To rebuild them,
run:

```sh
Scripts/build-openssl.sh
Scripts/build-libtorrent.sh
```

Before adding or reorganizing code, read the
[source placement and naming guide](Docs/Development/NamingGuide.md).
The [behavior guide](Docs/Development/BehaviorGuide.md) describes how the
app saves sessions, checks download locations and removes files.
Review the [test isolation notes](Docs/Development/TestingGuide.md) before
running tests. The shared scheme uses Release for Run with your regular
profile and Debug for Test.
Building the app does not require launching it or running the test host.
The standalone sequential-download diagnostic has its own
[recorded results and instructions](Scripts/Diagnostics/SequentialDownload/SequentialDownloadResults.md).

## Privacy

Starting with version 1.0.7, Shatl no longer collects or sends launch statistics.
On upgrade, it removes the old statistics settings and checks its own support
folder for the installation ID and the last report. It retries cleanup on later
launches if a file is unavailable. Files it cannot identify are left in place.

Earlier versions offered optional weekly reports with a random installation ID,
the reporting week, the launch count at the time of the report, the app version
and the interface language. Reports excluded torrent contents, names, paths and
magnet links. Updating the app does not erase reports already sent to the server.

Diagnostic file logging is disabled in release builds.

## License and responsible use

Shatl's first-party source code is licensed under
[GNU GPL version 3 only](LICENSE). Third-party components remain under their
respective licenses; see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

The Shatl name, wordmark, logomark, and application icon are covered by a
separate [brand and trademark policy](TRADEMARKS.md). The GPL license does not
grant permission to present modified software as an official Shatl release.

BitTorrent is a data-transfer protocol, not permission to infringe copyright.
Please download and share only lawfully available content.

Shatl was created with AI assistance under the author's direction. Product and
design decisions remain human-led.
