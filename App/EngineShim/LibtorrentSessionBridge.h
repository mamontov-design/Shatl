// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LTTorrentDraftState) {
    LTTorrentDraftStateLoadingMetadata = 0,
    LTTorrentDraftStateReady = 1,
    LTTorrentDraftStateInvalid = 2,
};

typedef NS_ENUM(NSInteger, LTTorrentRuntimeStatus) {
    LTTorrentRuntimeStatusDownloading = 0,
    LTTorrentRuntimeStatusStopped = 1,
    LTTorrentRuntimeStatusSeeding = 2,
    LTTorrentRuntimeStatusCompleted = 3,
    LTTorrentRuntimeStatusError = 4,
    LTTorrentRuntimeStatusChecking = 5,
};

typedef NS_ENUM(NSInteger, LTPerformanceProfile) {
    LTPerformanceProfileEconomical = 0,
    LTPerformanceProfileBalanced = 1,
    LTPerformanceProfileMaximum = 2,
};

typedef NS_ENUM(NSInteger, LTPortMappingState) {
    /// Port forwarding is off.
    LTPortMappingStateOff = 0,
    /// It is on and the router has not opened the port yet.
    LTPortMappingStateSearching = 1,
    /// The router opened a port for incoming connections.
    LTPortMappingStateMapped = 2,
};

/// A file entry used by the add flow.
/// Kept separate so Swift does not depend on libtorrent C++ types.
@interface LTPreparedFile : NSObject

@property (nonatomic, readonly) NSString *name;
@property (nonatomic, readonly) long long sizeBytes;
@property (nonatomic, readonly) NSInteger fileIndex;
@property (nonatomic, readonly) BOOL isPadding;

- (instancetype)initWithName:(NSString *)name
                   sizeBytes:(long long)sizeBytes
                   fileIndex:(NSInteger)fileIndex
                   isPadding:(BOOL)isPadding NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

/// Ephemeral proof of an already approved first destination. Never persisted.
@interface LTFirstFolder : NSObject
- (instancetype)initWithChosenPath:(NSString *)chosenPath
                      resolvedPath:(NSString *)resolvedPath
                            device:(int32_t)device
                             inode:(uint64_t)inode;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Full protocol hashes from metainfo, or the identity source available in an older session.
@interface LTArchiveIdentity : NSObject
@property (nonatomic, readonly, nullable) NSString *v1;
@property (nonatomic, readonly, nullable) NSString *v2;
- (instancetype)initWithV1:(nullable NSString *)v1 v2:(nullable NSString *)v2;
- (instancetype)initWithLegacyHash:(NSString *)legacyHash;
- (instancetype)initWithCheckpointID:(NSUUID *)checkpointID;
- (instancetype)init NS_UNAVAILABLE;
@end

/// The result of preparing the add-flow review window.
@interface LTPreparedDraft : NSObject

@property (nonatomic, readonly) NSString *originalName;
@property (nonatomic, readonly, nullable) NSString *infoHash;
@property (nonatomic, readonly, nullable) LTArchiveIdentity *archiveIdentity;
@property (nonatomic, readonly) NSString *suggestedSavePath;
@property (nonatomic, readonly) NSArray<LTPreparedFile *> *files;
@property (nonatomic, readonly) LTTorrentDraftState reviewState;
@property (nonatomic, readonly, nullable) NSString *invalidMessage;
@property (nonatomic, copy, nullable) NSArray<NSString *> *directPeers;
@property (nonatomic) NSInteger metadataProgressPPM;
/// Tracker totals already available when magnet metadata arrives.
@property (nonatomic, strong, nullable) NSNumber *trackerSeeds;
@property (nonatomic, strong, nullable) NSNumber *trackerLeechers;

- (instancetype)initWithOriginalName:(NSString *)originalName
                            infoHash:(nullable NSString *)infoHash
                     archiveIdentity:(nullable LTArchiveIdentity *)archiveIdentity
                   suggestedSavePath:(NSString *)suggestedSavePath
                               files:(NSArray<LTPreparedFile *> *)files
                         reviewState:(LTTorrentDraftState)reviewState
                      invalidMessage:(nullable NSString *)invalidMessage NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

/// The result of adding a torrent to the live session.
@interface LTAddedTorrent : NSObject

