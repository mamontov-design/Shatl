// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#import "LibtorrentSessionBridge.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <ifaddrs.h>
#include <libproc.h>
#include <netinet/in.h>
#include <pthread/qos.h>
#include <sys/resource.h>
#include <sys/syslimits.h>
#include <sys/sysctl.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <thread>
#include <tuple>
#include <string>
#include <unordered_map>
#include <vector>

#include "libtorrent/add_torrent_params.hpp"
#include "libtorrent/alert_types.hpp"
#include "libtorrent/download_priority.hpp"
#include "libtorrent/extensions.hpp"
#include "libtorrent/file_storage.hpp"
#include "libtorrent/hex.hpp"
#include "libtorrent/magnet_uri.hpp"
#include "libtorrent/read_resume_data.hpp"
#include "libtorrent/session.hpp"
#include "libtorrent/socket_io.hpp"
#include "libtorrent/ip_filter.hpp"
#include "libtorrent/settings_pack.hpp"
#include "libtorrent/torrent_flags.hpp"
#include "libtorrent/torrent_handle.hpp"
#include "libtorrent/torrent_info.hpp"
#include "libtorrent/torrent_status.hpp"
#include "libtorrent/write_resume_data.hpp"

namespace lt = libtorrent;

static NSString * const ShatlLibtorrentErrorDomain = @"mamontov.design.shatl.libtorrent";

typedef NS_ENUM(NSInteger, ShatlLibtorrentErrorCode) {
    ShatlLibtorrentErrorCodeSessionNotBooted = 1,
    ShatlLibtorrentErrorCodeInvalidMagnet = 2,
    ShatlLibtorrentErrorCodeInvalidTorrentFile = 3,
    ShatlLibtorrentErrorCodeDuplicateTorrent = 4,
    ShatlLibtorrentErrorCodeMetadataTimeout = 5,
    ShatlLibtorrentErrorCodeTorrentNotFound = 6,
    ShatlLibtorrentErrorCodeEngineFailure = 7,
    ShatlLibtorrentErrorCodeDraftPreparationLost = 8,
    ShatlLibtorrentErrorCodePreviousInstanceClosing = 9,
    ShatlLibtorrentErrorCodeArchiveIdentityMismatch = 10,
    ShatlLibtorrentErrorCodeFirstFolderUnconfirmed = 11,
    ShatlLibtorrentErrorCodeFirstFolderUnavailable = 12,
};

static lt::status_flags_t LTMinimalStatusQueryFlags();
static LTTorrentRuntimeStatus LTRuntimeStatusFromTorrentStatus(lt::torrent_status const& status);

static std::string LTToStdString(NSString *value) {
    return value == nil ? std::string() : std::string(value.UTF8String);
}

static NSString *LTToNSString(std::string const& value) {
    return [[NSString alloc] initWithBytes:value.data()
                                    length:value.size()
                                  encoding:NSUTF8StringEncoding] ?: @"";
}

template<typename Hash>
static NSString *LTHexHash(Hash const& hash) {
    return LTToNSString(lt::aux::to_hex({hash.data(), int(hash.size())}));
}

static NSString *LTInfoHashString(lt::info_hash_t const& hashes) {
    return LTHexHash(hashes.get_best());
}

static NSString *LTPartfileName(lt::info_hash_t const& hashes) {
    return [NSString stringWithFormat:@".%@.parts", LTInfoHashString(hashes)];
}

static LTArchiveIdentity *LTFullArchiveIdentity(lt::info_hash_t const& hashes) {
    return [[LTArchiveIdentity alloc] initWithV1:hashes.has_v1() ? LTHexHash(hashes.v1) : nil
                                             v2:hashes.has_v2() ? LTHexHash(hashes.v2) : nil];
}

static bool LTCheckpointMatchesArchive(lt::info_hash_t const& saved, lt::info_hash_t const& archive) {
    return (saved.has_v1() || saved.has_v2())
        && (!saved.has_v1() || saved.v1 == archive.v1)
        && (!saved.has_v2() || saved.v2 == archive.v2);
}

