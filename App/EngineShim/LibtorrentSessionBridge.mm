// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#import "LibtorrentSessionBridge.h"

// Match the vendored build's disabled WebTorrent support and public type layout.
#ifndef TORRENT_USE_RTC
#define TORRENT_USE_RTC 0
#endif
static_assert(TORRENT_USE_RTC == 0, "The bridge must match libtorrent built without WebTorrent");

#include <ifaddrs.h>
#include <libproc.h>
#include <netinet/in.h>
#include <pthread/qos.h>
#include <sys/resource.h>
#include <sys/syslimits.h>
#include <sys/sysctl.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <system_error>
#include <thread>
#include <string>
#include <unordered_map>
#include <vector>

#include "libtorrent/add_torrent_params.hpp"
#include "libtorrent/alert_types.hpp"
#include "libtorrent/download_priority.hpp"
#include "libtorrent/file_storage.hpp"
#include "libtorrent/hex.hpp"
#include "libtorrent/magnet_uri.hpp"
#include "libtorrent/load_torrent.hpp"
#include "libtorrent/pread_disk_io.hpp"
#include "libtorrent/read_resume_data.hpp"
#include "libtorrent/session.hpp"
#include "libtorrent/session_params.hpp"
#include "libtorrent/ip_filter.hpp"
#include "libtorrent/settings_pack.hpp"
#include "libtorrent/torrent_flags.hpp"
#include "libtorrent/torrent_handle.hpp"
#include "libtorrent/torrent_info.hpp"
#include "libtorrent/torrent_status.hpp"
#include "libtorrent/write_resume_data.hpp"
#if DEBUG
#include "libtorrent/extensions.hpp"
#endif

namespace lt = libtorrent;

static void LTWaitForNativeRemovalTail(lt::session_handle const& session) {
    // A public, read-only network-thread round trip; this is not a pause.
    (void)session.is_paused();
}

static std::string LTNativeReleaseDiagnostic(lt::system_error const& exception) {
    auto const code = exception.code();
    return std::string(exception.what()) + " [domain=" + code.category().name()
        + ", code=" + std::to_string(code.value()) + "]";
}

static std::string LTNativeReleaseDiagnostic(std::system_error const& exception) {
    auto const code = exception.code();
    return std::string(exception.what()) + " [domain=" + code.category().name()
        + ", code=" + std::to_string(code.value()) + "]";
}

#if DEBUG
struct LTInjectedStartupNSError {
    NSError *original;
};

struct LTRemovalInjectedFailure {
    bool enabled = false;
    std::optional<std::string> description;

    void throwIfEnabled() {
        if (!enabled) { return; }
        enabled = false;
        if (description) { throw std::runtime_error(*description); }
        throw 1; // A non-standard exception has no diagnostic string to invent.
    }
};

struct LTRemovalConfirmationGate {
    std::mutex mutex;
    std::condition_variable condition;
    bool held = true;
    dispatch_block_t reached;
    dispatch_block_t finished;

    explicit LTRemovalConfirmationGate(dispatch_block_t callback) : reached([callback copy]) {}

    void arriveAndWait() {
        dispatch_block_t callback;
        {
            std::lock_guard<std::mutex> lock(mutex);
            callback = reached;
            reached = nil;
        }
        if (callback) { callback(); }
        std::unique_lock<std::mutex> lock(mutex);
        condition.wait(lock, [this] { return !held; });
    }

    void release() {
        { std::lock_guard<std::mutex> lock(mutex); held = false; }
        condition.notify_all();
    }

    void notifyFinished() {
        dispatch_block_t callback;
        { std::lock_guard<std::mutex> lock(mutex); callback = finished; finished = nil; }
        if (callback) { callback(); }
    }
};

/// Only installed by an explicitly isolated test fixture. Holding the real
/// removed-alert callout keeps call_job_handlers() ahead of its job destruction,
/// so the test can prove that the production round trip waits for that tail.
struct LTRemovalTailTestPlugin final : lt::plugin {
    lt::torrent_handle handle;
    lt::session_handle session;
    dispatch_semaphore_t release;
    dispatch_block_t reached;
    dispatch_block_t probeStarted;
    void (^probeFinished)(BOOL);
    bool fired = false;

    LTRemovalTailTestPlugin(lt::torrent_handle h, lt::session_handle s,
                           dispatch_semaphore_t semaphore, dispatch_block_t onReached,
                           dispatch_block_t onStarted, void (^onFinished)(BOOL))
        : handle(h), session(s), release(semaphore), reached([onReached copy]),
          probeStarted([onStarted copy]), probeFinished([onFinished copy]) {}

    lt::feature_flags_t implemented_features() override { return alert_feature; }

    void on_alert(lt::alert const* alert) override {
        auto const* removed = lt::alert_cast<lt::torrent_removed_alert>(alert);
        if (!removed || removed->handle != handle || fired) { return; }
        fired = true;
        auto const copiedSession = session;
        dispatch_block_t started = probeStarted;
        void (^finished)(BOOL) = probeFinished;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            if (started) { started(); }
            BOOL success = YES;
            try { LTWaitForNativeRemovalTail(copiedSession); }
            catch (...) { success = NO; }
            if (finished) { finished(success); }
        });
        if (reached) { reached(); }
        dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
    }
};
#endif

struct LTRemovalOperation {
    uint64_t token;
    uint64_t sessionGeneration;
    std::string recordID;
    lt::torrent_handle handle;
    lt::info_hash_t hashes;
    std::atomic<NSInteger> state{LTTorrentRemovalStatePending};
    // Worker diagnostics are guarded independently of actor-owned containers.
    // Release/acquire on state publishes the terminal outcome; the lock also
    // protects a read against retry or a late failure after session shutdown.
    std::mutex failureMutex;
    std::string failureReason;
    std::optional<std::string> failureDiagnostic;
    // These fields are only touched on the owning Swift engine actor.
    std::size_t observers = 1;
    bool removedAlertReceived = false;
    bool barrierScheduled = false;
#if DEBUG
    std::shared_ptr<LTRemovalConfirmationGate> testGate;
    LTRemovalInjectedFailure injectedFailure;
#endif
};

static void LTScheduleRemovalBarrier(std::shared_ptr<LTRemovalOperation> operation,
                                    lt::session_handle session, dispatch_queue_t queue) {
    operation->barrierScheduled = true;
    dispatch_async(queue, ^{
        if (operation->state.load(std::memory_order_acquire) != LTTorrentRemovalStatePending) { return; }
        NSInteger outcome = LTTorrentRemovalStateReleased;
        std::string failureReason;
        std::optional<std::string> failureDiagnostic;
        try {
            // 2.1.3/pread posts the removed alert inside call_job_handlers(),
            // before freeing its stop job/storage. A synchronous read-only job
            // on the same network thread cannot finish before that tail does.
            // Never run this wait on the Swift engine actor.
            LTWaitForNativeRemovalTail(session);
#if DEBUG
            if (operation->testGate) { operation->testGate->arriveAndWait(); }
            operation->injectedFailure.throwIfEnabled();
#endif
        } catch (lt::system_error const& exception) {
            outcome = LTTorrentRemovalStateFailed;
            failureReason = "confirmationFailed";
            failureDiagnostic = LTNativeReleaseDiagnostic(exception);
        } catch (std::system_error const& exception) {
            outcome = LTTorrentRemovalStateFailed;
            failureReason = "confirmationFailed";
            failureDiagnostic = LTNativeReleaseDiagnostic(exception);
        } catch (std::exception const& exception) {
            outcome = LTTorrentRemovalStateFailed;
            failureReason = "confirmationFailed";
            failureDiagnostic = exception.what();
        } catch (...) {
            outcome = LTTorrentRemovalStateFailed;
            failureReason = "unknown";
        }
        if (outcome == LTTorrentRemovalStateFailed) {
            std::lock_guard<std::mutex> lock(operation->failureMutex);
            operation->failureReason = std::move(failureReason);
            operation->failureDiagnostic = std::move(failureDiagnostic);
        }
        NSInteger pending = LTTorrentRemovalStatePending;
        // Shutdown invalidates the operation first; late completions cannot
        // turn interrupted work into successful release.
        operation->state.compare_exchange_strong(pending, outcome, std::memory_order_release);
#if DEBUG
        if (operation->testGate) { operation->testGate->notifyFinished(); }
#endif
    });
}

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

static NSString *LTInfoHashString(lt::info_hash_t const& infoHash) {
    lt::sha1_hash bestHash = infoHash.get_best();
    auto bytes = bestHash.data();
    return LTToNSString(lt::aux::to_hex({reinterpret_cast<char const*>(bytes), int(bestHash.size())}));
}