@property (nonatomic, readonly) NSString *recordIdentifier;
@property (nonatomic, readonly) NSString *attemptIdentifier;
@property (nonatomic, readonly, nullable) NSString *infoHash;
@property (nonatomic, readonly, nullable) LTArchiveIdentity *archiveIdentity;
@property (nonatomic, readonly) NSString *originalName;
@property (nonatomic, readonly) long long totalBytes;
@property (nonatomic, readonly) long long selectedBytes;
@property (nonatomic, readonly) NSInteger selectedFileCount;
@property (nonatomic, readonly) NSInteger totalFileCount;

- (instancetype)initWithRecordIdentifier:(NSString *)recordIdentifier
                       attemptIdentifier:(NSString *)attemptIdentifier
                                infoHash:(nullable NSString *)infoHash
                         archiveIdentity:(nullable LTArchiveIdentity *)archiveIdentity
                            originalName:(NSString *)originalName
                              totalBytes:(long long)totalBytes
                           selectedBytes:(long long)selectedBytes
                       selectedFileCount:(NSInteger)selectedFileCount
                          totalFileCount:(NSInteger)totalFileCount NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

/// A snapshot of torrent runtime state.
@interface LTTorrentSnapshot : NSObject

@property (nonatomic, readonly) NSString *recordIdentifier;
@property (nonatomic, readonly) LTTorrentRuntimeStatus status;
@property (nonatomic, readonly) double progress;
@property (nonatomic, readonly) long long downloadSpeedBytesPerSecond;
@property (nonatomic, readonly) long long uploadSpeedBytesPerSecond;
@property (nonatomic, readonly) long long downloadPayloadBytes;
@property (nonatomic, readonly) long long downloadPayloadBytesPerSecond;
/// Evidence of payload for a finished selection. New v1 transfers without resume also require a transition from downloading to finished.
/// The counters do not identify which pieces made the selection complete.
@property (nonatomic, readonly) BOOL hasUsefulDownloadPayload;
/// Selected bytes left. Zero is measured, -1 means inconsistent counters.
@property (nonatomic, readonly) long long selectedRemainingBytes;
/// libtorrent reports -1 when a tracker count is unavailable, and 0 for a known zero.
@property (nonatomic, readonly) NSInteger trackerSeeds;
@property (nonatomic, readonly) NSInteger trackerLeechers;
@property (nonatomic, readonly, nullable) NSNumber *etaSeconds;
/// Connected peers that have the whole torrent; nil when none.
@property (nonatomic, readonly, nullable) NSNumber *seeds;
/// Connected peers still downloading, seeds left out; nil when none.
@property (nonatomic, readonly, nullable) NSNumber *peers;
@property (nonatomic, readonly) long long uploadedBytes;
@property (nonatomic, readonly) long long totalBytes;
@property (nonatomic, readonly) long long selectedBytes;
@property (nonatomic, readonly, nullable) NSString *errorMessage;
/// A file error's POSIX code (ENOSPC, EACCES…), so the app can name the
/// cause; zero for any other error.
@property (nonatomic, readonly) NSInteger errorCode;
@property (nonatomic, readonly, nullable) NSString *resumeDataStatus;
/// The selected files have been checked and the handle is paused until admission.
@property (nonatomic, readonly) BOOL verifiedRestoreReady;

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
                               etaSeconds:(nullable NSNumber *)etaSeconds
                                    seeds:(nullable NSNumber *)seeds
                                    peers:(nullable NSNumber *)peers
                            uploadedBytes:(long long)uploadedBytes
                               totalBytes:(long long)totalBytes
                            selectedBytes:(long long)selectedBytes
                             errorMessage:(nullable NSString *)errorMessage
                                errorCode:(NSInteger)errorCode
                         resumeDataStatus:(nullable NSString *)resumeDataStatus NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

@interface LTResumeCheckpoint : NSObject

@property (nonatomic, readonly) NSString *recordIdentifier;
@property (nonatomic, readonly) NSString *status;
@property (nonatomic, readonly, nullable) NSString *errorMessage;

- (instancetype)initWithRecordIdentifier:(NSString *)recordIdentifier
                                  status:(NSString *)status
                            errorMessage:(nullable NSString *)errorMessage NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

/// How many descriptors the session may use. An app gets a soft limit of 256
/// open files (2560 once AppKit starts from Finder or the Dock), while every
/// TCP peer and every open payload file takes one of them.
@interface LTResourceBudget : NSObject