static std::optional<lt::add_torrent_params> LTReadCheckpoint(NSURL *url, lt::error_code& ec) {
    std::ifstream input(LTToStdString(url.path), std::ios::binary);
    if (!input.good()) { return std::nullopt; }
    std::vector<char> data((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    return lt::read_resume_data(data, ec);
}

static NSError *LTMakeError(ShatlLibtorrentErrorCode code, NSString *message) {
    return [NSError errorWithDomain:ShatlLibtorrentErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// Names the torrent already in the session, when its name is known, so the
/// add window can say which one it is, and gives its info hash, so the window
/// can show that download in the list.
static NSString * const ShatlLibtorrentTorrentNameKey = @"mamontov.design.shatl.libtorrent.torrent-name";
static NSString * const ShatlLibtorrentInfoHashKey = @"mamontov.design.shatl.libtorrent.info-hash";

static NSError *LTMakeDuplicateError(std::string const& torrentName, lt::info_hash_t const& infoHashes) {
    NSMutableDictionary *userInfo = [@{NSLocalizedDescriptionKey: @"Такая загрузка уже есть."} mutableCopy];
    if (!torrentName.empty()) {
        userInfo[ShatlLibtorrentTorrentNameKey] = LTToNSString(torrentName);
    }
    userInfo[ShatlLibtorrentInfoHashKey] = LTInfoHashString(infoHashes);
    return [NSError errorWithDomain:ShatlLibtorrentErrorDomain
                               code:ShatlLibtorrentErrorCodeDuplicateTorrent
                           userInfo:userInfo];
}

static NSError *LTMakeErrorFromCode(ShatlLibtorrentErrorCode code, lt::error_code const& ec, NSString *fallback) {
    NSString *message = ec ? LTToNSString(ec.message()) : fallback;
    return LTMakeError(code, message);
}

/// Connections one torrent may hold: 120 in Orbit, as many as the profile
/// allows in Halo and Nova (-1). libtorrent has no session setting for it:
/// each torrent gets it as it is added and again on a switch of profile.
static int LTConnectionsPerTorrent(LTPerformanceProfile profile) {
    return profile == LTPerformanceProfileBalanced ? 120 : -1;
}

/// UPnP and NAT-PMP follow the user's preference, not the profile: see
/// `LTMakeSessionSettingsPack`.
static void LTApplyNetworkDiscoverySettings(lt::settings_pack& pack, bool enableLSD) {
    pack.set_bool(lt::settings_pack::enable_dht, true);
    pack.set_bool(lt::settings_pack::enable_lsd, enableLSD);
}

/// What a profile asks for. The session gets it only through
/// `LTMakeSessionSettingsPack`, which fits it into the open-file limit.
static lt::settings_pack LTMakePerformanceSettingsPack(LTPerformanceProfile profile) {
    switch (profile) {
    case LTPerformanceProfileEconomical: {
        lt::settings_pack pack = lt::min_memory_usage();
        pack.set_int(lt::settings_pack::connections_limit, 24);
        pack.set_int(lt::settings_pack::max_peerlist_size, 100);
        pack.set_int(lt::settings_pack::max_paused_peerlist_size, 20);
        pack.set_int(lt::settings_pack::download_rate_limit, 0);
        pack.set_int(lt::settings_pack::upload_rate_limit, 0);
        pack.set_int(lt::settings_pack::dht_upload_rate_limit, 2048);
        pack.set_int(lt::settings_pack::connection_speed, 3);
        pack.set_int(lt::settings_pack::torrent_connect_boost, 4);
        pack.set_int(lt::settings_pack::tick_interval, 1000);
        pack.set_int(lt::settings_pack::unchoke_slots_limit, 2);
        pack.set_int(lt::settings_pack::send_buffer_watermark, 16 * 1024);
        pack.set_int(lt::settings_pack::max_queued_disk_bytes, 256 * 1024);
        pack.set_int(lt::settings_pack::aio_threads, 1);
        pack.set_int(lt::settings_pack::hashing_threads, 1);
        pack.set_int(lt::settings_pack::checking_mem_usage, 2);
        // Set in every profile: a switch applies only what the new profile
        // names, and Orbit's TCP-first stayed on in Halo and Nova.
        pack.set_int(lt::settings_pack::mixed_mode_algorithm, lt::settings_pack::peer_proportional);
        LTApplyNetworkDiscoverySettings(pack, false);
        return pack;
    }
    case LTPerformanceProfileMaximum: {
        lt::settings_pack pack = lt::high_performance_seed();
        pack.set_int(lt::settings_pack::connections_limit, 5000);
        pack.set_int(lt::settings_pack::max_peerlist_size, 0);
        pack.set_int(lt::settings_pack::max_paused_peerlist_size, 0);
        pack.set_int(lt::settings_pack::download_rate_limit, 0);
        pack.set_int(lt::settings_pack::upload_rate_limit, 0);
        pack.set_int(lt::settings_pack::dht_upload_rate_limit, 0);
        pack.set_int(lt::settings_pack::send_buffer_watermark, 4 * 1024 * 1024);
        pack.set_int(lt::settings_pack::send_buffer_watermark_factor, 200);
        pack.set_int(lt::settings_pack::max_queued_disk_bytes, 64 * 1024 * 1024);
        pack.set_int(lt::settings_pack::connection_speed, 200);
        pack.set_int(lt::settings_pack::torrent_connect_boost, 100);
        pack.set_int(lt::settings_pack::file_pool_size, 400);
        pack.set_int(lt::settings_pack::aio_threads, 16);
        pack.set_int(lt::settings_pack::hashing_threads, 8);
        pack.set_int(lt::settings_pack::checking_mem_usage, 512);
        pack.set_int(lt::settings_pack::unchoke_slots_limit, -1);
        pack.set_int(lt::settings_pack::mixed_mode_algorithm, lt::settings_pack::peer_proportional);
        LTApplyNetworkDiscoverySettings(pack, true);
        return pack;
    }
    case LTPerformanceProfileBalanced:
    default: {
        lt::settings_pack pack;
        // Closer to qBittorrent (500 in all, 30 new a second; Transmission
        // 240 and 18): with dozens of downloads 1 000 connections and 100 new
        // ones a second kept the engine's network thread busy (the owner,
        // 2026-11-13). Each torrent also takes at most
        // `LTConnectionsPerTorrent`.
        pack.set_int(lt::settings_pack::connections_limit, 500);
        pack.set_int(lt::settings_pack::max_peerlist_size, 3000);
        pack.set_int(lt::settings_pack::max_paused_peerlist_size, 1000);
        pack.set_int(lt::settings_pack::download_rate_limit, 0);
        pack.set_int(lt::settings_pack::upload_rate_limit, 0);
        pack.set_int(lt::settings_pack::dht_upload_rate_limit, 16 * 1024);
        pack.set_int(lt::settings_pack::send_buffer_watermark, 1024 * 1024);
        pack.set_int(lt::settings_pack::send_buffer_watermark_factor, 150);
        pack.set_int(lt::settings_pack::max_queued_disk_bytes, 16 * 1024 * 1024);
        pack.set_int(lt::settings_pack::connection_speed, 50);
        // TCP goes first, as in qBittorrent: uTP yields to it by itself.
        // libtorrent's default holds TCP to its share so uTP is not starved,
        // and more of the traffic then goes over uTP, whose packets the
        // engine handles one by one; it took most of the engine's time with
        // 26 downloads (2026-11-12).
        pack.set_int(lt::settings_pack::mixed_mode_algorithm, lt::settings_pack::prefer_tcp);
        pack.set_int(lt::settings_pack::file_pool_size, 200);
        pack.set_int(lt::settings_pack::aio_threads, 8);
        pack.set_int(lt::settings_pack::hashing_threads, 4);
        pack.set_int(lt::settings_pack::checking_mem_usage, 256);
        LTApplyNetworkDiscoverySettings(pack, true);
        return pack;
    }
    }
}

/// apply_settings only changes explicitly supplied keys. Restore the defaults
/// for the other profiles' options without resetting unrelated session settings.
static void LTCompleteProfileSettings(lt::settings_pack& pack) {
    static std::set<int> const keys = [] {
        std::set<int> result;
        for (auto profile : {LTPerformanceProfileEconomical, LTPerformanceProfileBalanced, LTPerformanceProfileMaximum}) {
            LTMakePerformanceSettingsPack(profile).for_each([&](int key, auto const&) { result.insert(key); });
        }
        return result;
    }();
    // An unset settings_pack entry reads as its libtorrent default.
    for (int key : keys) {
        if (pack.has_val(key)) continue;
        switch (key & lt::settings_pack::type_mask) {
            case lt::settings_pack::int_type_base: pack.set_int(key, pack.get_int(key)); break;
            case lt::settings_pack::bool_type_base: pack.set_bool(key, pack.get_bool(key)); break;
            case lt::settings_pack::string_type_base: pack.set_str(key, pack.get_str(key)); break;
        }
    }
}

static NSString *LTMillisecondsString(std::chrono::steady_clock::time_point startedAt) {
    auto now = std::chrono::steady_clock::now();
    auto duration = std::chrono::duration_cast<std::chrono::milliseconds>(now - startedAt);
    return [NSString stringWithFormat:@"%lld", static_cast<long long>(duration.count())];
}

#if DEBUG
static NSString *LTDiagnosticsField(NSString *key, NSString *value) {
    NSString *escaped = [[value stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    NSCharacterSet *quoteTriggers = [NSCharacterSet characterSetWithCharactersInString:@" =\""];
    BOOL needsQuotes = [escaped rangeOfCharacterFromSet:quoteTriggers].location != NSNotFound;
    return needsQuotes
        ? [NSString stringWithFormat:@"%@=\"%@\"", key, escaped]
        : [NSString stringWithFormat:@"%@=%@", key, escaped];
}

/// The Swift switch that says whether a diagnostics log is on, looked up once:
/// the 1 Hz tick asks it for every torrent.
struct LTLoggingSwitch {
    Class bridgeClass = Nil;
    SEL selector = nullptr;
    BOOL (*isEnabled)(id, SEL) = nullptr;

    explicit LTLoggingSwitch(NSString *className) {
        bridgeClass = NSClassFromString(className);
        selector = NSSelectorFromString(@"loggingEnabled");
        if (bridgeClass != Nil && [bridgeClass respondsToSelector:selector]) {
            isEnabled = reinterpret_cast<BOOL (*)(id, SEL)>([bridgeClass methodForSelector:selector]);
        }
    }

    BOOL value() const {
        return isEnabled != nullptr && isEnabled(bridgeClass, selector);
    }
};

static BOOL LTDiagnosticsLoggingEnabled(void) {
    static LTLoggingSwitch const loggingSwitch(@"ShatlDiagnosticsBridge");
    return loggingSwitch.value();
}

static void LTDiagnosticsLog(NSString *category, NSString *level, NSString *message, BOOL flush) {
    if (!LTDiagnosticsLoggingEnabled()) {
        return;
    }

    Class bridgeClass = NSClassFromString(@"ShatlDiagnosticsBridge");
    SEL selector = NSSelectorFromString(@"logWithCategory:level:message:flush:");
    if (bridgeClass == Nil || ![bridgeClass respondsToSelector:selector]) {
        return;
    }

    void (*messageSend)(id, SEL, NSString *, NSString *, NSString *, BOOL) =
        reinterpret_cast<void (*)(id, SEL, NSString *, NSString *, NSString *, BOOL)>([bridgeClass methodForSelector:selector]);
    messageSend(bridgeClass, selector, category, level, message, flush);
}

static void LTDiagnosticsBridgeLog(NSString *phase,
                                   NSString *recordIdentifier,
                                   NSDictionary<NSString *, NSString *> * _Nullable extra,
                                   BOOL flush) {
    if (!LTDiagnosticsLoggingEnabled()) {
        return;
    }

    NSMutableArray<NSString *> *fields = [[NSMutableArray alloc] initWithObjects:
        LTDiagnosticsField(@"torrent", recordIdentifier),
        LTDiagnosticsField(@"phase", phase),
        nil];

    NSArray<NSString *> *sortedKeys = [[extra allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *key in sortedKeys) {
        NSString *value = extra[key];
        if (value == nil) {
            continue;
        }
        [fields addObject:LTDiagnosticsField(key, value)];
    }

    LTDiagnosticsLog(@"Bridge", @"DEBUG", [fields componentsJoinedByString:@" "], flush);
}

static BOOL LTSnapshotDiagnosticsLoggingEnabled(void) {
    static LTLoggingSwitch const loggingSwitch(@"ShatlSnapshotDiagnosticsBridge");
    return loggingSwitch.value();
}

static void LTSnapshotDiagnosticsLog(NSString *event,
                                     NSDictionary<NSString *, NSString *> *fields,
                                     BOOL flush) {
    if (!LTSnapshotDiagnosticsLoggingEnabled()) {
        return;
    }

    Class bridgeClass = NSClassFromString(@"ShatlSnapshotDiagnosticsBridge");
    SEL selector = NSSelectorFromString(@"logWithEvent:fields:flush:");
    if (bridgeClass == Nil || ![bridgeClass respondsToSelector:selector]) {
        return;
    }

    void (*messageSend)(id, SEL, NSString *, NSDictionary<NSString *, NSString *> *, BOOL) =
        reinterpret_cast<void (*)(id, SEL, NSString *, NSDictionary<NSString *, NSString *> *, BOOL)>([bridgeClass methodForSelector:selector]);
    messageSend(bridgeClass, selector, event, fields ?: @{}, flush);
}
#else
// Release builds carry no logging code. The switches are a constant NO, so
// the compiler drops every diagnostics branch with its strings, and these
// empty functions are never reached.
static constexpr BOOL LTDiagnosticsLoggingEnabled(void) {
    return NO;
}

static inline void LTDiagnosticsLog(NSString *, NSString *, NSString *, BOOL) {}

static inline void LTDiagnosticsBridgeLog(NSString *,
                                          NSString *,
                                          NSDictionary<NSString *, NSString *> * _Nullable,
                                          BOOL) {}

static constexpr BOOL LTSnapshotDiagnosticsLoggingEnabled(void) {
    return NO;
}

static inline void LTSnapshotDiagnosticsLog(NSString *, NSDictionary<NSString *, NSString *> *, BOOL) {}
#endif

// Every diagnostics call goes through these: the arguments, often dictionaries
// of formatted strings, are built only while the log is on. Diagnostics are
// always off in Release, and the 1 Hz tick logs for every torrent.
#define LT_BRIDGE_LOG(...) \
    do { \
        if (LTDiagnosticsLoggingEnabled()) { \
            LTDiagnosticsBridgeLog(__VA_ARGS__); \
        } \
    } while (0)
#define LT_SNAPSHOT_LOG(...) \
    do { \
        if (LTSnapshotDiagnosticsLoggingEnabled()) { \
            LTSnapshotDiagnosticsLog(__VA_ARGS__); \
        } \
    } while (0)

// Only diagnostic categories follow the Debug log. Pause receipts stay on.
#if DEBUG
#define LT_DIAGNOSTIC_ALERTS_ENABLED (self->_diagnosticAlertsEnabled)
#else
#define LT_DIAGNOSTIC_ALERTS_ENABLED NO
#endif

#if DEBUG
static NSString *LTStatusQueryFlagsDescription(void) {
    return @"query_name,query_torrent_file,query_accurate_download_counters";
}

static NSMutableDictionary<NSString *, NSString *> *LTSnapshotBaseFields(NSString *source,
                                                                         NSString *recordIdentifier,
                                                                         uint64_t tickID,
                                                                         NSUInteger handleIndex,
                                                                         NSString *phase) {
    NSMutableDictionary<NSString *, NSString *> *fields = [[NSMutableDictionary alloc] init];
    fields[@"source"] = source ?: @"unknown";
    fields[@"torrent"] = recordIdentifier ?: @"-";
    fields[@"tickID"] = [NSString stringWithFormat:@"%llu", static_cast<unsigned long long>(tickID)];
    fields[@"handleIndex"] = handleIndex == NSNotFound
        ? @"-"
        : [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(handleIndex)];
    fields[@"phase"] = phase ?: @"status";
    fields[@"queryFlags"] = LTStatusQueryFlagsDescription();
    return fields;
}
#endif

static lt::torrent_status LTStatusWithSnapshotDiagnostics(lt::torrent_handle const& handle,
                                                          NSString *source,
                                                          NSString *recordIdentifier,
                                                          uint64_t tickID,
                                                          NSUInteger handleIndex,
                                                          NSString *phase,
                                                          BOOL stopAfterDownloadPending) {
#if DEBUG
    if (!LTSnapshotDiagnosticsLoggingEnabled()) {
        return handle.status(LTMinimalStatusQueryFlags());
    }

    auto startedAt = std::chrono::steady_clock::now();
    lt::torrent_handle watchdogHandle = handle;
    std::shared_ptr<std::atomic_bool> completed = std::make_shared<std::atomic_bool>(false);
    NSMutableDictionary<NSString *, NSString *> *fields = LTSnapshotBaseFields(
        source,
        recordIdentifier,
        tickID,
        handleIndex,
        phase
    );
    fields[@"handleValid"] = handle.is_valid() ? @"1" : @"0";
    fields[@"stopAfterDownloadPending"] = stopAfterDownloadPending ? @"1" : @"0";
    LT_SNAPSHOT_LOG(@"snapshot.status.begin", fields, YES);

    auto logWatchdog = ^(NSString *event, NSString *thresholdMs) {
        if (completed->load()) {
            return;
        }

        NSMutableDictionary<NSString *, NSString *> *watchdogFields = LTSnapshotBaseFields(
            source,
            recordIdentifier,
            tickID,
            handleIndex,
            phase
        );
        watchdogFields[@"durationMs"] = LTMillisecondsString(startedAt);
        watchdogFields[@"thresholdMs"] = thresholdMs;
        watchdogFields[@"handleValid"] = watchdogHandle.is_valid() ? @"1" : @"0";
        watchdogFields[@"stopAfterDownloadPending"] = stopAfterDownloadPending ? @"1" : @"0";
        LT_SNAPSHOT_LOG(event, watchdogFields, YES);
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(500 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        logWatchdog(@"snapshot.status.slow", @"500");
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(2000 * NSEC_PER_MSEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        logWatchdog(@"snapshot.status.stalled", @"2000");
    });

    lt::torrent_status status = handle.status(LTMinimalStatusQueryFlags());
    completed->store(true);

    NSMutableDictionary<NSString *, NSString *> *endFields = LTSnapshotBaseFields(
        source,
        recordIdentifier,
        tickID,
        handleIndex,
        phase
    );
    endFields[@"durationMs"] = LTMillisecondsString(startedAt);
    endFields[@"runtimeStatus"] = [NSString stringWithFormat:@"%d", static_cast<int>(LTRuntimeStatusFromTorrentStatus(status))];
    endFields[@"state"] = [NSString stringWithFormat:@"%d", static_cast<int>(status.state)];
    endFields[@"progress"] = [NSString stringWithFormat:@"%.3f", status.progress];
    endFields[@"downloadRate"] = [NSString stringWithFormat:@"%lld", static_cast<long long>(status.download_rate)];
    endFields[@"uploadPayloadRate"] = [NSString stringWithFormat:@"%lld", static_cast<long long>(status.upload_payload_rate)];
    endFields[@"errc"] = status.errc ? LTToNSString(status.errc.message()) : @"none";
    LT_SNAPSHOT_LOG(@"snapshot.status.end", endFields, NO);

    return status;
#else
    return handle.status(LTMinimalStatusQueryFlags());
#endif
}

static lt::status_flags_t LTMinimalStatusQueryFlags() {
    return lt::torrent_handle::query_name
        | lt::torrent_handle::query_torrent_file
        | lt::torrent_handle::query_accurate_download_counters;
}

static bool LTFlagEnabled(lt::torrent_flags_t const flags, lt::torrent_flags_t const flag) {
    return (flags & flag) != lt::torrent_flags_t{};
}

static NSNumber * _Nullable LTBoxedIntIfPositive(int value) {
    return value > 0 ? @(value) : nil;
}

/// The connected peers that are still downloading. libtorrent's `num_peers`
/// counts every connection, seeds too, so a card that showed it beside the
/// seeds named the same seeds twice whenever only seeds were connected.
static int LTDownloadingPeerCount(lt::torrent_status const& status) {
    return std::max(0, status.num_peers - status.num_seeds);
}

// For a fresh v1 selection, local checking goes straight to finished if
// all wanted pieces are present. A later unselected piece must not arm it.
struct LTFirstV1Completion final : lt::torrent_plugin {
    bool downloading = false; // session thread only
    std::atomic<bool> completed{false};

    void on_state(lt::torrent_status::state_t state) override {
        if (state == lt::torrent_status::seeding) { return; }
        completed = downloading && state == lt::torrent_status::finished;
        downloading = state == lt::torrent_status::downloading;
    }

    bool on_resume() override {
        // Keep the result through auto-stop and clear it on actual resume.
        completed = false;
        return false;
    }
};

static std::shared_ptr<LTFirstV1Completion> LTObserveFirstV1(lt::add_torrent_params& params, bool usesResumeData) {
    if (usesResumeData || params.last_download != 0 || !params.ti->info_hashes().has_v1()
        || params.ti->info_hashes().has_v2()) { return {}; }
    auto result = std::make_shared<LTFirstV1Completion>();
    params.extensions.emplace_back([result](lt::torrent_handle const&, lt::client_data_t) { return result; });
    return result;
}

static bool LTHasUsefulDownloadPayload(lt::torrent_status const& status,
                                       LTTorrentRuntimeStatus runtimeStatus,
                                       bool heldForVerification,
                                       LTFirstV1Completion const *firstV1) {
    if (heldForVerification || !status.is_finished || status.total_wanted <= 0
        || status.total_wanted_done != status.total_wanted
        || (runtimeStatus != LTTorrentRuntimeStatusCompleted && runtimeStatus != LTTorrentRuntimeStatusSeeding)) {
        return false;
    }

    auto const payload = status.total_payload_download;
    auto const failed = status.total_failed_bytes;
    auto const redundant = status.total_redundant_bytes;
    if (firstV1) {
        // With no prior history, last_download first changes in we_have() outside file checking.
        // Failed bytes can include padding which was never received from a peer.
        return firstV1->completed.load() && failed >= 0 && redundant >= 0
            && payload > redundant && status.last_download != lt::time_point{};
    }
    // Subtract only after the bounds check. The sum of the deductions can overflow.
    return failed >= 0 && redundant >= 0 && payload > failed && payload - failed > redundant;
}

static std::optional<std::int64_t> LTSelectedRemainingBytes(lt::torrent_status const& status) {
    if (status.total_wanted_done < 0 || status.total_wanted < status.total_wanted_done) {
        return std::nullopt;
    }
    return status.total_wanted - status.total_wanted_done;
}

static std::optional<std::int64_t> LTETASeconds(std::optional<std::int64_t> remainingBytes, int downloadRate) {
    if (!remainingBytes || downloadRate <= 0 || *remainingBytes < downloadRate) {
        return std::nullopt;
    }
    return *remainingBytes / downloadRate;
}

/// A file error's POSIX code, which names the cause (a full disk, no write
/// access); zero for libtorrent's own errors, which the app shows as general.
static NSInteger LTPOSIXErrorCode(lt::error_code const& error) {
    if (!error) {
        return 0;
    }
    if (error.category() == boost::system::system_category()
        || error.category() == boost::system::generic_category()) {
        return error.value();
    }
    return 0;
}

static LTTorrentRuntimeStatus LTRuntimeStatusFromTorrentStatus(lt::torrent_status const& status) {
    if (status.errc) {
        return LTTorrentRuntimeStatusError;
    }

    if (status.state == lt::torrent_status::checking_files
        || status.state == lt::torrent_status::checking_resume_data) {
        return LTTorrentRuntimeStatusChecking;
    }

    if (LTFlagEnabled(status.flags, lt::torrent_flags::paused)) {
        return status.is_finished ? LTTorrentRuntimeStatusCompleted : LTTorrentRuntimeStatusStopped;
    }

    if (status.is_seeding || status.state == lt::torrent_status::seeding) {
        return LTTorrentRuntimeStatusSeeding;
    }

    // libtorrent can keep a partially selected multi-file torrent in `finished`
    // while it remains an active peer. Shatl treats this as seeding rather than
    // completed; otherwise the card appears sleeping and the toolbar attempts
    // lazy restoration over a live handle.
    if (status.is_finished || status.state == lt::torrent_status::finished) {
        return LTTorrentRuntimeStatusSeeding;
    }

    return LTTorrentRuntimeStatusDownloading;
}

// libtorrent keeps padding in its file index space, including in fastresume.
static NSArray<LTPreparedFile *> *LTFileEntries(lt::file_storage const& storage, bool includePadding) {
    NSMutableArray<LTPreparedFile *> *entries = [[NSMutableArray alloc] init];
    for (auto const file : storage.file_range()) {
        bool const padding = storage.pad_file_at(file);
        if (padding && !includePadding) { continue; }
        [entries addObject:[[LTPreparedFile alloc] initWithName:LTToNSString(storage.file_path(file))
                                                      sizeBytes:storage.file_size(file)
                                                      fileIndex:static_cast<int>(file)
                                                      isPadding:padding]];
    }
    return entries;
}

struct LTSelectionSizes {
    int totalFiles = 0;
    int selectedFiles = 0;
    std::int64_t totalBytes = 0;
    std::int64_t selectedBytes = 0;
};

static LTSelectionSizes LTApplyFileSelection(lt::add_torrent_params& params, lt::file_storage const& storage,
                                              NSArray<NSNumber *> *selectedIndices) {
    params.file_priorities.assign(storage.num_files(), lt::dont_download);
    for (NSNumber *number in selectedIndices) {
        NSInteger const index = number.integerValue;
        if (index >= 0 && index < storage.num_files()) { params.file_priorities[index] = lt::default_priority; }
    }

    LTSelectionSizes sizes;
    for (auto const file : storage.file_range()) {
        auto& priority = params.file_priorities[static_cast<int>(file)];
        if (storage.pad_file_at(file)) {
            // Older cards may list a padding index among their selected files.
            priority = lt::dont_download;
            continue;
        }
        auto const size = storage.file_size(file);
        ++sizes.totalFiles;
        sizes.totalBytes += size;
        if (priority != lt::dont_download) {
            ++sizes.selectedFiles;
            sizes.selectedBytes += size;
        }
    }
    return sizes;
}

static bool LTHasAllSelectedPieces(lt::add_torrent_params const& params, lt::file_storage const& files) {
    for (auto const file : files.file_range()) {
        auto const size = files.file_size(file);
        auto const index = static_cast<std::size_t>(file);
        auto const omittedPriority = LTFlagEnabled(params.flags, lt::torrent_flags::default_dont_download)
            ? lt::dont_download : lt::default_priority;
        auto const priority = index < params.file_priorities.size() ? params.file_priorities[index] : omittedPriority;
        if (size == 0 || files.pad_file_at(file) || priority == lt::dont_download) {
            continue;
        }
        // v1 selections can share a boundary piece with an unselected file.
        auto const first = files.map_file(file, 0, 1).piece;
        auto const last = files.map_file(file, size - 1, 1).piece;
        if (last >= params.have_pieces.end_index()) { return false; }
        for (auto piece = first; piece <= last; ++piece) {
            if (!params.have_pieces[piece]) { return false; }
        }
    }
    return true;
}

@interface LTArchiveIdentity ()
@property (nonatomic, readonly, nullable) NSString *legacyHash;
@property (nonatomic, readonly, nullable) NSUUID *checkpointID;
@end

static bool LTAbsoluteFolderPath(NSString *path) {
    auto const bytes = path.UTF8String;
    return bytes && bytes[0] == '/' && std::strlen(bytes) == [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}

// Swift checks ownership and pins the destination. Check the exact entry
// libtorrent will use, including the actual live handle's save path.
static bool LTPartfileTargetIsSafe(NSString *name, NSString *savePath,
                                   lt::info_hash_t const& hashes, std::string const& actual) {
    if (!LTAbsoluteFolderPath(savePath) || ![name isEqualToString:LTPartfileName(hashes)]
        || actual != LTToStdString(savePath.stringByStandardizingPath)) { return false; }
    struct stat chosen{}, directory{}, entry{};
    if (lstat(savePath.UTF8String, &chosen) != 0 || !S_ISDIR(chosen.st_mode)
        || lstat(actual.c_str(), &directory) != 0 || !S_ISDIR(directory.st_mode)
        || chosen.st_dev != directory.st_dev || chosen.st_ino != directory.st_ino) { return false; }
    auto const target = actual + "/" + LTToStdString(name);
    if (lstat(target.c_str(), &entry) != 0) { return errno == ENOENT; }
    return S_ISREG(entry.st_mode) && entry.st_nlink == 1 && entry.st_size > 0;
}

static BOOL LTRejectPartfile(NSError **error) {
    if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"partfile-unconfirmed"); }
    return NO;
}

@implementation LTFirstFolder {
    NSString *_chosen;
    NSString *_resolved;
    int _directory;
    dev_t _device;
    ino_t _inode;
}

- (instancetype)initWithChosenPath:(NSString *)chosenPath
                      resolvedPath:(NSString *)resolvedPath
                            device:(int32_t)device
                             inode:(uint64_t)inode {
    if ((self = [super init])) {
        _chosen = [chosenPath copy];
        _resolved = [resolvedPath copy];
        _device = device;
        _inode = inode;
        // An open failure leaves a rejecting proof. Never silently treat it as an older request.
        _directory = LTAbsoluteFolderPath(_resolved)
            ? open(_resolved.UTF8String, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1;
    }
    return self;
}

- (void)dealloc {
    if (_directory >= 0) close(_directory);
}

- (NSError *)failureForSavePath:(std::string const&)path {
    auto directory = [](char const *name, struct stat& info) {
        return stat(name, &info) == 0 && S_ISDIR(info.st_mode);
    };
    auto matches = [&](struct stat const& info) {
        return info.st_dev == _device && info.st_ino == _inode;
    };
    struct stat held{}, chosen{}, resolved{}, actual{};
    bool const pinned = _directory >= 0 && fstat(_directory, &held) == 0 && S_ISDIR(held.st_mode);
    bool const hasChosen = LTAbsoluteFolderPath(_chosen) && directory(_chosen.UTF8String, chosen);
    bool const hasResolved = LTAbsoluteFolderPath(_resolved) && directory(_resolved.UTF8String, resolved);
    bool const hasPath = !path.empty() && path.front() == '/' && path.find('\0') == std::string::npos
        && directory(path.c_str(), actual);
    if (pinned && matches(held) && hasChosen && matches(chosen) && hasResolved && matches(resolved)
        && hasPath && matches(actual)) return nil;

    if ((pinned && !matches(held)) || (hasChosen && !matches(chosen)) || (hasResolved && !matches(resolved))
        || (hasPath && !matches(actual)) || hasChosen != hasResolved || hasResolved != hasPath) {
        return LTMakeError(ShatlLibtorrentErrorCodeFirstFolderUnconfirmed, @"first-folder-unconfirmed");
    }
    return LTMakeError(ShatlLibtorrentErrorCodeFirstFolderUnavailable, @"first-folder-unavailable");
}
@end

@implementation LTArchiveIdentity

- (instancetype)initWithV1:(NSString *)v1 v2:(NSString *)v2 {
    if ((self = [super init])) {
        _v1 = [v1 copy];
        _v2 = [v2 copy];
    }
    return self;
}

- (instancetype)initWithLegacyHash:(NSString *)legacyHash {
    if ((self = [super init])) { _legacyHash = [legacyHash copy]; }
    return self;
}

- (instancetype)initWithCheckpointID:(NSUUID *)checkpointID {
    if ((self = [super init])) { _checkpointID = [checkpointID copy]; }
    return self;
}

@end

@implementation LTPreparedFile

- (instancetype)initWithName:(NSString *)name
                   sizeBytes:(long long)sizeBytes
                   fileIndex:(NSInteger)fileIndex
                   isPadding:(BOOL)isPadding {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _name = [name copy];
    _sizeBytes = sizeBytes;
    _fileIndex = fileIndex;
    _isPadding = isPadding;
    return self;
}

@end

@implementation LTPreparedDraft

- (instancetype)initWithOriginalName:(NSString *)originalName
                            infoHash:(NSString *)infoHash
                     archiveIdentity:(LTArchiveIdentity *)archiveIdentity
                   suggestedSavePath:(NSString *)suggestedSavePath
                               files:(NSArray<LTPreparedFile *> *)files
                         reviewState:(LTTorrentDraftState)reviewState
                      invalidMessage:(NSString *)invalidMessage {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _originalName = [originalName copy];
    _infoHash = [infoHash copy];
    _archiveIdentity = archiveIdentity;
    _suggestedSavePath = [suggestedSavePath copy];
    _files = [files copy];
    _reviewState = reviewState;
    _invalidMessage = [invalidMessage copy];
    return self;
}

@end

@implementation LTAddedTorrent

- (instancetype)initWithRecordIdentifier:(NSString *)recordIdentifier
                       attemptIdentifier:(NSString *)attemptIdentifier
                                infoHash:(NSString *)infoHash
                         archiveIdentity:(LTArchiveIdentity *)archiveIdentity
                            originalName:(NSString *)originalName
                              totalBytes:(long long)totalBytes
                           selectedBytes:(long long)selectedBytes
                       selectedFileCount:(NSInteger)selectedFileCount
                          totalFileCount:(NSInteger)totalFileCount {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _recordIdentifier = [recordIdentifier copy];
    _attemptIdentifier = [attemptIdentifier copy];
    _infoHash = [infoHash copy];
    _archiveIdentity = archiveIdentity;
    _originalName = [originalName copy];
    _totalBytes = totalBytes;
    _selectedBytes = selectedBytes;
    _selectedFileCount = selectedFileCount;
    _totalFileCount = totalFileCount;
    return self;
}

@end

@interface LTTorrentSnapshot ()
@property (nonatomic, readwrite) BOOL hasUsefulDownloadPayload;
@property (nonatomic, readwrite) BOOL verifiedRestoreReady;
@end

@implementation LTTorrentSnapshot

- (instancetype)initWithRecordIdentifier:(NSString *)recordIdentifier
                                  status:(LTTorrentRuntimeStatus)status
                                progress:(double)progress
              downloadSpeedBytesPerSecond:(long long)downloadSpeedBytesPerSecond
                uploadSpeedBytesPerSecond:(long long)uploadSpeedBytesPerSecond
                     downloadPayloadBytes:(long long)downloadPayloadBytes
            downloadPayloadBytesPerSecond:(long long)downloadPayloadBytesPerSecond
                    selectedRemainingBytes:(long long)selectedRemainingBytes
                             trackerSeeds:(NSInteger)trackerSeeds
                          trackerLeechers:(NSInteger)trackerLeechers
                               etaSeconds:(NSNumber *)etaSeconds
                                    seeds:(NSNumber *)seeds
                                    peers:(NSNumber *)peers
                            uploadedBytes:(long long)uploadedBytes
                               totalBytes:(long long)totalBytes
                            selectedBytes:(long long)selectedBytes
                             errorMessage:(NSString *)errorMessage
                                errorCode:(NSInteger)errorCode
                         resumeDataStatus:(NSString *)resumeDataStatus {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _recordIdentifier = [recordIdentifier copy];
    _status = status;
    _progress = progress;
    _downloadSpeedBytesPerSecond = downloadSpeedBytesPerSecond;
    _uploadSpeedBytesPerSecond = uploadSpeedBytesPerSecond;
    _downloadPayloadBytes = downloadPayloadBytes;
    _downloadPayloadBytesPerSecond = downloadPayloadBytesPerSecond;
    _selectedRemainingBytes = selectedRemainingBytes;
    _trackerSeeds = trackerSeeds;
    _trackerLeechers = trackerLeechers;
    _etaSeconds = etaSeconds;
    _seeds = seeds;
    _peers = peers;
    _uploadedBytes = uploadedBytes;
    _totalBytes = totalBytes;
    _selectedBytes = selectedBytes;
    _errorMessage = [errorMessage copy];
    _errorCode = errorCode;
    _resumeDataStatus = [resumeDataStatus copy];
    return self;
}

@end

@implementation LTResumeCheckpoint

- (instancetype)initWithRecordIdentifier:(NSString *)recordIdentifier
                                  status:(NSString *)status
                            errorMessage:(NSString *)errorMessage {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _recordIdentifier = [recordIdentifier copy];
    _status = [status copy];
    _errorMessage = [errorMessage copy];
    return self;
}

@end

@implementation LTResourceBudget

- (instancetype)initWithInitialOpenFileLimit:(NSInteger)initialOpenFileLimit
                               openFileLimit:(NSInteger)openFileLimit
                   requestedConnectionsLimit:(NSInteger)requestedConnectionsLimit
                       requestedFilePoolSize:(NSInteger)requestedFilePoolSize
                            connectionsLimit:(NSInteger)connectionsLimit
                                filePoolSize:(NSInteger)filePoolSize {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _initialOpenFileLimit = initialOpenFileLimit;
    _openFileLimit = openFileLimit;
    _requestedConnectionsLimit = requestedConnectionsLimit;
    _requestedFilePoolSize = requestedFilePoolSize;
    _connectionsLimit = connectionsLimit;
    _filePoolSize = filePoolSize;
    return self;
}

@end

@implementation LTPortMappingStatus

- (instancetype)initWithState:(LTPortMappingState)state
                 externalPort:(NSInteger)externalPort
               waitingSeconds:(NSTimeInterval)waitingSeconds
                    transport:(NSString *)transport
                 errorMessage:(NSString *)errorMessage {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _state = state;
    _externalPort = externalPort;
    _waitingSeconds = waitingSeconds;
    _transport = [transport copy];
    _errorMessage = [errorMessage copy];
    return self;
}

@end

#if DEBUG
@implementation LTTrackerScrapeAnswer

- (instancetype)initWithTracker:(NSString *)tracker
                   milliseconds:(double)milliseconds
                          seeds:(NSInteger)seeds
                       leechers:(NSInteger)leechers
                   errorMessage:(NSString *)errorMessage {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _tracker = [tracker copy];
    _milliseconds = milliseconds;
    _seeds = seeds;
    _leechers = leechers;
    _errorMessage = [errorMessage copy];
    return self;
}

@end

@implementation LTTrackerScrape

- (instancetype)initWithTrackerCount:(NSInteger)trackerCount
                 elapsedMilliseconds:(double)elapsedMilliseconds
                             answers:(NSArray<LTTrackerScrapeAnswer *> *)answers {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _trackerCount = trackerCount;
    _elapsedMilliseconds = elapsedMilliseconds;
    _answers = [answers copy];
    return self;
}

@end

/// A torrent's trackers asked for seeds and leechers, and their answers.
struct LTTrackerScrapeProbe {
    struct Answer {
        std::string tracker;
        double milliseconds = 0;
        int seeds = -1;
        int leechers = -1;
        std::string error;
    };

    std::chrono::steady_clock::time_point startedAt;
    int trackerCount = 0;
    std::vector<Answer> answers;
};
#endif

/// The soft open-file limit, capped like libtorrent's own `max_open_files()`.
static int LTCurrentOpenFileLimit() {
    int const unlimited = 10000000;
    struct rlimit limit {};
    if (getrlimit(RLIMIT_NOFILE, &limit) != 0) {
        return 1024;
    }
    return limit.rlim_cur >= static_cast<rlim_t>(unlimited) ? unlimited : static_cast<int>(limit.rlim_cur);
}

/// launchd starts processes with a soft limit of 256 open files, and AppKit
/// raises it to 2560 for an app opened from Finder or the Dock. A busy Nova
/// session needs more. Apple's setrlimit(2) asks for at most `OPEN_MAX`
/// (10 240); the hard limit and `kern.maxfilesperproc` may be lower.
static void LTRaiseOpenFileLimit() {
    struct rlimit limit {};
    if (getrlimit(RLIMIT_NOFILE, &limit) != 0) {
        return;
    }

    rlim_t target = std::min<rlim_t>(OPEN_MAX, limit.rlim_max);
    int perProcessLimit = 0;
    std::size_t size = sizeof(perProcessLimit);
    if (sysctlbyname("kern.maxfilesperproc", &perProcessLimit, &size, nullptr, 0) == 0 && perProcessLimit > 0) {
        target = std::min<rlim_t>(target, static_cast<rlim_t>(perProcessLimit));
    }
    // Never lower a limit that is already higher, e.g. after a launch from Terminal.
    if (limit.rlim_cur >= target) {
        return;
    }

    limit.rlim_cur = target;
    // On failure the budget fits the session into the limit it has.
    setrlimit(RLIMIT_NOFILE, &limit);
}

/// Descriptors kept outside peer connections and the file pool: Shatl itself,
/// the three sockets libtorrent opens per local address (75 on a Mac with VPN
/// interfaces), up to 50 concurrent tracker announces and short writes such as
/// `session.json`.
static int LTReservedDescriptorCount(int openFileLimit) {
    return std::clamp(openFileLimit / 4, 160, 1024);
}

struct LTDescriptorBudget {
    int connectionsLimit;
    int filePoolSize;
};

/// Under the raised limit every profile keeps its values; a smaller limit cuts
/// them, with libtorrent's own split of 80% to connections and 20% to files.
static LTDescriptorBudget LTFitProfileIntoOpenFileLimit(lt::settings_pack const& profilePack, int openFileLimit) {
    int const available = std::max(0, openFileLimit - LTReservedDescriptorCount(openFileLimit));
    int const filePoolSize = std::min(
        profilePack.get_int(lt::settings_pack::file_pool_size),
        std::max(4, available / 5)
    );
    int const connectionsLimit = std::min(
        profilePack.get_int(lt::settings_pack::connections_limit),
        std::max(10, available - filePoolSize)
    );
    return {connectionsLimit, filePoolSize};
}

/// Every profile needs pause receipts, even with all logging switched off.
/// Router answers follow port forwarding. Debug also takes tracker replies
/// for its tracker probe and connection events for the diagnostic log.
static int LTSessionAlertMask(BOOL diagnostics, BOOL portForwarding) {
    lt::alert_category_t mask = lt::alert_category::error | lt::alert_category::status;
    if (portForwarding) {
        mask |= lt::alert_category::port_mapping;
    }
#if DEBUG
    mask |= lt::alert_category::tracker;
    if (diagnostics) {
        mask |= lt::alert_category::connect;
    }
#else
    (void)diagnostics;
#endif
    return static_cast<int>(static_cast<std::uint32_t>(mask));
}

// Both mapper settings default to one hour in libtorrent 2.0.14. Its alerts
// omit the granted lifetime. A confirmation is shown at most for the lease
// we requested, and a refusal invalidates it immediately.
static constexpr int LTRequestedPortLeaseSeconds = 3600;

/// The only settings the session gets, at boot and on every profile switch.
/// libtorrent caps connections to the limit only when the session is created,
/// and never caps the file pool. Port forwarding and the alert mask
/// are controlled independently of the performance profile.
static lt::settings_pack LTMakeSessionSettingsPack(LTPerformanceProfile profile,
                                                   int openFileLimit,
                                                   BOOL portForwarding,
                                                   BOOL diagnostics) {
    lt::settings_pack pack = LTMakePerformanceSettingsPack(profile);
    LTCompleteProfileSettings(pack);
    LTDescriptorBudget const budget = LTFitProfileIntoOpenFileLimit(pack, openFileLimit);
    pack.set_int(lt::settings_pack::connections_limit, budget.connectionsLimit);
    pack.set_int(lt::settings_pack::file_pool_size, budget.filePoolSize);
    pack.set_int(lt::settings_pack::upnp_lease_duration, LTRequestedPortLeaseSeconds);
    pack.set_int(lt::settings_pack::natpmp_lease_duration, LTRequestedPortLeaseSeconds);
    pack.set_bool(lt::settings_pack::enable_upnp, portForwarding);
    pack.set_bool(lt::settings_pack::enable_natpmp, portForwarding);
    pack.set_int(lt::settings_pack::alert_mask, LTSessionAlertMask(diagnostics, portForwarding));
    // Payload goes to disk through write calls, not the memory map. When
    // the disk fills, macOS drops what was written into a mapping without a
    // word: the download finished with almost all of its data missing,
    // checked against pages still in memory. A write call is refused with
    // ENOSPC, and the download stops with its cause. A torrent's storage
    // reads this when the torrent is added.
    pack.set_int(lt::settings_pack::disk_write_mode, lt::settings_pack::always_pwrite);
    return pack;
}

// Only archive metadata belongs to the draft. Transfer flags, peers and
// checkpoints of the temporary metadata fetch belong to its handle.
struct LTPreparedTorrent {
    lt::add_torrent_params metadata;
    NSData *originalFile = nil;
    std::vector<lt::tcp::endpoint> directPeers;
};

/// A temporary upload-mode torrent that exists only to receive magnet metadata.
struct LTMagnetMetadataFetch {
    lt::torrent_handle handle;
    lt::info_hash_t infoHashes;
    lt::add_torrent_params archiveMetadata;
    std::vector<lt::tcp::endpoint> directPeers;
    std::string draftIdentifier;
    std::string suggestedSavePath;
    // Set when a record or a newer add took the same torrent: the temporary
    // torrent is already gone and the next poll reports a duplicate.
    bool isSuperseded = false;
};

/// A hash and a single tracker, separate from all record handles. It never
/// acquires metadata or opens payload storage. A real start can supersede it.
struct LTQueueTrackerHint {
    lt::torrent_handle handle;
    lt::info_hash_t hashes;
    std::string host;
    bool replied = false;
    int seeds = -1;
    int leechers = -1;
};

static bool LTInfoHashesOverlap(lt::info_hash_t const& lhs, lt::info_hash_t const& rhs) {
    return (lhs.has_v1() && rhs.has_v1() && lhs.v1 == rhs.v1)
        || (lhs.has_v2() && rhs.has_v2() && lhs.v2 == rhs.v2);
}

static NSString *LTPortMappingTransportName(lt::portmap_transport transport) {
    return transport == lt::portmap_transport::upnp ? @"UPnP" : @"NAT-PMP";
}

static NSTimeInterval LTPortMappingTime(lt::time_point instant = lt::clock_type::now()) {
    return std::chrono::duration<double>(instant.time_since_epoch()).count();
}

struct LTConfirmedPort {
    NSInteger port;
    bool tcp;
    NSTimeInterval expires;
};

@implementation LTPortMappingTable {
    // Each local mapper reuses indices independently. Its error alert has
    // the index, transport and local address but no TCP/UDP field.
    std::map<std::tuple<std::string, std::string, NSInteger>, LTConfirmedPort> _confirmed;
    NSTimeInterval _startTime;
    NSString *_lastError;
    NSString *_lastErrorTransport;
}

- (instancetype)initWithStartTime:(NSTimeInterval)startTime {
    if ((self = [super init])) {
        _startTime = startTime;
    }
    return self;
}

- (void)recordMapping:(NSInteger)mapping atAddress:(NSString *)address transport:(NSString *)transport
                  tcp:(BOOL)tcp externalPort:(NSInteger)port error:(NSString *)error atTime:(NSTimeInterval)time {
    if (time < _startTime) { return; } // Queued before the network changed.
    auto key = std::make_tuple(LTToStdString(address), LTToStdString(transport), mapping);
    if (error || port <= 0) {
        _confirmed.erase(key);
        if (error) {
            _lastError = [error copy];
            _lastErrorTransport = [transport copy];
        }
        return;
    }
    _confirmed[key] = {port, bool(tcp), time + LTRequestedPortLeaseSeconds};
    _needsNewCheck = NO;
}

- (LTPortMappingStatus *)statusAtTime:(NSTimeInterval)time {
    auto const expired = std::erase_if(_confirmed, [time](auto const& item) {
        return item.second.expires <= time;
    });
    if (!_confirmed.empty()) {
        // Prefer the TCP port when both protocols are confirmed.
        auto it = std::find_if(_confirmed.begin(), _confirmed.end(), [](auto const& item) { return item.second.tcp; });
        if (it == _confirmed.end()) { it = _confirmed.begin(); }
        return [[LTPortMappingStatus alloc] initWithState:LTPortMappingStateMapped externalPort:it->second.port
            waitingSeconds:-1 transport:LTToNSString(std::get<1>(it->first)) errorMessage:nil];
    }
    if (expired) { _needsNewCheck = YES; }
    return [[LTPortMappingStatus alloc] initWithState:LTPortMappingStateSearching externalPort:0
        waitingSeconds:time - _startTime transport:_lastErrorTransport errorMessage:_lastError];
}
@end

#if DEBUG
/// A tracker URL reduced to its scheme and host: private trackers keep the
/// user's passkey in the path or the query, and the log must not carry it.
static NSString *LTRedactedTrackerURL(char const *url) {
    std::string const value = url != nullptr ? url : "";
    auto const schemeEnd = value.find("://");
    if (schemeEnd == std::string::npos) {
        return @"unknown";
    }
    auto const authorityStart = schemeEnd + 3;
    auto authorityEnd = value.find_first_of("/?#", authorityStart);
    if (authorityEnd == std::string::npos) {
        authorityEnd = value.size();
    }
    std::string authority = value.substr(authorityStart, authorityEnd - authorityStart);
    auto const credentialsEnd = authority.rfind('@');
    if (credentialsEnd != std::string::npos) {
        authority.erase(0, credentialsEnd + 1);
    }
    return LTToNSString(value.substr(0, authorityStart) + authority);
}

static NSString *LTTrackerEventName(lt::event_t event) {
    switch (event) {
    case lt::event_t::completed: return @"completed";
    case lt::event_t::started: return @"started";
    case lt::event_t::stopped: return @"stopped";
    case lt::event_t::paused: return @"paused";
    case lt::event_t::none: return @"none";
    }
    return @"unknown";
}
#endif

/// Compares a libtorrent address with one from the interface list. A missing
/// IPv6 scope matches any: link-local addresses differ only by scope, which
/// one side may leave out.
static bool LTSameLocalAddress(lt::address const& lhs, lt::address const& rhs) {
    if (lhs.is_v4() && rhs.is_v4()) {
        return lhs.to_v4() == rhs.to_v4();
    }
    if (lhs.is_v6() && rhs.is_v6()) {
        auto const left = lhs.to_v6();
        auto const right = rhs.to_v6();
        return left.to_bytes() == right.to_bytes()
            && (left.scope_id() == 0 || right.scope_id() == 0 || left.scope_id() == right.scope_id());
    }
    return false;
}

/// Names the interface of a local address, such as en0 or utun7: it tells
/// Wi-Fi from a VPN without writing the address itself to the log. Reads the
/// interfaces once per batch of alerts.
class LTInterfaceNames {
public:
    NSString *labelFor(lt::address const& address) {
        NSString *family = address.is_v4() ? @"v4" : @"v6";
        if (address.is_unspecified()) {
            return [@"any/" stringByAppendingString:family];
        }
        load();
        for (auto const& entry : _entries) {
            if (LTSameLocalAddress(entry.first, address)) {
                return [NSString stringWithFormat:@"%@/%@", LTToNSString(entry.second), family];
            }
        }
        return [@"unknown/" stringByAppendingString:family];
    }

private:
    void load() {
        if (_isLoaded) {
            return;
        }
        _isLoaded = true;
        struct ifaddrs *interfaces = nullptr;
        if (getifaddrs(&interfaces) != 0) {
            return;
        }
        for (struct ifaddrs *entry = interfaces; entry != nullptr; entry = entry->ifa_next) {
            if (entry->ifa_addr == nullptr || entry->ifa_name == nullptr) {
                continue;
            }
            if (entry->ifa_addr->sa_family == AF_INET) {
                auto const *ipv4 = reinterpret_cast<sockaddr_in const *>(entry->ifa_addr);
                _entries.emplace_back(lt::address_v4(ntohl(ipv4->sin_addr.s_addr)), entry->ifa_name);
            } else if (entry->ifa_addr->sa_family == AF_INET6) {
                auto const *ipv6 = reinterpret_cast<sockaddr_in6 const *>(entry->ifa_addr);
                lt::address_v6::bytes_type bytes;
                std::memcpy(bytes.data(), ipv6->sin6_addr.s6_addr, bytes.size());
                auto scope = static_cast<boost::asio::ip::scope_id_type>(ipv6->sin6_scope_id);
                // The kernel may keep the scope of a link-local address inside
                // its second 16-bit group; the real address has zeros there.
                if (IN6_IS_ADDR_LINKLOCAL(&ipv6->sin6_addr)) {
                    if (scope == 0) {
                        scope = static_cast<boost::asio::ip::scope_id_type>((bytes[2] << 8) | bytes[3]);
                    }
                    bytes[2] = 0;
                    bytes[3] = 0;
                }
                _entries.emplace_back(lt::address_v6(bytes, scope), entry->ifa_name);
            }
        }
        freeifaddrs(interfaces);
    }

    bool _isLoaded = false;
    std::vector<std::pair<lt::address, std::string>> _entries;
};

#if DEBUG
/// What the swarm of a torrent looks like to the engine; logged when it changes.
struct LTSwarmSample {
    int state = -1;
    bool paused = false;
    int seeds = 0;
    int peers = 0;
    int connections = 0;
    int knownSeeds = 0;
    int knownPeers = 0;
    int candidates = 0;
    int trackerSeeds = -1;
    int trackerPeers = -1;
    bool announcing = false;

    bool operator==(LTSwarmSample const&) const = default;
};

/// Peer connections of one torrent since the last diagnostics window, by
/// direction and transport: behind a provider's NAT incoming TCP never
/// arrives, while uTP can come through the UDP mapping of the listen port.
struct LTPeerEventCounts {
    int connectedOutTCP = 0;
    int connectedOutUTP = 0;
    int connectedInTCP = 0;
    int connectedInUTP = 0;
    std::map<std::string, int> disconnectReasons;
};

static bool LTIsUTPSocket(lt::socket_type_t type) {
    return type == lt::socket_type_t::utp || type == lt::socket_type_t::utp_ssl;
}
#endif

// All access is serialized by LibtorrentEngine. A cancelled request still
// owns its reply, which must not satisfy a newer quit or detach checkpoint.
struct LTCompletionCheckpoint {
    enum Phase { ready, requested, discardReply, saved };
    std::string recordID;
    Phase phase = ready;
    std::chrono::steady_clock::time_point nextAttempt{};
    int retrySeconds = 1;
    bool forPause = false;
};

// libtorrent sends one receipt per actual pause, with no command ID.
// A native stop_when_ready receipt can precede the user's decision. Keep
// delivering that verification until the actor explicitly parks the handle.
struct LTPauseCycle {
    bool requested = false;
    bool confirmed = false;
    bool needsCheckpoint = false;
    LTTorrentSnapshot *finalSnapshot = nil;
    lt::time_point resumedAt{};
};

// The engine actor registers every payload attachment before returning it.
// A missed close survives the ordinary closing-handle pruning and reattach.
struct LTWriterReceipt {
    std::string recordID;
    lt::info_hash_t hashes;
    bool requested = false;
    bool removed = false;
};

// The deletion receipt can arrive on either side of the writer's close.
struct LTPartfileRequest {
    std::string token;
    std::string recordID;
    lt::info_hash_t hashes;
};

@interface LibtorrentSessionBridge () {
    NSURL *_resumeDataDirectoryURL;
    std::unique_ptr<lt::session> _session;
    std::map<std::string, lt::torrent_handle> _handlesByRecordID;
    // Keep the same record order as the owner map without walking parked
    // attachments on every tick. A held verification is still being polled.
    std::set<std::string> _polledRecordIDs;
    std::set<lt::torrent_handle> _restoresAwaitingDecision;
    std::map<lt::torrent_handle, LTPauseCycle> _pauseCycles;
    std::set<lt::torrent_handle> _timedOutCheckpoints;
    std::map<lt::torrent_handle, std::shared_ptr<LTFirstV1Completion>> _firstV1Completions;
    // torrent_handle is weak. The last disk job may outlive remove_torrent().
    std::map<std::string, lt::torrent_handle> _closingHandlesByRecordID;
    std::map<lt::torrent_handle, LTWriterReceipt> _payloadWriters;
    std::map<lt::torrent_handle, LTPartfileRequest> _pendingPartfiles;
    std::map<std::string, std::optional<bool>> _partfileResults;
#if DEBUG
    std::map<std::string, LTTrackerScrapeProbe> _trackerScrapesByRecordID;
#endif
    std::unordered_map<std::string, LTMagnetMetadataFetch> _magnetMetadataFetchesByToken;
    std::map<std::string, LTQueueTrackerHint> _queueTrackerHints;
    std::map<std::string, std::chrono::steady_clock::time_point> _queueTrackerCooldowns;
    // Metadata of prepared drafts, kept until Swift releases the draft after
    // closing Review or finishing the add. Each draft owns its entry, so a
    // Review and an add of the same source never drop each other's metadata.
    std::unordered_map<std::string, LTPreparedTorrent> _preparedTorrentsByDraftID;
    std::unordered_map<std::string, bool> _stopAfterDownloadByRecordID;
    std::unordered_map<std::string, NSInteger> _lastSnapshotStatusByRecordID;
    std::map<lt::torrent_handle, LTCompletionCheckpoint> _completionCheckpoints;
#if DEBUG
    std::unordered_map<std::string, LTSwarmSample> _lastSwarmByRecordID;
#endif
    // The last file error libtorrent reported for a download, and the write
    // error that stopped one: see `stopDownloadRefusedByDiskIfNeeded`.
    std::unordered_map<std::string, lt::error_code> _lastFileErrorByRecordID;
    std::unordered_map<std::string, lt::error_code> _writeErrorStopByRecordID;
#if DEBUG
    std::unordered_map<std::string, LTPeerEventCounts> _peerEventsByRecordID;
    std::chrono::steady_clock::time_point _peerEventsWindowStartedAt;
    BOOL _diagnosticAlertsEnabled;
#endif
    BOOL _portForwardingEnabled;
    LTPortMappingTable *_portMapping;
    LTPerformanceProfile _performanceProfile;
    int _downloadRateLimit;
    int _uploadRateLimit;
    int _initialOpenFileLimit;
    BOOL _isShutDown;
    uint64_t _snapshotTickCounter;
}
@end

@implementation LibtorrentSessionBridge

- (instancetype)initWithResumeDataDirectoryURL:(NSURL *)resumeDataDirectoryURL {
    self = [super init];
    if (self != nil) {
        _resumeDataDirectoryURL = [resumeDataDirectoryURL copy];
        _performanceProfile = LTPerformanceProfileBalanced;
        _snapshotTickCounter = 0;
    }
    return self;
}

+ (BOOL)writeResumeData:(NSData *)data
              toFileURL:(NSURL *)fileURL
                  error:(NSError * _Nullable __autoreleasing *)error {
    NSError *writeError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:[fileURL URLByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&writeError]) {
        if (error != nullptr) {
            *error = writeError ?: LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Не удалось подготовить папку для fastresume-файла."
            );
        }
        return NO;
    }

    // An atomic write goes through a temporary file and a rename, so the
    // previous fast-resume file survives a failed or interrupted write.
    if (![data writeToURL:fileURL options:NSDataWritingAtomic error:&writeError]) {
        if (error != nullptr) {
            *error = writeError ?: LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Не удалось сохранить fastresume-файл."
            );
        }
        return NO;
    }

    return YES;
}

- (NSURL *)resumeDataFileURLForRecordIdentifier:(NSString *)recordIdentifier {
    NSString *fileName = [recordIdentifier stringByAppendingPathExtension:@"fastresume"];
    return [_resumeDataDirectoryURL URLByAppendingPathComponent:fileName isDirectory:NO];
}

- (BOOL)persistResumeDataFromParams:(lt::add_torrent_params const&)params
                forRecordIdentifier:(NSString *)recordIdentifier
                              error:(NSError * _Nullable __autoreleasing *)error {
    NSData *data = nil;
    try {
        std::vector<char> buffer = lt::write_resume_data_buf(params);
        data = [NSData dataWithBytes:buffer.data() length:buffer.size()];
    } catch (std::exception const& exception) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return NO;
    } catch (...) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"write_resume_data_buf-throw");
        }
        return NO;
    }

    return [LibtorrentSessionBridge writeResumeData:data
                                          toFileURL:[self resumeDataFileURLForRecordIdentifier:recordIdentifier]
                                              error:error];
}

- (LTResumeCheckpoint *)checkpointResultForRecordIdentifier:(NSString *)recordIdentifier
                                                     status:(NSString *)status
                                               errorMessage:(NSString *)errorMessage {
    return [[LTResumeCheckpoint alloc] initWithRecordIdentifier:recordIdentifier
                                                         status:status
                                                   errorMessage:errorMessage];
}

// All save replies for a handle share one untagged channel. A synchronous
// session read fences previous async submissions without waiting on disk.
// Drain before a batch, never between submissions to its pending table.
- (void)drainCheckpointReplyForHandle:(lt::torrent_handle const&)handle {
    auto const prior = _completionCheckpoints.find(handle);
    if (prior != _completionCheckpoints.end()
        && (prior->second.phase == LTCompletionCheckpoint::requested
            || prior->second.phase == LTCompletionCheckpoint::discardReply)) {
        try { (void)handle.flags(); } catch (...) { return; }
        [self drainAlerts];
    }
}

// A lost reply still owns its slot. A check interrupted by Stop has no
// authoritative piece map. In either case preserve the old file.
- (BOOL)canCheckpointHandle:(lt::torrent_handle const&)handle {
    auto const prior = _completionCheckpoints.find(handle);
    if (prior != _completionCheckpoints.end()
        && (prior->second.phase == LTCompletionCheckpoint::requested
            || prior->second.phase == LTCompletionCheckpoint::discardReply)) { return NO; }
    if (_timedOutCheckpoints.count(handle)) { return NO; }
    auto const pause = _pauseCycles.find(handle);
    if (pause == _pauseCycles.end() || !pause->second.requested) { return YES; }
    if (!pause->second.confirmed) { return NO; }
    if (auto const last = pause->second.finalSnapshot) {
        return last.status != LTTorrentRuntimeStatusChecking && last.status != LTTorrentRuntimeStatusError;
    }
    try {
        auto const status = handle.status(lt::status_flags_t{});
        return !status.errc && status.state != lt::torrent_status::checking_files
            && status.state != lt::torrent_status::checking_resume_data;
    } catch (...) {
        return NO;
    }
}

- (void)saveResumeDataForHandle:(lt::torrent_handle const&)handle
               recordIdentifier:(NSString *)recordIdentifier {
    if (_session && handle.is_valid()) {
        [self drainCheckpointReplyForHandle:handle];
        if (![self canCheckpointHandle:handle]) { return; }
    }
    auto const previous = _completionCheckpoints.find(handle);
    bool const completionWasUnsaved = previous != _completionCheckpoints.end()
        && previous->second.phase != LTCompletionCheckpoint::saved;
    [self cancelCompletionCheckpoint:handle];
    if (_session == nullptr || !handle.is_valid()) {
        LT_BRIDGE_LOG(
            @"resume.skip",
            recordIdentifier,
            @{ @"reason": @"invalid-session-or-handle" },
            YES
        );
        return;
    }

    auto startedAt = std::chrono::steady_clock::now();
    try {
        // A live request clears libtorrent's dirty flags before our atomic
        // write. Detach still needs fresh data if that request was superseded.
        handle.save_resume_data(completionWasUnsaved ? lt::resume_data_flags_t{} : lt::torrent_handle::only_if_modified);
        LT_BRIDGE_LOG(
            @"resume.requested",
            recordIdentifier,
            @{ @"resumeMode": completionWasUnsaved ? @"checkpoint" : @"only_if_modified" },
            YES
        );
    } catch (...) {
        LT_BRIDGE_LOG(
            @"resume.request.failed",
            recordIdentifier,
            @{ @"reason": @"save_resume_data-throw" },
            YES
        );
        return;
    }

    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (std::chrono::steady_clock::now() < deadline) {
        _session->wait_for_alert(std::chrono::milliseconds(100));

        std::vector<lt::alert *> alerts;
        _session->pop_alerts(&alerts);
        [self noteAlerts:alerts];

        for (lt::alert *alert : alerts) {
            if (auto *resumeAlert = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
                if (resumeAlert->handle != handle) {
                    continue;
                }

                // Detach still proceeds: the atomic write keeps the previous
                // fast-resume file, so a failure costs a recheck, not data.
                NSError *persistError = nil;
                if (![self persistResumeDataFromParams:resumeAlert->params
                                   forRecordIdentifier:recordIdentifier
                                                 error:&persistError]) {
                    LT_BRIDGE_LOG(
                        @"resume.persist.failed",
                        recordIdentifier,
                        @{
                            @"resumeWaitMs": LTMillisecondsString(startedAt),
                            @"reason": persistError.localizedDescription ?: @"unknown"
                        },
                        YES
                    );
                    return;
                }
                LT_BRIDGE_LOG(
                    @"resume.alert.received",
                    recordIdentifier,
                    @{ @"resumeWaitMs": LTMillisecondsString(startedAt) },
                    YES
                );
                return;
            }

            if (auto *failedAlert = lt::alert_cast<lt::save_resume_data_failed_alert>(alert)) {
                if (failedAlert->handle == handle) {
                    LT_BRIDGE_LOG(
                        @"resume.alert.failed",
                        recordIdentifier,
                        @{
                            @"resumeWaitMs": LTMillisecondsString(startedAt),
                            @"reason": LTToNSString(failedAlert->error.message())
                        },
                        YES
                    );
                    return;
                }
            }
        }
    }

    _timedOutCheckpoints.insert(handle);
    LT_BRIDGE_LOG(
        @"resume.timeout",
        recordIdentifier,
        @{ @"resumeWaitMs": LTMillisecondsString(startedAt) },
        YES
    );
}

- (BOOL)boot:(NSError * _Nullable __autoreleasing *)error {
    if (_session != nullptr) {
        return YES;
    }
    // Commands arriving while the app quits must not start a new session.
    if (_isShutDown) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeSessionNotBooted, @"Сессия libtorrent уже остановлена.");
        }
        return NO;
    }

    _initialOpenFileLimit = LTCurrentOpenFileLimit();
    LTRaiseOpenFileLimit();
    int const openFileLimit = LTCurrentOpenFileLimit();