static NSError *LTMakeError(ShatlLibtorrentErrorCode code, NSString *message) {
    return [NSError errorWithDomain:ShatlLibtorrentErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSError *LTMakeStorageReleaseError(NSString *reason, NSString *diagnostic) {
    NSMutableDictionary *fields = [@{
        @"mamontov.design.shatl.libtorrent.storage-release-reason": reason,
        NSLocalizedDescriptionKey: diagnostic ?: @"Storage release failed without diagnostic details."
    } mutableCopy];
    if (diagnostic != nil) { fields[@"mamontov.design.shatl.libtorrent.storage-release-diagnostic"] = diagnostic; }
    return [NSError errorWithDomain:ShatlLibtorrentErrorDomain
                              code:ShatlLibtorrentErrorCodeEngineFailure userInfo:fields];
}

static NSDictionary *LTStartupFailureSnapshot(NSString *stage, NSError *original, NSString *diagnostic, NSString *exceptionKind) {
    NSMutableDictionary *snapshot = [@{@"stage": stage} mutableCopy];
    if (original) {
        snapshot[@"domain"] = original.domain;
        snapshot[@"code"] = @(original.code);
        diagnostic = original.localizedDescription;
    }
    if (diagnostic) { snapshot[@"diagnosticDescription"] = diagnostic; }
    if (exceptionKind) { snapshot[@"exceptionKind"] = exceptionKind; }
    NSMutableArray *causes = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSError *current = original;
    if (current) { [seen addObject:[NSValue valueWithNonretainedObject:current]]; }
    BOOL truncated = NO;
    while (current) {
        id underlying = current.userInfo[NSUnderlyingErrorKey];
        if (![underlying isKindOfClass:NSError.class]) { break; }
        NSValue *identity = [NSValue valueWithNonretainedObject:underlying];
        if (causes.count == 4 || [seen containsObject:identity]) { truncated = YES; break; }
        current = underlying;
        [seen addObject:identity];
        [causes addObject:@{@"domain": current.domain, @"code": @(current.code),
                           @"diagnosticDescription": current.localizedDescription}];
    }
    snapshot[@"underlyingCauses"] = [causes copy];
    snapshot[@"underlyingChainTruncated"] = @(truncated);
    return [snapshot copy];
}

static NSError *LTErrorWithStartupFailure(NSError *error, NSDictionary *startupFailure) {
    if (!startupFailure) { return error; }
    NSMutableDictionary *fields = [error.userInfo mutableCopy];
    fields[@"mamontov.design.shatl.libtorrent.startup-failure"] = startupFailure;
    return [NSError errorWithDomain:error.domain code:error.code userInfo:fields];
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
        lt::settings_pack pack = lt::default_settings();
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

// Numeric-only flight recorder entry points. Resolve Objective-C dispatch once;
// disabled polls perform one armed check and allocate no fields or timers.
struct LTPerformanceFlightBridge {
    using Recording = BOOL (*)(id, SEL);
    using Token = uint64_t (*)(id, SEL);
    using Subject = uint64_t (*)(id, SEL, uint64_t, uint64_t);
    using Record = void (*)(id, SEL, uint16_t, uint8_t, uint64_t, uint64_t, int64_t, int64_t, int64_t, uint64_t);
    Class bridgeClass = Nil;
    SEL recordingSelector = nullptr;
    SEL tokenSelector = nullptr;
    SEL subjectSelector = nullptr;
    SEL recordSelector = nullptr;
    Recording recording = nullptr;
    Token token = nullptr;
    Subject subject = nullptr;
    Record record = nullptr;

    LTPerformanceFlightBridge() {
        bridgeClass = NSClassFromString(@"ShatlDiagnosticsBridge");
        recordingSelector = NSSelectorFromString(@"performanceRecordingEnabled");
        tokenSelector = NSSelectorFromString(@"performanceRecordingToken");
        subjectSelector = NSSelectorFromString(@"performanceSubjectWithHigh:low:");
        recordSelector = NSSelectorFromString(@"recordPerformanceWithKind:phase:correlationID:subject:value1:value2:value3:recordingToken:");
        if (bridgeClass != Nil && [bridgeClass respondsToSelector:recordingSelector]
            && [bridgeClass respondsToSelector:tokenSelector]
            && [bridgeClass respondsToSelector:subjectSelector] && [bridgeClass respondsToSelector:recordSelector]) {
            recording = reinterpret_cast<Recording>([bridgeClass methodForSelector:recordingSelector]);
            token = reinterpret_cast<Token>([bridgeClass methodForSelector:tokenSelector]);
            subject = reinterpret_cast<Subject>([bridgeClass methodForSelector:subjectSelector]);
            record = reinterpret_cast<Record>([bridgeClass methodForSelector:recordSelector]);
        }
    }

    bool isRecording() const { return recording != nullptr && recording(bridgeClass, recordingSelector); }
    uint64_t recordingToken() const { return token != nullptr ? token(bridgeClass, tokenSelector) : 0; }
    void write(uint16_t kind, uint8_t phase, uint64_t correlation, uint64_t row,
               int64_t first, int64_t second, int64_t third, uint64_t recordingToken) const {
        if (record != nullptr) record(bridgeClass, recordSelector, kind, phase, correlation, row,
                                     first, second, third, recordingToken);
    }

    uint64_t subjectForIdentifier(std::string const& identifier) const {
        if (!isRecording() || identifier.size() != 36) return 0;
        uint64_t high = 0, low = 0;
        int digit = 0;
        for (std::size_t i = 0; i < identifier.size(); ++i) {
            char const c = identifier[i];
            if (i == 8 || i == 13 || i == 18 || i == 23) {
                if (c != '-') return 0;
                continue;
            }
            int const nibble = c >= '0' && c <= '9' ? c - '0'
                : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
            if (nibble < 0) return 0;
            auto& part = digit++ < 16 ? high : low;
            part = (part << 4) | static_cast<uint64_t>(nibble);
        }
        return subject(bridgeClass, subjectSelector, high, low);
    }
};

static LTPerformanceFlightBridge const& LTFlightBridge() {
    static LTPerformanceFlightBridge const bridge;
    return bridge;
}

struct LTPerformanceFlightInterval {
    uint16_t kind;
    uint64_t correlation;
    uint64_t subject;
    uint64_t token;
    bool armed;
    int64_t endValue1 = 0;
    int64_t endValue2 = 0;

    LTPerformanceFlightInterval(uint16_t kind, uint64_t correlation, uint64_t subject = 0,
                               int64_t first = 0, int64_t second = 0)
        : kind(kind), correlation(correlation), subject(subject), token(LTFlightBridge().recordingToken()), armed(token != 0) {
        if (armed) LTFlightBridge().write(kind, 1, correlation, subject, first, second, 0, token);
    }
    ~LTPerformanceFlightInterval() {
        if (armed && LTFlightBridge().recordingToken() == token) {
            LTFlightBridge().write(kind, 2, correlation, subject, endValue1, endValue2, 0, token);
        }
    }
    LTPerformanceFlightInterval(LTPerformanceFlightInterval const&) = delete;
    LTPerformanceFlightInterval& operator=(LTPerformanceFlightInterval const&) = delete;
};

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

// Diagnostics alerts exist only while the Debug log is on; Release asks
// libtorrent for errors and router answers alone.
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

static NSNumber * _Nullable LTBoxedETA(lt::torrent_status const& status) {
    if (status.download_rate <= 0 || status.total_wanted <= status.total_wanted_done) {
        return nil;
    }

    auto remainingBytes = status.total_wanted - status.total_wanted_done;
    auto etaSeconds = int(remainingBytes / std::max(status.download_rate, 1));
    return etaSeconds > 0 ? @(etaSeconds) : nil;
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

@implementation LTPreparedFile

- (instancetype)initWithName:(NSString *)name
                   sizeBytes:(long long)sizeBytes
                   fileIndex:(NSInteger)fileIndex {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _name = [name copy];
    _sizeBytes = sizeBytes;
    _fileIndex = fileIndex;
    return self;
}

@end

@implementation LTPreparedDraft

- (instancetype)initWithOriginalName:(NSString *)originalName
                            infoHash:(NSString *)infoHash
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
    _originalName = [originalName copy];
    _totalBytes = totalBytes;
    _selectedBytes = selectedBytes;
    _selectedFileCount = selectedFileCount;
    _totalFileCount = totalFileCount;
    return self;
}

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

/// Alert categories the session posts. Router answers are posted only while
/// port forwarding is on; tracker replies, peer connections and listen sockets
/// only while the log is on, so a quiet session queues no alerts nobody reads.
/// A Debug build always takes tracker replies: its tracker probe reads the
/// scrape answers from them, a handful an hour per torrent otherwise.
static int LTSessionAlertMask(BOOL diagnostics, BOOL portForwarding) {
    lt::alert_category_t mask = lt::alert_category::error;
    if (portForwarding) {
        mask |= lt::alert_category::port_mapping;
    }
#if DEBUG
    mask |= lt::alert_category::tracker;
    if (diagnostics) {
        mask |= lt::alert_category::tracker | lt::alert_category::connect | lt::alert_category::status;
    }
#else
    (void)diagnostics;
#endif
    return static_cast<int>(static_cast<std::uint32_t>(mask));
}

/// The only settings the session gets, at boot and on every profile switch.
/// libtorrent caps connections to the limit only when the session is created,
/// and never caps the file pool. A profile pack alone would also reset port
/// forwarding and the alert mask: `default_settings()` turns UPnP on.
static lt::settings_pack LTMakeSessionSettingsPack(LTPerformanceProfile profile,
                                                   int openFileLimit,
                                                   BOOL portForwarding,
                                                   BOOL diagnostics) {
    lt::settings_pack pack = LTMakePerformanceSettingsPack(profile);
    LTDescriptorBudget const budget = LTFitProfileIntoOpenFileLimit(pack, openFileLimit);
    pack.set_int(lt::settings_pack::connections_limit, budget.connectionsLimit);
    pack.set_int(lt::settings_pack::file_pool_size, budget.filePoolSize);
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

#if DEBUG
static void LTIsolateNetworkForTesting(lt::settings_pack& pack) {
    pack.set_bool(lt::settings_pack::enable_dht, false);
    pack.set_bool(lt::settings_pack::enable_lsd, false);
    pack.set_bool(lt::settings_pack::enable_upnp, false);
    pack.set_bool(lt::settings_pack::enable_natpmp, false);
    pack.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
    pack.set_str(lt::settings_pack::outgoing_interfaces, "127.0.0.1");
}
#endif

// A draft owns torrent metadata, not the transient runtime state of the
// metadata-fetch handle. Moving these fields keeps the shared info dictionary
// and available v2 hashes without retaining peers, counters or transfer flags.
static lt::add_torrent_params LTMetadataOnlyParams(lt::add_torrent_params source) {
    lt::add_torrent_params metadata;
    metadata.ti = std::move(source.ti);
    metadata.info_hashes = source.info_hashes;
    metadata.name = std::move(source.name);
    metadata.trackers = std::move(source.trackers);
    metadata.tracker_tiers = std::move(source.tracker_tiers);
    metadata.dht_nodes = std::move(source.dht_nodes);
    metadata.url_seeds = std::move(source.url_seeds);
    // libtorrent 2.1 no longer supports BEP 17 HTTP seeds. Do not reinterpret
    // them as BEP 19 URL seeds; full parsed file metadata stays in the draft
    // cache for lossless archive export.
    metadata.merkle_trees = std::move(source.merkle_trees);
    metadata.merkle_tree_mask = std::move(source.merkle_tree_mask);
    metadata.verified_leaf_hashes = std::move(source.verified_leaf_hashes);
    metadata.renamed_files = std::move(source.renamed_files);
    metadata.comment = std::move(source.comment);
    metadata.created_by = std::move(source.created_by);
    metadata.creation_date = source.creation_date;
    metadata.flags |= source.flags & lt::torrent_flags::i2p_torrent;
    return metadata;
}

static lt::add_torrent_params LTLoadTorrentMetadata(NSString *path, lt::error_code& error) {
    auto metadata = lt::load_torrent_file(LTToStdString(path), error, lt::load_torrent_limits{});
    if (!error && !metadata.ti) {
        error = lt::errors::torrent_missing_info;
    }
    return metadata;
}

static void LTApplyArchiveMetadata(lt::add_torrent_params& resumed,
                                   lt::add_torrent_params const& metadata) {
    resumed.ti = metadata.ti;
    // read_resume_data records whether these lists were explicitly saved,
    // including an empty list. Preserve that choice; older files without the
    // fields used to obtain their fallback from the legacy torrent_info.
    if (!(resumed.flags & lt::torrent_flags::deprecated_override_trackers)) {
        resumed.trackers = metadata.trackers;
        resumed.tracker_tiers = metadata.tracker_tiers;
    }
    if (!(resumed.flags & lt::torrent_flags::deprecated_override_web_seeds)) {
        resumed.url_seeds = metadata.url_seeds;
    }
    if (resumed.merkle_trees.empty()) {
        resumed.merkle_trees = metadata.merkle_trees;
        resumed.merkle_tree_mask = metadata.merkle_tree_mask;
        resumed.verified_leaf_hashes = metadata.verified_leaf_hashes;
    }
    for (auto const& rename : metadata.renamed_files) {
        resumed.renamed_files.emplace(rename);
    }
    resumed.dht_nodes = metadata.dht_nodes;
    resumed.comment = metadata.comment;
    resumed.created_by = metadata.created_by;
    resumed.creation_date = metadata.creation_date;
}

/// A temporary upload-mode torrent that exists only to receive magnet metadata.
struct LTMagnetMetadataFetch {
    lt::torrent_handle handle;
    lt::info_hash_t infoHashes;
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

/// What the router answered since port forwarding was switched on. libtorrent
/// asks it over UPnP and NAT-PMP for every listen socket; one opened port is
/// enough for peers to reach Shatl.
struct LTPortMappingSummary {
    /// When the running session started asking the router; empty before boot.
    std::optional<std::chrono::steady_clock::time_point> startedAt;
    bool hasMapping = false;
    int externalPort = 0;
    std::string transport;
    int failureCount = 0;
    std::string lastError;
    std::string lastErrorTransport;
};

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

@interface LibtorrentSessionBridge () {
    NSURL *_resumeDataDirectoryURL;
    std::unique_ptr<lt::session> _session;
    std::map<std::string, lt::torrent_handle> _handlesByRecordID;
    std::map<std::string, std::shared_ptr<LTRemovalOperation>> _removalsByRecordID;
    std::map<uint64_t, std::shared_ptr<LTRemovalOperation>> _removalsByToken;
    dispatch_queue_t _removalBarrierQueue;
    uint64_t _sessionGeneration;
    uint64_t _nextRemovalToken;
    uint64_t _removalPruneCursor;
#if DEBUG
    BOOL _isolatesNetworkForTesting;
    std::shared_ptr<LTRemovalConfirmationGate> _removalConfirmationGateForTesting;
    LTRemovalInjectedFailure _removalRequestFailureForTesting;
    LTRemovalInjectedFailure _removalConfirmationFailureForTesting;
    BOOL _failNextRemovalRegistrationForTesting;
    NSInteger _nativeRemovalRequestCountForTesting;
    NSInteger _bootFailureStageForTesting;
    int _bootFailureCodeForTesting;
    NSInteger _bootFailureKindForTesting;
    NSError *_bootFailureNSErrorForTesting;
    NSString *_bootFailureDiagnosticForTesting;
    uint64_t _performanceFlightCorrelationID;
    std::shared_ptr<std::atomic<bool>> _preadDiskIOConstructed;
    std::map<std::string, LTTrackerScrapeProbe> _trackerScrapesByRecordID;
#endif
    std::unordered_map<std::string, LTMagnetMetadataFetch> _magnetMetadataFetchesByToken;
    std::map<std::string, LTQueueTrackerHint> _queueTrackerHints;
    std::map<std::string, std::chrono::steady_clock::time_point> _queueTrackerCooldowns;
    // Metadata of prepared drafts, kept until Swift releases the draft after
    // closing Review or finishing the add. Each draft owns its entry, so a
    // Review and an add of the same source never drop each other's metadata.
    // Keep the shared torrent_info together with top-level tracker, rename and
    // v2 piece-layer metadata; torrent_info alone no longer contains all of it.
    std::unordered_map<std::string, lt::add_torrent_params> _preparedTorrentParamsByDraftID;
    std::unordered_map<std::string, bool> _stopAfterDownloadByRecordID;
    std::unordered_map<std::string, NSInteger> _lastSnapshotStatusByRecordID;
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
    LTPortMappingSummary _portMapping;
    LTPerformanceProfile _performanceProfile;
    int _downloadRateLimit;
    int _uploadRateLimit;
    int _initialOpenFileLimit;
    BOOL _isShutDown;
    NSDictionary *_startupFailureSnapshot;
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
        _removalBarrierQueue = dispatch_queue_create("mamontov.design.shatl.removal-barrier", DISPATCH_QUEUE_SERIAL);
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

- (void)saveResumeDataForHandle:(lt::torrent_handle const&)handle
               recordIdentifier:(NSString *)recordIdentifier {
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
        handle.save_resume_data(lt::torrent_handle::only_if_modified);
        LT_BRIDGE_LOG(
            @"resume.requested",
            recordIdentifier,
            @{ @"resumeMode": @"only_if_modified" },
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

    LT_BRIDGE_LOG(
        @"resume.timeout",
        recordIdentifier,
        @{ @"resumeWaitMs": LTMillisecondsString(startedAt) },
        YES
    );
}

- (NSError *)engineUnavailableError {
    NSString *reason;
    NSString *diagnostic;
    if (_isShutDown) {
        reason = @"engineShutDown";
        diagnostic = @"Session stopped explicitly before storage release was confirmed.";
    } else if (_startupFailureSnapshot) {
        reason = @"engineStartupFailed";
        diagnostic = _startupFailureSnapshot[@"diagnosticDescription"];
    } else {
        reason = @"engineNotStarted";
        diagnostic = @"Session has not been started.";
    }
    return LTErrorWithStartupFailure(LTMakeStorageReleaseError(reason, diagnostic), _startupFailureSnapshot);
}

- (BOOL)failStartupAtStage:(NSString *)stage originalError:(NSError *)original
                diagnostic:(NSString *)diagnostic exceptionKind:(NSString *)exceptionKind
                     error:(NSError * _Nullable __autoreleasing *)error {
    // Capture the primary failure even when the caller passes error:nil. Later
    // release attempts read this snapshot, never a secondary bridge wrapper.
    _startupFailureSnapshot = LTStartupFailureSnapshot(stage, original, diagnostic, exceptionKind);
    if (error) { *error = [self engineUnavailableError]; }
    return NO;
}

- (BOOL)boot:(NSError * _Nullable __autoreleasing *)error {
    // Explicit shutdown is terminal for this bridge, even if a member survived
    // some future partial setup path. Only a new app instance may start again.
    if (_isShutDown) {
        if (error) { *error = [self engineUnavailableError]; }
        return NO;
    }
    if (_session) { return YES; }

    std::unique_ptr<lt::session> candidate;
    NSString *stage = @"preparingSession";
    int configuredConnections = 0;
    int configuredFilePool = 0;
    try {
        _initialOpenFileLimit = LTCurrentOpenFileLimit();
        LTRaiseOpenFileLimit();
        int const openFileLimit = LTCurrentOpenFileLimit();
#if DEBUG
        _diagnosticAlertsEnabled = LTDiagnosticsLoggingEnabled();
        _peerEventsWindowStartedAt = std::chrono::steady_clock::now();
#endif
        lt::settings_pack pack = LTMakeSessionSettingsPack(
            _performanceProfile, openFileLimit, _portForwardingEnabled, LT_DIAGNOSTIC_ALERTS_ENABLED);
        pack.set_int(lt::settings_pack::download_rate_limit, _downloadRateLimit);
        pack.set_int(lt::settings_pack::upload_rate_limit, _uploadRateLimit);
#if DEBUG
        if (_isolatesNetworkForTesting) LTIsolateNetworkForTesting(pack);
#endif
        lt::session_params params(pack);
#if DEBUG
        if (_isolatesNetworkForTesting) {
            params.ip_filter.add_rule(lt::make_address("0.0.0.0"), lt::make_address("255.255.255.255"), lt::ip_filter::blocked);
            params.ip_filter.add_rule(lt::make_address("::"), lt::make_address("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), lt::ip_filter::blocked);
            params.ip_filter.add_rule(lt::make_address("127.0.0.0"), lt::make_address("127.255.255.255"), 0);
            params.ip_filter.add_rule(lt::make_address("::1"), lt::make_address("::1"), 0);
        }
        _preadDiskIOConstructed = std::make_shared<std::atomic<bool>>(false);
        params.disk_io_constructor = [constructed = _preadDiskIOConstructed](
            lt::io_context& context, lt::settings_interface const& settings, lt::counters& counters) {
            auto disk = lt::pread_disk_io_constructor(context, settings, counters);
            constructed->store(true);
            return disk;
        };
#else
        params.disk_io_constructor = lt::pread_disk_io_constructor;
#endif
        configuredConnections = pack.get_int(lt::settings_pack::connections_limit);
        configuredFilePool = pack.get_int(lt::settings_pack::file_pool_size);
        stage = @"sessionConstruction";
#if DEBUG
        [self throwBootFailureForTestingAtStage:1];
#endif
        candidate = std::make_unique<lt::session>(std::move(params));
        stage = @"postConstructionSetup";
#if DEBUG
        [self throwBootFailureForTestingAtStage:2];
#endif
        // Configure the candidate before publishing it. A thrown setup call
        // destroys this local session; the next boot must perform a real retry.
        lt::ip_filter classes;
        classes.add_rule(lt::make_address("0.0.0.0"), lt::make_address("255.255.255.255"), 1);
        classes.add_rule(lt::make_address("::"), lt::make_address("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), 1);
        candidate->set_peer_class_filter(classes);
        _session = std::move(candidate);
        ++_sessionGeneration;
        _startupFailureSnapshot = nil;
#if DEBUG
    } catch (LTInjectedStartupNSError const& failure) {
        return [self failStartupAtStage:stage originalError:failure.original diagnostic:nil exceptionKind:nil error:error];
#endif
    } catch (lt::system_error const& exception) {
        auto const code = exception.code();
        NSError *original = [NSError errorWithDomain:LTToNSString(code.category().name()) code:code.value()
            userInfo:@{NSLocalizedDescriptionKey: LTToNSString(exception.what())}];
        return [self failStartupAtStage:stage originalError:original diagnostic:nil exceptionKind:nil error:error];
    } catch (std::system_error const& exception) {
        auto const code = exception.code();
        NSError *original = [NSError errorWithDomain:LTToNSString(code.category().name()) code:code.value()
            userInfo:@{NSLocalizedDescriptionKey: LTToNSString(exception.what())}];
        return [self failStartupAtStage:stage originalError:original diagnostic:nil exceptionKind:nil error:error];
    } catch (std::bad_alloc const& exception) {
        return [self failStartupAtStage:stage originalError:nil diagnostic:LTToNSString(exception.what())
                         exceptionKind:@"memoryAllocation" error:error];
    } catch (std::exception const& exception) {
        return [self failStartupAtStage:stage originalError:nil diagnostic:LTToNSString(exception.what()) exceptionKind:nil error:error];
    } catch (...) {
        return [self failStartupAtStage:stage originalError:nil diagnostic:nil exceptionKind:nil error:error];
    }
    if (_portForwardingEnabled) { _portMapping.startedAt = std::chrono::steady_clock::now(); }
    if (LTDiagnosticsLoggingEnabled()) {
        LTDiagnosticsLog(@"Bridge", @"INFO",
            [NSString stringWithFormat:@"phase=boot.open-file-limit initial=%d limit=%d connections=%d filePool=%d",
                _initialOpenFileLimit, LTCurrentOpenFileLimit(), configuredConnections, configuredFilePool], YES);
    }
    return YES;
}

- (void)shutdownWithTimeout:(NSTimeInterval)timeout {
    _isShutDown = YES;
    ++_sessionGeneration;
    for (auto const& entry : _removalsByToken) {
        entry.second->state.store(LTTorrentRemovalStateInterrupted, std::memory_order_release);
    }
    _removalsByRecordID.clear();
    // Unknown tokens report Interrupted, never Released. Workers retain only
    // their own state and cannot repopulate either actor-owned container.
    _removalsByToken.clear();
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
#if DEBUG
        if (_isolatesNetworkForTesting) LTIsolateNetworkForTesting(pack);
#endif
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
- (void)holdRemovalConfirmationForTesting:(dispatch_block_t)reached {
    NSAssert(_isolatesNetworkForTesting, @"Removal gates require an isolated fixture");
    if (!_isolatesNetworkForTesting) { return; }
    if (_removalConfirmationGateForTesting) { _removalConfirmationGateForTesting->release(); }
    _removalConfirmationGateForTesting = std::make_shared<LTRemovalConfirmationGate>(reached);
}

- (void)releaseRemovalConfirmationForTesting {
    if (_removalConfirmationGateForTesting) { _removalConfirmationGateForTesting->release(); }
    _removalConfirmationGateForTesting.reset();
}

- (void)observeRemovalConfirmationFinishedForTesting:(dispatch_block_t)finished {
    if (!_isolatesNetworkForTesting || !_removalConfirmationGateForTesting) { return; }
    std::lock_guard<std::mutex> lock(_removalConfirmationGateForTesting->mutex);
    _removalConfirmationGateForTesting->finished = [finished copy];
}

- (NSInteger)removalOperationCountForTesting {
    return _isolatesNetworkForTesting ? static_cast<NSInteger>(_removalsByToken.size()) : -1;
}

- (void)failNextRemovalRegistrationForTesting {
    if (_isolatesNetworkForTesting) { _failNextRemovalRegistrationForTesting = YES; }
}

- (NSError *)probeRemovalRegistrationForTestingWithIdentifier:(NSString *)recordIdentifier {
    if (!_isolatesNetworkForTesting) { return LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"Fixture is not isolated."); }
    try {
        NSError *error = nil;
        NSNumber *token = [self beginTorrentRemovalWithIdentifier:recordIdentifier checkpoint:NO error:&error];
        if (token) { [self finishRemovalWithToken:token.unsignedLongLongValue]; }
        return error;
    } catch (std::exception const& exception) {
        return [NSError errorWithDomain:@"mamontov.design.shatl.tests.escaped-native-exception" code:1
            userInfo:@{NSLocalizedDescriptionKey: LTToNSString(exception.what())}];
    } catch (...) {
        return [NSError errorWithDomain:@"mamontov.design.shatl.tests.escaped-native-exception" code:2 userInfo:nil];
    }
}

- (NSInteger)nativeRemovalRequestCountForTesting {
    return _isolatesNetworkForTesting ? _nativeRemovalRequestCountForTesting : -1;
}

- (void)failNextRemovalForTestingAtConfirmation:(BOOL)confirmation diagnostic:(NSString *)diagnostic {
    if (!_isolatesNetworkForTesting) { return; }
    auto& failure = confirmation ? _removalConfirmationFailureForTesting : _removalRequestFailureForTesting;
    failure.enabled = true;
    failure.description = diagnostic ? std::optional<std::string>(LTToStdString(diagnostic)) : std::nullopt;
}

- (void)failNextBootForTestingAfterConstruction:(BOOL)afterConstruction errorCode:(int)errorCode {
    if (!_isolatesNetworkForTesting || _session) { return; }
    _bootFailureStageForTesting = afterConstruction ? 2 : 1;
    _bootFailureCodeForTesting = errorCode;
    _bootFailureKindForTesting = 1;
}

- (void)failNextBootForTestingAfterConstruction:(BOOL)afterConstruction originalError:(NSError *)originalError {
    if (!_isolatesNetworkForTesting || _session) { return; }
    _bootFailureStageForTesting = afterConstruction ? 2 : 1;
    _bootFailureKindForTesting = 2;
    _bootFailureNSErrorForTesting = originalError;
}

- (void)failNextBootForTestingAfterConstruction:(BOOL)afterConstruction diagnostic:(NSString *)diagnostic {
    if (!_isolatesNetworkForTesting || _session) { return; }
    _bootFailureStageForTesting = afterConstruction ? 2 : 1;
    _bootFailureKindForTesting = diagnostic ? 3 : 4;
    _bootFailureDiagnosticForTesting = diagnostic;
}

- (void)failNextBootForTestingAfterConstruction:(BOOL)afterConstruction standardErrorCode:(int)errorCode {
    if (!_isolatesNetworkForTesting || _session) { return; }
    _bootFailureStageForTesting = afterConstruction ? 2 : 1;
    _bootFailureKindForTesting = 5;
    _bootFailureCodeForTesting = errorCode;
}

- (void)failNextBootMemoryAllocationForTestingAfterConstruction:(BOOL)afterConstruction {
    if (!_isolatesNetworkForTesting || _session) { return; }
    _bootFailureStageForTesting = afterConstruction ? 2 : 1;
    _bootFailureKindForTesting = 6;
}

- (void)throwBootFailureForTestingAtStage:(NSInteger)stage {
    if (!_isolatesNetworkForTesting || _bootFailureStageForTesting != stage) { return; }
    _bootFailureStageForTesting = 0;
    switch (_bootFailureKindForTesting) {
        case 2: {
            NSError *original = _bootFailureNSErrorForTesting;
            _bootFailureNSErrorForTesting = nil;
            throw LTInjectedStartupNSError{original};
        }
        case 3: throw std::runtime_error(LTToStdString(_bootFailureDiagnosticForTesting));
        case 4: throw 1;
        case 5: throw std::system_error(std::error_code(_bootFailureCodeForTesting, std::generic_category()),
                                       "Injected standard startup system failure");
        case 6: throw std::bad_alloc();
        default: throw lt::system_error(lt::error_code(_bootFailureCodeForTesting, lt::generic_category()),
            stage == 1 ? "Injected session construction failure" : "Injected post-construction setup failure");
    }
}

- (BOOL)bootIgnoringErrorForTesting {
    return _isolatesNetworkForTesting && [self boot:nil];
}

- (BOOL)holdNativeRemovalTailForTestingWithIdentifier:(NSString *)identifier
                                             release:(dispatch_semaphore_t)release
                                             reached:(dispatch_block_t)reached
                                        probeStarted:(dispatch_block_t)probeStarted
                                       probeFinished:(void (^)(BOOL))probeFinished {
    if (!_isolatesNetworkForTesting || !_session) { return NO; }
    auto const iterator = _handlesByRecordID.find(LTToStdString(identifier));
    if (iterator == _handlesByRecordID.end()) { return NO; }
    try {
        _session->add_extension(std::make_shared<LTRemovalTailTestPlugin>(
            iterator->second, *_session, release, reached, probeStarted, probeFinished));
        // Complete registration before the fixture begins its removal.
        LTWaitForNativeRemovalTail(*_session);
        return YES;
    } catch (...) { return NO; }
}

- (void)setPerformanceFlightCorrelationID:(uint64_t)correlationID {
    _performanceFlightCorrelationID = correlationID;
}

- (void)isolateNetworkForTesting {
    NSAssert(_session == nullptr, @"Test network isolation must be configured before boot");
    if (_session == nullptr) {
        _isolatesNetworkForTesting = YES;
        _portForwardingEnabled = NO;
        _portMapping = LTPortMappingSummary();
    }
}

- (nullable NSString *)diskIOBackendForTesting {
    if (_session == nullptr) return nil;
    return _preadDiskIOConstructed && _preadDiskIOConstructed->load() ? @"pread" : @"uninitialized";
}

- (BOOL)supplyMagnetMetadataForInfoHash:(NSString *)infoHash data:(NSData *)metadata {
    for (auto const& entry : _magnetMetadataFetchesByToken) {
        auto const& fetch = entry.second;
        if (fetch.isSuperseded || !fetch.handle.is_valid()
            || ![LTInfoHashString(fetch.infoHashes) isEqualToString:infoHash]) {
            continue;
        }
        return fetch.handle.set_metadata(lt::span<char const>(
            static_cast<char const *>(metadata.bytes), metadata.length));
    }
    return NO;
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
#if DEBUG
    if (_isolatesNetworkForTesting) enabled = NO;
#endif
    if (enabled == _portForwardingEnabled) {
        return YES;
    }
    _portForwardingEnabled = enabled;
    _portMapping = LTPortMappingSummary();

    if (_session == nullptr) {
        return YES;
    }
    if (enabled) {
        _portMapping.startedAt = std::chrono::steady_clock::now();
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
#if DEBUG
    if (_isolatesNetworkForTesting) return YES;
#endif
    if (!_portForwardingEnabled || _session == nullptr) {
        return YES;
    }
    _portMapping = LTPortMappingSummary();
    _portMapping.startedAt = std::chrono::steady_clock::now();

    try {
        // Off and on again, in order: the mappings of the old router are
        // dropped, and UPnP and NAT-PMP look for the router anew. With the
        // Mac's address unchanged, libtorrent would not ask by itself.
        for (bool const enabled : {false, true}) {
            lt::settings_pack pack;
            pack.set_bool(lt::settings_pack::enable_upnp, enabled);
            pack.set_bool(lt::settings_pack::enable_natpmp, enabled);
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
    if (_portMapping.hasMapping) {
        return [[LTPortMappingStatus alloc] initWithState:LTPortMappingStateMapped
                                             externalPort:_portMapping.externalPort
                                           waitingSeconds:-1
                                                transport:LTToNSString(_portMapping.transport)
                                             errorMessage:nil];
    }
    // A refusal from one of the ways does not close the port: another one
    // may still open it, so the caller decides when the wait is over.
    NSTimeInterval waitingSeconds = -1;
    if (_portMapping.startedAt.has_value()) {
        waitingSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - *_portMapping.startedAt
        ).count();
    }
    BOOL const hasError = _portMapping.failureCount > 0;
    return [[LTPortMappingStatus alloc] initWithState:LTPortMappingStateSearching
                                         externalPort:0
                                       waitingSeconds:waitingSeconds
                                            transport:hasError ? LTToNSString(_portMapping.lastErrorTransport) : nil
                                         errorMessage:hasError ? LTToNSString(_portMapping.lastError) : nil];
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
    fetch.draftIdentifier = LTToStdString(draftIdentifier);
    fetch.suggestedSavePath = LTToStdString(normalizedSavePath);
    self->_magnetMetadataFetchesByToken[LTToStdString(token)] = fetch;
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

    LTMagnetMetadataFetch fetch = iterator->second;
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
                                           suggestedSavePath:suggestedSavePath
                                                       files:@[]
                                                 reviewState:LTTorrentDraftStateLoadingMetadata
                                              invalidMessage:nil];
        pending.metadataProgressPPM = status.progress_ppm;
        return pending;
    }

    lt::add_torrent_params metadata;
    try {
        // Capture top-level trackers, file renames and available v2 hashes before
        // removing the temporary handle. No disk flush or resume-file write.
        metadata = LTMetadataOnlyParams(fetch.handle.get_resume_data(lt::torrent_handle::save_info_dict));
    } catch (std::exception const& exception) {
        [self removeMagnetMetadataFetchWithKey:key];
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return nil;
    }
    if (!metadata.ti) {
        [self removeMagnetMetadataFetchWithKey:key];
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeDraftPreparationLost,
                                 @"Черновик торрента потерян и требует повторной подготовки.");
        }
        return nil;
    }
    self->_preparedTorrentParamsByDraftID[fetch.draftIdentifier] = std::move(metadata);
    LTPreparedDraft *preparedDraft = [self makePreparedDraftFromParams:
                                        self->_preparedTorrentParamsByDraftID.at(fetch.draftIdentifier)
                                                   suggestedSavePath:suggestedSavePath];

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
    lt::error_code ec;
    lt::add_torrent_params metadata = LTLoadTorrentMetadata(path, ec);
    auto const torrentInfo = metadata.ti;
    if (ec) {
        if (error != nullptr) {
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

    auto const key = LTToStdString(draftIdentifier);
    self->_preparedTorrentParamsByDraftID[key] = std::move(metadata);
    return [self makePreparedDraftFromParams:self->_preparedTorrentParamsByDraftID.at(key)
                          suggestedSavePath:suggestedSavePath];
}

- (NSArray<LTPreparedFile *> *)inspectTorrentContentsAtPath:(NSString *)torrentFilePath
                                                      error:(NSError * _Nullable __autoreleasing *)error {
    lt::error_code ec;
    lt::add_torrent_params metadata = LTLoadTorrentMetadata(torrentFilePath, ec);
    auto const torrentInfo = metadata.ti;
    if (ec) {
        if (error != nullptr) {
            *error = LTMakeErrorFromCode(
                ShatlLibtorrentErrorCodeInvalidTorrentFile,
                ec,
                @"Не удалось прочитать torrent-файл."
            );
        }
        return nil;
    }

    lt::file_storage const& fileStorage = torrentInfo->layout();
    lt::renamed_files renames;
    renames.import_filenames(fileStorage, metadata.renamed_files);
    lt::filenames const fileNames(fileStorage, renames);
    NSMutableArray<LTPreparedFile *> *files = [[NSMutableArray alloc] init];

    for (int index = 0; index < fileStorage.num_files(); ++index) {
        lt::file_index_t fileIndex{index};
        NSString *filePath = LTToNSString(fileNames.file_path(fileIndex));
        long long fileSize = fileStorage.file_size(fileIndex);

        [files addObject:[[LTPreparedFile alloc] initWithName:filePath
                                                    sizeBytes:fileSize
                                                    fileIndex:index]];
    }

    return files;
}

- (LTPreparedDraft *)makePreparedDraftFromParams:(lt::add_torrent_params const&)metadata
                             suggestedSavePath:(NSString *)suggestedSavePath {
    auto const& torrentInfo = metadata.ti;
    NSMutableArray<LTPreparedFile *> *files = [[NSMutableArray alloc] init];
    lt::file_storage const& fileStorage = torrentInfo->layout();
    lt::renamed_files renames;
    renames.import_filenames(fileStorage, metadata.renamed_files);
    lt::filenames const fileNames(fileStorage, renames);

    for (int index = 0; index < fileStorage.num_files(); ++index) {
        lt::file_index_t fileIndex{index};
        NSString *filePath = LTToNSString(fileNames.file_path(fileIndex));
        long long fileSize = fileStorage.file_size(fileIndex);

        [files addObject:[[LTPreparedFile alloc] initWithName:filePath
                                                    sizeBytes:fileSize
                                                    fileIndex:index]];
    }

    return [[LTPreparedDraft alloc] initWithOriginalName:LTToNSString(torrentInfo->name())
                                                infoHash:LTInfoHashString(torrentInfo->info_hashes())
                                       suggestedSavePath:suggestedSavePath
                                                   files:files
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

    auto cachedInfoIterator = self->_preparedTorrentParamsByDraftID.find(LTToStdString(draftIdentifier));
    if (cachedInfoIterator == self->_preparedTorrentParamsByDraftID.end()) {
        LT_BRIDGE_LOG(@"add.draft-missing", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeDraftPreparationLost,
                @"Черновик торрента потерян и требует повторной подготовки."
            );
        }
        return nil;
    }

    auto const& torrentInfo = cachedInfoIterator->second.ti;
    if ([self hasUnreleasedRemovalForIdentifier:recordIdentifier hashes:torrentInfo->info_hashes()]) {
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"Previous torrent storage is still being released."); }
        return nil;
    }
    lt::sha1_hash bestHash = torrentInfo->info_hashes().get_best();
    [self supersedeTemporaryHandlesForInfoHashes:torrentInfo->info_hashes()];
    if (self->_session->find_torrent(bestHash).is_valid()) {
        LT_BRIDGE_LOG(@"add.duplicate", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeDuplicateError(torrentInfo->name(), torrentInfo->info_hashes());
        }
        return nil;
    }

    lt::add_torrent_params params = LTMetadataOnlyParams(cachedInfoIterator->second);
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

    lt::file_storage const& fileStorage = torrentInfo->layout();
    params.file_priorities.reserve(fileStorage.num_files());

    if (selectedFileIndices.count == 0) {
        LT_BRIDGE_LOG(@"add.invalid-selection", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Для загрузки должен быть выбран хотя бы один файл."
            );
        }
        return nil;
    }

    std::unordered_map<int, bool> selectedIndices;
    for (NSNumber *index in selectedFileIndices) {
        selectedIndices[index.intValue] = true;
    }

    long long selectedBytes = 0;
    NSInteger selectedFileCount = 0;

    for (int index = 0; index < fileStorage.num_files(); ++index) {
        bool isSelected = selectedIndices.count(index) > 0;
        params.file_priorities.push_back(isSelected ? lt::default_priority : lt::dont_download);
        if (isSelected) {
            selectedBytes += fileStorage.file_size(lt::file_index_t{index});
            selectedFileCount += 1;
        }
    }

    params.max_connections = LTConnectionsPerTorrent(self->_performanceProfile);
    lt::error_code ec;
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

    self->_removalsByRecordID.erase(LTToStdString(recordIdentifier));
    self->_handlesByRecordID[LTToStdString(recordIdentifier)] = handle;
    self->_stopAfterDownloadByRecordID[LTToStdString(recordIdentifier)] = stopAfterDownload;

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
                                               originalName:LTToNSString(torrentInfo->name())
                                                 totalBytes:torrentInfo->total_size()
                                              selectedBytes:selectedBytes
                                          selectedFileCount:selectedFileCount
                                             totalFileCount:fileStorage.num_files()];
}

- (BOOL)exportPreparedTorrentWithDraftIdentifier:(NSString *)draftIdentifier
                                 destinationPath:(NSString *)destinationPath
                                           error:(NSError * _Nullable __autoreleasing *)error {
    auto cachedInfoIterator = self->_preparedTorrentParamsByDraftID.find(LTToStdString(draftIdentifier));
    if (cachedInfoIterator == self->_preparedTorrentParamsByDraftID.end()) {
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeDraftPreparationLost,
                @"Черновик торрента потерян и требует повторной подготовки."
            );
        }
        return NO;
    }

    std::vector<char> encodedData;
    try {
        // Magnet metadata can legitimately lack v2 piece layers until payload
        // hashes arrive. Preserve every available layer from file preparation.
        encodedData = lt::write_torrent_file_buf(cachedInfoIterator->second,
            lt::write_flags::allow_missing_piece_layer | lt::write_flags::include_dht_nodes);
    } catch (std::exception const& exception) {
        if (error != nullptr) {
            *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, LTToNSString(exception.what()));
        }
        return NO;
    }

    NSString *normalizedDestinationPath = [destinationPath stringByStandardizingPath];
    NSURL *destinationURL = [NSURL fileURLWithPath:normalizedDestinationPath];
    NSURL *parentDirectoryURL = [destinationURL URLByDeletingLastPathComponent];

    NSError *directoryError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:parentDirectoryURL
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&directoryError]) {
        if (error != nullptr) {
            *error = directoryError ?: LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Не удалось подготовить папку для архивного torrent-файла."
            );
        }
        return NO;
    }

    NSData *data = [NSData dataWithBytes:encodedData.data() length:encodedData.size()];
    if (![data writeToURL:destinationURL options:NSDataWritingAtomic error:&directoryError]) {
        if (error != nullptr) {
            *error = directoryError ?: LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Не удалось сохранить архивный torrent-файл."
            );
        }
        return NO;
    }

    return YES;
}