/// The soft open-file limit before the bridge raised it.
@property (nonatomic, readonly) NSInteger initialOpenFileLimit;
/// The soft open-file limit the session runs within.
@property (nonatomic, readonly) NSInteger openFileLimit;
/// What the performance profile asks for.
@property (nonatomic, readonly) NSInteger requestedConnectionsLimit;
@property (nonatomic, readonly) NSInteger requestedFilePoolSize;
/// What the session gets.
@property (nonatomic, readonly) NSInteger connectionsLimit;
@property (nonatomic, readonly) NSInteger filePoolSize;

- (instancetype)initWithInitialOpenFileLimit:(NSInteger)initialOpenFileLimit
                               openFileLimit:(NSInteger)openFileLimit
                   requestedConnectionsLimit:(NSInteger)requestedConnectionsLimit
                       requestedFilePoolSize:(NSInteger)requestedFilePoolSize
                            connectionsLimit:(NSInteger)connectionsLimit
                                filePoolSize:(NSInteger)filePoolSize NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

/// Whether the router opened a port for incoming connections, for the dot
/// next to the switch in Settings.
@interface LTPortMappingStatus : NSObject

@property (nonatomic, readonly) LTPortMappingState state;
/// The port the router opened, for `Mapped`.
@property (nonatomic, readonly) NSInteger externalPort;
/// For `Searching`: how long the running session has been asking the router;
/// negative before boot.
@property (nonatomic, readonly) NSTimeInterval waitingSeconds;
/// `UPnP` or `NAT-PMP`: how it opened for `Mapped`, how it last refused for
/// `Searching`.
@property (nonatomic, readonly, nullable) NSString *transport;
/// The router's last refusal, for `Searching`.
@property (nonatomic, readonly, nullable) NSString *errorMessage;

- (instancetype)initWithState:(LTPortMappingState)state
                 externalPort:(NSInteger)externalPort
               waitingSeconds:(NSTimeInterval)waitingSeconds
                    transport:(nullable NSString *)transport
                 errorMessage:(nullable NSString *)errorMessage NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

/// The confirmations for one network, in libtorrent's monotonic clock.
@interface LTPortMappingTable : NSObject
- (instancetype)initWithStartTime:(NSTimeInterval)startTime NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (void)recordMapping:(NSInteger)mapping
            atAddress:(NSString *)address
            transport:(NSString *)transport
                  tcp:(BOOL)tcp
         externalPort:(NSInteger)port
                error:(nullable NSString *)error
               atTime:(NSTimeInterval)time
    NS_SWIFT_NAME(recordMapping(_:atAddress:transport:tcp:externalPort:error:atTime:));
- (LTPortMappingStatus *)statusAtTime:(NSTimeInterval)time NS_SWIFT_NAME(status(atTime:));
/// Set when the last confirmation aged out without a renewal.
@property (nonatomic, readonly) BOOL needsNewCheck;
@end

/// The single entry point into the Objective-C++ layer.
/// All implementation details of `libtorrent` remain inside it.
#if DEBUG
/// What one tracker answered when asked how many seeds and leechers a
/// torrent has (a scrape), without the torrent downloading anything. Debug
/// only: the first step of a queue that would rank downloads by their
/// swarms, tried on real trackers.
@interface LTTrackerScrapeAnswer : NSObject

/// The tracker's scheme and host; a private tracker keeps the user's key in
/// the rest of its address.
@property (nonatomic, readonly) NSString *tracker;
/// From the request to the answer.
@property (nonatomic, readonly) double milliseconds;
/// -1 when the tracker failed.
@property (nonatomic, readonly) NSInteger seeds;
@property (nonatomic, readonly) NSInteger leechers;
@property (nonatomic, readonly, nullable) NSString *errorMessage;

- (instancetype)initWithTracker:(NSString *)tracker
                   milliseconds:(double)milliseconds
                          seeds:(NSInteger)seeds
                       leechers:(NSInteger)leechers
                   errorMessage:(nullable NSString *)errorMessage NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

/// Every tracker of one torrent asked at once, and what came back so far.
@interface LTTrackerScrape : NSObject

@property (nonatomic, readonly) NSInteger trackerCount;
/// Since the trackers were asked.
@property (nonatomic, readonly) double elapsedMilliseconds;
/// One per tracker that answered or failed, in the order they did.
@property (nonatomic, readonly) NSArray<LTTrackerScrapeAnswer *> *answers;