#if DEBUG
    _diagnosticAlertsEnabled = LTDiagnosticsLoggingEnabled();
    _peerEventsWindowStartedAt = std::chrono::steady_clock::now();
#endif
    lt::settings_pack pack = LTMakeSessionSettingsPack(
        _performanceProfile,
        openFileLimit,
        _portForwardingEnabled,
        LT_DIAGNOSTIC_ALERTS_ENABLED
    );

    auto const mappingStart = LTPortMappingTime();
    try {
        pack.set_int(lt::settings_pack::download_rate_limit, _downloadRateLimit);
        pack.set_int(lt::settings_pack::upload_rate_limit, _uploadRateLimit);
        _session = std::make_unique<lt::session>(pack);
        // All peers, including LAN, share the session's bandwidth budget.
        // Install before any torrent or metadata transfer can make connections.
        lt::ip_filter classes;
        classes.add_rule(lt::make_address("0.0.0.0"), lt::make_address("255.255.255.255"), 1);
        classes.add_rule(lt::make_address("::"), lt::make_address("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), 1);
        _session->set_peer_class_filter(classes);
    } catch (std::exception const& exception) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return NO;
    }
    if (_portForwardingEnabled) {
        _portMapping = [[LTPortMappingTable alloc] initWithStartTime:mappingStart];
    }

    if (LTDiagnosticsLoggingEnabled()) {
        LTDiagnosticsLog(
            @"Bridge",
            @"INFO",
            [NSString stringWithFormat:@"phase=boot.open-file-limit initial=%d limit=%d connections=%d filePool=%d",
                _initialOpenFileLimit,
                openFileLimit,
                pack.get_int(lt::settings_pack::connections_limit),
                pack.get_int(lt::settings_pack::file_pool_size)],
            YES
        );
    }
    return YES;
}

- (void)shutdownWithTimeout:(NSTimeInterval)timeout {
    _isShutDown = YES;
    _preparedTorrentsByDraftID.clear();
    _completionCheckpoints.clear();
    if (_session == nullptr) {
        return;
    }

    // Trackers get a second to hear `stopped` instead of the default five.
    lt::settings_pack pack;
    pack.set_int(lt::settings_pack::stop_tracker_timeout, 1);
    _session->apply_settings(pack);

    // With the proxy alive the session's destructor does not wait; the
    // proxy's destructor waits for trackers, pending writes and sockets.
    lt::session_proxy proxy = _session->abort();
    _session.reset();
    _handlesByRecordID.clear();
    _polledRecordIDs.clear();
    _restoresAwaitingDecision.clear();
    _pauseCycles.clear();
    _timedOutCheckpoints.clear();
    _firstV1Completions.clear();
    _closingHandlesByRecordID.clear();
    _payloadWriters.clear();
    _pendingPartfiles.clear();
    _partfileResults.clear();
    _magnetMetadataFetchesByToken.clear();
    _queueTrackerHints.clear();
    _queueTrackerCooldowns.clear();
    _stopAfterDownloadByRecordID.clear();
    _lastSnapshotStatusByRecordID.clear();
    _lastFileErrorByRecordID.clear();
    _writeErrorStopByRecordID.clear();
#if DEBUG
    _lastSwarmByRecordID.clear();
    _peerEventsByRecordID.clear();
#endif

    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    // The thread that lets go of the proxy runs at the priority of the one
    // waiting for it below: a semaphore lends a waiter's priority to no
    // one, and on a busy Mac the quit could wait on a thread the system put
    // off (Xcode's Hang Risk).
    qos_class_t const waiterPriority = qos_class_self();
    std::thread([proxy = std::move(proxy), finished, waiterPriority]() mutable {
        if (waiterPriority != QOS_CLASS_UNSPECIFIED) {
            pthread_set_qos_class_self_np(waiterPriority, 0);
        }
        {
            lt::session_proxy lastReference = std::move(proxy);
        }
        dispatch_semaphore_signal(finished);
    }).detach();
    long const timedOut = dispatch_semaphore_wait(
        finished,
        dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(timeout * NSEC_PER_SEC))
    );
    if (LTDiagnosticsLoggingEnabled()) {
        LTDiagnosticsLog(
            @"Bridge",
            @"INFO",
            timedOut == 0 ? @"phase=shutdown.finished" : @"phase=shutdown.timed-out",
            YES
        );
    }
}