- (void)releasePreparedDraftWithIdentifier:(NSString *)draftIdentifier {
    self->_preparedTorrentParamsByDraftID.erase(LTToStdString(draftIdentifier));
}

- (NSInteger)preparedDraftCount {
    return static_cast<NSInteger>(self->_preparedTorrentParamsByDraftID.size());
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

    if (![self boot:error]) {
        LT_BRIDGE_LOG(@"restore.boot.failed", recordIdentifier, nil, YES);
        return nil;
    }

    lt::error_code ec;
    lt::add_torrent_params metadata = LTLoadTorrentMetadata(torrentFilePath, ec);
    auto const torrentInfo = metadata.ti;
    if (ec) {
        LT_BRIDGE_LOG(
            @"restore.archive-invalid",
            recordIdentifier,
            @{ @"reason": LTToNSString(ec.message()) },
            YES
        );
        if (error != nullptr) {
            *error = LTMakeErrorFromCode(
                ShatlLibtorrentErrorCodeInvalidTorrentFile,
                ec,
                @"Не удалось прочитать архивный torrent-файл."
            );
        }
        return nil;
    }

    if ([self hasUnreleasedRemovalForIdentifier:recordIdentifier hashes:torrentInfo->info_hashes()]) {
        if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeEngineFailure, @"Previous torrent storage is still being released."); }
        return nil;
    }
    NSString *normalizedSavePath = [suggestedSavePath stringByStandardizingPath];
    lt::add_torrent_params params = std::move(metadata);
    params.save_path = LTToStdString(normalizedSavePath);
    params.storage_mode = lt::storage_mode_sparse;
    params.flags &= ~lt::torrent_flags::auto_managed;
    params.flags |= lt::torrent_flags::duplicate_is_error;
    NSString *resumeDataStatus = @"missing";

    if (usesResumeData) {
        std::ifstream in(
            LTToStdString([self resumeDataFileURLForRecordIdentifier:recordIdentifier].path),
            std::ios::binary
        );
        if (in.good()) {
            std::vector<char> data((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
            lt::error_code resumeError;
            lt::add_torrent_params resumed = lt::read_resume_data(data, resumeError);
            if (!resumeError) {
                LTApplyArchiveMetadata(resumed, params);
                resumed.save_path = LTToStdString(normalizedSavePath);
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

    lt::file_storage const& fileStorage = torrentInfo->layout();

    if (selectedFileIndices.count == 0) {
        LT_BRIDGE_LOG(@"restore.invalid-selection", recordIdentifier, nil, YES);
        if (error != nullptr) {
            *error = LTMakeError(
                ShatlLibtorrentErrorCodeEngineFailure,
                @"Для восстановления должен быть выбран хотя бы один файл."
            );
        }
        return nil;
    }

    std::unordered_map<int, bool> selectedIndices;
    for (NSNumber *index in selectedFileIndices) {
        selectedIndices[index.intValue] = true;
    }

    params.file_priorities.assign(
        static_cast<std::size_t>(fileStorage.num_files()),
        lt::dont_download
    );
    for (int index = 0; index < fileStorage.num_files(); ++index) {
        bool isSelected = selectedIndices.count(index) > 0;
        params.file_priorities[static_cast<std::size_t>(index)] =
            isSelected ? lt::default_priority : lt::dont_download;
    }

    // fastresume may contain the previous probe's cap. Only a current retry can set one.
    params.download_limit = probeDownloadLimit;
    // Resume data brings the limit it was saved with; the profile's holds.
    params.max_connections = LTConnectionsPerTorrent(self->_performanceProfile);
    [self supersedeTemporaryHandlesForInfoHashes:torrentInfo->info_hashes()];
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
    self->_removalsByRecordID.erase(key);
    self->_handlesByRecordID[key] = handle;
    self->_stopAfterDownloadByRecordID[key] = stopAfterDownload;

    if (shouldStart) {
        handle.resume();
        handle.unset_flags(lt::torrent_flags::paused);
    } else {
        handle.pause();
        handle.set_flags(lt::torrent_flags::paused);
    }

    LTTorrentSnapshot *snapshot = [self snapshotFromHandle:handle
                                          recordIdentifier:recordIdentifier
                                          resumeDataStatus:resumeDataStatus];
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

    // A torrent libtorrent stopped with an error stays stopped until the
    // error is cleared; "Повторить" may reach a handle that was kept. One
    // the disk refused a write to also leaves upload mode, or it would seed
    // without downloading.
    iterator->second.clear_error();
    iterator->second.unset_flags(lt::torrent_flags::upload_mode);
    self->_lastFileErrorByRecordID.erase(iterator->first);
    self->_writeErrorStopByRecordID.erase(iterator->first);
    iterator->second.unset_flags(lt::torrent_flags::paused);
    iterator->second.resume();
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

    iterator->second.force_recheck();
    LT_BRIDGE_LOG(
        @"recheck.end",
        recordIdentifier,
        @{ @"totalMs": LTMillisecondsString(startedAt) },
        YES
    );
    return YES;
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
        auto key = LTToStdString(recordIdentifier);
        auto iterator = self->_handlesByRecordID.find(key);
        if (iterator == self->_handlesByRecordID.end() || !iterator->second.is_valid()) {
            LT_BRIDGE_LOG(@"resume.skip", recordIdentifier, @{ @"reason": @"not-found" }, YES);
            [results addObject:[self checkpointResultForRecordIdentifier:recordIdentifier
                                                                  status:@"not-found"
                                                            errorMessage:nil]];
            continue;
        }

        try {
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

- (BOOL)removeTorrentWithIdentifier:(NSString *)recordIdentifier
                              error:(NSError * _Nullable __autoreleasing *)error {
    NSNumber *token = [self beginTorrentRemovalWithIdentifier:recordIdentifier checkpoint:YES error:error];
    if (!token) { return NO; }
    [self finishRemovalWithToken:token.unsignedLongLongValue];
    return YES;
}

- (NSNumber *)beginTorrentRemovalWithIdentifier:(NSString *)recordIdentifier
                                     checkpoint:(BOOL)checkpoint
                                          error:(NSError * _Nullable __autoreleasing *)error {
    // Retrying a reclaimed token can allocate just like a first registration.
    // Keep both paths, including identifier conversion, inside the C++ boundary.
    try {
        [self pruneFinishedRemovalOperations];
        auto const key = LTToStdString(recordIdentifier);
        if (!_session || _isShutDown) {
            if (error) { *error = [self engineUnavailableError]; }
            return nil;
        }
        if (auto const existing = _removalsByRecordID.find(key); existing != _removalsByRecordID.end()) {
            auto const& operation = existing->second;
            auto state = operation->state.load(std::memory_order_acquire);
            if (operation->sessionGeneration != _sessionGeneration || state == LTTorrentRemovalStateInterrupted) {
                if (error) { *error = LTMakeStorageReleaseError(@"confirmationUnavailable", @"The original session no longer owns this release operation."); }
                return nil;
            }
            if (state == LTTorrentRemovalStateFailed && operation->removedAlertReceived) {
                {
                    std::lock_guard<std::mutex> lock(operation->failureMutex);
                    operation->failureReason.clear();
                    operation->failureDiagnostic.reset();
                }
                operation->state.store(LTTorrentRemovalStatePending, std::memory_order_release);
                LTScheduleRemovalBarrier(operation, *_session, _removalBarrierQueue);
            }
            // A cancelled waiter may have relinquished its completed token. Keep
            // record-level release evidence until a retry acknowledges it or a new
            // native attempt replaces the record; never turn proof into NotFound.
#if DEBUG
            if (_failNextRemovalRegistrationForTesting && _removalsByToken.find(operation->token) == _removalsByToken.end()) {
                _failNextRemovalRegistrationForTesting = NO;
                throw std::bad_alloc();
            }
#endif
            _removalsByToken[operation->token] = operation;
            ++operation->observers;
            return @(operation->token);
        }
        auto iterator = _handlesByRecordID.find(key);
        if (iterator == _handlesByRecordID.end() || !iterator->second.is_valid()) {
            if (error) { *error = LTMakeError(ShatlLibtorrentErrorCodeTorrentNotFound, @"Торрент не найден в активной сессии."); }
            return nil;
        }
        if (checkpoint) { [self saveResumeDataForHandle:iterator->second recordIdentifier:recordIdentifier]; }
#if DEBUG
        _removalRequestFailureForTesting.throwIfEnabled();
#endif
        auto operation = std::make_shared<LTRemovalOperation>();
        operation->token = ++_nextRemovalToken;
        operation->sessionGeneration = _sessionGeneration;
        operation->recordID = key;
        operation->handle = iterator->second;
        operation->hashes = iterator->second.info_hashes();
#if DEBUG
        operation->testGate = _removalConfirmationGateForTesting;
        operation->injectedFailure = std::move(_removalConfirmationFailureForTesting);
        _removalConfirmationFailureForTesting = {};
#endif
        // Both indexes must exist before the asynchronous native request can
        // invalidate its handle. An allocation failure must not leave a removed
        // owner with no release evidence and later masquerade as NotFound.
        NSNumber *token = @(operation->token);
        try {
            _removalsByRecordID[key] = operation;
#if DEBUG
            if (_failNextRemovalRegistrationForTesting) {
                _failNextRemovalRegistrationForTesting = NO;
                throw std::bad_alloc();
            }
#endif
            _removalsByToken[operation->token] = operation;
            // No delete_files: the secure payload service remains the only
            // owner of deletion. Retain this exact handle until release is proven.
#if DEBUG
            if (_isolatesNetworkForTesting) { ++_nativeRemovalRequestCountForTesting; }
#endif
            _session->remove_torrent(iterator->second);
        } catch (...) {
            auto const recordEntry = _removalsByRecordID.find(key);
            if (recordEntry != _removalsByRecordID.end() && recordEntry->second == operation) {
                _removalsByRecordID.erase(recordEntry);
            }
            auto const tokenEntry = _removalsByToken.find(operation->token);
            if (tokenEntry != _removalsByToken.end() && tokenEntry->second == operation) {
                _removalsByToken.erase(tokenEntry);
            }
            throw;
        }
        _handlesByRecordID.erase(iterator);
        _stopAfterDownloadByRecordID.erase(key);
        _lastSnapshotStatusByRecordID.erase(key);
#if DEBUG
        _lastSwarmByRecordID.erase(key);
#endif
        _lastFileErrorByRecordID.erase(key);
        _writeErrorStopByRecordID.erase(key);
        return token;
    } catch (lt::system_error const& exception) {
        if (error) { *error = LTMakeStorageReleaseError(@"nativeRemovalFailed", LTToNSString(LTNativeReleaseDiagnostic(exception))); }
        return nil;
    } catch (std::system_error const& exception) {
        if (error) { *error = LTMakeStorageReleaseError(@"nativeRemovalFailed", LTToNSString(LTNativeReleaseDiagnostic(exception))); }
        return nil;
    } catch (std::exception const& exception) {
        if (error) { *error = LTMakeStorageReleaseError(@"nativeRemovalFailed", LTToNSString(exception.what())); }
        return nil;
    } catch (...) {
        if (error) { *error = LTMakeStorageReleaseError(@"unknown", nil); }
        return nil;
    }
}

- (LTTorrentRemovalState)removalStateForToken:(uint64_t)token {
    if (_session) { [self drainAlerts]; }
    auto const iterator = _removalsByToken.find(token);
    if (iterator == _removalsByToken.end()) { return LTTorrentRemovalStateInterrupted; }
    auto const& operation = iterator->second;
    if (operation->sessionGeneration != _sessionGeneration || _isShutDown) { return LTTorrentRemovalStateInterrupted; }
    return static_cast<LTTorrentRemovalState>(operation->state.load(std::memory_order_acquire));
}

- (NSError *)removalFailureForToken:(uint64_t)token {
    if (!_session || _isShutDown) {
        return [self engineUnavailableError];
    }
    auto const iterator = _removalsByToken.find(token);
    if (iterator == _removalsByToken.end()) {
        return LTMakeStorageReleaseError(@"confirmationUnavailable", @"Native release confirmation is no longer available.");
    }
    auto const& operation = iterator->second;
    if (operation->sessionGeneration != _sessionGeneration
        || operation->state.load(std::memory_order_acquire) == LTTorrentRemovalStateInterrupted) {
        return LTMakeStorageReleaseError(@"confirmationUnavailable", @"The original session no longer owns this release operation.");
    }
    if (operation->state.load(std::memory_order_acquire) != LTTorrentRemovalStateFailed) { return nil; }
    std::lock_guard<std::mutex> lock(operation->failureMutex);
    NSString *reason = operation->failureReason.empty() ? @"unknown" : LTToNSString(operation->failureReason);
    NSString *diagnostic = operation->failureDiagnostic ? LTToNSString(*operation->failureDiagnostic) : nil;
    return LTMakeStorageReleaseError(reason, diagnostic);
}

- (void)finishRemovalWithToken:(uint64_t)token {
    auto iterator = _removalsByToken.find(token);
    if (iterator == _removalsByToken.end()) { return; }
    auto operation = iterator->second;
    if (operation->observers > 0) { --operation->observers; }
    auto const state = operation->state.load(std::memory_order_acquire);
    if (operation->observers != 0 || state == LTTorrentRemovalStatePending || state == LTTorrentRemovalStateFailed) { return; }
    auto const entry = _removalsByRecordID.find(operation->recordID);
    if (entry != _removalsByRecordID.end() && entry->second == operation) { _removalsByRecordID.erase(entry); }
    _removalsByToken.erase(iterator);
}

- (void)pruneFinishedRemovalOperations {
    // An abandoned waiter leaves its safety fence intact while native work is
    // pending. Reclaim a bounded number once that worker actually finishes;
    // this runs on existing actor entries, never on the native worker or timer.
    auto const budget = std::min<std::size_t>(8, _removalsByToken.size());
    for (std::size_t count = 0; count < budget && !_removalsByToken.empty(); ++count) {
        auto iterator = _removalsByToken.upper_bound(_removalPruneCursor);
        if (iterator == _removalsByToken.end()) { iterator = _removalsByToken.begin(); }
        _removalPruneCursor = iterator->first;
        auto const operation = iterator->second;
        auto const state = operation->state.load(std::memory_order_acquire);
        if (operation->observers != 0 || (state != LTTorrentRemovalStateReleased && state != LTTorrentRemovalStateInterrupted)) { continue; }
        // The record index retains confirmed-release evidence for an existing
        // durable removal retry. Successful acknowledgement or replacement
        // removes that last owner; no abandoned token accumulates in this map.
        _removalsByToken.erase(iterator);
    }
}

- (BOOL)hasPendingRemovalWithIdentifier:(NSString *)recordIdentifier {
    if (_session) { [self drainAlerts]; }
    auto const iterator = _removalsByRecordID.find(LTToStdString(recordIdentifier));
    return iterator != _removalsByRecordID.end()
        && iterator->second->state.load(std::memory_order_acquire) == LTTorrentRemovalStatePending;
}

- (BOOL)hasNeverPublishedTorrentSession {
    // A failed boot's local candidate is destroyed before boot returns to its
    // owning actor. A published session increments this generation permanently;
    // explicit shutdown may still own an asynchronous proxy and is never proof.
    return !_isShutDown && !_session && _sessionGeneration == 0
        && _handlesByRecordID.empty() && _removalsByRecordID.empty() && _removalsByToken.empty()
        && _magnetMetadataFetchesByToken.empty() && _queueTrackerHints.empty();
}

- (BOOL)hasUnreleasedRemovalForIdentifier:(NSString *)identifier hashes:(lt::info_hash_t const&)hashes {
    [self pruneFinishedRemovalOperations];
    auto const key = LTToStdString(identifier);
    for (auto const& [record, operation] : _removalsByRecordID) {
        if (operation->state.load(std::memory_order_acquire) == LTTorrentRemovalStateReleased) { continue; }
        if (record == key || LTInfoHashesOverlap(operation->hashes, hashes)) { return YES; }
    }
    return NO;
}

/// Reads the alerts nothing else waits for: router answers while port
/// forwarding is on, diagnostics while the log is on. Keeps the alert mask in
/// step with the log, which can be switched on while the session runs.
- (void)drainAlerts {
    [self pruneFinishedRemovalOperations];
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
    // Read every tick: a file error arrives only as an alert. A quiet
    // session posts errors alone, so the queue is mostly empty.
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
    auto const key = LTToStdString(token);
    if (!_session || _queueTrackerHints.size() >= 2 || _queueTrackerHints.contains(key)) { return NO; }

    lt::error_code ec;
    lt::add_torrent_params const metadata = LTLoadTorrentMetadata(path, ec);
    if (ec || _session->find_torrent(metadata.ti->info_hashes().get_best()).is_valid()) { return NO; }
    auto const& infoHashes = metadata.ti->info_hashes();

    auto const now = std::chrono::steady_clock::now();
    std::erase_if(_queueTrackerCooldowns, [now](auto const& entry) { return entry.second <= now; });
    for (std::size_t trackerIndex = 0; trackerIndex < metadata.trackers.size(); ++trackerIndex) {
        auto const& tracker = metadata.trackers[trackerIndex];
        NSURLComponents *url = [NSURLComponents componentsWithString:LTToNSString(tracker)];
        NSString *scheme = url.scheme.lowercaseString;
        if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"udp"])
            || !url.host.length) { continue; }
        auto const host = LTToStdString(url.host.lowercaseString);
        if (_queueTrackerCooldowns.contains(host)) { continue; }
        bool const busy = std::any_of(_queueTrackerHints.begin(), _queueTrackerHints.end(),
            [&](auto const& entry) { return entry.second.host == host; });
        if (busy) { continue; }

        lt::add_torrent_params params;
        params.info_hashes = infoHashes;
        params.trackers = {tracker};
        if (!metadata.tracker_tiers.empty()) {
            params.tracker_tiers = {metadata.tracker_tiers[std::min(trackerIndex, metadata.tracker_tiers.size() - 1)]};
        }
        params.save_path = LTToStdString(_resumeDataDirectoryURL.path);
        params.flags &= ~lt::torrent_flags::auto_managed;
        params.flags |= lt::torrent_flags::paused | lt::torrent_flags::upload_mode
            | lt::torrent_flags::disable_dht | lt::torrent_flags::disable_lsd
            | lt::torrent_flags::disable_pex | lt::torrent_flags::duplicate_is_error;
        auto const handle = _session->add_torrent(params, ec);
        if (ec || !handle.is_valid()) { return NO; }
        _queueTrackerHints.emplace(key, LTQueueTrackerHint{handle, infoHashes, host});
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

- (void)noteAlerts:(std::vector<lt::alert *> const&)alerts {
    // The removed alert ends payload jobs, but the native completion handler
    // can still own storage/partfile cleanup. Confirm that tail separately.
    for (lt::alert *alert : alerts) {
        if (auto *removed = lt::alert_cast<lt::torrent_removed_alert>(alert)) {
            for (auto const& [record, operation] : _removalsByRecordID) {
                if (operation->handle != removed->handle || operation->sessionGeneration != _sessionGeneration
                    || operation->barrierScheduled) { continue; }
                operation->removedAlertReceived = true;
                LTScheduleRemovalBarrier(operation, *_session, _removalBarrierQueue);
            }
        }
    }
    [self noteQueueTrackerHintAlerts:alerts];
    [self noteFileErrorAlerts:alerts];
    [self notePortMappingAlerts:alerts];
#if DEBUG
    [self noteTrackerScrapeAlerts:alerts];
    [self logDiagnosticAlerts:alerts];
#endif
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
            // Peers connect over TCP first; its port is the one to show.
            if (!_portMapping.hasMapping || mapped->map_protocol == lt::portmap_protocol::tcp) {
                _portMapping.hasMapping = true;
                _portMapping.externalPort = mapped->external_port;
                _portMapping.transport = LTToStdString(LTPortMappingTransportName(mapped->map_transport));
            }
        } else if (auto *failed = lt::alert_cast<lt::portmap_error_alert>(alert)) {
            _portMapping.failureCount += 1;
            _portMapping.lastError = failed->error.message();
            _portMapping.lastErrorTransport = LTToStdString(LTPortMappingTransportName(failed->map_transport));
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

    #if DEBUG
    LTPerformanceFlightInterval flightPoll(3, _performanceFlightCorrelationID, 0,
        static_cast<int64_t>(_handlesByRecordID.size()));
    #endif
    [self drainAlerts];

    uint64_t tickID = ++self->_snapshotTickCounter;
    auto tickStartedAt = std::chrono::steady_clock::now();
    LT_SNAPSHOT_LOG(
        @"snapshot.tick.begin",
        @{
            @"source": @"active",
            @"tickID": [NSString stringWithFormat:@"%llu", static_cast<unsigned long long>(tickID)],
            @"handleCount": [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(self->_handlesByRecordID.size())]
        },
        YES
    );

    NSMutableArray<LTTorrentSnapshot *> *snapshots = [[NSMutableArray alloc] init];
    NSUInteger handleIndex = 0;

    for (auto const& entry : self->_handlesByRecordID) {
        if (!entry.second.is_valid()) {
            handleIndex += 1;
            continue;
        }

        NSString *recordIdentifier = LTToNSString(entry.first);
        #if DEBUG
        std::optional<LTPerformanceFlightInterval> flightStatus;
        if (flightPoll.armed && LTFlightBridge().recordingToken() == flightPoll.token) {
            flightStatus.emplace(4, _performanceFlightCorrelationID,
                LTFlightBridge().subjectForIdentifier(entry.first), static_cast<int64_t>(handleIndex));
        }
        #endif
        LTTorrentSnapshot *snapshot = [self snapshotFromHandle:entry.second
                                              recordIdentifier:recordIdentifier
                                              resumeDataStatus:nil
                                                        source:@"active"
                                                        tickID:tickID
                                                   handleIndex:handleIndex];
        #if DEBUG
        flightStatus.reset();
        #endif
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

    #if DEBUG
    flightPoll.endValue1 = static_cast<int64_t>(snapshots.count);
    flightPoll.endValue2 = static_cast<int64_t>(handleIndex);
    #endif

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
    if (handleIterator != self->_handlesByRecordID.end()
        && status.is_finished
        && self->_stopAfterDownloadByRecordID[recordKey]
        && !LTFlagEnabled(status.flags, lt::torrent_flags::paused)) {
        handleIterator->second.pause();
        handleIterator->second.set_flags(lt::torrent_flags::paused);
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

    return [[LTTorrentSnapshot alloc] initWithRecordIdentifier:recordIdentifier
                                                        status:reportedError
                                                                ? LTTorrentRuntimeStatusError
                                                                : LTRuntimeStatusFromTorrentStatus(status)
                                                      progress:visibleProgress
                                    downloadSpeedBytesPerSecond:status.download_rate
                                      uploadSpeedBytesPerSecond:status.upload_payload_rate
                                           downloadPayloadBytes:status.total_payload_download
                                  downloadPayloadBytesPerSecond:status.download_payload_rate
                                         selectedRemainingBytes:std::max<std::int64_t>(0, status.total_wanted - status.total_wanted_done)
                                                   trackerSeeds:status.num_complete
                                                trackerLeechers:status.num_incomplete
                                                     etaSeconds:LTBoxedETA(status)
                                                          seeds:LTBoxedIntIfPositive(status.num_seeds)
                                                          peers:LTBoxedIntIfPositive(LTDownloadingPeerCount(status))
                                                  uploadedBytes:status.all_time_upload
                                                     totalBytes:status.total
                                                  selectedBytes:status.total_wanted > 0 ? status.total_wanted : status.total
                                                   errorMessage:reportedError ? LTToNSString(reportedError.message()) : nil
                                                      errorCode:LTPOSIXErrorCode(reportedError)
                                               resumeDataStatus:resumeDataStatus];
	}

@end
