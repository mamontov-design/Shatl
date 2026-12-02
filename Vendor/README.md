# Vendor

This directory contains third-party artifacts required for reproducible Shatl builds.

Main directories:

- `Artifacts/` contains prebuilt dependencies referenced by the Xcode project.
- `Licenses/` contains the corresponding third-party license texts.
- `Sources/` is local and ignored by Git; build scripts download pinned source archives there.

Sparkle is resolved through Swift Package Manager rather than stored in
`Artifacts/`. Its complete license text is retained in `Licenses/` for release
notices.

The Radix Colors values are copied into `App/UI/Styles/Palette.swift`;
their MIT license text is kept in `Licenses/` as well.

Current pipeline:

- OpenSSL is built into `Vendor/Artifacts/openssl/macos-arm64/`.
- libtorrent is built into `Vendor/Artifacts/libtorrent/macos-arm64/`.
- Boost headers live in `Vendor/Artifacts/boost/include/`.

Boost 1.90.0 is kept to a reduced set of 1,887 headers, about 14 MB.
The set retains the previously required headers and includes the union
of the headers `LibtorrentSessionBridge.mm` includes in Debug and
Release and the headers libtorrent 2.1.3 includes when
`Scripts/build-libtorrent.sh` builds it. The reduced set was collected from
successful compiler dependency files. A libtorrent update, a new compiler flag or a new
Boost include may need headers that are gone: put the full
`boost/` folder of the same Boost release back into
`Vendor/Artifacts/boost/include/`, build libtorrent and the app, and prune
again to the union of the build's dependency files (`ninja -t deps` in
`.build/vendor-build/libtorrent-rasterbar-2.1.3` and the bridge's `.d`
files in DerivedData).

The build applies `Patches/libtorrent-metadata-progress.patch` to expose
accepted metadata progress through `torrent_status::progress_ppm` while
the torrent is still waiting for metadata.

The libtorrent build uses C++20 to match the application bridge and disables
WebTorrent, so the native torrent engine does not acquire libdatachannel
dependencies. The application explicitly selects the upstream multithreaded
`pread_disk_io` backend rather than relying on the default mmap backend.
Native consumers must also compile with `TORRENT_USE_RTC=0`, matching the
library's exported configuration; the bridge and diagnostic tool set it explicitly.
The 2.1 runtime supports BEP 19 URL seeds; upstream retired the older BEP 17
HTTP-seed protocol. Do not reinterpret those legacy URLs as BEP 19 sources.

Rebuild scripts:

- `Scripts/build-openssl.sh`
- `Scripts/build-libtorrent.sh`