- (BOOL)applyPerformanceProfile:(LTPerformanceProfile)profile
                           error:(NSError * _Nullable __autoreleasing *)error {
    _performanceProfile = profile;

    if (_session == nullptr) {
        return YES;
    }

    try {
        auto pack = LTMakeSessionSettingsPack(
            profile,
            LTCurrentOpenFileLimit(),
            _portForwardingEnabled,
            LT_DIAGNOSTIC_ALERTS_ENABLED
        );
        pack.set_int(lt::settings_pack::download_rate_limit, _downloadRateLimit);
        pack.set_int(lt::settings_pack::upload_rate_limit, _uploadRateLimit);
        _session->apply_settings(pack);
        int const perTorrent = LTConnectionsPerTorrent(profile);
        for (lt::torrent_handle const& handle : _session->get_torrents()) {
            handle.set_max_connections(perTorrent);
        }
    } catch (std::exception const& exception) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return NO;
    }

    return YES;
}

- (BOOL)applyTransferLimitsWithDownload:(NSInteger)download upload:(NSInteger)upload
                                 error:(NSError * _Nullable __autoreleasing *)error {
    _downloadRateLimit = static_cast<int>(std::clamp<NSInteger>(download, 0, INT_MAX));
    _uploadRateLimit = static_cast<int>(std::clamp<NSInteger>(upload, 0, INT_MAX));
    if (_session == nullptr) return YES;
    try {
        lt::settings_pack pack;
        pack.set_int(lt::settings_pack::download_rate_limit, _downloadRateLimit);
        pack.set_int(lt::settings_pack::upload_rate_limit, _uploadRateLimit);
        _session->apply_settings(pack);
        return YES;
    } catch (std::exception const& exception) {
        if (error != nullptr) *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        return NO;
    }
}

- (NSInteger)currentDownloadRateLimit {
    return _session == nullptr ? _downloadRateLimit : _session->get_settings().get_int(lt::settings_pack::download_rate_limit);
}

- (NSInteger)currentUploadRateLimit {
    return _session == nullptr ? _uploadRateLimit : _session->get_settings().get_int(lt::settings_pack::upload_rate_limit);
}

+ (LTResourceBudget *)resourceBudgetForProfile:(LTPerformanceProfile)profile
                                 openFileLimit:(NSInteger)openFileLimit {
    int const limit = static_cast<int>(std::clamp<NSInteger>(openFileLimit, 0, 10000000));
    lt::settings_pack const requested = LTMakePerformanceSettingsPack(profile);
    LTDescriptorBudget const budget = LTFitProfileIntoOpenFileLimit(requested, limit);
    return [[LTResourceBudget alloc]
        initWithInitialOpenFileLimit:limit
                       openFileLimit:limit
           requestedConnectionsLimit:requested.get_int(lt::settings_pack::connections_limit)
               requestedFilePoolSize:requested.get_int(lt::settings_pack::file_pool_size)
                    connectionsLimit:budget.connectionsLimit
                        filePoolSize:budget.filePoolSize];
}

- (LTResourceBudget *)currentResourceBudget {
    if (_session == nullptr) {
        return nil;
    }

    lt::settings_pack const requested = LTMakePerformanceSettingsPack(_performanceProfile);
    lt::settings_pack const applied = _session->get_settings();
    return [[LTResourceBudget alloc]
        initWithInitialOpenFileLimit:_initialOpenFileLimit
                       openFileLimit:LTCurrentOpenFileLimit()
           requestedConnectionsLimit:requested.get_int(lt::settings_pack::connections_limit)
               requestedFilePoolSize:requested.get_int(lt::settings_pack::file_pool_size)
                    connectionsLimit:applied.get_int(lt::settings_pack::connections_limit)
                        filePoolSize:applied.get_int(lt::settings_pack::file_pool_size)];
}

- (BOOL)writesPayloadThroughWriteCalls {
    return _session != nullptr
        && _session->get_settings().get_int(lt::settings_pack::disk_write_mode) == lt::settings_pack::always_pwrite;
}

- (BOOL)prefersTCPOverUTP {
    return _session != nullptr
        && _session->get_settings().get_int(lt::settings_pack::mixed_mode_algorithm) == lt::settings_pack::prefer_tcp;
}

#if DEBUG
- (BOOL)matchesFreshPerformanceProfile:(LTPerformanceProfile)profile {
    if (!_session) return NO;
    auto const fresh = LTMakePerformanceSettingsPack(profile);
    auto const applied = _session->get_settings();
    for (auto key : {lt::settings_pack::tick_interval, lt::settings_pack::send_socket_buffer_size,
                     lt::settings_pack::recv_socket_buffer_size, lt::settings_pack::send_buffer_watermark_factor,
                     lt::settings_pack::send_buffer_low_watermark}) {
        if (applied.get_int(key) != fresh.get_int(key)) return NO;
    }
    return YES;
}

- (nullable NSNumber *)downloadLimitForTorrentWithIdentifier:(NSString *)recordIdentifier {
    auto iterator = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (iterator == _handlesByRecordID.end() || !iterator->second.is_valid()) {
        return nil;
    }
    return @(iterator->second.download_limit());
}

- (nullable NSNumber *)sequentialDownloadForTorrentWithIdentifier:(NSString *)recordIdentifier {
    auto iterator = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (iterator == _handlesByRecordID.end() || !iterator->second.is_valid()) {
        return nil;
    }
    return @((iterator->second.flags() & lt::torrent_flags::sequential_download) != lt::torrent_flags_t{});
}
#endif

- (nullable NSNumber *)maxConnectionsForTorrentWithIdentifier:(NSString *)recordIdentifier {
    auto iterator = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (iterator == _handlesByRecordID.end() || !iterator->second.is_valid()) {
        return nil;
    }
    int const limit = iterator->second.max_connections();
    // libtorrent keeps the limit in 24 bits and reads "as many as allowed"
    // back as their largest value.
    return @(limit < 0 || limit >= (1 << 24) - 1 ? -1 : limit);
}

- (BOOL)applyPortForwarding:(BOOL)enabled error:(NSError * _Nullable __autoreleasing *)error {
    if (enabled == _portForwardingEnabled) {
        return YES;
    }
    _portForwardingEnabled = enabled;
    _portMapping = nil;

    if (_session == nullptr) {
        return YES;
    }
    if (enabled) {
        _portMapping = [[LTPortMappingTable alloc] initWithStartTime:LTPortMappingTime()];
    }

    try {
        // Switching it off also removes the mappings from the router.
        lt::settings_pack pack;
        pack.set_bool(lt::settings_pack::enable_upnp, enabled);
        pack.set_bool(lt::settings_pack::enable_natpmp, enabled);
        pack.set_int(lt::settings_pack::alert_mask, LTSessionAlertMask(LT_DIAGNOSTIC_ALERTS_ENABLED, enabled));
        _session->apply_settings(pack);
    } catch (std::exception const& exception) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return NO;
    }

    return YES;
}

- (BOOL)restartPortMappingCheck:(NSError * _Nullable __autoreleasing *)error {
    if (!_portForwardingEnabled || _session == nullptr) {
        return YES;
    }
    _portMapping = nil;

    try {
        // Off and on again, in order: the mappings of the old router are
        // dropped, and UPnP and NAT-PMP look for the router anew. With the
        // Mac's address unchanged, libtorrent would not ask by itself.
        for (bool const enabled : {false, true}) {
            lt::settings_pack pack;
            pack.set_bool(lt::settings_pack::enable_upnp, enabled);
            pack.set_bool(lt::settings_pack::enable_natpmp, enabled);
            if (enabled) {
                // apply_settings is asynchronous; wait for disable to finish
                // before dating the new network's confirmation table.
                (void)_session->get_settings();
                _portMapping = [[LTPortMappingTable alloc] initWithStartTime:LTPortMappingTime()];
            }
            _session->apply_settings(pack);
        }
    } catch (std::exception const& exception) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return NO;
    }

    return YES;
}

+ (BOOL)sessionSettingsForwardPortForProfile:(LTPerformanceProfile)profile
                              portForwarding:(BOOL)portForwarding {
    lt::settings_pack const pack = LTMakeSessionSettingsPack(profile, OPEN_MAX, portForwarding, NO);
    return pack.get_bool(lt::settings_pack::enable_upnp) && pack.get_bool(lt::settings_pack::enable_natpmp);
}

+ (NSInteger)downloadingPeerCountForConnectedPeers:(NSInteger)connectedPeers
                                             seeds:(NSInteger)seeds {
    lt::torrent_status status;
    status.num_peers = static_cast<int>(connectedPeers);
    status.num_seeds = static_cast<int>(seeds);
    return LTDownloadingPeerCount(status);
}

- (LTPortMappingStatus *)currentPortMappingStatus {
    if (!_portForwardingEnabled) {
        return [[LTPortMappingStatus alloc] initWithState:LTPortMappingStateOff
                                             externalPort:0
                                           waitingSeconds:-1
                                                transport:nil
                                             errorMessage:nil];
    }
    LTPortMappingStatus *current = [_portMapping statusAtTime:LTPortMappingTime()];
    if (_portMapping.needsNewCheck) {
        // A router can silently lose a lease or grant a permanent UPnP
        // mapping without renewal alerts. Ask again if this was the last
        // confirmation, once, when Settings next reads the indicator.
        [self restartPortMappingCheck:nullptr];
        current = [_portMapping statusAtTime:LTPortMappingTime()];
    }
    return current ?: [[LTPortMappingStatus alloc] initWithState:LTPortMappingStateSearching
        externalPort:0 waitingSeconds:-1 transport:nil errorMessage:nil];
}

+ (NSInteger)openFileDescriptorCount {
    pid_t const pid = getpid();
    int const estimatedBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nullptr, 0);
    if (estimatedBytes <= 0) {
        return 0;
    }

    // Room for descriptors opened between the two calls.
    std::vector<proc_fdinfo> descriptors(static_cast<std::size_t>(estimatedBytes) / sizeof(proc_fdinfo) + 64);
    int const filledBytes = proc_pidinfo(
        pid,
        PROC_PIDLISTFDS,
        0,
        descriptors.data(),
        static_cast<int>(descriptors.size() * sizeof(proc_fdinfo))
    );
    return filledBytes <= 0 ? 0 : filledBytes / static_cast<int>(sizeof(proc_fdinfo));
}

- (LTPreparedDraft *)prepareDraftWithSourceKind:(NSString *)sourceKind
                                       rawValue:(NSString *)rawValue
                                draftIdentifier:(NSString *)draftIdentifier
                              suggestedSavePath:(NSString *)suggestedSavePath
                                         error:(NSError * _Nullable __autoreleasing *)error {
    if (![self boot:error]) {
        return nil;
    }

    NSString *normalizedSavePath = [suggestedSavePath stringByStandardizingPath];

    if ([sourceKind isEqualToString:@"torrentFile"] || [sourceKind isEqualToString:@"externalOpen"]) {
        return [self prepareTorrentFileDraftWithPath:rawValue
                                     draftIdentifier:draftIdentifier
                                   suggestedSavePath:normalizedSavePath
                                               error:error];
    }

    if (error != nullptr) {
        *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"Неизвестный тип источника торрента.");
    }
    return nil;
}

- (NSString *)beginMagnetMetadataFetchWithRawValue:(NSString *)rawValue
                                   draftIdentifier:(NSString *)draftIdentifier
                                 suggestedSavePath:(NSString *)suggestedSavePath
                                             error:(NSError * _Nullable __autoreleasing *)error {
    if (![self boot:error]) {
        return nil;
    }

    lt::error_code ec;
    lt::add_torrent_params params = lt::parse_magnet_uri(LTToStdString(rawValue), ec);
    if (ec) {
        if (error != nullptr) {
            *error = LTMakeErrorFromCode(ShatlLibtorrentErrorCodeInvalidMagnet, ec, @"Magnet-ссылка не прошла валидацию.");
        }
        return nil;
    }

    // A fetch left behind by a just-closed Review window must not turn the
    // same magnet into a duplicate of itself when the window is reopened.
    [self supersedeTemporaryHandlesForInfoHashes:params.info_hashes];

    if (self->_session->find_torrent(params.info_hashes.get_best()).is_valid()) {
        if (error != nullptr) {
            *error = LTMakeDuplicateError(params.name, params.info_hashes);
        }
        return nil;
    }

    NSString *normalizedSavePath = [suggestedSavePath stringByStandardizingPath];
    params.save_path = LTToStdString(normalizedSavePath);
    params.flags &= ~lt::torrent_flags::paused;
    params.flags &= ~lt::torrent_flags::auto_managed;
    params.flags |= lt::torrent_flags::upload_mode;
    params.flags |= lt::torrent_flags::duplicate_is_error;
    params.flags |= lt::torrent_flags::default_dont_download;
    params.max_connections = LTConnectionsPerTorrent(self->_performanceProfile);

    lt::torrent_handle handle = self->_session->add_torrent(params, ec);
    if (ec || !handle.is_valid()) {
        if (error != nullptr) {
            *error = LTMakeErrorFromCode(ShatlLibtorrentErrorCodeEngineFailure, ec, @"Не удалось начать получение метаданных.");
        }
        return nil;
    }

    NSString *token = [NSUUID UUID].UUIDString;
    LTMagnetMetadataFetch fetch;
    fetch.handle = handle;
    fetch.infoHashes = params.info_hashes;
    std::set<lt::tcp::endpoint> seen;
    for (auto const& peer : params.peers) {
        if (peer.port() != 0 && seen.insert(peer).second) { fetch.directPeers.push_back(peer); }
    }
    fetch.archiveMetadata.trackers = std::move(params.trackers);
    fetch.archiveMetadata.tracker_tiers = std::move(params.tracker_tiers);
    fetch.archiveMetadata.url_seeds = std::move(params.url_seeds);
    fetch.draftIdentifier = LTToStdString(draftIdentifier);
    fetch.suggestedSavePath = LTToStdString(normalizedSavePath);
    self->_magnetMetadataFetchesByToken[LTToStdString(token)] = std::move(fetch);
    return token;
}

- (LTPreparedDraft *)pollMagnetMetadataFetchWithToken:(NSString *)token
                                                error:(NSError * _Nullable __autoreleasing *)error {
    std::string key = LTToStdString(token);
    auto iterator = self->_magnetMetadataFetchesByToken.find(key);
    if (iterator == self->_magnetMetadataFetchesByToken.end()) {
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeDraftPreparationLost,
                @"Получение метаданных уже завершено или отменено."
            );
        }
        return nil;
    }

    LTMagnetMetadataFetch& fetch = iterator->second;
    if (fetch.isSuperseded) {
        self->_magnetMetadataFetchesByToken.erase(iterator);
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeDuplicateTorrent, @"Такая загрузка уже есть.");
        }
        return nil;
    }

    lt::torrent_status status;
    try {
        status = fetch.handle.status(LTMinimalStatusQueryFlags());
    } catch (std::exception const& exception) {
        [self removeMagnetMetadataFetchWithKey:key];
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return nil;
    }

    if (status.errc) {
        [self removeMagnetMetadataFetchWithKey:key];
        if (error != nullptr) {
            *error = LTMakeErrorFromCode(ShatlLibtorrentErrorCodeEngineFailure, status.errc, @"Получение метаданных завершилось с ошибкой.");
        }
        return nil;
    }

    NSString *suggestedSavePath = LTToNSString(fetch.suggestedSavePath);
    auto torrentInfo = status.torrent_file.lock();
    if (!status.has_metadata || !torrentInfo) {
        LTPreparedDraft *pending = [[LTPreparedDraft alloc] initWithOriginalName:@""
                                                    infoHash:nil
                                             archiveIdentity:nil
                                           suggestedSavePath:suggestedSavePath
                                                       files:@[]
                                                 reviewState:LTTorrentDraftStateLoadingMetadata
                                              invalidMessage:nil];
        pending.metadataProgressPPM = status.progress_ppm;
        return pending;
    }

    // libtorrent exposes const metadata from a handle but accepts a mutable
    // shared_ptr in add_torrent_params. Shatl never edits the info dictionary.
    fetch.archiveMetadata.ti = std::const_pointer_cast<lt::torrent_info>(torrentInfo);
    NSMutableArray<NSString *> *addresses = [NSMutableArray arrayWithCapacity:fetch.directPeers.size()];
    for (auto const& peer : fetch.directPeers) { [addresses addObject:LTToNSString(lt::print_endpoint(peer))]; }
    self->_preparedTorrentsByDraftID[fetch.draftIdentifier] = {std::move(fetch.archiveMetadata), nil, std::move(fetch.directPeers)};
    LTPreparedDraft *preparedDraft = [self makePreparedDraftFromTorrentInfo:torrentInfo
                                                          suggestedSavePath:suggestedSavePath];

    if (addresses.count > 0) { preparedDraft.directPeers = addresses; }
    if (status.num_complete >= 0) { preparedDraft.trackerSeeds = @(status.num_complete); }
    if (status.num_incomplete >= 0) { preparedDraft.trackerLeechers = @(status.num_incomplete); }

    // Session calls run in order on libtorrent's network thread, so the
    // temporary torrent is gone before a later Confirm adds the real one.
    [self removeMagnetMetadataFetchWithKey:key];
    return preparedDraft;
}

- (void)cancelMagnetMetadataFetchWithToken:(NSString *)token {
    [self removeMagnetMetadataFetchWithKey:LTToStdString(token)];
}

- (void)removeMagnetMetadataFetchWithKey:(std::string const&)key {
    auto iterator = self->_magnetMetadataFetchesByToken.find(key);
    if (iterator == self->_magnetMetadataFetchesByToken.end()) {
        return;
    }

    if (self->_session != nullptr && iterator->second.handle.is_valid()) {
        self->_session->remove_torrent(iterator->second.handle);
    }
    self->_magnetMetadataFetchesByToken.erase(iterator);
}

/// A record or a newer add always wins over a pending magnet fetch of the same
/// torrent, so Start or Confirm never fails because a Review is still loading.
- (void)supersedeTemporaryHandlesForInfoHashes:(lt::info_hash_t const&)infoHashes {
    for (auto it = _queueTrackerHints.begin(); it != _queueTrackerHints.end();) {
        if (!LTInfoHashesOverlap(it->second.hashes, infoHashes)) { ++it; continue; }
        if (_session && it->second.handle.is_valid()) { _session->remove_torrent(it->second.handle); }
        it = _queueTrackerHints.erase(it);
    }
    for (auto& entry : self->_magnetMetadataFetchesByToken) {
        LTMagnetMetadataFetch& fetch = entry.second;
        if (fetch.isSuperseded || !LTInfoHashesOverlap(fetch.infoHashes, infoHashes)) {
            continue;
        }

        if (self->_session != nullptr && fetch.handle.is_valid()) {
            self->_session->remove_torrent(fetch.handle);
        }
        fetch.handle = lt::torrent_handle();
        fetch.isSuperseded = true;
    }
}

- (NSInteger)temporaryTorrentCount {
    if (_session == nullptr) {
        return 0;
    }

    NSInteger count = 0;
    for (lt::torrent_handle const& handle : _session->get_torrents()) {
        bool belongsToRecord = false;
        for (auto const& entry : self->_handlesByRecordID) {
            if (entry.second == handle) {
                belongsToRecord = true;
                break;
            }
        }
        if (!belongsToRecord) {
            count += 1;
        }
    }
    return count;
}

- (LTPreparedDraft *)prepareTorrentFileDraftWithPath:(NSString *)path
                                     draftIdentifier:(NSString *)draftIdentifier
                                   suggestedSavePath:(NSString *)suggestedSavePath
                                               error:(NSError * _Nullable __autoreleasing *)error {
    // Read the file once. The user can move or overwrite it while Review is open.
    // Keep the same size limit as libtorrent's filename constructor.
    std::ifstream input(LTToStdString(path), std::ios::binary | std::ios::ate);
    std::streamoff const size = input.tellg();
    if (size <= 0 || size > lt::load_torrent_limits{}.max_buffer_size) {
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeInvalidTorrentFile, @"Не удалось прочитать torrent-файл."); }
        return nil;
    }
    NSMutableData *bytes = [NSMutableData dataWithLength:static_cast<NSUInteger>(size)];
    input.seekg(0);
    if (!input.read(static_cast<char *>(bytes.mutableBytes), size)) {
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeInvalidTorrentFile, @"Не удалось прочитать torrent-файл."); }
        return nil;
    }
    lt::error_code ec;
    auto torrentInfo = std::make_shared<lt::torrent_info>(
        lt::span<char const>{static_cast<char const *>(bytes.bytes), size}, ec, lt::from_span);
    if (ec) {
        if (error) {
            *error = LTMakeErrorFromCode(ShatlLibtorrentErrorCodeInvalidTorrentFile, ec, @"Torrent-файл не прошёл валидацию.");
        }
        return nil;
    }

    [self supersedeTemporaryHandlesForInfoHashes:torrentInfo->info_hashes()];
    if (self->_session->find_torrent(torrentInfo->info_hashes().get_best()).is_valid()) {
        if (error != nullptr) {
            *error = LTMakeDuplicateError(torrentInfo->name(), torrentInfo->info_hashes());
        }
        return nil;
    }

    lt::add_torrent_params metadata;
    metadata.ti = torrentInfo;
    self->_preparedTorrentsByDraftID[LTToStdString(draftIdentifier)] = {std::move(metadata), bytes, {}};
    return [self makePreparedDraftFromTorrentInfo:torrentInfo suggestedSavePath:suggestedSavePath];
}

// All consumers use the same parsed object for the identity check and the operation.
- (std::shared_ptr<lt::torrent_info>)readArchiveAtPath:(NSString *)path
                                             expecting:(LTArchiveIdentity *)expected
                                    verifiedCheckpoint:(lt::add_torrent_params *)verifiedCheckpoint
                                                 error:(NSError * _Nullable __autoreleasing *)error {
    lt::error_code ec;
    auto info = std::make_shared<lt::torrent_info>(LTToStdString(path), ec);
    if (ec) {
        if (error) {
            *error = LTMakeErrorFromCode(ShatlLibtorrentErrorCodeInvalidTorrentFile, ec, @"Не удалось прочитать torrent-файл.");
        }
        return nullptr;
    }
    if (!expected) { return info; }

    auto const& hashes = info->info_hashes();
    if (expected.checkpointID) {
        auto checkpoint = LTReadCheckpoint([self resumeDataFileURLForRecordIdentifier:expected.checkpointID.UUIDString], ec);
        if (checkpoint && !ec && LTCheckpointMatchesArchive(checkpoint->info_hashes, hashes)) {
            if (verifiedCheckpoint) { *verifiedCheckpoint = std::move(*checkpoint); }
            return info;
        }
    } else if (expected.legacyHash) {
        // Shatl 1.0.6 persisted get_best(): v1 SHA-1 or the first 20 bytes of v2.
        if ([expected.legacyHash.lowercaseString isEqualToString:LTInfoHashString(hashes)]) { return info; }
    } else {
        LTArchiveIdentity *actual = LTFullArchiveIdentity(hashes);
        auto matches = [](NSString *wanted, NSString *found) {
            return wanted ? [wanted.lowercaseString isEqualToString:found] : found == nil;
        };
        if ((expected.v1 || expected.v2) && matches(expected.v1, actual.v1) && matches(expected.v2, actual.v2)) {
            return info;
        }
    }

    if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeArchiveIdentityMismatch, @"archive-identity-mismatch"); }
    return nullptr;
}

- (LTArchiveIdentity *)verifiedArchiveIdentityAtPath:(NSString *)path expecting:(LTArchiveIdentity *)identity
                                                error:(NSError * _Nullable __autoreleasing *)error {
    auto info = [self readArchiveAtPath:path expecting:identity verifiedCheckpoint:nullptr error:error];
    return info ? LTFullArchiveIdentity(info->info_hashes()) : nil;
}

- (NSString *)partfileNameAtPath:(NSString *)path expecting:(LTArchiveIdentity *)identity
                           error:(NSError * _Nullable __autoreleasing *)error {
    if (!identity) {
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeArchiveIdentityMismatch, @"archive-identity-mismatch"); }
        return nil;
    }
    auto info = [self readArchiveAtPath:path expecting:identity verifiedCheckpoint:nullptr error:error];
    return info ? LTPartfileName(info->info_hashes()) : nil;
}