- (instancetype)initWithTrackerCount:(NSInteger)trackerCount
                 elapsedMilliseconds:(double)elapsedMilliseconds
                             answers:(NSArray<LTTrackerScrapeAnswer *> *)answers NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end
#endif

@interface LibtorrentSessionBridge : NSObject

/// The resume directory comes from `ShatlDirectories` so the bridge never
/// derives durable storage paths on its own.
- (instancetype)initWithResumeDataDirectoryURL:(NSURL *)resumeDataDirectoryURL NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// Replaces a fast-resume file only after the new bytes are fully written,
/// so a failed write keeps the previous checkpoint intact.
+ (BOOL)writeResumeData:(NSData *)data
              toFileURL:(NSURL *)fileURL
                  error:(NSError * _Nullable * _Nullable)error;

- (BOOL)boot:(NSError * _Nullable * _Nullable)error;

/// Stops libtorrent the way it expects before the app exits: trackers hear
/// `stopped`, pending writes reach the disk, sockets close. Waits at most
/// `timeout` seconds; the shutdown may finish on its own thread after that.
/// The bridge accepts no commands afterwards.
- (void)shutdownWithTimeout:(NSTimeInterval)timeout;

- (BOOL)applyPerformanceProfile:(LTPerformanceProfile)profile
                           error:(NSError * _Nullable * _Nullable)error;

/// Session-wide payload rate limits in bytes per second; zero means unlimited.
- (BOOL)applyTransferLimitsWithDownload:(NSInteger)download
                                upload:(NSInteger)upload
                                 error:(NSError * _Nullable * _Nullable)error;
- (NSInteger)currentDownloadRateLimit;
- (NSInteger)currentUploadRateLimit;

/// What a profile gets under a limit. Boot raises the soft limit towards
/// 10 240, and boot and every profile switch fit connections and the file
/// pool into it.
+ (LTResourceBudget *)resourceBudgetForProfile:(LTPerformanceProfile)profile
                                 openFileLimit:(NSInteger)openFileLimit;

/// The budget of the running session, read back from libtorrent. Nil before boot.
- (nullable LTResourceBudget *)currentResourceBudget;

/// Whether the running session writes payload through write calls, which
/// report a full disk, rather than the memory map, which does not. Read back
/// from libtorrent; NO before boot.
@property (nonatomic, readonly) BOOL writesPayloadThroughWriteCalls;

/// Whether the running session lets TCP go first and uTP yield to it, as
/// Orbit asks. Read back from libtorrent; NO before boot.
@property (nonatomic, readonly) BOOL prefersTCPOverUTP;

/// How many connections the torrent may hold, read back from libtorrent:
/// -1 for as many as the session allows; nil for a torrent it does not hold.
- (nullable NSNumber *)maxConnectionsForTorrentWithIdentifier:(NSString *)recordIdentifier;

/// Scrapes one original tracker for an archived torrent with a transient,
/// paused hash-only handle. Returns NO when no tracker, capacity or cooldown permits.
- (BOOL)beginQueueTrackerHintForArchive:(NSString *)path token:(NSString *)token;
- (BOOL)beginQueueTrackerHintForArchive:(NSString *)path token:(NSString *)token
                        archiveIdentity:(nullable LTArchiveIdentity *)archiveIdentity;
/// nil while pending, empty when unavailable, otherwise seeds/leechers (-1 means unknown).
- (nullable NSArray<NSNumber *> *)queueTrackerHintForToken:(NSString *)token;
- (void)finishQueueTrackerHintForToken:(NSString *)token;

#if DEBUG
/// Samples settings which only one of the stock profiles writes explicitly.
- (BOOL)matchesFreshPerformanceProfile:(LTPerformanceProfile)profile
    NS_SWIFT_NAME(matchesFreshProfile(_:));

/// Reads the actual engine flag for integration tests; nil for an unknown torrent.
- (nullable NSNumber *)sequentialDownloadForTorrentWithIdentifier:(NSString *)recordIdentifier;
- (nullable NSNumber *)downloadLimitForTorrentWithIdentifier:(NSString *)recordIdentifier;

/// Asks every tracker of the torrent for its seeds and leechers. The torrent
/// stays as it is: a stopped one sends no announce and connects to nobody.
/// NO for a torrent the session does not hold.
- (BOOL)scrapeTrackersForTorrentWithIdentifier:(NSString *)recordIdentifier;

