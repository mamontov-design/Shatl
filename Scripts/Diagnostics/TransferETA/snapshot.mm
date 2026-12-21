// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#import "bridge.h"
#include <algorithm>
#include <optional>
#include <type_traits>
#include <libtorrent/torrent_status.hpp>

// @native

static_assert(std::is_same_v<decltype(lt::torrent_status::total_wanted), std::int64_t>);
static_assert(std::is_same_v<decltype(lt::torrent_status::total_wanted_done), std::int64_t>);
static_assert(std::is_same_v<decltype(lt::torrent_status::download_rate), int>);
static_assert(sizeof(int) == 4 && sizeof(NSInteger) == 8);

static LTTorrentSnapshot *build(lt::torrent_status const& status) {
    NSString *recordIdentifier = @"00000000-0000-4000-8000-000000000037";
    auto const runtimeStatus = LTTorrentRuntimeStatusDownloading;
    double const visibleProgress = 0;
    lt::error_code reportedError;
    NSString *resumeDataStatus = nil;
    BOOL const verifiedRestoreReady = NO;
// @constructor
}

extern "C" LTTorrentSnapshot *ETARead(int64_t wanted, int64_t done, int rate, int useful, ETAEvidence *out) {
    lt::torrent_status status;
    status.total_wanted = wanted;
    status.total_wanted_done = done;
    status.download_rate = rate;
    status.download_payload_rate = useful;
    status.total_payload_download = 4294967305LL;
    status.upload_payload_rate = 37;
    status.num_seeds = 2;
    status.num_peers = 5;
    status.num_complete = 7;
    status.num_incomplete = 11;
    out->wanted = status.total_wanted;
    out->done = status.total_wanted_done;

    // Repeat the exact argument in isolation, then call the intact construction path.
// @locals
    NSNumber *boxed = /*@argument*/;
    out->hasBox = boxed != nil;
    out->boxed = boxed.longLongValue;
    LTTorrentSnapshot *snapshot = build(status);
    out->hasStored = snapshot.etaSeconds != nil;
    out->stored = snapshot.etaSeconds.longLongValue;
    return snapshot;
}