- (NSArray<LTPreparedFile *> *)inspectTorrentContentsAtPath:(NSString *)torrentFilePath
                                                      error:(NSError * _Nullable __autoreleasing *)error {
    return [self inspectTorrentContentsAtPath:torrentFilePath archiveIdentity:nil error:error];
}

- (NSArray<LTPreparedFile *> *)inspectTorrentContentsAtPath:(NSString *)torrentFilePath
                                            archiveIdentity:(LTArchiveIdentity *)archiveIdentity
                                                      error:(NSError * _Nullable __autoreleasing *)error {
    auto torrentInfo = [self readArchiveAtPath:torrentFilePath expecting:archiveIdentity verifiedCheckpoint:nullptr error:error];
    if (!torrentInfo) { return nil; }

    return LTFileEntries(torrentInfo->files(), true);
}

- (LTPreparedDraft *)makePreparedDraftFromTorrentInfo:(std::shared_ptr<const lt::torrent_info>)torrentInfo
                                    suggestedSavePath:(NSString *)suggestedSavePath {
    return [[LTPreparedDraft alloc] initWithOriginalName:LTToNSString(torrentInfo->name())
                                                infoHash:LTInfoHashString(torrentInfo->info_hashes())
                                         archiveIdentity:LTFullArchiveIdentity(torrentInfo->info_hashes())
                                       suggestedSavePath:suggestedSavePath
                                                   files:LTFileEntries(torrentInfo->files(), false)
                                             reviewState:LTTorrentDraftStateReady
                                          invalidMessage:nil];
}

- (LTAddedTorrent *)addTorrentWithSourceKind:(NSString *)sourceKind
                             draftIdentifier:(NSString *)draftIdentifier
                           suggestedSavePath:(NSString *)suggestedSavePath
                            stopAfterDownload:(BOOL)stopAfterDownload
                           sequentialDownload:(BOOL)sequentialDownload
                           selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                              recordIdentifier:(NSString *)recordIdentifier
                             attemptIdentifier:(NSString *)attemptIdentifier
                                         error:(NSError * _Nullable __autoreleasing *)error {
    return [self addTorrentWithSourceKind:sourceKind draftIdentifier:draftIdentifier
                        suggestedSavePath:suggestedSavePath stopAfterDownload:stopAfterDownload
                       sequentialDownload:sequentialDownload selectedFileIndices:selectedFileIndices
                         recordIdentifier:recordIdentifier attemptIdentifier:attemptIdentifier
                              firstFolder:nil error:error];
}

- (LTAddedTorrent *)addTorrentWithSourceKind:(NSString *)sourceKind
                             draftIdentifier:(NSString *)draftIdentifier
                           suggestedSavePath:(NSString *)suggestedSavePath
                            stopAfterDownload:(BOOL)stopAfterDownload
                           sequentialDownload:(BOOL)sequentialDownload
                           selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                              recordIdentifier:(NSString *)recordIdentifier
                             attemptIdentifier:(NSString *)attemptIdentifier
                                   firstFolder:(LTFirstFolder *)firstFolder
                                         error:(NSError * _Nullable __autoreleasing *)error {
    auto addStartedAt = std::chrono::steady_clock::now();
    if (![self boot:error]) {
        LT_BRIDGE_LOG(@"add.boot.failed", recordIdentifier, nil, YES);
        return nil;
    }

    NSString *normalizedSavePath = [suggestedSavePath stringByStandardizingPath];
    LT_BRIDGE_LOG(
        @"add.begin",
        recordIdentifier,
        @{
            @"sourceKind": sourceKind ?: @"unknown",
            @"savePath": normalizedSavePath ?: @"",
            @"selectedCount": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(selectedFileIndices.count)]
        },
        YES
    );

    auto prepared = self->_preparedTorrentsByDraftID.find(LTToStdString(draftIdentifier));
    if (prepared == self->_preparedTorrentsByDraftID.end()) {
        LT_BRIDGE_LOG(@"add.draft-missing", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeDraftPreparationLost,
                @"Черновик торрента потерян и требует повторной подготовки."
            );
        }
        return nil;
    }

    auto const& torrentInfo = prepared->second.metadata.ti;
    if (![self canAttachRecordIdentifier:recordIdentifier error:error]) { return nil; }
    lt::sha1_hash bestHash = torrentInfo->info_hashes().get_best();
    [self supersedeTemporaryHandlesForInfoHashes:torrentInfo->info_hashes()];
    if (self->_session->find_torrent(bestHash).is_valid()) {
        LT_BRIDGE_LOG(@"add.duplicate", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeDuplicateError(torrentInfo->name(), torrentInfo->info_hashes());
        }
        return nil;
    }

    lt::add_torrent_params params = prepared->second.metadata;
    params.peers.assign(prepared->second.directPeers.begin(), prepared->second.directPeers.end());
    params.save_path = LTToStdString(normalizedSavePath);
    params.storage_mode = lt::storage_mode_sparse;
    params.flags &= ~lt::torrent_flags::paused;
    params.flags &= ~lt::torrent_flags::auto_managed;
    params.flags |= lt::torrent_flags::duplicate_is_error;

    // The persisted product choice overrides any flag read from fastresume.
    if (sequentialDownload) {
        params.flags |= lt::torrent_flags::sequential_download;
    } else {
        params.flags &= ~lt::torrent_flags::sequential_download;
    }

    auto const sizes = LTApplyFileSelection(params, torrentInfo->files(), selectedFileIndices);
    if (sizes.selectedFiles == 0) {
        LT_BRIDGE_LOG(@"add.invalid-selection", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Для загрузки должен быть выбран хотя бы один файл."
            );
        }
        return nil;
    }

    params.max_connections = LTConnectionsPerTorrent(self->_performanceProfile);
    lt::error_code ec;
    auto completion = LTObserveFirstV1(params, false);
    if (NSError *failure = [firstFolder failureForSavePath:params.save_path]) {
        if (error) *error = failure;
        return nil;
    }
    lt::torrent_handle handle = self->_session->add_torrent(params, ec);
    if (ec || !handle.is_valid()) {
        LT_BRIDGE_LOG(
            @"add.failed",
            recordIdentifier,
            @{ @"reason": ec ? LTToNSString(ec.message()) : @"invalid-handle" },
            YES
        );
        if (error != nullptr) {
            ShatlLibtorrentErrorCode code = ec == lt::errors::duplicate_torrent
                ? ShatlLibtorrentErrorCodeDuplicateTorrent
                : ShatlLibtorrentErrorCodeEngineFailure;
            *error = LTMakeErrorFromCode(code, ec, @"Не удалось добавить торрент в сессию.");
        }
        return nil;
    }

    auto const key = LTToStdString(recordIdentifier);
    self->_handlesByRecordID[key] = handle;
    _polledRecordIDs.insert(key);
    _payloadWriters[handle] = {key, torrentInfo->info_hashes()};
    if (completion) { _firstV1Completions[handle] = std::move(completion); }
    self->_stopAfterDownloadByRecordID[key] = stopAfterDownload;

    // A fresh add needs the same explicit start kick as restore and start.
    // On external drives, clearing the paused flag in add_torrent_params is not
    // reliable enough: the handle can report downloading without writing data
    // until the user performs a manual stop and start.
    handle.resume();
    handle.unset_flags(lt::torrent_flags::paused);

    lt::torrent_status status = handle.status(LTMinimalStatusQueryFlags());
    LT_BRIDGE_LOG(
        @"add.end",
        recordIdentifier,
        @{
            @"status": [NSString stringWithFormat:@"%d", static_cast<int>(LTRuntimeStatusFromTorrentStatus(status))],
            @"progress": [NSString stringWithFormat:@"%.3f", status.progress],
            @"paused": LTFlagEnabled(status.flags, lt::torrent_flags::paused) ? @"1" : @"0",
            @"errc": status.errc ? LTToNSString(status.errc.message()) : @"none",
            @"totalMs": LTMillisecondsString(addStartedAt)
        },
        YES
    );

    return [[LTAddedTorrent alloc] initWithRecordIdentifier:recordIdentifier
                                          attemptIdentifier:attemptIdentifier
                                                   infoHash:LTInfoHashString(torrentInfo->info_hashes())
                                            archiveIdentity:LTFullArchiveIdentity(torrentInfo->info_hashes())
                                               originalName:LTToNSString(torrentInfo->name())
                                                 totalBytes:sizes.totalBytes
                                              selectedBytes:sizes.selectedBytes
                                          selectedFileCount:sizes.selectedFiles
                                             totalFileCount:sizes.totalFiles];
}

- (BOOL)exportPreparedTorrentWithDraftIdentifier:(NSString *)draftIdentifier
                                 destinationPath:(NSString *)destinationPath
                                           error:(NSError * _Nullable __autoreleasing *)error {
    auto prepared = self->_preparedTorrentsByDraftID.find(LTToStdString(draftIdentifier));
    if (prepared == self->_preparedTorrentsByDraftID.end()) {
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeDraftPreparationLost,
                @"Черновик торрента потерян и требует повторной подготовки."
            );
        }
        return NO;
    }

    auto const& draft = prepared->second;
    NSData *bytes = draft.originalFile;
    try {
        if (!bytes) {
            // BEP 9 delivers the info dictionary without BEP 52 piece layers.
            // Keep the original roots. Peers can supply the missing hashes after restore.
            auto encoded = lt::write_torrent_file_buf(draft.metadata, lt::write_flags::allow_missing_piece_layer);
            bytes = [NSData dataWithBytes:encoded.data() length:encoded.size()];
        }
        NSURL *destination = [NSURL fileURLWithPath:destinationPath.stringByStandardizingPath];
        return [self writeArchiveBytes:bytes toURL:destination
                              identity:LTFullArchiveIdentity(draft.metadata.ti->info_hashes()) error:error];
    } catch (std::exception const& exception) {
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what())); }
        return NO;
    }
}

// Validate the actual file with the restore reader before atomically installing
// it. A failed write or validation leaves an existing archive available.
- (BOOL)writeArchiveBytes:(NSData *)bytes toURL:(NSURL *)destination
                 identity:(LTArchiveIdentity *)identity error:(NSError * _Nullable __autoreleasing *)error {
    NSFileManager *manager = NSFileManager.defaultManager;
    if (![manager createDirectoryAtURL:destination.URLByDeletingLastPathComponent
           withIntermediateDirectories:YES attributes:nil error:error]) { return NO; }
    NSURL *staging = [manager URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                            appropriateForURL:destination create:YES error:error];
    if (!staging) { return NO; }

    @try {
        NSURL *file = [staging URLByAppendingPathComponent:@"archive.torrent"];
        if (![bytes writeToURL:file options:0 error:error]) { return NO; }
        if (![self readArchiveAtPath:file.path expecting:identity verifiedCheckpoint:nullptr error:error]) { return NO; }
        if (std::rename(file.fileSystemRepresentation, destination.fileSystemRepresentation) != 0) {
            if (error) { *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]; }
            return NO;
        }
        return YES;
    } @finally {
        [manager removeItemAtURL:staging error:nil];
    }
}

- (void)releasePreparedDraftWithIdentifier:(NSString *)draftIdentifier {
    self->_preparedTorrentsByDraftID.erase(LTToStdString(draftIdentifier));
}

- (NSInteger)preparedDraftCount {
    return static_cast<NSInteger>(self->_preparedTorrentsByDraftID.size());
}

- (LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                       suggestedSavePath:(NSString *)suggestedSavePath
                                        stopAfterDownload:(BOOL)stopAfterDownload
                                       sequentialDownload:(BOOL)sequentialDownload
                                       selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                          recordIdentifier:(NSString *)recordIdentifier
                                               shouldStart:(BOOL)shouldStart
                                                     error:(NSError * _Nullable __autoreleasing *)error {
    return [self restoreTorrentWithTorrentFilePath:torrentFilePath
                                suggestedSavePath:suggestedSavePath
                                stopAfterDownload:stopAfterDownload
                               sequentialDownload:sequentialDownload
                              selectedFileIndices:selectedFileIndices
                                 recordIdentifier:recordIdentifier
                                      shouldStart:shouldStart
                                   usesResumeData:YES
                               probeDownloadLimit:-1
                                            error:error];
}

- (LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                       suggestedSavePath:(NSString *)suggestedSavePath
                                        stopAfterDownload:(BOOL)stopAfterDownload
                                       sequentialDownload:(BOOL)sequentialDownload
                                       selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                          recordIdentifier:(NSString *)recordIdentifier
                                               shouldStart:(BOOL)shouldStart
                                            usesResumeData:(BOOL)usesResumeData
                                        probeDownloadLimit:(int)probeDownloadLimit
                                                     error:(NSError * _Nullable __autoreleasing *)error {
    return [self restoreTorrentWithTorrentFilePath:torrentFilePath
                                suggestedSavePath:suggestedSavePath
                                stopAfterDownload:stopAfterDownload
                               sequentialDownload:sequentialDownload
                              selectedFileIndices:selectedFileIndices
                                 recordIdentifier:recordIdentifier
                                      shouldStart:shouldStart
                                   usesResumeData:usesResumeData
                               probeDownloadLimit:probeDownloadLimit
                         expectsCompletedSelection:NO
                                            error:error];
}

- (LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                       suggestedSavePath:(NSString *)suggestedSavePath
                                        stopAfterDownload:(BOOL)stopAfterDownload
                                       sequentialDownload:(BOOL)sequentialDownload
                                       selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                          recordIdentifier:(NSString *)recordIdentifier
                                               shouldStart:(BOOL)shouldStart
                                            usesResumeData:(BOOL)usesResumeData
                                        probeDownloadLimit:(int)probeDownloadLimit
                                  expectsCompletedSelection:(BOOL)expectsCompletedSelection
                                                     error:(NSError * _Nullable __autoreleasing *)error {
    return [self restoreTorrentWithTorrentFilePath:torrentFilePath archiveIdentity:nil directPeers:@[]
                                suggestedSavePath:suggestedSavePath stopAfterDownload:stopAfterDownload
                               sequentialDownload:sequentialDownload selectedFileIndices:selectedFileIndices
                                 recordIdentifier:recordIdentifier shouldStart:shouldStart usesResumeData:usesResumeData
                               probeDownloadLimit:probeDownloadLimit expectsCompletedSelection:expectsCompletedSelection error:error];
}

- (LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                          archiveIdentity:(LTArchiveIdentity *)archiveIdentity
                                              directPeers:(NSArray<NSString *> *)directPeers
                                       suggestedSavePath:(NSString *)suggestedSavePath
                                        stopAfterDownload:(BOOL)stopAfterDownload
                                       sequentialDownload:(BOOL)sequentialDownload
                                       selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                          recordIdentifier:(NSString *)recordIdentifier
                                               shouldStart:(BOOL)shouldStart
                                            usesResumeData:(BOOL)usesResumeData
                                        probeDownloadLimit:(int)probeDownloadLimit
                                  expectsCompletedSelection:(BOOL)expectsCompletedSelection
                                                     error:(NSError * _Nullable __autoreleasing *)error {
    return [self restoreTorrentWithTorrentFilePath:torrentFilePath archiveIdentity:archiveIdentity
                                       directPeers:directPeers suggestedSavePath:suggestedSavePath
                                  stopAfterDownload:stopAfterDownload sequentialDownload:sequentialDownload
                               selectedFileIndices:selectedFileIndices recordIdentifier:recordIdentifier
                                       shouldStart:shouldStart usesResumeData:usesResumeData
                                probeDownloadLimit:probeDownloadLimit expectsCompletedSelection:expectsCompletedSelection
                                       firstFolder:nil error:error];
}

- (LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                          archiveIdentity:(LTArchiveIdentity *)archiveIdentity
                                              directPeers:(NSArray<NSString *> *)directPeers
                                       suggestedSavePath:(NSString *)suggestedSavePath
                                        stopAfterDownload:(BOOL)stopAfterDownload
                                       sequentialDownload:(BOOL)sequentialDownload
                                       selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                          recordIdentifier:(NSString *)recordIdentifier
                                               shouldStart:(BOOL)shouldStart
                                            usesResumeData:(BOOL)usesResumeData
                                        probeDownloadLimit:(int)probeDownloadLimit
                                  expectsCompletedSelection:(BOOL)expectsCompletedSelection
                                               firstFolder:(LTFirstFolder *)firstFolder
                                                     error:(NSError * _Nullable __autoreleasing *)error {
    auto restoreStartedAt = std::chrono::steady_clock::now();
    LT_BRIDGE_LOG(
        @"restore.begin",
        recordIdentifier,
        @{
            @"shouldStart": shouldStart ? @"1" : @"0",
            @"selectedCount": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(selectedFileIndices.count)]
        },
        YES
    );

    if (archiveIdentity.checkpointID && ![archiveIdentity.checkpointID.UUIDString isEqualToString:recordIdentifier]) {
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeArchiveIdentityMismatch, @"checkpoint-record-mismatch"); }
        return nil;
    }
    lt::add_torrent_params verifiedCheckpoint;
    auto torrentInfo = [self readArchiveAtPath:torrentFilePath expecting:archiveIdentity
                            verifiedCheckpoint:&verifiedCheckpoint error:error];
    if (!torrentInfo) {
        LT_BRIDGE_LOG(@"restore.archive-invalid", recordIdentifier, nil, YES);
        return nil;
    }
    if (![self boot:error]) {
        LT_BRIDGE_LOG(@"restore.boot.failed", recordIdentifier, nil, YES);
        return nil;
    }

    lt::error_code ec;
    NSString *normalizedSavePath = [suggestedSavePath stringByStandardizingPath];
    lt::add_torrent_params params;
    params.ti = torrentInfo;
    params.save_path = LTToStdString(normalizedSavePath);
    params.storage_mode = lt::storage_mode_sparse;
    params.flags &= ~lt::torrent_flags::auto_managed;
    params.flags |= lt::torrent_flags::duplicate_is_error;
    NSString *resumeDataStatus = @"missing";
    bool const guardCompletedSelection = expectsCompletedSelection && shouldStart && usesResumeData;

    if (usesResumeData) {
        lt::error_code resumeError;
        auto checkpoint = archiveIdentity.checkpointID
            ? std::optional<lt::add_torrent_params>(std::move(verifiedCheckpoint))
            : LTReadCheckpoint([self resumeDataFileURLForRecordIdentifier:recordIdentifier], resumeError);
        if (checkpoint) {
            auto& resumed = *checkpoint;
            if (!resumeError && !LTCheckpointMatchesArchive(resumed.info_hashes, torrentInfo->info_hashes())) {
                // A foreign checkpoint can carry file mappings and paths for another torrent.
                resumeError = lt::errors::mismatching_info_hash;
            }
            // The same record ID can outlive a folder change or a failed list write.
            if (!resumeError && (resumed.save_path.empty() || resumed.save_path != params.save_path)) {
                resumeError = lt::errors::invalid_save_path;
            }
            if (!resumeError) {
                resumed.ti = torrentInfo;
                resumed.storage_mode = lt::storage_mode_sparse;
                resumed.flags &= ~lt::torrent_flags::auto_managed;
                // Saved while the disk refused writes: a download never
                // stays in upload mode, or it would seed without downloading.
                resumed.flags &= ~lt::torrent_flags::upload_mode;
                resumed.flags |= lt::torrent_flags::duplicate_is_error;
                params = std::move(resumed);
                resumeDataStatus = @"loaded";
                LT_BRIDGE_LOG(
                    @"restore.resume.loaded",
                    recordIdentifier,
                    @{ @"savedPeers": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(params.peers.size())] },
                    YES
                );
            } else {
                resumeDataStatus = @"invalid";
                LT_BRIDGE_LOG(
                    @"restore.resume.invalid",
                    recordIdentifier,
                    @{ @"reason": LTToNSString(resumeError.message()) },
                    YES
                );
            }
        } else {
            LT_BRIDGE_LOG(@"restore.resume.missing", recordIdentifier, nil, YES);
        }
    }

    // Keep resume-data peers and merge only this verified card's explicit magnet peers.
    if (archiveIdentity && directPeers.count > 0) {
        std::set<lt::tcp::endpoint> known(params.peers.begin(), params.peers.end());
        for (NSString *address in directPeers) {
            lt::error_code ec;
            auto const peer = lt::parse_endpoint(LTToStdString(address), ec);
            if (!ec && peer.port() != 0 && known.insert(peer).second) { params.peers.push_back(peer); }
        }
    }

    // The persisted product choice overrides any flag read from fastresume.
    if (sequentialDownload) {
        params.flags |= lt::torrent_flags::sequential_download;
    } else {
        params.flags &= ~lt::torrent_flags::sequential_download;
    }

    if (shouldStart) {
        params.flags &= ~lt::torrent_flags::paused;
    } else {
        params.flags |= lt::torrent_flags::paused;
    }

    lt::file_storage const& fileStorage = torrentInfo->files();

    if (LTApplyFileSelection(params, fileStorage, selectedFileIndices).selectedFiles == 0) {
        LT_BRIDGE_LOG(@"restore.invalid-selection", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Для восстановления должен быть выбран хотя бы один файл."
            );
        }
        return nil;
    }

    // libtorrent persists stop_when_ready, but this hold belongs to one attachment.
    params.flags &= ~lt::torrent_flags::stop_when_ready;
    if (guardCompletedSelection) {
        // Keep a complete checkpoint on the quick-check path. When pieces are
        // missing from its map, let libtorrent hash the files already on disk.
        params.flags &= ~(lt::torrent_flags::seed_mode | lt::torrent_flags::no_verify_files);
        params.flags |= lt::torrent_flags::stop_when_ready;
        params.piece_priorities.clear();
        if (!LTHasAllSelectedPieces(params, fileStorage)) {
            params.have_pieces.clear();
            params.verified_pieces.clear();
            params.unfinished_pieces.clear();
        }
    }

    // fastresume may contain the previous probe's cap. Only a current retry can set one.
    params.download_limit = probeDownloadLimit;
    // Resume data brings the limit it was saved with; the profile's holds.
    params.max_connections = LTConnectionsPerTorrent(self->_performanceProfile);
    if (![self canAttachRecordIdentifier:recordIdentifier error:error]) { return nil; }
    [self supersedeTemporaryHandlesForInfoHashes:torrentInfo->info_hashes()];
    auto completion = LTObserveFirstV1(params, usesResumeData);
    if (NSError *failure = [firstFolder failureForSavePath:params.save_path]) {
        if (error) *error = failure;
        return nil;
    }
    lt::torrent_handle handle = self->_session->add_torrent(params, ec);
    if (ec || !handle.is_valid()) {
        LT_BRIDGE_LOG(
            @"restore.add.failed",
            recordIdentifier,
            @{ @"reason": ec ? LTToNSString(ec.message()) : @"invalid-handle" },
            YES
        );
        if (error != nullptr) {
            ShatlLibtorrentErrorCode code = ec == lt::errors::duplicate_torrent
                ? ShatlLibtorrentErrorCodeDuplicateTorrent
                : ShatlLibtorrentErrorCodeEngineFailure;
            *error = LTMakeErrorFromCode(code, ec, @"Не удалось восстановить торрент в сессии.");
        }
        return nil;
    }

    auto key = LTToStdString(recordIdentifier);
    self->_handlesByRecordID[key] = handle;
    if (shouldStart) { _polledRecordIDs.insert(key); }
    _payloadWriters[handle] = {key, torrentInfo->info_hashes()};
    if (completion) { _firstV1Completions[handle] = std::move(completion); }
    self->_stopAfterDownloadByRecordID[key] = stopAfterDownload;

    if (guardCompletedSelection) {
        // An immediate resume here could race the native stop_when_ready pause.
        self->_restoresAwaitingDecision.insert(handle);
        // This checked map was already saved. A later actual download rearms
        // the completion checkpoint if verification finds missing pieces.
        if (!params.have_pieces.empty()) {
            _completionCheckpoints[handle] = {key, LTCompletionCheckpoint::saved};
        }
    } else if (shouldStart) {
        handle.resume();
        handle.unset_flags(lt::torrent_flags::paused);
    } else {
        // Added paused, never active. There is no transition or disk-stop
        // receipt to wait for. Only this path can start out confirmed.
        _pauseCycles[handle] = {.confirmed = true};
    }

    LTTorrentSnapshot *snapshot = [self snapshotFromHandle:handle
                                          recordIdentifier:recordIdentifier
                                          resumeDataStatus:resumeDataStatus];
    if (!shouldStart) {
        _pauseCycles[handle].finalSnapshot = snapshot;
        _polledRecordIDs.erase(key);
    }
    [self recordSnapshotStatus:snapshot key:key];
    LT_BRIDGE_LOG(
        @"restore.end",
        recordIdentifier,
        @{
            @"status": [NSString stringWithFormat:@"%ld", static_cast<long>(snapshot.status)],
            @"progress": [NSString stringWithFormat:@"%.3f", snapshot.progress],
            @"resumeDataStatus": resumeDataStatus,
            @"totalMs": LTMillisecondsString(restoreStartedAt)
        },
        YES
    );
    return snapshot;
}