/// What the trackers answered since `scrapeTrackersForTorrentWithIdentifier:`;
/// nil before it was asked.
- (nullable LTTrackerScrape *)trackerScrapeForTorrentWithIdentifier:(NSString *)recordIdentifier;
#endif

/// Descriptors the process has open right now.
+ (NSInteger)openFileDescriptorCount;

/// Asks the router over UPnP and NAT-PMP to open the listen port, so peers can
/// connect to Shatl. Off until the app turns it on from its preferences, so
/// test sessions never touch the router.
- (BOOL)applyPortForwarding:(BOOL)enabled
                      error:(NSError * _Nullable * _Nullable)error;

/// Whether the settings a profile switch gives the session keep UPnP and
/// NAT-PMP as the preference says.
+ (BOOL)sessionSettingsForwardPortForProfile:(LTPerformanceProfile)profile
                              portForwarding:(BOOL)portForwarding;

/// The peers a snapshot reports for libtorrent's connected peers and seeds:
/// the same count the snapshot takes, seeds left out.
+ (NSInteger)downloadingPeerCountForConnectedPeers:(NSInteger)connectedPeers
                                             seeds:(NSInteger)seeds;

/// What the router answered since port forwarding was switched on.
- (LTPortMappingStatus *)currentPortMappingStatus;

/// Forgets the router's answer and asks again: port forwarding goes off and
/// on, as the switch would. For a Mac that moved to another network; does
/// nothing while port forwarding is off or before boot.
- (BOOL)restartPortMappingCheck:(NSError * _Nullable * _Nullable)error;

/// Prepares `.torrent` sources. Magnet links use the metadata fetch below,
/// because their metadata arrives from the network over seconds.
/// The metadata is kept under `draftIdentifier` until the draft is released.
- (nullable LTPreparedDraft *)prepareDraftWithSourceKind:(NSString *)sourceKind
                                                rawValue:(NSString *)rawValue
                                         draftIdentifier:(NSString *)draftIdentifier
                                       suggestedSavePath:(NSString *)suggestedSavePath
                                                  error:(NSError * _Nullable * _Nullable)error;

/// Adds a temporary torrent that only receives metadata and returns a token
/// for it. Every call of the fetch is short, so the caller can suspend between
/// polls and other commands are served while the metadata is on its way.
- (nullable NSString *)beginMagnetMetadataFetchWithRawValue:(NSString *)rawValue
                                            draftIdentifier:(NSString *)draftIdentifier
                                          suggestedSavePath:(NSString *)suggestedSavePath
                                                      error:(NSError * _Nullable * _Nullable)error;

/// Returns a `LoadingMetadata` draft while the metadata is missing and a ready
/// draft once it arrived. A ready or failed fetch is finished: its temporary
/// torrent is already removed from the session, and a ready draft keeps the
/// metadata under its draft identifier.
- (nullable LTPreparedDraft *)pollMagnetMetadataFetchWithToken:(NSString *)token
                                                         error:(NSError * _Nullable * _Nullable)error;

/// Removes the temporary torrent of an unfinished fetch. Unknown tokens are ignored.
- (void)cancelMagnetMetadataFetchWithToken:(NSString *)token;

/// Torrents in the session that belong to no record, i.e. magnet metadata
/// fetches. Tests use it to prove that a fetch leaves nothing behind.
- (NSInteger)temporaryTorrentCount;

- (nullable LTArchiveIdentity *)verifiedArchiveIdentityAtPath:(NSString *)path
                                                    expecting:(LTArchiveIdentity *)identity
                                                        error:(NSError * _Nullable * _Nullable)error;

/// The exact service filename chosen by libtorrent for this verified archive.
- (nullable NSString *)partfileNameAtPath:(NSString *)path
                                 expecting:(LTArchiveIdentity *)identity
                                     error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(partfileName(atPath:expecting:));

- (nullable NSArray<LTPreparedFile *> *)inspectTorrentContentsAtPath:(NSString *)torrentFilePath
                                                               error:(NSError * _Nullable * _Nullable)error;
- (nullable NSArray<LTPreparedFile *> *)inspectTorrentContentsAtPath:(NSString *)torrentFilePath
                                                     archiveIdentity:(nullable LTArchiveIdentity *)archiveIdentity
                                                               error:(NSError * _Nullable * _Nullable)error;