- (nullable LTTorrentSnapshot *)setStopAfterDownload:(BOOL)enabled
                                     forIdentifier:(NSString *)recordIdentifier {
    auto key = LTToStdString(recordIdentifier);
    auto iterator = self->_handlesByRecordID.find(key);
    if (iterator == self->_handlesByRecordID.end() || !iterator->second.is_valid()) {
        return nil;
    }
    self->_stopAfterDownloadByRecordID[key] = enabled;
    auto const pause = _pauseCycles.find(iterator->second);
    if (pause != _pauseCycles.end() && pause->second.finalSnapshot) {
        return nil;
    }
    return [self snapshotFromHandle:iterator->second
                  recordIdentifier:recordIdentifier
                  resumeDataStatus:nil];
}

- (BOOL)setProbeDownloadLimit:(int)bytesPerSecond
                forIdentifier:(NSString *)recordIdentifier
                        error:(NSError * _Nullable __autoreleasing *)error {
    auto iterator = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (iterator == _handlesByRecordID.end() || !iterator->second.is_valid()) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeTorrentNotFound, @"missing-probe-handle");
        }
        return NO;
    }

    try {
        auto const& handle = iterator->second;
        handle.set_download_limit(bytesPerSecond);
        // The setter posts to libtorrent. The synchronous read waits for that change.
        int const applied = handle.download_limit();
        if (applied == bytesPerSecond || (bytesPerSecond == -1 && applied <= 0)) {
            return YES;
        }
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"probe-limit-not-applied");
        }
    } catch (std::exception const& exception) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
    }
    return NO;
}

- (BOOL)requestPauseWithIdentifier:(NSString *)recordIdentifier
                             error:(NSError * _Nullable __autoreleasing *)error {
    auto const owner = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (!_session || owner == _handlesByRecordID.end() || !owner->second.is_valid()) {
        if (error) *error = LTMakeError(ShatlLibtorrentErrorCodeTorrentNotFound, @"missing-pause-handle");
        return NO;
    }
    [self drainAlerts];
    auto const& handle = owner->second;
    auto& pause = _pauseCycles[handle];
    if (pause.requested) { return YES; }
    try {
        // stop_when_ready may have set the flag before its disk receipt.
        // Join that transition, never treating the flag itself as success.
        if (!pause.confirmed && !(_restoresAwaitingDecision.count(handle)
                                && LTFlagEnabled(handle.flags(), lt::torrent_flags::paused))) {
            handle.pause();
        }
        pause.requested = true;
        return YES;
    } catch (std::exception const& exception) {
        if (error) *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        return NO;
    }
}

- (BOOL)hasPendingPauseForIdentifier:(NSString *)recordIdentifier {
    auto const owner = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (!_session || owner == _handlesByRecordID.end() || !owner->second.is_valid()) { return NO; }
    [self drainAlerts];
    auto const pause = _pauseCycles.find(owner->second);
    if (pause != _pauseCycles.end() && pause->second.confirmed) { return NO; }
    return (pause != _pauseCycles.end() && pause->second.requested)
        || _restoresAwaitingDecision.count(owner->second)
        || _writeErrorStopByRecordID.count(owner->first);
}

- (BOOL)isPauseConfirmedForIdentifier:(NSString *)recordIdentifier {
    auto const owner = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (!_session || owner == _handlesByRecordID.end() || !owner->second.is_valid()) { return NO; }
    [self drainAlerts];
    auto const pause = _pauseCycles.find(owner->second);
    return pause != _pauseCycles.end() && pause->second.confirmed;
}

- (BOOL)canResumePausedTorrentWithIdentifier:(NSString *)recordIdentifier
                                   savePath:(NSString *)savePath
                  expectsCompletedSelection:(BOOL)expectsCompletedSelection {
    if (![self isPauseConfirmedForIdentifier:recordIdentifier]) { return NO; }
    auto const& owner = *_handlesByRecordID.find(LTToStdString(recordIdentifier));
    auto const& pause = _pauseCycles.at(owner.second);
    if (!pause.requested || _writeErrorStopByRecordID.count(owner.first)) { return NO; }
    if (pause.finalSnapshot.status == LTTorrentRuntimeStatusChecking
        || pause.finalSnapshot.status == LTTorrentRuntimeStatusError) { return NO; }
    if (_restoresAwaitingDecision.count(owner.second)
        && !(pause.finalSnapshot.verifiedRestoreReady && pause.finalSnapshot.status == LTTorrentRuntimeStatusSeeding)) {
        return NO;
    }
    try {
        auto const status = owner.second.status(lt::torrent_handle::query_save_path);
        return !status.errc && LTFlagEnabled(status.flags, lt::torrent_flags::paused)
            && !LTFlagEnabled(status.flags, lt::torrent_flags::stop_when_ready)
            && status.save_path == LTToStdString(savePath.stringByStandardizingPath)
            && (status.state == lt::torrent_status::downloading || status.state == lt::torrent_status::finished
                || status.state == lt::torrent_status::seeding)
            && status.is_finished == bool(expectsCompletedSelection);
    } catch (...) {
        return NO;
    }
}

- (BOOL)startTorrentWithIdentifier:(NSString *)recordIdentifier
                             error:(NSError * _Nullable __autoreleasing *)error {
    auto startedAt = std::chrono::steady_clock::now();
    LT_BRIDGE_LOG(@"start.begin", recordIdentifier, nil, YES);
    auto iterator = self->_handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (iterator == self->_handlesByRecordID.end() || !iterator->second.is_valid()) {
        LT_BRIDGE_LOG(@"start.not-found", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeTorrentNotFound, @"Торрент не найден в активной сессии.");
        }
        return NO;
    }

    // No second transfer may start while the previous disk receipt could
    // still arrive. Resuming retires exactly this handle's confirmed cycle.
    if ([self hasPendingPauseForIdentifier:recordIdentifier]) {
        if (error) *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"pause-pending");
        return NO;
    }
    auto const pause = _pauseCycles.find(iterator->second);
    if (pause != _pauseCycles.end()) {
        auto const last = pause->second.finalSnapshot;
        if (last.status == LTTorrentRuntimeStatusCompleted
            || (last.verifiedRestoreReady && last.status == LTTorrentRuntimeStatusSeeding)) {
            _stopAfterDownloadByRecordID[iterator->first] = false;
        }
        auto const save = _completionCheckpoints.find(iterator->second);
        if (save != _completionCheckpoints.end() && save->second.forPause) {
            [self cancelCompletionCheckpoint:iterator->second];
        }
        pause->second = {.resumedAt = lt::clock_type::now()};
    }
    _lastSnapshotStatusByRecordID.erase(iterator->first);

    // A torrent libtorrent stopped with an error stays stopped until the
    // error is cleared; "Повторить" may reach a handle that was kept. One
    // the disk refused a write to also leaves upload mode, or it would seed
    // without downloading.
    self->_restoresAwaitingDecision.erase(iterator->second);
    iterator->second.clear_error();
    iterator->second.unset_flags(lt::torrent_flags::upload_mode);
    self->_lastFileErrorByRecordID.erase(iterator->first);
    self->_writeErrorStopByRecordID.erase(iterator->first);
    iterator->second.unset_flags(lt::torrent_flags::paused);
    iterator->second.resume();
    _polledRecordIDs.insert(iterator->first);
    LT_BRIDGE_LOG(
        @"start.end",
        recordIdentifier,
        @{ @"totalMs": LTMillisecondsString(startedAt) },
        YES
    );
    return YES;
}

- (BOOL)forceRecheckTorrentWithIdentifier:(NSString *)recordIdentifier
                                    error:(NSError * _Nullable __autoreleasing *)error {
    auto startedAt = std::chrono::steady_clock::now();
    LT_BRIDGE_LOG(@"recheck.begin", recordIdentifier, nil, YES);
    auto iterator = self->_handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (iterator == self->_handlesByRecordID.end() || !iterator->second.is_valid()) {
        LT_BRIDGE_LOG(@"recheck.not-found", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeTorrentNotFound, @"Торрент не найден в активной сессии.");
        }
        return NO;
    }

    auto const pause = _pauseCycles.find(iterator->second);
    if (pause != _pauseCycles.end()) {
        // An initially paused attachment also gets one new observation.
        // Rechecking it does not grant permission to transfer.
        if (pause->second.finalSnapshot) { pause->second.requested = true; }
        pause->second.finalSnapshot = nil;
        pause->second.needsCheckpoint = false;
        [self cancelCompletionCheckpoint:iterator->second];
    }
    iterator->second.force_recheck();
    _polledRecordIDs.insert(iterator->first);
    LT_BRIDGE_LOG(
        @"recheck.end",
        recordIdentifier,
        @{ @"totalMs": LTMillisecondsString(startedAt) },
        YES
    );
    return YES;
}

- (void)requestPausedCheckpointWithIdentifier:(NSString *)recordIdentifier {
    if (![self isPauseConfirmedForIdentifier:recordIdentifier]) { return; }
    auto const& owner = *_handlesByRecordID.find(LTToStdString(recordIdentifier));
    auto const& handle = owner.second;
    auto& pause = _pauseCycles.at(handle);
    [self drainCheckpointReplyForHandle:handle];
    if (!pause.requested || pause.needsCheckpoint) { return; }
    if (![self canCheckpointHandle:handle]) {
        // A late reply may still arrive before quit. Only a settled pause
        // can be retried then, never an interrupted verification.
        pause.needsCheckpoint = pause.finalSnapshot
            && pause.finalSnapshot.status != LTTorrentRuntimeStatusChecking
            && pause.finalSnapshot.status != LTTorrentRuntimeStatusError;
        return;
    }
    auto& save = _completionCheckpoints.try_emplace(handle, owner.first).first->second;
    if (save.forPause && save.phase == LTCompletionCheckpoint::saved) { return; }
    pause.needsCheckpoint = true;
    save.forPause = true;
    save.phase = LTCompletionCheckpoint::ready;
    try {
        handle.save_resume_data(lt::torrent_handle::save_info_dict);
        save.phase = LTCompletionCheckpoint::requested;
    } catch (...) {
        // Keep the last installed map and let the final batch retry.
    }
}

- (NSArray<NSString *> *)pendingPausedCheckpointIdentifiers {
    if (!_session) { return @[]; }
    [self drainAlerts];
    NSMutableArray<NSString *> *pending = [NSMutableArray array];
    for (auto const& [handle, pause] : _pauseCycles) {
        if (!pause.needsCheckpoint) { continue; }
        auto const writer = _payloadWriters.find(handle);
        if (writer != _payloadWriters.end() && !writer->second.requested) {
            [pending addObject:LTToNSString(writer->second.recordID)];
        }
    }
    return pending;
}

- (NSArray<LTResumeCheckpoint *> *)checkpointTorrentsWithIdentifiers:(NSArray<NSString *> *)recordIdentifiers
                                                               error:(NSError * _Nullable __autoreleasing *)error {
    if (_session == nullptr) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeSessionNotBooted, @"Сессия libtorrent ещё не запущена.");
        }
        return nil;
    }

    auto startedAt = std::chrono::steady_clock::now();
    LT_BRIDGE_LOG(
        @"resume.batch.begin",
        @"-",
        @{ @"count": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(recordIdentifiers.count)] },
        YES
    );

    NSMutableArray<LTResumeCheckpoint *> *results = [[NSMutableArray alloc] init];
    std::map<std::string, lt::torrent_handle> pending;
    for (NSString *recordIdentifier in recordIdentifiers) {
        auto const owner = _handlesByRecordID.find(LTToStdString(recordIdentifier));
        if (owner != _handlesByRecordID.end()) { [self drainCheckpointReplyForHandle:owner->second]; }
    }
    [self drainAlerts];

    for (NSString *recordIdentifier in recordIdentifiers) {
        auto key = LTToStdString(recordIdentifier);
        auto iterator = self->_handlesByRecordID.find(key);
        if (iterator == self->_handlesByRecordID.end() || !iterator->second.is_valid()) {
            LT_BRIDGE_LOG(@"resume.skip", recordIdentifier, @{ @"reason": @"not-found" }, YES);
            [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                  status:@"not-found"
                                                            errorMessage:nil]];
            continue;
        }

        if (pending.count(key)) { continue; }
        if (![self canCheckpointHandle:iterator->second]) {
            [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                  status:@"failed"
                                                            errorMessage:@"checkpoint-unavailable"]];
            continue;
        }
        auto const previous = _completionCheckpoints.find(iterator->second);
        if (previous != _completionCheckpoints.end() && previous->second.forPause
            && previous->second.phase == LTCompletionCheckpoint::saved) {
            [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                  status:@"saved" errorMessage:nil]];
            continue;
        }
        try {
            [self cancelCompletionCheckpoint:iterator->second];
            iterator->second.save_resume_data();
            pending[key] = iterator->second;
            LT_BRIDGE_LOG(
                @"resume.requested",
                recordIdentifier,
                @{ @"resumeMode": @"checkpoint" },
                YES
            );
        } catch (std::exception const& exception) {
            LT_BRIDGE_LOG(
                @"resume.request.failed",
                recordIdentifier,
                @{ @"reason": LTToNSString(exception.what()) },
                YES
            );
            [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                  status:@"failed"
                                                            errorMessage:LTToNSString(exception.what())]];
        } catch (...) {
            LT_BRIDGE_LOG(
                @"resume.request.failed",
                recordIdentifier,
                @{ @"reason": @"save_resume_data-throw" },
                YES
            );
            [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                  status:@"failed"
                                                            errorMessage:@"save_resume_data-throw"]];
        }
    }

    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (!pending.empty() && std::chrono::steady_clock::now() < deadline) {
        _session->wait_for_alert(std::chrono::milliseconds(100));

        std::vector<lt::alert *> alerts;
        _session->pop_alerts(&alerts);
        [self noteAlerts:alerts];

        for (lt::alert *alert : alerts) {
            if (auto *resumeAlert = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
                for (auto iterator = pending.begin(); iterator != pending.end(); ++iterator) {
                    if (iterator->second != resumeAlert->handle) {
                        continue;
                    }

                    NSString *recordIdentifier = LTToNSString(iterator->first);
                    NSError *persistError = nil;
                    if (![self persistResumeDataFromParams:resumeAlert->params
                                       forRecordIdentifier:recordIdentifier
                                                     error:&persistError]) {
                        // A checkpoint is `saved` only after the file write is
                        // confirmed; one failure must not abort the whole batch.
                        [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                              status:@"failed"
                                                                        errorMessage:@"resume-persist-failed"]];
                        LT_BRIDGE_LOG(
                            @"resume.persist.failed",
                            recordIdentifier,
                            @{
                                @"resumeWaitMs": LTMillisecondsString(startedAt),
                                @"reason": persistError.localizedDescription ?: @"unknown"
                            },
                            YES
                        );
                        pending.erase(iterator);
                        break;
                    }

                    auto const pause = _pauseCycles.find(iterator->second);
                    if (pause != _pauseCycles.end() && pause->second.needsCheckpoint) {
                        pause->second.needsCheckpoint = false;
                        auto& save = _completionCheckpoints.try_emplace(iterator->second, iterator->first).first->second;
                        save.phase = LTCompletionCheckpoint::saved;
                        save.forPause = true;
                    }
                    [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                          status:@"saved"
                                                                    errorMessage:nil]];
                    LT_BRIDGE_LOG(
                        @"resume.alert.received",
                        recordIdentifier,
                        @{ @"resumeWaitMs": LTMillisecondsString(startedAt) },
                        YES
                    );
                    pending.erase(iterator);
                    break;
                }
                continue;
            }

            if (auto *failedAlert = lt::alert_cast<lt::save_resume_data_failed_alert>(alert)) {
                for (auto iterator = pending.begin(); iterator != pending.end(); ++iterator) {
                    if (iterator->second != failedAlert->handle) {
                        continue;
                    }

                    NSString *recordIdentifier = LTToNSString(iterator->first);
                    NSString *reason = LTToNSString(failedAlert->error.message());
                    [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                          status:@"failed"
                                                                    errorMessage:reason]];
                    LT_BRIDGE_LOG(
                        @"resume.alert.failed",
                        recordIdentifier,
                        @{
                            @"resumeWaitMs": LTMillisecondsString(startedAt),
                            @"reason": reason
                        },
                        YES
                    );
                    pending.erase(iterator);
                    break;
                }
            }
        }
    }

    for (auto const& entry : pending) {
        _timedOutCheckpoints.insert(entry.second);
        NSString *recordIdentifier = LTToNSString(entry.first);
        [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                              status:@"timed-out"
                                                        errorMessage:nil]];
        LT_BRIDGE_LOG(
            @"resume.timeout",
            recordIdentifier,
            @{ @"resumeWaitMs": LTMillisecondsString(startedAt) },
            YES
        );
    }

    LT_BRIDGE_LOG(
        @"resume.batch.end",
        @"-",
        @{
            @"resultCount": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(results.count)],
            @"totalMs": LTMillisecondsString(startedAt)
        },
        YES
    );

    return results;
}

// 2.0.14 posts torrent_removed_alert in on_torrent_aborted after the
// stop_torrent disk fence. A cache flush or an expired weak handle alone
// is insufficient. operator< compares weak owners even after expiration.
- (void)retireWriterIfClosed:(lt::torrent_handle const&)handle {
    auto const writer = _payloadWriters.find(handle);
    if (writer == _payloadWriters.end() || !writer->second.requested || handle.is_valid()) { return; }
    if (!writer->second.removed) { return; }
    _payloadWriters.erase(writer);
}

- (void)pruneClosingHandles {
    std::erase_if(_closingHandlesByRecordID, [&](auto const& entry) {
        if (entry.second.is_valid()) { return false; }
        [self retireWriterIfClosed:entry.second];
        LT_BRIDGE_LOG(@"remove.instance-released", LTToNSString(entry.first), nil, NO);
        return true;
    });
}

- (NSArray<NSString *> *)unresolvedPayloadWriterIdentifiers {
    if (_isShutDown) { return nil; }
    if (_session) { [self drainAlerts]; }
    [self pruneClosingHandles];
    NSMutableSet<NSString *> *pending = [NSMutableSet set];
    for (auto const& entry : _payloadWriters) { [pending addObject:LTToNSString(entry.second.recordID)]; }
    return pending.allObjects;
}

- (NSArray<NSString *> *)closingTorrentIdentifiers {
    [self pruneClosingHandles];
    NSMutableArray<NSString *> *identifiers = [NSMutableArray arrayWithCapacity:_closingHandlesByRecordID.size()];
    for (auto const& entry : _closingHandlesByRecordID) {
        [identifiers addObject:LTToNSString(entry.first)];
    }
    return identifiers;
}

- (BOOL)canAttachRecordIdentifier:(NSString *)recordIdentifier error:(NSError **)error {
    [self pruneClosingHandles];
    if (!_closingHandlesByRecordID.contains(LTToStdString(recordIdentifier))) { return YES; }
    if (error != nullptr) {
        *error = LTMakeError(ShatlLibtorrentErrorCodePreviousInstanceClosing, @"previous-instance-closing");
    }
    return NO;
}

- (BOOL)removeTorrentWithIdentifier:(NSString *)recordIdentifier
                              error:(NSError * _Nullable __autoreleasing *)error {
    return [self detachTorrent:recordIdentifier checkpoint:YES partfileRequest:nil error:error];
}

- (BOOL)detachPayloadWriterWithIdentifier:(NSString *)recordIdentifier
                                   error:(NSError * _Nullable __autoreleasing *)error {
    return [self detachTorrent:recordIdentifier checkpoint:NO partfileRequest:nil error:error];
}

// An expired writer can still lack its close receipt. Keep its original
// hashes available even when this download is attached under another ID.
- (BOOL)hasConflictingPartfileOwner:(std::string const&)key
                             hashes:(lt::info_hash_t const&)hashes
                          excluding:(lt::torrent_handle const&)owner {
    auto conflicts = [&](auto const& other) {
        return other.recordID == key || LTInfoHashesOverlap(other.hashes, hashes)
            || other.hashes.get_best() == hashes.get_best();
    };
    for (auto const& [handle, writer] : _payloadWriters) {
        if (handle != owner && conflicts(writer)) { return YES; }
    }
    for (auto const& pending : _pendingPartfiles) {
        if (conflicts(pending.second)) { return YES; }
    }
    return NO;
}

- (BOOL)submitRemovalForHandle:(lt::torrent_handle const&)handle
                      recordID:(std::string const&)key
               partfileRequest:(NSUUID *)request
                         error:(NSError **)error {
    auto& writer = _payloadWriters.try_emplace(handle, LTWriterReceipt{key, {}}).first->second;
    if (request) {
        auto const token = LTToStdString(request.UUIDString);
        if (_partfileResults.contains(token) || _pendingPartfiles.contains(handle)) {
            return LTRejectPartfile(error);
        }
        _pendingPartfiles.emplace(handle, LTPartfileRequest{token, key, writer.hashes});
        _partfileResults.emplace(token, std::nullopt);
    }
    _closingHandlesByRecordID.emplace(key, handle);
    writer.requested = true;
    try {
        if (request) {
            _session->remove_torrent(handle, lt::session_handle::delete_partfile);
        } else {
            _session->remove_torrent(handle);
        }
    } catch (std::exception const& exception) {
        writer.requested = false;
        _closingHandlesByRecordID.erase(key);
        if (request) { [self forgetPartfileRequest:request]; }
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what())); }
        return NO;
    }
    return YES;
}

- (BOOL)removeColdPartfileWithIdentifier:(NSString *)recordIdentifier
                          torrentFilePath:(NSString *)path
                          archiveIdentity:(LTArchiveIdentity *)identity
                             partfileName:(NSString *)name
                                 savePath:(NSString *)savePath
                                  request:(NSUUID *)request
                                    error:(NSError * _Nullable __autoreleasing *)error {
    // Never boot networking for cleanup or allow a checkpoint to supply peers,
    // file mappings, flags or the destination.
    if (!_session || !request || !identity || !recordIdentifier.length || !LTAbsoluteFolderPath(savePath)
        || (identity.checkpointID && ![identity.checkpointID.UUIDString isEqualToString:recordIdentifier])
        || _partfileResults.contains(LTToStdString(request.UUIDString))) {
        return LTRejectPartfile(error);
    }
    auto info = [self readArchiveAtPath:path expecting:identity verifiedCheckpoint:nullptr error:error];
    if (!info) { return NO; }
    auto const hashes = info->info_hashes();
    auto const key = LTToStdString(recordIdentifier);
    lt::torrent_handle handle;
    try {
        [self drainAlerts];
        [self pruneClosingHandles];
        if (_handlesByRecordID.contains(key) || _closingHandlesByRecordID.contains(key)
            || [self hasConflictingPartfileOwner:key hashes:hashes excluding:handle]
            || (hashes.has_v1() && _session->find_torrent(hashes.v1).is_valid())
            || (hashes.has_v2() && _session->find_torrent(hashes.v2).is_valid())) {
            return LTRejectPartfile(error);
        }

        // In 2.0.14 even a paused torrent can supply bootstrap nodes to the
        // session. Drain all three lists from this verified metadata object.
        (void)info->_internal_drain();
        if (!info->trackers().empty() || !info->web_seeds().empty() || !info->nodes().empty()) {
            return LTRejectPartfile(error);
        }
        lt::add_torrent_params params;
        params.ti = std::move(info);
        params.save_path = LTToStdString(savePath.stringByStandardizingPath);
        params.flags = lt::torrent_flags::paused | lt::torrent_flags::duplicate_is_error
            | lt::torrent_flags::no_verify_files | lt::torrent_flags::disable_dht
            | lt::torrent_flags::disable_lsd | lt::torrent_flags::disable_pex
            | lt::torrent_flags::override_trackers | lt::torrent_flags::override_web_seeds
            | lt::torrent_flags::apply_ip_filter;
        if (!LTPartfileTargetIsSafe(name, savePath, hashes, params.save_path)) { return LTRejectPartfile(error); }
        lt::error_code ec;
        handle = _session->add_torrent(params, ec);
        if (ec || !handle.is_valid() || _payloadWriters.contains(handle)) { return LTRejectPartfile(error); }
    } catch (std::exception const&) {
        return LTRejectPartfile(error);
    }

    // This handle never enters the lists used by Start, polling or checkpoints.
    // Even a failed cleanup must close through the ordinary writer barrier.
    _payloadWriters.emplace(handle, LTWriterReceipt{key, hashes});
    bool eligible = false;
    try {
        auto const status = handle.status(lt::torrent_handle::query_save_path);
        eligible = status.info_hashes == hashes && LTFlagEnabled(status.flags, lt::torrent_flags::paused)
            && !LTFlagEnabled(status.flags, lt::torrent_flags::auto_managed)
            && LTPartfileTargetIsSafe(name, savePath, hashes, status.save_path);
    } catch (std::exception const&) {
        // Only plain removal is allowed if the attachment cannot be verified.
    }
    if (eligible && [self submitRemovalForHandle:handle recordID:key partfileRequest:request error:error]) { return YES; }
    [self submitRemovalForHandle:handle recordID:key partfileRequest:nil error:nullptr];
    return eligible ? NO : LTRejectPartfile(error);
}

- (BOOL)detachPayloadWriterWithIdentifier:(NSString *)recordIdentifier
                         deletingPartfile:(NSString *)name
                                 savePath:(NSString *)savePath
                                  request:(NSUUID *)request
                                    error:(NSError * _Nullable __autoreleasing *)error {
    auto const key = LTToStdString(recordIdentifier);
    auto const owner = _handlesByRecordID.find(key);
    if (!request || !_session || owner == _handlesByRecordID.end() || !owner->second.is_valid()) {
        return LTRejectPartfile(error);
    }
    auto const& handle = owner->second;
    auto const writer = _payloadWriters.find(handle);
    if (writer == _payloadWriters.end() || writer->second.recordID != key || writer->second.requested
        || [self hasConflictingPartfileOwner:key hashes:writer->second.hashes excluding:handle]) {
        return LTRejectPartfile(error);
    }
    try {
        auto const status = handle.status(lt::torrent_handle::query_save_path);
        if (status.info_hashes != writer->second.hashes
            || !LTPartfileTargetIsSafe(name, savePath, status.info_hashes, status.save_path)) {
            return LTRejectPartfile(error);
        }
    } catch (std::exception const&) {
        return LTRejectPartfile(error);
    }
    return [self detachTorrent:recordIdentifier checkpoint:NO partfileRequest:request error:error];
}

- (BOOL)detachTorrent:(NSString *)recordIdentifier
            checkpoint:(BOOL)checkpoint
       partfileRequest:(NSUUID *)request
                 error:(NSError * _Nullable __autoreleasing *)error {
    auto startedAt = std::chrono::steady_clock::now();
    LT_BRIDGE_LOG(@"remove.begin", recordIdentifier, nil, YES);
    auto key = LTToStdString(recordIdentifier);
    auto iterator = self->_handlesByRecordID.find(key);
    if (iterator == self->_handlesByRecordID.end() || !iterator->second.is_valid()) {
        LT_BRIDGE_LOG(@"remove.not-found", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeTorrentNotFound, @"Торрент не найден в активной сессии.");
        }
        return NO;
    }

    if (checkpoint) {
        [self saveResumeDataForHandle:iterator->second recordIdentifier:recordIdentifier];
    }

    LT_BRIDGE_LOG(@"remove.session-call", recordIdentifier, nil, YES);
    if (![self submitRemovalForHandle:iterator->second recordID:key partfileRequest:request error:error]) { return NO; }
    self->_restoresAwaitingDecision.erase(iterator->second);
    _completionCheckpoints.erase(iterator->second);
    _firstV1Completions.erase(iterator->second);
    [self forgetPauseForHandle:iterator->second];
    _polledRecordIDs.erase(key);
    self->_handlesByRecordID.erase(iterator);
    self->_stopAfterDownloadByRecordID.erase(key);
    self->_lastSnapshotStatusByRecordID.erase(key);
#if DEBUG
    self->_lastSwarmByRecordID.erase(key);
#endif
    self->_lastFileErrorByRecordID.erase(key);
    self->_writeErrorStopByRecordID.erase(key);
    LT_BRIDGE_LOG(
        @"remove.end",
        recordIdentifier,
        @{ @"totalMs": LTMillisecondsString(startedAt) },
        YES
    );
    return YES;
}

/// Reads the alerts nothing else waits for: router answers while port
/// forwarding is on, diagnostics while the log is on. Keeps the alert mask in
/// step with the log, which can be switched on while the session runs.
- (void)drainAlerts {
#if DEBUG
    BOOL const diagnostics = LTDiagnosticsLoggingEnabled();
    if (diagnostics != _diagnosticAlertsEnabled) {
        _diagnosticAlertsEnabled = diagnostics;
        lt::settings_pack pack;
        pack.set_int(lt::settings_pack::alert_mask, LTSessionAlertMask(diagnostics, _portForwardingEnabled));
        _session->apply_settings(pack);
        _peerEventsByRecordID.clear();
        _peerEventsWindowStartedAt = std::chrono::steady_clock::now();
    }
#endif
    // Status receipts and file errors are shared with every other reader.
    std::vector<lt::alert *> alerts;
    _session->pop_alerts(&alerts);
    [self noteAlerts:alerts];
#if DEBUG
    if (!diagnostics) {
        return;
    }

    auto const now = std::chrono::steady_clock::now();
    if (now - _peerEventsWindowStartedAt >= std::chrono::seconds(10)) {
        [self flushPeerEventsWithWindow:now - _peerEventsWindowStartedAt];
        _peerEventsWindowStartedAt = now;
    }
#endif
}

- (BOOL)beginQueueTrackerHintForArchive:(NSString *)path token:(NSString *)token {
    return [self beginQueueTrackerHintForArchive:path token:token archiveIdentity:nil];
}

- (BOOL)beginQueueTrackerHintForArchive:(NSString *)path token:(NSString *)token archiveIdentity:(LTArchiveIdentity *)archiveIdentity {
    auto const key = LTToStdString(token);
    if (!_session || _queueTrackerHints.size() >= 2 || _queueTrackerHints.contains(key)) { return NO; }

    lt::error_code ec;
    auto info = [self readArchiveAtPath:path expecting:archiveIdentity verifiedCheckpoint:nullptr error:nil];
    if (!info || _session->find_torrent(info->info_hashes().get_best()).is_valid()) { return NO; }

    auto const now = std::chrono::steady_clock::now();
    std::erase_if(_queueTrackerCooldowns, [now](auto const& entry) { return entry.second <= now; });
    for (auto const& tracker : info->trackers()) {
        NSURLComponents *url = [NSURLComponents componentsWithString:LTToNSString(tracker.url)];
        NSString *scheme = url.scheme.lowercaseString;
        if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"udp"])
            || !url.host.length) { continue; }
        auto const host = LTToStdString(url.host.lowercaseString);
        if (_queueTrackerCooldowns.contains(host)) { continue; }
        bool const busy = std::any_of(_queueTrackerHints.begin(), _queueTrackerHints.end(),
            [&](auto const& entry) { return entry.second.host == host; });
        if (busy) { continue; }

        lt::add_torrent_params params;
        params.info_hashes = info->info_hashes();
        params.trackers = {tracker.url};
        params.save_path = LTToStdString(_resumeDataDirectoryURL.path);
        params.flags &= ~lt::torrent_flags::auto_managed;
        params.flags |= lt::torrent_flags::paused | lt::torrent_flags::upload_mode
            | lt::torrent_flags::disable_dht | lt::torrent_flags::disable_lsd
            | lt::torrent_flags::disable_pex | lt::torrent_flags::duplicate_is_error;
        auto const handle = _session->add_torrent(params, ec);
        if (ec || !handle.is_valid()) { return NO; }
        _queueTrackerHints.emplace(key, LTQueueTrackerHint{handle, info->info_hashes(), host});
        // Also applies after cancellation/timeout. Do not hammer a shared
        // tracker when a batch contains hundreds of different torrents.
        _queueTrackerCooldowns[host] = now + std::chrono::seconds(60);
        handle.scrape_tracker(0);
        return YES;
    }
    return NO;
}

- (nullable NSArray<NSNumber *> *)queueTrackerHintForToken:(NSString *)token {
    if (!_session) { return @[]; }
    [self drainAlerts];
    auto const it = _queueTrackerHints.find(LTToStdString(token));
    if (it == _queueTrackerHints.end()) { return @[]; }
    auto const& hint = it->second;
    if (!hint.replied) { return nil; }
    return @[@(hint.seeds), @(hint.leechers)];
}

- (void)finishQueueTrackerHintForToken:(NSString *)token {
    auto const it = _queueTrackerHints.find(LTToStdString(token));
    if (it == _queueTrackerHints.end()) { return; }
    if (_session && it->second.handle.is_valid()) { _session->remove_torrent(it->second.handle); }
    _queueTrackerHints.erase(it);
}

/// libtorrent posts replies to a manual scrape even with tracker alert logging
/// disabled. All alert consumers feed noteAlerts, including resume checkpoints.
- (void)noteQueueTrackerHintAlerts:(std::vector<lt::alert *> const&)alerts {
    if (_queueTrackerHints.empty()) { return; }
    for (lt::alert *alert : alerts) {
        auto const reply = lt::alert_cast<lt::scrape_reply_alert>(alert);
        auto const failed = lt::alert_cast<lt::scrape_failed_alert>(alert);
        if (!reply && !failed) { continue; }
        auto const& handle = reply ? reply->handle : failed->handle;
        for (auto& [key, hint] : _queueTrackerHints) {
            if (hint.handle != handle) { continue; }
            hint.replied = true;
            if (reply) {
                hint.seeds = std::max(hint.seeds, reply->complete);
                hint.leechers = std::max(hint.leechers, reply->incomplete);
            } else {
                _queueTrackerCooldowns[hint.host] = std::chrono::steady_clock::now() + std::chrono::minutes(15);
            }
        }
    }
}

- (void)cancelCompletionCheckpoint:(lt::torrent_handle const&)handle {
    auto it = _completionCheckpoints.find(handle);
    if (it == _completionCheckpoints.end()) { return; }
    if (it->second.phase == LTCompletionCheckpoint::requested) {
        it->second.phase = LTCompletionCheckpoint::discardReply;
    } else if (it->second.phase == LTCompletionCheckpoint::saved) {
        _completionCheckpoints.erase(it);
    }
}

- (void)observeCompletion:(LTTorrentSnapshot *)snapshot forKey:(std::string const&)key {
    auto const owner = _handlesByRecordID.find(key);
    if (owner == _handlesByRecordID.end()) { return; }
    auto const& handle = owner->second;
    if (snapshot.verifiedRestoreReady) { return; }
    auto const pause = _pauseCycles.find(handle);
    if (_timedOutCheckpoints.count(handle)
        || (pause != _pauseCycles.end() && pause->second.requested && pause->second.confirmed)) { return; }
    if (snapshot.status != LTTorrentRuntimeStatusSeeding) {
        auto const previous = _completionCheckpoints.find(handle);
        if (snapshot.status != LTTorrentRuntimeStatusChecking || (previous != _completionCheckpoints.end()
                && previous->second.phase != LTCompletionCheckpoint::saved)) {
            [self cancelCompletionCheckpoint:handle];
        }
        return;
    }
    auto& save = _completionCheckpoints.try_emplace(handle, key).first->second;
    auto const now = std::chrono::steady_clock::now();
    if (save.phase != LTCompletionCheckpoint::ready || now < save.nextAttempt) { return; }
    save.nextAttempt = now + std::chrono::seconds(save.retrySeconds);
    save.retrySeconds = std::min(save.retrySeconds * 2, 60);
    try {
        // Metadata lets the response validate selected piece ranges without a
        // second synchronous handle call. The archive already stores it.
        save.forPause = false;
        handle.save_resume_data(lt::torrent_handle::save_info_dict);
        save.phase = LTCompletionCheckpoint::requested;
    } catch (...) {
        // The next eligible poll can retry while this instance is still seeding.
    }
}

- (bool)consumeCompletionReply:(lt::alert *)alert {
    auto *reply = lt::alert_cast<lt::save_resume_data_alert>(alert);
    auto const *failure = lt::alert_cast<lt::save_resume_data_failed_alert>(alert);
    if (!reply && !failure) { return false; }
    auto const& handle = reply ? reply->handle : failure->handle;
    // A timed-out batch retains its reply slot. No newer save can use it.
    if (_timedOutCheckpoints.erase(handle)) { return true; }
    // Only the asynchronous completion and pause saves ask for metadata.
    if (reply && !reply->params.ti) { return false; }
    auto it = _completionCheckpoints.find(handle);
    if (it == _completionCheckpoints.end()) { return reply != nullptr; }
    auto& save = it->second;
    if (save.phase == LTCompletionCheckpoint::discardReply) {
        // A skipped save still cleared the handle's dirty flags.
        save.phase = LTCompletionCheckpoint::ready;
        return true;
    }
    if (save.phase != LTCompletionCheckpoint::requested) { return reply != nullptr; }
    save.phase = LTCompletionCheckpoint::ready;
    auto const owner = _handlesByRecordID.find(save.recordID);
    if (owner == _handlesByRecordID.end() || owner->second != handle) {
        _completionCheckpoints.erase(it);
        return true;
    }
    auto const pause = _pauseCycles.find(handle);
    if (save.forPause && (pause == _pauseCycles.end() || !pause->second.needsCheckpoint)) { return true; }
    if (reply && (save.forPause || LTHasAllSelectedPieces(reply->params, reply->params.ti->files()))) {
        reply->params.ti.reset();
        if ([self persistResumeDataFromParams:reply->params forRecordIdentifier:LTToNSString(save.recordID) error:nullptr]) {
            save.phase = LTCompletionCheckpoint::saved;
            if (save.forPause) { pause->second.needsCheckpoint = false; }
        }
    }
    return true;
}

- (void)forgetPauseForHandle:(lt::torrent_handle const&)handle {
    _pauseCycles.erase(handle);
    _timedOutCheckpoints.erase(handle);
}

- (void)notePauseAlerts:(std::vector<lt::alert *> const&)alerts {
    for (auto const *alert : alerts) {
        auto const *paused = lt::alert_cast<lt::torrent_paused_alert>(alert);
        if (!paused) { continue; }
        auto const writer = _payloadWriters.find(paused->handle);
        if (writer == _payloadWriters.end() || writer->second.requested) { continue; }
        auto const owner = _handlesByRecordID.find(writer->second.recordID);
        if (owner == _handlesByRecordID.end() || owner->second != paused->handle) { continue; }
        auto& pause = _pauseCycles[paused->handle];
        if (paused->timestamp() >= pause.resumedAt) { pause.confirmed = true; }
    }
}

- (void)notePartfileAlerts:(std::vector<lt::alert *> const&)alerts {
    if (_pendingPartfiles.empty()) { return; }
    for (lt::alert *alert : alerts) {
        auto const *deleted = lt::alert_cast<lt::torrent_deleted_alert>(alert);
        auto const *failed = lt::alert_cast<lt::torrent_delete_failed_alert>(alert);
        if (!deleted && !failed) { continue; }
        // Weak ownership survives expiry. A late reply from an older handle
        // must never resolve a new request for the same record or hashes.
        auto const pending = _pendingPartfiles.find(deleted ? deleted->handle : failed->handle);
        if (pending == _pendingPartfiles.end()) { continue; }
        _partfileResults.at(pending->second.token) = deleted || LTPOSIXErrorCode(failed->error) == ENOENT;
        _pendingPartfiles.erase(pending);
    }
}

- (NSNumber *)takePartfileResultForRequest:(NSUUID *)request {
    if (!_session) { return nil; }
    auto const result = _partfileResults.find(LTToStdString(request.UUIDString));
    if (result == _partfileResults.end()) { return nil; }
    if (!result->second.has_value()) { [self drainAlerts]; }
    if (!result->second.has_value()) { return nil; }
    BOOL const success = *result->second;
    _partfileResults.erase(result);
    return @(success);
}

- (void)forgetPartfileRequest:(NSUUID *)request {
    auto const token = LTToStdString(request.UUIDString);
    _partfileResults.erase(token);
    std::erase_if(_pendingPartfiles, [&](auto const& entry) { return entry.second.token == token; });
}

- (void)noteAlerts:(std::vector<lt::alert *>&)alerts {
    // Every consumer sees the same close receipts here. An earlier I/O
    // error or a dropped alert cannot invalidate a matching receipt.
    // If that receipt itself is lost, the writer stays pending.
    for (lt::alert *alert : alerts) {
        auto *removed = lt::alert_cast<lt::torrent_removed_alert>(alert);
        if (!removed) { continue; }
        auto writer = _payloadWriters.find(removed->handle);
        if (writer == _payloadWriters.end() || !writer->second.requested) { continue; }
        writer->second.removed = true;
        [self retireWriterIfClosed:removed->handle];
    }
    [self notePauseAlerts:alerts];
    [self noteQueueTrackerHintAlerts:alerts];
    [self noteFileErrorAlerts:alerts];
    [self notePartfileAlerts:alerts];
    [self notePortMappingAlerts:alerts];
#if DEBUG
    [self noteTrackerScrapeAlerts:alerts];
    [self logDiagnosticAlerts:alerts];
#endif
    // save_resume_data replies are posted in request order on libtorrent's
    // session thread. Leave synchronous quit/detach only their own replies.
    std::erase_if(alerts, [&](lt::alert *alert) { return [self consumeCompletionReply:alert]; });
}

#if DEBUG
- (BOOL)scrapeTrackersForTorrentWithIdentifier:(NSString *)recordIdentifier {
    auto iterator = _handlesByRecordID.find(LTToStdString(recordIdentifier));
    if (_session == nullptr || iterator == _handlesByRecordID.end() || !iterator->second.is_valid()) {
        return NO;
    }
    std::vector<lt::announce_entry> const trackers = iterator->second.trackers();
    LTTrackerScrapeProbe probe;
    probe.startedAt = std::chrono::steady_clock::now();
    probe.trackerCount = static_cast<int>(trackers.size());
    _trackerScrapesByRecordID[iterator->first] = probe;
    for (int index = 0; index < static_cast<int>(trackers.size()); ++index) {
        iterator->second.scrape_tracker(index);
    }
    return YES;
}

- (nullable LTTrackerScrape *)trackerScrapeForTorrentWithIdentifier:(NSString *)recordIdentifier {
    if (_session != nullptr) {
        std::vector<lt::alert *> alerts;
        _session->pop_alerts(&alerts);
        [self noteAlerts:alerts];
    }
    auto found = _trackerScrapesByRecordID.find(LTToStdString(recordIdentifier));
    if (found == _trackerScrapesByRecordID.end()) {
        return nil;
    }
    NSMutableArray<LTTrackerScrapeAnswer *> *answers = [NSMutableArray array];
    for (auto const& answer : found->second.answers) {
        [answers addObject:[[LTTrackerScrapeAnswer alloc]
            initWithTracker:LTToNSString(answer.tracker)
               milliseconds:answer.milliseconds
                      seeds:answer.seeds
                   leechers:answer.leechers
               errorMessage:answer.error.empty() ? nil : LTToNSString(answer.error)]];
    }
    auto const elapsed = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - found->second.startedAt
    ).count();
    return [[LTTrackerScrape alloc] initWithTrackerCount:found->second.trackerCount
                                     elapsedMilliseconds:elapsed
                                                 answers:answers];
}

/// One answer per tracker: libtorrent may answer once per listen socket, and
/// a success counts over a failure.
- (void)noteTrackerScrapeAlerts:(std::vector<lt::alert *> const&)alerts {
    if (_trackerScrapesByRecordID.empty()) {
        return;
    }
    for (lt::alert *alert : alerts) {
        auto *reply = lt::alert_cast<lt::scrape_reply_alert>(alert);
        auto *failure = reply == nullptr ? lt::alert_cast<lt::scrape_failed_alert>(alert) : nullptr;
        if (reply == nullptr && failure == nullptr) {
            continue;
        }
        lt::torrent_handle const& handle = reply != nullptr ? reply->handle : failure->handle;
        for (auto const& entry : _handlesByRecordID) {
            if (entry.second != handle) {
                continue;
            }
            auto probe = _trackerScrapesByRecordID.find(entry.first);
            if (probe == _trackerScrapesByRecordID.end()) {
                break;
            }
            LTTrackerScrapeProbe::Answer answer;
            answer.tracker = LTToStdString(LTRedactedTrackerURL(reply != nullptr ? reply->tracker_url() : failure->tracker_url()));
            answer.milliseconds = std::chrono::duration<double, std::milli>(
                std::chrono::steady_clock::now() - probe->second.startedAt
            ).count();
            if (reply != nullptr) {
                answer.seeds = reply->complete;
                answer.leechers = reply->incomplete;
            } else {
                std::string const message = failure->error_message();
                answer.error = message.empty() ? failure->error.message() : message;
                if (answer.error.empty()) {
                    answer.error = "failed";
                }
            }
            auto& answers = probe->second.answers;
            auto same = std::find_if(answers.begin(), answers.end(), [&](auto const& known) {
                return known.tracker == answer.tracker;
            });
            if (same == answers.end()) {
                answers.push_back(answer);
            } else if (!same->error.empty() && answer.error.empty()) {
                *same = answer;
            }
            break;
        }
    }
}
#endif

/// Keeps the last file error of each download: the status keeps no error
/// when the disk refuses a write, and the alert alone says why.
- (void)noteFileErrorAlerts:(std::vector<lt::alert *> const&)alerts {
    for (lt::alert *alert : alerts) {
        auto *fileError = lt::alert_cast<lt::file_error_alert>(alert);
        if (fileError == nullptr) {
            continue;
        }
        for (auto const& entry : _handlesByRecordID) {
            if (entry.second == fileError->handle) {
                _lastFileErrorByRecordID[entry.first] = fileError->error;
                LT_BRIDGE_LOG(
                    @"file.error",
                    LTToNSString(entry.first),
                    (@{
                        @"operation": LTToNSString(lt::operation_name(fileError->op)),
                        @"error": LTToNSString(fileError->error.message()),
                        @"code": [NSString stringWithFormat:@"%ld", static_cast<long>(LTPOSIXErrorCode(fileError->error))]
                    }),
                    YES
                );
                break;
            }
        }
    }
}

/// libtorrent answers a write the disk refuses (no space, no access, a
/// read-only disk) by downloading no more and seeding what it has, trying
/// again on its own every ten minutes, with no error in the status: the
/// card showed "Скачивается" at no speed. Shatl stops such a download and
/// reports the refusal as its error, so the card says why and "Повторить"
/// starts it again. Returns the error that stopped the download, or none.
- (lt::error_code)stopDownloadRefusedByDiskIfNeeded:(lt::torrent_handle const&)handle
                                          recordKey:(std::string const&)recordKey
                                             status:(lt::torrent_status&)status {
    auto stop = _writeErrorStopByRecordID.find(recordKey);
    if (stop != _writeErrorStopByRecordID.end()) {
        return stop->second;
    }
    if (status.errc || !LTFlagEnabled(status.flags, lt::torrent_flags::upload_mode)) {
        return {};
    }

    auto lastError = _lastFileErrorByRecordID.find(recordKey);
    if (lastError == _lastFileErrorByRecordID.end()) {
        // libtorrent posts the alert before it turns upload mode on, so an
        // alert not read yet is already in the queue.
        std::vector<lt::alert *> alerts;
        _session->pop_alerts(&alerts);
        [self noteAlerts:alerts];
        lastError = _lastFileErrorByRecordID.find(recordKey);
    }
    // Without its alert the cause is unknown, and the card shows an
    // internal error rather than guess one.
    lt::error_code const refusal = lastError != _lastFileErrorByRecordID.end()
        ? lastError->second
        : lt::error_code(ECANCELED, boost::system::generic_category());
    _writeErrorStopByRecordID[recordKey] = refusal;
    handle.pause();
    handle.set_flags(lt::torrent_flags::paused);
    // libtorrent checks a piece against the blocks still in memory, so a
    // piece whose write was refused may already count as downloaded and go
    // into resume data as such. Checking the files again, paused, keeps
    // only what reached the disk; resume data saved meanwhile keeps only
    // the pieces checked so far.
    handle.force_recheck();
    LT_BRIDGE_LOG(
        @"write.refused.stop",
        LTToNSString(recordKey),
        (@{
            @"error": LTToNSString(refusal.message()),
            @"code": [NSString stringWithFormat:@"%ld", static_cast<long>(LTPOSIXErrorCode(refusal))],
            @"alertSeen": lastError != _lastFileErrorByRecordID.end() ? @"1" : @"0"
        }),
        YES
    );
    status = handle.status();
    return refusal;
}

- (void)notePortMappingAlerts:(std::vector<lt::alert *> const&)alerts {
    if (!_portForwardingEnabled) {
        return;
    }
    for (lt::alert *alert : alerts) {
        if (auto *mapped = lt::alert_cast<lt::portmap_alert>(alert)) {
            [_portMapping recordMapping:static_cast<int>(mapped->mapping)
                atAddress:LTToNSString(mapped->local_address.to_string())
                transport:LTPortMappingTransportName(mapped->map_transport)
                tcp:mapped->map_protocol == lt::portmap_protocol::tcp
                externalPort:mapped->map_protocol == lt::portmap_protocol::none ? 0 : mapped->external_port
                error:nil atTime:LTPortMappingTime(mapped->timestamp())];
        } else if (auto *failed = lt::alert_cast<lt::portmap_error_alert>(alert)) {
            [_portMapping recordMapping:static_cast<int>(failed->mapping)
                atAddress:LTToNSString(failed->local_address.to_string())
                transport:LTPortMappingTransportName(failed->map_transport)
                tcp:NO externalPort:0 error:LTToNSString(failed->error.message())
                atTime:LTPortMappingTime(failed->timestamp())];
        }
    }
}