- (nullable LTAddedTorrent *)addTorrentWithSourceKind:(NSString *)sourceKind
                                      draftIdentifier:(NSString *)draftIdentifier
                                    suggestedSavePath:(NSString *)suggestedSavePath
                                     stopAfterDownload:(BOOL)stopAfterDownload
                                    sequentialDownload:(BOOL)sequentialDownload
                                    selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                       recordIdentifier:(NSString *)recordIdentifier
                                      attemptIdentifier:(NSString *)attemptIdentifier
                                                  error:(NSError * _Nullable * _Nullable)error;

- (nullable LTAddedTorrent *)addTorrentWithSourceKind:(NSString *)sourceKind
                                      draftIdentifier:(NSString *)draftIdentifier
                                    suggestedSavePath:(NSString *)suggestedSavePath
                                     stopAfterDownload:(BOOL)stopAfterDownload
                                    sequentialDownload:(BOOL)sequentialDownload
                                    selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                       recordIdentifier:(NSString *)recordIdentifier
                                      attemptIdentifier:(NSString *)attemptIdentifier
                                            firstFolder:(nullable LTFirstFolder *)firstFolder
                                                  error:(NSError * _Nullable * _Nullable)error;

- (BOOL)exportPreparedTorrentWithDraftIdentifier:(NSString *)draftIdentifier
                                 destinationPath:(NSString *)destinationPath
                                           error:(NSError * _Nullable * _Nullable)error;

/// Drops the metadata of a draft that was closed or finished adding.
/// Unknown identifiers are ignored.
- (void)releasePreparedDraftWithIdentifier:(NSString *)draftIdentifier;

/// Drafts whose metadata is still held. Tests use it to prove release.
- (NSInteger)preparedDraftCount;

- (nullable LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                                suggestedSavePath:(NSString *)suggestedSavePath
                                                 stopAfterDownload:(BOOL)stopAfterDownload
                                                sequentialDownload:(BOOL)sequentialDownload
                                                selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                                   recordIdentifier:(NSString *)recordIdentifier
                                                        shouldStart:(BOOL)shouldStart
                                                              error:(NSError * _Nullable * _Nullable)error;

/// A new download attempt can ignore checkpoints belonging to its predecessor.
- (nullable LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                                suggestedSavePath:(NSString *)suggestedSavePath
                                                 stopAfterDownload:(BOOL)stopAfterDownload
                                                sequentialDownload:(BOOL)sequentialDownload
                                                selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                                   recordIdentifier:(NSString *)recordIdentifier
                                                        shouldStart:(BOOL)shouldStart
                                                     usesResumeData:(BOOL)usesResumeData
                                                 probeDownloadLimit:(int)probeDownloadLimit
                                                              error:(NSError * _Nullable * _Nullable)error;

/// Holds a previously complete selection at the end of libtorrent's file check.
- (nullable LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                                suggestedSavePath:(NSString *)suggestedSavePath
                                                 stopAfterDownload:(BOOL)stopAfterDownload
                                                sequentialDownload:(BOOL)sequentialDownload
                                                selectedFileIndices:(NSArray<NSNumber *> *)selectedFileIndices
                                                   recordIdentifier:(NSString *)recordIdentifier
                                                        shouldStart:(BOOL)shouldStart
                                                     usesResumeData:(BOOL)usesResumeData
                                                 probeDownloadLimit:(int)probeDownloadLimit
                                           expectsCompletedSelection:(BOOL)expectsCompletedSelection
                                                              error:(NSError * _Nullable * _Nullable)error;

- (nullable LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                                  archiveIdentity:(nullable LTArchiveIdentity *)archiveIdentity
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
                                                              error:(NSError * _Nullable * _Nullable)error;

- (nullable LTTorrentSnapshot *)restoreTorrentWithTorrentFilePath:(NSString *)torrentFilePath
                                                  archiveIdentity:(nullable LTArchiveIdentity *)archiveIdentity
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
                                                        firstFolder:(nullable LTFirstFolder *)firstFolder
                                                              error:(NSError * _Nullable * _Nullable)error;

/// Returns the current snapshot, applying auto-stop if completion raced the change.
- (nullable LTTorrentSnapshot *)setStopAfterDownload:(BOOL)enabled
                                     forIdentifier:(NSString *)recordIdentifier;

- (BOOL)setProbeDownloadLimit:(int)bytesPerSecond
                forIdentifier:(NSString *)recordIdentifier
                        error:(NSError * _Nullable * _Nullable)error;

/// Join an automatic or earlier pause of this attachment. The actor waits
/// for the receipt separately, without blocking other session commands.
- (BOOL)requestPauseWithIdentifier:(NSString *)recordIdentifier
                             error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(requestPause(withIdentifier:));
- (BOOL)hasPendingPauseForIdentifier:(NSString *)recordIdentifier
    NS_SWIFT_NAME(hasPendingPause(forIdentifier:));
- (BOOL)isPauseConfirmedForIdentifier:(NSString *)recordIdentifier
    NS_SWIFT_NAME(isPauseConfirmed(forIdentifier:));
- (BOOL)canResumePausedTorrentWithIdentifier:(NSString *)recordIdentifier
                                   savePath:(NSString *)savePath
                  expectsCompletedSelection:(BOOL)expectsCompletedSelection
    NS_SWIFT_NAME(canResumePausedTorrent(withIdentifier:savePath:expectsCompletedSelection:));

/// Request an asynchronous save after the final observation. A failed save
/// remains eligible for one of the actor's ordinary shutdown batches.
- (void)requestPausedCheckpointWithIdentifier:(NSString *)recordIdentifier
    NS_SWIFT_NAME(requestPausedCheckpoint(withIdentifier:));
- (NSArray<NSString *> *)pendingPausedCheckpointIdentifiers
    NS_SWIFT_NAME(pendingPausedCheckpointIdentifiers());

- (BOOL)startTorrentWithIdentifier:(NSString *)recordIdentifier
                             error:(NSError * _Nullable * _Nullable)error;

- (BOOL)forceRecheckTorrentWithIdentifier:(NSString *)recordIdentifier
                                    error:(NSError * _Nullable * _Nullable)error;

- (nullable NSArray<LTResumeCheckpoint *> *)checkpointTorrentsWithIdentifiers:(NSArray<NSString *> *)recordIdentifiers
                                                                        error:(NSError * _Nullable * _Nullable)error;

/// Saves fast-resume data and detaches the torrent from the session. Files
/// stay on disk: payload deletion belongs to `TorrentPayloadDeletionService`,
/// never to libtorrent.
- (BOOL)removeTorrentWithIdentifier:(NSString *)recordIdentifier
                              error:(NSError * _Nullable * _Nullable)error;

/// Submit without waiting for a fast-resume checkpoint after list commit.
- (BOOL)detachPayloadWriterWithIdentifier:(NSString *)recordIdentifier
                                   error:(NSError * _Nullable * _Nullable)error;

/// Final removal only. A rejected request leaves the live writer attached.
- (BOOL)detachPayloadWriterWithIdentifier:(NSString *)recordIdentifier
                         deletingPartfile:(NSString *)name
                                 savePath:(NSString *)savePath
                                  request:(NSUUID *)request
                                    error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(detachPayloadWriter(withIdentifier:deletingPartfile:savePath:request:));

/// Register a previously started, detached download solely for partfile removal.
- (BOOL)removeColdPartfileWithIdentifier:(NSString *)recordIdentifier
                          torrentFilePath:(NSString *)path
                          archiveIdentity:(LTArchiveIdentity *)identity
                             partfileName:(NSString *)name
                                 savePath:(NSString *)savePath
                                  request:(NSUUID *)request
                                    error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(removeColdPartfile(withIdentifier:torrentFilePath:archiveIdentity:partfileName:savePath:request:));

/// Consume a deletion result once. nil means no receipt. Closing a writer
/// is tracked independently, including after the caller stops waiting.
- (nullable NSNumber *)takePartfileResultForRequest:(NSUUID *)request
    NS_SWIFT_NAME(takePartfileResult(for:));
- (void)forgetPartfileRequest:(NSUUID *)request NS_SWIFT_NAME(forgetPartfileRequest(_:));

/// Drains alerts and returns active writers and those still awaiting
/// their own removal receipt or the expiry of their native handle.
/// nil means that the session can no longer provide evidence.
- (nullable NSArray<NSString *> *)unresolvedPayloadWriterIdentifiers;

/// Record identifiers whose detached handle is still alive inside this session.
- (NSArray<NSString *> *)closingTorrentIdentifiers;

- (nullable NSArray<LTTorrentSnapshot *> *)fetchActiveSnapshots:(NSError * _Nullable * _Nullable)error;

- (nullable NSArray<LTTorrentSnapshot *> *)reconcileTorrentIdentifiers:(NSArray<NSString *> *)recordIdentifiers
                                                                 error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