#if DEBUG
/// Tracker replies, router answers and listen sockets go to the log one by
/// one. Peer connections are only counted: a busy swarm makes hundreds a second.
- (void)logDiagnosticAlerts:(std::vector<lt::alert *> const&)alerts {
    if (alerts.empty() || !LTDiagnosticsLoggingEnabled()) {
        return;
    }

    std::unordered_map<lt::torrent_handle, std::string> recordKeysByHandle;
    bool hasRecordKeys = false;
    auto recordKeyFor = [&](lt::torrent_handle const& handle) -> std::string const * {
        if (!hasRecordKeys) {
            hasRecordKeys = true;
            for (auto const& entry : self->_handlesByRecordID) {
                recordKeysByHandle.emplace(entry.second, entry.first);
            }
        }
        auto found = recordKeysByHandle.find(handle);
        return found != recordKeysByHandle.end() ? &found->second : nullptr;
    };
    auto recordIdentifierFor = [&](lt::torrent_handle const& handle) -> NSString * {
        std::string const *key = recordKeyFor(handle);
        return key != nullptr ? LTToNSString(*key) : @"-";
    };
    LTInterfaceNames interfaces;

    for (lt::alert *alert : alerts) {
        if (auto *announce = lt::alert_cast<lt::tracker_announce_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"tracker.announce",
                recordIdentifierFor(announce->handle),
                (@{
                    @"event": LTTrackerEventName(announce->event),
                    @"tracker": LTRedactedTrackerURL(announce->tracker_url()),
                    @"via": interfaces.labelFor(announce->local_endpoint.address())
                }),
                NO
            );
        } else if (auto *reply = lt::alert_cast<lt::tracker_reply_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"tracker.reply",
                recordIdentifierFor(reply->handle),
                (@{
                    @"peers": [NSString stringWithFormat:@"%d", reply->num_peers],
                    @"tracker": LTRedactedTrackerURL(reply->tracker_url()),
                    @"via": interfaces.labelFor(reply->local_endpoint.address())
                }),
                NO
            );
        } else if (auto *trackerError = lt::alert_cast<lt::tracker_error_alert>(alert)) {
            // libtorrent tries every local address and skips those that
            // cannot reach the tracker; that is not an answer from it.
            if (trackerError->error == lt::errors::announce_skipped) {
                continue;
            }
            // A tracker that answers with a refusal puts its text in
            // `failure_reason`; a network failure leaves it empty.
            char const *failureReason = trackerError->failure_reason();
            LT_BRIDGE_LOG(
                @"tracker.error",
                recordIdentifierFor(trackerError->handle),
                (@{
                    @"reason": LTToNSString(failureReason != nullptr ? failureReason : ""),
                    @"error": LTToNSString(trackerError->error.message()),
                    @"operation": LTToNSString(lt::operation_name(trackerError->op)),
                    @"timesInRow": [NSString stringWithFormat:@"%d", trackerError->times_in_row],
                    @"tracker": LTRedactedTrackerURL(trackerError->tracker_url()),
                    @"via": interfaces.labelFor(trackerError->local_endpoint.address())
                }),
                YES
            );
        } else if (auto *warning = lt::alert_cast<lt::tracker_warning_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"tracker.warning",
                recordIdentifierFor(warning->handle),
                (@{
                    @"message": LTToNSString(warning->warning_message()),
                    @"tracker": LTRedactedTrackerURL(warning->tracker_url()),
                    @"via": interfaces.labelFor(warning->local_endpoint.address())
                }),
                NO
            );
        } else if (auto *connected = lt::alert_cast<lt::peer_connect_alert>(alert)) {
            if (std::string const *key = recordKeyFor(connected->handle)) {
                LTPeerEventCounts& counts = _peerEventsByRecordID[*key];
                bool const isUTP = LTIsUTPSocket(connected->socket_type);
                if (connected->direction == lt::peer_connect_alert::direction_t::in) {
                    (isUTP ? counts.connectedInUTP : counts.connectedInTCP) += 1;
                } else {
                    (isUTP ? counts.connectedOutUTP : counts.connectedOutTCP) += 1;
                }
            }
        } else if (auto *disconnected = lt::alert_cast<lt::peer_disconnected_alert>(alert)) {
            if (std::string const *key = recordKeyFor(disconnected->handle)) {
                std::string reason = std::string(lt::operation_name(disconnected->op))
                    + ": " + disconnected->error.message();
                _peerEventsByRecordID[*key].disconnectReasons[reason] += 1;
            }
        } else if (auto *listening = lt::alert_cast<lt::listen_succeeded_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"listen.succeeded",
                @"-",
                (@{
                    @"port": [NSString stringWithFormat:@"%d", listening->port],
                    @"type": LTToNSString(lt::socket_type_name(listening->socket_type)),
                    @"via": interfaces.labelFor(listening->address)
                }),
                NO
            );
        } else if (auto *listenFailed = lt::alert_cast<lt::listen_failed_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"listen.failed",
                @"-",
                (@{
                    @"error": LTToNSString(listenFailed->error.message()),
                    @"operation": LTToNSString(lt::operation_name(listenFailed->op)),
                    @"port": [NSString stringWithFormat:@"%d", listenFailed->port],
                    @"type": LTToNSString(lt::socket_type_name(listenFailed->socket_type)),
                    @"via": interfaces.labelFor(listenFailed->address)
                }),
                YES
            );
        } else if (auto *mapped = lt::alert_cast<lt::portmap_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"portmap.mapped",
                @"-",
                (@{
                    @"externalPort": [NSString stringWithFormat:@"%d", mapped->external_port],
                    @"protocol": mapped->map_protocol == lt::portmap_protocol::tcp ? @"TCP" : @"UDP",
                    @"transport": LTPortMappingTransportName(mapped->map_transport),
                    @"via": interfaces.labelFor(mapped->local_address)
                }),
                YES
            );
        } else if (auto *failed = lt::alert_cast<lt::portmap_error_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"portmap.failed",
                @"-",
                (@{
                    @"error": LTToNSString(failed->error.message()),
                    @"transport": LTPortMappingTransportName(failed->map_transport),
                    @"via": interfaces.labelFor(failed->local_address)
                }),
                YES
            );
        } else if (auto *dropped = lt::alert_cast<lt::alerts_dropped_alert>(alert)) {
            LT_BRIDGE_LOG(
                @"alerts.dropped",
                @"-",
                @{ @"types": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(dropped->dropped_alerts.count())] },
                NO
            );
        }
    }
}
#endif

#if DEBUG
/// One line per torrent with the peer connections of the window and the most
/// common reasons they closed.
- (void)flushPeerEventsWithWindow:(std::chrono::steady_clock::duration)window {
    NSString *windowSeconds = [NSString stringWithFormat:@"%lld",
        static_cast<long long>(std::chrono::duration_cast<std::chrono::seconds>(window).count())];
    for (auto const& entry : _peerEventsByRecordID) {
        LTPeerEventCounts const& counts = entry.second;
        std::vector<std::pair<std::string, int>> reasons(
            counts.disconnectReasons.begin(),
            counts.disconnectReasons.end()
        );
        std::sort(reasons.begin(), reasons.end(), [](auto const& lhs, auto const& rhs) {
            return lhs.second > rhs.second;
        });
        int disconnects = 0;
        for (auto const& reason : reasons) {
            disconnects += reason.second;
        }
        NSMutableArray<NSString *> *topReasons = [[NSMutableArray alloc] init];
        for (std::size_t index = 0; index < reasons.size() && index < 5; ++index) {
            [topReasons addObject:[NSString stringWithFormat:@"%@ (%d)",
                LTToNSString(reasons[index].first),
                reasons[index].second]];
        }
        LT_BRIDGE_LOG(
            @"peers.window",
            LTToNSString(entry.first),
            (@{
                @"connectedIn": [NSString stringWithFormat:@"%d", counts.connectedInTCP + counts.connectedInUTP],
                @"connectedInTCP": [NSString stringWithFormat:@"%d", counts.connectedInTCP],
                @"connectedInUTP": [NSString stringWithFormat:@"%d", counts.connectedInUTP],
                @"connectedOut": [NSString stringWithFormat:@"%d", counts.connectedOutTCP + counts.connectedOutUTP],
                @"connectedOutTCP": [NSString stringWithFormat:@"%d", counts.connectedOutTCP],
                @"connectedOutUTP": [NSString stringWithFormat:@"%d", counts.connectedOutUTP],
                @"disconnects": [NSString stringWithFormat:@"%d", disconnects],
                @"reasons": topReasons.count > 0 ? [topReasons componentsJoinedByString:@"; "] : @"-",
                @"windowSeconds": windowSeconds
            }),
            NO
        );
    }
    _peerEventsByRecordID.clear();
}
#endif

#if DEBUG
/// Writes how many peers a torrent knows and reaches when that changes: a
/// slow download then shows whether peers are missing or refuse to connect.
- (void)logSwarmChangeForStatus:(lt::torrent_status const&)status
                      recordKey:(std::string const&)recordKey
               recordIdentifier:(NSString *)recordIdentifier {
    LTSwarmSample sample;
    sample.state = static_cast<int>(status.state);
    sample.paused = LTFlagEnabled(status.flags, lt::torrent_flags::paused);
    sample.seeds = status.num_seeds;
    sample.peers = status.num_peers;
    sample.connections = status.num_connections;
    sample.knownSeeds = status.list_seeds;
    sample.knownPeers = status.list_peers;
    sample.candidates = status.connect_candidates;
    sample.trackerSeeds = status.num_complete;
    sample.trackerPeers = status.num_incomplete;
    sample.announcing = status.announcing_to_trackers;

    auto previous = _lastSwarmByRecordID.find(recordKey);
    if (previous != _lastSwarmByRecordID.end() && previous->second == sample) {
        return;
    }
    _lastSwarmByRecordID[recordKey] = sample;

    auto const nextAnnounce = std::chrono::duration_cast<std::chrono::seconds>(status.next_announce).count();
    LT_BRIDGE_LOG(
        @"swarm.changed",
        recordIdentifier,
        (@{
            @"announcing": sample.announcing ? @"1" : @"0",
            @"candidates": [NSString stringWithFormat:@"%d", sample.candidates],
            @"connections": [NSString stringWithFormat:@"%d", sample.connections],
            @"downloadRate": [NSString stringWithFormat:@"%d", status.download_payload_rate],
            @"knownPeers": [NSString stringWithFormat:@"%d", sample.knownPeers],
            @"knownSeeds": [NSString stringWithFormat:@"%d", sample.knownSeeds],
            @"nextAnnounceSec": [NSString stringWithFormat:@"%lld", static_cast<long long>(nextAnnounce)],
            @"paused": sample.paused ? @"1" : @"0",
            @"peers": [NSString stringWithFormat:@"%d", sample.peers],
            @"seeds": [NSString stringWithFormat:@"%d", sample.seeds],
            @"state": [NSString stringWithFormat:@"%d", sample.state],
            @"trackerPeers": [NSString stringWithFormat:@"%d", sample.trackerPeers],
            @"trackerSeeds": [NSString stringWithFormat:@"%d", sample.trackerSeeds]
        }),
        NO
    );
}
#endif

/// Remembers the status of a torrent and returns whether it changed. The card
/// of a torrent in error shows only a generic text, so the libtorrent reason
/// goes to the main log, once per fall into error.
- (BOOL)recordSnapshotStatus:(LTTorrentSnapshot *)snapshot key:(std::string const&)key {
    auto previous = self->_lastSnapshotStatusByRecordID.find(key);
    BOOL didChange = previous == self->_lastSnapshotStatusByRecordID.end() || previous->second != snapshot.status;
    self->_lastSnapshotStatusByRecordID[key] = snapshot.status;
    if (didChange || snapshot.status == LTTorrentRuntimeStatusSeeding) {
        [self observeCompletion:snapshot forKey:key];
    }

#if DEBUG
    if (didChange && snapshot.status == LTTorrentRuntimeStatusError && LTDiagnosticsLoggingEnabled()) {
        NSString *message = [@[
            LTDiagnosticsField(@"torrent", snapshot.recordIdentifier),
            LTDiagnosticsField(@"phase", @"snapshot.error"),
            LTDiagnosticsField(@"reason", snapshot.errorMessage ?: @"unknown"),
        ] componentsJoinedByString:@" "];
        LTDiagnosticsLog(@"Bridge", @"ERROR", message, YES);
    }
#endif
    return didChange;
}

- (NSArray<LTTorrentSnapshot *> *)fetchActiveSnapshots:(NSError * _Nullable __autoreleasing *)error {
    if (_session == nullptr) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeSessionNotBooted, @"Сессия libtorrent ещё не запущена.");
        }
        return nil;
    }

    [self pruneClosingHandles];
    [self drainAlerts];

    uint64_t tickID = ++self->_snapshotTickCounter;
    auto tickStartedAt = std::chrono::steady_clock::now();
    LT_SNAPSHOT_LOG(
        @"snapshot.tick.begin",
        @{
            @"source": @"active",
            @"tickID": [NSString stringWithFormat:@"%llu", static_cast<unsigned long long>(tickID)],
            @"handleCount": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(self->_handlesByRecordID.size())],
            @"pollCount": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(_polledRecordIDs.size())]
        },
        YES
    );

    NSMutableArray<LTTorrentSnapshot *> *snapshots = [[NSMutableArray alloc] init];
    NSUInteger handleIndex = 0;

    for (auto next = _polledRecordIDs.begin(); next != _polledRecordIDs.end();) {
        // The final snapshot can erase this ID. Advance before building it.
        auto const current = next++;
        auto const owner = _handlesByRecordID.find(*current);
        if (owner == _handlesByRecordID.end() || !owner->second.is_valid()) {
            _polledRecordIDs.erase(current);
            handleIndex += 1;
            continue;
        }

        auto const& entry = *owner;
        NSString *recordIdentifier = LTToNSString(entry.first);
        LTTorrentSnapshot *snapshot = [self snapshotFromHandle:entry.second
                                              recordIdentifier:recordIdentifier
                                              resumeDataStatus:nil
                                                        source:@"active"
                                                        tickID:tickID
                                                   handleIndex:handleIndex];
        auto runtimeStatus = snapshot.status;
        bool isSleeping = runtimeStatus == LTTorrentRuntimeStatusCompleted
            || runtimeStatus == LTTorrentRuntimeStatusStopped;
        bool didTransitionToNewState = [self recordSnapshotStatus:snapshot key:entry.first];

        // Sleeping torrents emit one final snapshot during the transition,
        // then leave active polling.
        if (isSleeping && !didTransitionToNewState) {
            handleIndex += 1;
            continue;
        }

        [snapshots addObject:snapshot];
        handleIndex += 1;
    }

    LT_SNAPSHOT_LOG(
        @"snapshot.tick.end",
        @{
            @"source": @"active",
            @"tickID": [NSString stringWithFormat:@"%llu", static_cast<unsigned long long>(tickID)],
            @"durationMs": LTMillisecondsString(tickStartedAt),
            @"snapshotCount": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(snapshots.count)]
        },
        NO
    );

    return snapshots;
}

- (NSArray<LTTorrentSnapshot *> *)reconcileTorrentIdentifiers:(NSArray<NSString *> *)recordIdentifiers
                                                        error:(NSError * _Nullable __autoreleasing *)error {
    if (_session == nullptr) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeSessionNotBooted, @"Сессия libtorrent ещё не запущена.");
        }
        return nil;
    }

    NSMutableArray<LTTorrentSnapshot *> *snapshots = [[NSMutableArray alloc] init];
    uint64_t tickID = ++self->_snapshotTickCounter;
    NSUInteger handleIndex = 0;

    for (NSString *recordIdentifier in recordIdentifiers) {
        auto iterator = self->_handlesByRecordID.find(LTToStdString(recordIdentifier));
        if (iterator == self->_handlesByRecordID.end() || !iterator->second.is_valid()) {
            handleIndex += 1;
            continue;
        }

        auto const pause = _pauseCycles.find(iterator->second);
        if (pause != _pauseCycles.end() && pause->second.finalSnapshot) {
            [snapshots addObject:pause->second.finalSnapshot];
            handleIndex += 1;
            continue;
        }
        LTTorrentSnapshot *snapshot = [self snapshotFromHandle:iterator->second
                                              recordIdentifier:recordIdentifier
                                              resumeDataStatus:nil
                                                        source:@"reconcile"
                                                        tickID:tickID
                                                   handleIndex:handleIndex];
        [self recordSnapshotStatus:snapshot key:LTToStdString(recordIdentifier)];
        [snapshots addObject:snapshot];
        handleIndex += 1;
    }

    return snapshots;
}

- (LTTorrentSnapshot *)snapshotFromHandle:(lt::torrent_handle const&)handle
                         recordIdentifier:(NSString *)recordIdentifier {
    return [self snapshotFromHandle:handle recordIdentifier:recordIdentifier resumeDataStatus:nil];
}

- (LTTorrentSnapshot *)snapshotFromHandle:(lt::torrent_handle const&)handle
                         recordIdentifier:(NSString *)recordIdentifier
                         resumeDataStatus:(NSString *)resumeDataStatus {
    return [self snapshotFromHandle:handle
                    recordIdentifier:recordIdentifier
                    resumeDataStatus:resumeDataStatus
                              source:@"direct"
                              tickID:0
                         handleIndex:NSNotFound];
}

- (LTTorrentSnapshot *)snapshotFromHandle:(lt::torrent_handle const&)handle
                         recordIdentifier:(NSString *)recordIdentifier
                         resumeDataStatus:(NSString *)resumeDataStatus
                                   source:(NSString *)source
                                   tickID:(uint64_t)tickID
                              handleIndex:(NSUInteger)handleIndex {
    auto recordKey = LTToStdString(recordIdentifier);
    BOOL stopAfterDownloadPending = self->_stopAfterDownloadByRecordID[recordKey];
    lt::torrent_status status = LTStatusWithSnapshotDiagnostics(
        handle,
        source,
        recordIdentifier,
        tickID,
        handleIndex,
        @"initial-status",
        stopAfterDownloadPending
    );
    auto handleIterator = self->_handlesByRecordID.find(recordKey);
    bool const heldForVerification = self->_restoresAwaitingDecision.count(handle) != 0;
    if (!heldForVerification && handleIterator != self->_handlesByRecordID.end()
        && status.is_finished
        && self->_stopAfterDownloadByRecordID[recordKey]
        && !LTFlagEnabled(status.flags, lt::torrent_flags::paused)) {
        handleIterator->second.pause();
        _pauseCycles[handle].requested = true;
        // Auto-stop is a one-shot rule applied when a download completes.
        // After it fires, the user can manually start the finished torrent
        // for seeding without triggering another immediate pause.
        self->_stopAfterDownloadByRecordID[recordKey] = false;
        status = LTStatusWithSnapshotDiagnostics(
            handle,
            source,
            recordIdentifier,
            tickID,
            handleIndex,
            @"autostop-status",
            NO
        );
    }

    lt::error_code const writeRefusal = [self stopDownloadRefusedByDiskIfNeeded:handle
                                                                      recordKey:recordKey
                                                                         status:status];
    lt::error_code const reportedError = status.errc ? status.errc : writeRefusal;
    bool const finished = status.is_finished || status.state == lt::torrent_status::finished
        || status.state == lt::torrent_status::seeding;
    bool const verifiedRestoreReady = heldForVerification && !reportedError
        && LTFlagEnabled(status.flags, lt::torrent_flags::paused)
        && !LTFlagEnabled(status.flags, lt::torrent_flags::stop_when_ready)
        && (status.state == lt::torrent_status::downloading
            || status.state == lt::torrent_status::finished || status.state == lt::torrent_status::seeding);
    LTTorrentRuntimeStatus runtimeStatus = LTRuntimeStatusFromTorrentStatus(status);
    if (reportedError) {
        runtimeStatus = LTTorrentRuntimeStatusError;
    } else if (verifiedRestoreReady) {
        runtimeStatus = finished ? LTTorrentRuntimeStatusSeeding : LTTorrentRuntimeStatusDownloading;
    } else if (heldForVerification) {
        runtimeStatus = LTTorrentRuntimeStatusChecking;
    }

    // For partial selections, compute progress from wanted bytes instead of relying
    // on `status.progress`, whose calculation base can change between launches.
    double visibleProgress = status.progress;
    if (status.total_wanted > 0) {
        visibleProgress = double(status.total_wanted_done) / double(status.total_wanted);
    }

#if DEBUG
    if (LTDiagnosticsLoggingEnabled()) {
        [self logSwarmChangeForStatus:status recordKey:recordKey recordIdentifier:recordIdentifier];
    }
#endif

    if (status.upload_rate > 0 || status.upload_payload_rate > 0 || status.all_time_upload > 0) {
        LT_BRIDGE_LOG(
            @"snapshot.upload-counters.bridge",
            recordIdentifier,
            @{
                @"downloadRate": [NSString stringWithFormat:@"%lld", static_cast<long long>(status.download_rate)],
                @"progress": [NSString stringWithFormat:@"%.3f", visibleProgress],
                @"runtimeStatus": [NSString stringWithFormat:@"%d", static_cast<int>(LTRuntimeStatusFromTorrentStatus(status))],
                @"state": [NSString stringWithFormat:@"%d", static_cast<int>(status.state)],
                @"totalWanted": [NSString stringWithFormat:@"%lld", static_cast<long long>(status.total_wanted)],
                @"totalWantedDone": [NSString stringWithFormat:@"%lld", static_cast<long long>(status.total_wanted_done)],
                @"uploadRate": [NSString stringWithFormat:@"%lld", static_cast<long long>(status.upload_rate)],
                @"uploadPayloadRate": [NSString stringWithFormat:@"%lld", static_cast<long long>(status.upload_payload_rate)],
                @"uploadedBytes": [NSString stringWithFormat:@"%lld", static_cast<long long>(status.all_time_upload)],
                @"uploadedCounterSuspicious": status.upload_payload_rate > 0 && status.all_time_upload == 0 ? @"1" : @"0"
            },
            status.upload_payload_rate > 0 && status.all_time_upload == 0
        );
    }

    auto const remainingBytes = LTSelectedRemainingBytes(status);
    auto const etaSeconds = LTETASeconds(remainingBytes, status.download_rate);
    LTTorrentSnapshot *snapshot = [[LTTorrentSnapshot alloc] initWithRecordIdentifier:recordIdentifier
                                                        status:runtimeStatus
                                                      progress:visibleProgress
                                    downloadSpeedBytesPerSecond:status.download_rate
                                      uploadSpeedBytesPerSecond:status.upload_payload_rate
                                           downloadPayloadBytes:status.total_payload_download
                                  downloadPayloadBytesPerSecond:status.download_payload_rate
                                         selectedRemainingBytes:remainingBytes.value_or(-1)
                                                   trackerSeeds:status.num_complete
                                                trackerLeechers:status.num_incomplete
                                                     etaSeconds:(etaSeconds ? @(*etaSeconds) : nil)
                                                          seeds:LTBoxedIntIfPositive(status.num_seeds)
                                                          peers:LTBoxedIntIfPositive(LTDownloadingPeerCount(status))
                                                  uploadedBytes:status.all_time_upload
                                                     totalBytes:status.total
                                                  selectedBytes:status.total_wanted > 0 ? status.total_wanted : status.total
                                                   errorMessage:reportedError ? LTToNSString(reportedError.message()) : nil
                                                      errorCode:LTPOSIXErrorCode(reportedError)
                                               resumeDataStatus:resumeDataStatus];
    snapshot.verifiedRestoreReady = verifiedRestoreReady;
    if (status.is_finished) {
        auto const completion = _firstV1Completions.find(handle);
        snapshot.hasUsefulDownloadPayload = LTHasUsefulDownloadPayload(status, runtimeStatus, heldForVerification,
            completion == _firstV1Completions.end() ? nullptr : completion->second.get());
    }
    // Freeze only a requested, confirmed pause. A native verification hold
    // keeps reporting its result until the actor decides what to do with it.
    auto const pause = _pauseCycles.find(handle);
    if (pause != _pauseCycles.end() && pause->second.requested && pause->second.confirmed) {
        pause->second.finalSnapshot = snapshot;
        _polledRecordIDs.erase(recordKey);
    }
    return snapshot;
}

@end
