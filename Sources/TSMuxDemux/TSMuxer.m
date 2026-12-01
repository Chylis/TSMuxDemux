//
//  TSMuxer.m
//  TSMuxDemux
//
//  Created by Magnus G Eriksson on 2021-04-01.
//  Copyright © 2021 Magnus Makes Software. All rights reserved.
//

#import "TSMuxer.h"
#import "TSElementaryStream.h"
#import "TSAccessUnit.h"
#import "TSPacket.h"
#import "Table/TSProgramAssociationTable.h"
#import "Table/TSProgramMapTable.h"
#import "TSLog.h"

#pragma mark - TSMuxerSettings

#define STATS_LOG_INTERVAL_MS 10000

@implementation TSMuxerSettings

-(instancetype _Nonnull)initWithPresentationDelayMs:(NSUInteger)presentationDelayMs
{
    self = [super init];
    if (self) {
        _presentationDelayMs = presentationDelayMs;
    }
    return self;
}

-(instancetype)copyWithZone:(NSZone *)zone
{
    TSMuxerSettings *copy = [[[self class] allocWithZone:zone] initWithPresentationDelayMs:self.presentationDelayMs];
    copy.pmtPid = self.pmtPid;
    copy.pcrPid = self.pcrPid;
    copy.videoPid = self.videoPid;
    copy.audioPid = self.audioPid;
    copy.psiIntervalMs = self.psiIntervalMs;
    copy.pcrIntervalMs = self.pcrIntervalMs;
    copy.targetBitrateKbps = self.targetBitrateKbps;
    copy.maxNumQueuedAccessUnits = self.maxNumQueuedAccessUnits;
    return copy;
}

@end

#pragma mark - TSMuxer

/// The number of the (one and only) program carried in this ts-stream.
/// Will be present in the PAT.
/// Will have an associated PMT (see PID_PROGRAM1_PMT) and PCR (PID_PROGRAM1_PCR).
/// All elementary streams belong to this program.
/// Note: Program number 0 is reserved for the PID of the Network Information Table
#define PROGRAM_NUMBER 1

static const uint64_t kNeverSent = UINT64_MAX;


/// PCR state.
/// Value: transport-time-driven (virtual in CBR, wall-clock in VBR).
///        Per ISO 13818-1 §2.4.2.1, the PCR represents the STC at byte-arrival at the decoder,
///        which in a CBR stream is determined by byte position, not the encoder wall clock.
/// Interval: transport-time-driven per ISO 13818-1.
typedef struct {
    /// PID carrying the PCR for program 1.
    uint16_t pid;
    /// Time when the last PCR was emitted. kNeverSent = not yet emitted.
    uint64_t lastEmissionTimeNanos;
    /// Time when the first AU was processed — the PCR=0 anchor point. 0 = not yet set.
    uint64_t pcrAnchorNanos;
    /// CC of the last emitted packet on this PID. Updated by emitPacket:.
    uint8_t lastEmittedCc;
    /// The next PCR starts a new time base (after a pause, see resumeAfterPause): it is due at
    /// once and its packet carries the discontinuity indicator.
    BOOL discontinuityPending;
} TSPcrState;

/// A packetized TS packet with metadata extracted at creation time,
/// so consumers don't need to parse the raw bytes.
@interface TSPacketizedPacket : NSObject
@property(nonatomic, readonly, nonnull) NSData *data;
@property(nonatomic, readonly) uint16_t pid;
@property(nonatomic, readonly) uint8_t cc;
+(instancetype _Nonnull)packetWithData:(NSData * _Nonnull)data pid:(uint16_t)pid cc:(uint8_t)cc;
@end

@implementation TSPacketizedPacket
+(instancetype)packetWithData:(NSData *)data pid:(uint16_t)pid cc:(uint8_t)cc {
    TSPacketizedPacket *p = [[TSPacketizedPacket alloc] init];
    p->_data = data;
    p->_pid = pid;
    p->_cc = cc;
    return p;
}
@end

@interface TSMuxer() {
    TSPcrState _pcr;
    BOOL _started;
    /// Subtracted from all DTS/PTS, set when the first access unit is muxed (PCR 0). Without a
    /// presentation delay: that access unit's DTS (or PTS), so timestamps start from zero with the
    /// PCR. With one: the wall-clock time the delay before PCR 0 (see ptsAnchorForFirstTimestamp:).
    CMTime _ptsAnchor;
}

@property(nonatomic, readonly, nonnull) TSProgramAssociationTable *pat;
@property(nonatomic, readonly, nonnull) TSElementaryStream *patTrack;

@property(nonatomic, readonly, nonnull) TSElementaryStream *pmtTrack;
@property(nonatomic, readonly, nonnull) NSMutableArray<TSAccessUnit*> *accessUnits;

@property(nonatomic) uint8_t versionNumber;
@property(nonatomic, readonly, nonnull) NSSet<TSElementaryStream*> *elementaryStreams;

/// Transport time when the program specific information was last sent.
/// Shared by PAT and PMT since this is a single-program muxer — they're always emitted as a pair.
@property(nonatomic) uint64_t psiSendTimeNanos;

/// CBR state
@property(nonatomic) uint64_t numTsPacketsEmitted;
@property(nonatomic) uint64_t startTimeWallClockNanos;
/// Wall-clock time the pacer skipped at resumes (resumeAfterPause): the pauses, which are not
/// padded with null packets. Transport time still counts them, so the PCR keeps pace with the
/// wall clock (and with timestamps taken from it).
@property(nonatomic) uint64_t cbrSkippedNanos;

/// TS packets waiting to be paced out at the CBR rate. Contains packets from at most
/// one AU at a time (single PID) — fully drained before the next AU is packetized.
@property(nonatomic, readonly, nonnull) NSMutableArray<TSPacketizedPacket*> *pendingTsPackets;

/// PIDs that need their next emitted packet to carry the discontinuity flag.
@property(nonatomic, readonly, nonnull) NSMutableSet<NSNumber*> *discontinuousPids;

/// Stats. Reset by maybeLogStats every STATS_LOG_INTERVAL_MS, so all are per-period unless noted.
/// When the last stats line was logged. Not reset.
@property(nonatomic) uint64_t statsLastLogTimeMs;
/// How many TS packets went out on the wire, null stuffing included.
@property(nonatomic) uint64_t statsTsPacketCount;
/// How many of those were nulls, i.e. CBR padding emitted because there was nothing to send.
@property(nonatomic) uint64_t statsNullPacketCount;
/// How many access units were handed to the muxer.
@property(nonatomic) uint64_t statsAccessUnitCount;
/// How many of those were thrown away because the queue was full.
@property(nonatomic) uint64_t statsDroppedAccessUnitCount;
/// How deep the queue got at its worst, in access units.
@property(nonatomic) NSUInteger statsPeakQueueDepth;
/// How many access units were turned into TS packets.
@property(nonatomic) uint64_t statsPacketizedAccessUnitCount;
/// How much video arrived, in bytes — logged as a rate, to compare against targetBitrateKbps.
@property(nonatomic) uint64_t statsVideoBytes;
/// How much audio arrived, in bytes — same, as a rate.
@property(nonatomic) uint64_t statsAudioBytes;
/// Bytes arriving on any other PID, so the split accounts for everything enqueued.
@property(nonatomic) uint64_t statsOtherBytes;
/// The largest single access unit seen — spots keyframe spikes that stall CBR pacing.
@property(nonatomic) NSUInteger statsMaxAccessUnitBytes;
/// Which stream that largest access unit came from.
@property(nonatomic) uint16_t statsMaxAccessUnitPid;

@end

@implementation TSMuxer

@synthesize settings = _settings;

/// The longest presentation delay: a PTS leads the PCR by up to the delay, and the T-STD lets data
/// stay in its buffers for at most a second (ISO/IEC 13818-1 §2.4.2.6).
static const NSUInteger kTSMuxerMaxPresentationDelayMs = 1000;

+(void)validateSettings:(TSMuxerSettings *)settings
{
    if ([TSPidUtil isCustomPidInvalid:settings.pmtPid]) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"PMT PID is reserved/out of valid range"];
    }
    if ([TSPidUtil isCustomPidInvalid:settings.pcrPid]) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"PCR PID is reserved/out of valid range"];
    }
    if ([TSPidUtil isCustomPidInvalid:settings.videoPid]) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"Video PID is reserved/out of valid range"];
    }
    if ([TSPidUtil isCustomPidInvalid:settings.audioPid]) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"Audio PID is reserved/out of valid range"];
    }
    if (settings.pmtPid == settings.pcrPid) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"PMT PID and PCR PID must not be the same"];
    }
    if (settings.audioPid == settings.videoPid) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"Audio PID and Video PID must not be the same"];
    }
    if (settings.audioPid == settings.pmtPid || settings.videoPid == settings.pmtPid) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"Audio/Video PIDs must not be the same as PMT PID"];
    }
    if (settings.psiIntervalMs == 0) {
        [NSException raise:@"TSMuxerInvalidSettingsException" format:@"PSI interval must be > 0"];
    }
    if (settings.pcrIntervalMs == 0) {
        [NSException raise:@"TSMuxerInvalidSettingsException" format:@"PCR interval must be > 0"];
    }
    if (settings.presentationDelayMs > kTSMuxerMaxPresentationDelayMs) {
        [NSException raise:@"TSMuxerInvalidSettingsException" format:@"Presentation delay must be <= %lu ms",
         (unsigned long)kTSMuxerMaxPresentationDelayMs];
    }
}

-(instancetype _Nonnull)initWithSettings:(TSMuxerSettings * _Nonnull)settings
                          wallClockNanos:(uint64_t (^ _Nonnull)(void))wallClockNanos
                                delegate:(id<TSMuxerDelegate> _Nullable)delegate
{
    self = [super init];
    if (self) {
        self.settings = settings;
        self.delegate = delegate;
        self.psiSendTimeNanos = kNeverSent;
        
        const uint8_t streamTypeNotApplicable = 0;
        _pat = [[TSProgramAssociationTable alloc] initWithTransportStreamId:0
                                                                 programmes:@{ @(PROGRAM_NUMBER): @(_settings.pmtPid)}];
        _patTrack = [[TSElementaryStream alloc] initWithPid:PID_PAT
                                                 streamType:streamTypeNotApplicable
                                                descriptors:nil];
        
        _pmtTrack = [[TSElementaryStream alloc] initWithPid:settings.pmtPid
                                                 streamType:streamTypeNotApplicable
                                                descriptors:nil];
        
        _pcr = (TSPcrState){ .pid = _settings.pcrPid, .lastEmissionTimeNanos = kNeverSent };
        _ptsAnchor = kCMTimeInvalid;
        _versionNumber = 0;
        _elementaryStreams = [NSSet set];
        _accessUnits = [NSMutableArray array];
        _pendingTsPackets = [NSMutableArray array];
        _discontinuousPids = [NSMutableSet set];
        _wallClockNanos = [wallClockNanos copy];
    }
    
    return self;
}

-(TSMuxerSettings*)settings
{
    return [_settings copy];
}

-(void)setSettings:(TSMuxerSettings * _Nonnull)settings
{
    [TSMuxer validateSettings:settings];
    _settings = [settings copy];
}

-(void)setVersionNumber:(uint8_t)versionNumber
{
    _versionNumber = versionNumber % 32; // Version number is a 5 bit field. 2^5 = 32.
}

-(void)addElementaryStream:(TSElementaryStream* _Nonnull)es
{
    const BOOL alreadyExists = [self elementaryStreamWithPid:es.pid] != nil;
    if (!alreadyExists) {
        _elementaryStreams = [self.elementaryStreams setByAddingObject:es];
        [self setVersionNumber:self.versionNumber + 1];
    }
}

-(TSElementaryStream* _Nullable)elementaryStreamWithPid:(uint16_t)pid
{
    for (TSElementaryStream *es in self.elementaryStreams) {
        if (es.pid == pid) return es;
    }
    return nil;
}

-(void)enqueueAccessUnit:(TSAccessUnit *)accessUnit
{
    if ([TSPidUtil isCustomPidInvalid:accessUnit.pid] || accessUnit.pid == _settings.pmtPid) {
        [NSException raise:@"TSMuxerInvalidPidException" format:@"Pid is reserved/occupied/out of valid range"];
    }
    
    TSElementaryStream *track = [self elementaryStreamWithPid:accessUnit.pid];
    if (!track) {
        track = [[TSElementaryStream alloc] initWithPid:accessUnit.pid
                                             streamType:accessUnit.streamType
                                            descriptors:accessUnit.descriptors];
        [self addElementaryStream:track];
    }
    
    // Drop oldest access unit during backpressure to make room
    if (_settings.maxNumQueuedAccessUnits > 0 && self.accessUnits.count >= _settings.maxNumQueuedAccessUnits) {
        TSAccessUnit *dropped = self.accessUnits[0];
        [self.accessUnits removeObjectAtIndex:0];
        [self.discontinuousPids addObject:@(dropped.pid)];
        self.statsDroppedAccessUnitCount++;
        TSLogWarn(@"Queue overflow: dropped oldest access unit (PID: %u, maxNumQueuedAccessUnits: %lu)",
                  dropped.pid, (unsigned long)_settings.maxNumQueuedAccessUnits);
    }
    
    // Insert in DTS order (PTS fallback) for correct cross-stream interleaving.
    // Scan from the end since AUs typically arrive in near-order.
    CMTime auTime = CMTIME_IS_VALID(accessUnit.dts) ? accessUnit.dts : accessUnit.pts;
    NSUInteger insertIndex = self.accessUnits.count;
    if (CMTIME_IS_VALID(auTime)) {
        while (insertIndex > 0) {
            TSAccessUnit *existing = self.accessUnits[insertIndex - 1];
            CMTime existingTime = CMTIME_IS_VALID(existing.dts) ? existing.dts : existing.pts;
            if (!CMTIME_IS_VALID(existingTime) || CMTimeCompare(existingTime, auTime) <= 0) {
                break;
            }
            insertIndex--;
        }
    }
    [self.accessUnits insertObject:accessUnit atIndex:insertIndex];
    self.statsAccessUnitCount++;
    self.statsPeakQueueDepth = MAX(self.statsPeakQueueDepth, self.accessUnits.count);

    const NSUInteger auBytes = accessUnit.compressedData.length;
    if (accessUnit.pid == _settings.videoPid) {
        self.statsVideoBytes += auBytes;
    } else if (accessUnit.pid == _settings.audioPid) {
        self.statsAudioBytes += auBytes;
    } else {
        self.statsOtherBytes += auBytes;
    }
    if (auBytes > self.statsMaxAccessUnitBytes) {
        self.statsMaxAccessUnitBytes = auBytes;
        self.statsMaxAccessUnitPid = accessUnit.pid;
    }
}

-(void)tick
{
    _started = YES;
    if (_settings.targetBitrateKbps > 0) {
        [self doMuxCBR];
    } else {
        [self doMuxVBR];
    }
    
    [self maybeLogStats];
}

-(void)resumeAfterPause
{
    const BOOL isCBR = _settings.targetBitrateKbps > 0;
    // The first start keeps queued units. A later resume drops them even before the first PCR.
    if (!_started) {
        _started = YES;
        return;
    }

    // What is still waiting was captured before the pause; sent after it, it would be a pause
    // late. Drop it, and flag the PIDs it was on (an access unit cut short leaves a gap in the
    // continuity counter). On the PCR PID the PCR's own discontinuity indicator covers it: that
    // PID's continuity counter resumes from the last packetized one.
    if (self.pendingTsPackets.count > 0) {
        TSPacketizedPacket *last = self.pendingTsPackets.lastObject;
        if (last.pid == _pcr.pid) {
            _pcr.lastEmittedCc = last.cc;
        } else {
            [self.discontinuousPids addObject:@(last.pid)];
        }
        [self.pendingTsPackets removeAllObjects];
    }
    for (TSAccessUnit *au in self.accessUnits) {
        if (au.pid != _pcr.pid) {
            [self.discontinuousPids addObject:@(au.pid)];
        }
    }
    [self.accessUnits removeAllObjects];

    if (isCBR && self.startTimeWallClockNanos != 0) {
        // Re-anchor the pacer: what it owes for the pause is skipped, not sent as null packets.
        const uint64_t nowNanos = self.wallClockNanos();
        const uint64_t pacedNanos = nowNanos - self.startTimeWallClockNanos - self.cbrSkippedNanos;
        const uint64_t sentNanos = [self cbrNanosOfPacketsEmitted];
        if (pacedNanos > sentNanos) {
            self.cbrSkippedNanos += pacedNanos - sentNanos;
        }
    }

    // Transport time jumped by the pause: the next PCR starts a new time base.
    if (_pcr.lastEmissionTimeNanos != kNeverSent) {
        _pcr.discontinuityPending = YES;
    }
}

#pragma mark - Stats

-(void)maybeLogStats
{
    const uint64_t nowMs = self.wallClockNanos() / 1000000;
    if (self.statsLastLogTimeMs == 0) {
        self.statsLastLogTimeMs = nowMs;
        return;
    }
    
    const uint64_t elapsedMs = nowMs - self.statsLastLogTimeMs;
    if (elapsedMs < STATS_LOG_INTERVAL_MS) return;
    
    const double elapsedSeconds = elapsedMs / 1e3;
    const double actualBitrateKbps = (self.statsTsPacketCount * TS_PACKET_SIZE_188 * 8.0) / elapsedSeconds / 1e3;
    const BOOL isCBR = _settings.targetBitrateKbps > 0;
    const double nullPct = self.statsTsPacketCount > 0
        ? (double)self.statsNullPacketCount * 100.0 / self.statsTsPacketCount
        : 0.0;

    uint64_t queuedBytes = 0;
    for (TSAccessUnit *au in self.accessUnits) {
        queuedBytes += au.compressedData.length;
    }

    TSLogInfo(@"mode=%s targetKbps=%lu actualKbps=%.0f nullPct=%.1f"
              " | inVideoKbps=%.0f inAudioKbps=%.0f inOtherKbps=%.0f maxAUBytes=%lu maxAUPid=%u"
              " | receivedAUs=%llu droppedAUs=%llu packetizedAUs=%llu pendingAUs=%lu limit=%lu peakAUs=%lu queuedBytes=%llu"
              " | pendingTsPackets=%lu emittedTsPackets=%llu nullTsPackets=%llu (period=%.1fs)",
              isCBR ? "CBR" : "VBR",
              (unsigned long)_settings.targetBitrateKbps,
              actualBitrateKbps,
              nullPct,
              (double)self.statsVideoBytes * 8.0 / elapsedSeconds / 1e3,
              (double)self.statsAudioBytes * 8.0 / elapsedSeconds / 1e3,
              (double)self.statsOtherBytes * 8.0 / elapsedSeconds / 1e3,
              (unsigned long)self.statsMaxAccessUnitBytes,
              self.statsMaxAccessUnitPid,
              self.statsAccessUnitCount,
              self.statsDroppedAccessUnitCount,
              self.statsPacketizedAccessUnitCount,
              (unsigned long)self.accessUnits.count,
              (unsigned long)_settings.maxNumQueuedAccessUnits,
              (unsigned long)self.statsPeakQueueDepth,
              queuedBytes,
              (unsigned long)self.pendingTsPackets.count,
              self.statsTsPacketCount,
              self.statsNullPacketCount,
              elapsedSeconds);

    self.statsLastLogTimeMs = nowMs;
    self.statsTsPacketCount = 0;
    self.statsNullPacketCount = 0;
    self.statsAccessUnitCount = 0;
    self.statsDroppedAccessUnitCount = 0;
    self.statsPacketizedAccessUnitCount = 0;
    self.statsVideoBytes = 0;
    self.statsAudioBytes = 0;
    self.statsOtherBytes = 0;
    self.statsMaxAccessUnitBytes = 0;
    self.statsMaxAccessUnitPid = 0;
    // Reseed from the live depth rather than 0: peak is only sampled on enqueue, so a queue
    // that stays deep but stops receiving would otherwise report peakAUs=0.
    self.statsPeakQueueDepth = self.accessUnits.count;
}

#pragma mark - Shared Helpers


static inline BOOL isIntervalElapsed(uint64_t lastTimeNanos, uint64_t intervalNanos, uint64_t nowNanos)
{
    return lastTimeNanos == kNeverSent || (nowNanos - lastTimeNanos) >= intervalNanos;
}

-(void)packetizePsiTables:(OnTsPacketDataCallback)onTsPacketCb
{
    [TSPacket packetizePayload:[self.pat toTsPacketPayload]
                         track:self.patTrack
                       pcrBase:kNoPcr
                        pcrExt:0
             discontinuityFlag:NO
              randomAccessFlag:NO
                onTsPacketData:onTsPacketCb];

    TSProgramMapTable *pmt = [[TSProgramMapTable alloc] initWithProgramNumber:PROGRAM_NUMBER
                                                                versionNumber:self.versionNumber
                                                                       pcrPid:_pcr.pid
                                                            elementaryStreams:self.elementaryStreams];
    [TSPacket packetizePayload:[pmt toTsPacketPayload]
                         track:self.pmtTrack
                       pcrBase:kNoPcr
                        pcrExt:0
             discontinuityFlag:NO
              randomAccessFlag:NO
                onTsPacketData:onTsPacketCb];
}

-(NSMutableArray<TSPacketizedPacket*>*)packetizeAccessUnit:(TSAccessUnit *)accessUnit
                                                  nowNanos:(uint64_t)nowNanos
{
    self.statsPacketizedAccessUnitCount++;
    if (CMTIME_IS_INVALID(_ptsAnchor)) {
        const CMTime candidate = CMTIME_IS_VALID(accessUnit.dts) ? accessUnit.dts : accessUnit.pts;
        if (CMTIME_IS_VALID(candidate)) {
            _ptsAnchor = [self ptsAnchorForFirstTimestamp:candidate transportNanos:nowNanos];
            _pcr.pcrAnchorNanos = nowNanos;
        }
    }

    NSNumber *pidKey = @(accessUnit.pid);
    BOOL discontinuity = [self.discontinuousPids containsObject:pidKey];
    if (discontinuity) {
        [self.discontinuousPids removeObject:pidKey];
    }

    NSData *pesPacket = [accessUnit toTsPacketPayloadWithEpoch:_ptsAnchor];
    TSElementaryStream *track = [self elementaryStreamWithPid:accessUnit.pid];

    uint64_t pcrBase = kNoPcr;
    uint16_t pcrExt = 0;
    if (accessUnit.pid == _pcr.pid && [self isTimeToSendPcr:nowNanos]) {
        [self calculatePcr:nowNanos base:&pcrBase ext:&pcrExt];
        _pcr.lastEmissionTimeNanos = nowNanos;
        discontinuity = discontinuity || _pcr.discontinuityPending;
        _pcr.discontinuityPending = NO;
    }

    NSMutableArray<TSPacketizedPacket*> *packets = [NSMutableArray array];
    [TSPacket packetizePayload:pesPacket
                         track:track
                       pcrBase:pcrBase
                        pcrExt:pcrExt
             discontinuityFlag:discontinuity
              randomAccessFlag:accessUnit.isRandomAccessPoint
                onTsPacketData:^(NSData *tsPacketData, uint16_t pid, uint8_t cc) {
        [packets addObject:[TSPacketizedPacket packetWithData:tsPacketData pid:pid cc:cc]];
    }];
    return packets;
}


-(BOOL)isTimeToSendPsiTables:(uint64_t)nowNanos
{
    return isIntervalElapsed(self.psiSendTimeNanos, _settings.psiIntervalMs * 1000000ULL, nowNanos);
}

-(void)emitPacket:(TSPacketizedPacket *)packet
{
    self.numTsPacketsEmitted++;
    self.statsTsPacketCount++;
    if (packet.pid == _pcr.pid) {
        _pcr.lastEmittedCc = packet.cc;
    }
    [self.delegate muxer:self didMuxTSPacketData:packet.data];
}

#pragma mark - VBR
// enqueueAccessUnit: → accessUnits; tick → packetize → delegate (immediate, no pacing)

-(void)doMuxVBR
{
    do {
        const uint64_t nowNanos = self.wallClockNanos();
        
        if ([self isTimeToSendPsiTables:nowNanos]) {
            [self packetizePsiTables:^(NSData *tsPacketData, uint16_t pid, uint8_t cc) {
                [self emitPacket:[TSPacketizedPacket packetWithData:tsPacketData pid:pid cc:cc]];
            }];
            self.psiSendTimeNanos = nowNanos;
        }

        if (self.accessUnits.count) {
            TSAccessUnit *au = self.accessUnits[0];
            [self.accessUnits removeObjectAtIndex:0];
            // After a resume, the PCR that starts the new time base goes before any PES stamped in
            // it (ISO 13818-1 §2.4.3.5), as in CBR. An access unit on the PCR PID carries it inline.
            if (_pcr.discontinuityPending && au.pid != _pcr.pid && [self shouldSendStandalonePcr:nowNanos]) {
                [self emitStandalonePcr:nowNanos];
            }
            for (TSPacketizedPacket *packet in [self packetizeAccessUnit:au nowNanos:nowNanos]) {
                [self emitPacket:packet];
            }
        }

        if ([self shouldSendStandalonePcr:nowNanos]) {
            [self emitStandalonePcr:nowNanos];
        }

    } while (self.accessUnits.count);
}


#pragma mark - CBR
// enqueueAccessUnit: → accessUnits; tick → packetize → pendingTsPackets → paced out one-by-one at targetBitrateKbps.
// PSI and PCR-only packets are emitted directly, not via pendingTsPackets.

/// Returns the number of TS packets that should have been emitted by `nowNanos`
/// to maintain the target CBR. On the very first call (elapsed ≈ 0) this returns 0,
/// so no packets are emitted until wall-clock time has actually passed.
-(uint64_t)expectedPacketCount:(uint64_t)nowNanos
{
    NSAssert(_settings.targetBitrateKbps > 0, @"expectedPacketCount requires CBR mode");
    const double elapsedSeconds = (double)(nowNanos - self.startTimeWallClockNanos - self.cbrSkippedNanos) / 1e9;
    const double targetBytesPerSecond = (double)_settings.targetBitrateKbps * 1e3 / 8.0;
    const double targetPacketsPerSecond = targetBytesPerSecond / (double)TS_PACKET_SIZE_188;
    return (uint64_t)(targetPacketsPerSecond * elapsedSeconds);
}

/// Virtual stream time in nanoseconds, derived from packet count and target bitrate (in CBR, the byte counter is the clock),
/// plus the pauses skipped at resumes. Represents the time a receiver would perceive when reading at the target CBR.
-(uint64_t)cbrNanosElapsed
{
    return [self cbrNanosOfPacketsEmitted] + self.cbrSkippedNanos;
}

/// How long the packets emitted so far take at the target bitrate.
-(uint64_t)cbrNanosOfPacketsEmitted
{
    NSAssert(_settings.targetBitrateKbps > 0, @"cbrNanosOfPacketsEmitted requires CBR mode");
    const double totalBitsEmitted = self.numTsPacketsEmitted * TS_PACKET_SIZE_188 * 8.0;
    const double targetBitsPerSecond = (double)_settings.targetBitrateKbps * 1000.0;
    const double seconds = totalBitsEmitted / targetBitsPerSecond;
    return (uint64_t)(seconds * 1e9);
}

-(void)doMuxCBR
{
    const uint64_t wallClockTimeNs = self.wallClockNanos();
    if (self.startTimeWallClockNanos == 0) {
        self.startTimeWallClockNanos = wallClockTimeNs;
    }
    const uint64_t expectedNumTsPacketsEmitted = [self expectedPacketCount:wallClockTimeNs];
    
    // Paced output loop.
    // Each iteration emits one packet, except:
    // - PSI: emits 2 packets (PAT + PMT)
    // - packetizeAccessUnit: emits zero packets (enqueues into pendingTsPackets for subsequent iterations).
    while (self.numTsPacketsEmitted < expectedNumTsPacketsEmitted) {
        const uint64_t nowNanos = [self cbrNanosElapsed];
        
        if ([self isTimeToSendPsiTables:nowNanos]) {
            [self packetizePsiTables:^(NSData *tsPacketData, uint16_t pid, uint8_t cc) {
                [self emitPacket:[TSPacketizedPacket packetWithData:tsPacketData pid:pid cc:cc]];
            }];
            self.psiSendTimeNanos = nowNanos;
            continue;
        }

        if ([self shouldSendStandalonePcr:nowNanos]) {
            [self emitStandalonePcr:nowNanos];
            continue;
        }

        if (self.pendingTsPackets.count > 0) {
            TSPacketizedPacket *packet = self.pendingTsPackets[0];
            [self.pendingTsPackets removeObjectAtIndex:0];
            [self emitPacket:packet];
        } else if (self.accessUnits.count > 0) {
            // Packetize the next AU into pending TS packets (on demand, to limit memory) for subsequent iterations.
            TSAccessUnit *au = self.accessUnits[0];
            [self.accessUnits removeObjectAtIndex:0];
            _pendingTsPackets = [self packetizeAccessUnit:au nowNanos:nowNanos];
        } else {
            // No content available — null stuff to maintain CBR
            self.statsNullPacketCount++;
            [self emitPacket:[TSPacketizedPacket packetWithData:[TSPacket nullPacketData] pid:PID_NULL_PACKET cc:0]];
        }
    }
}

#pragma mark - PCR

/// The wall-clock time of a transport time: in VBR they are the same; in CBR transport time is
/// virtual (the bytes sent at the target rate, plus the pauses skipped), counted from the first tick.
-(uint64_t)wallClockNanosOfTransportTime:(uint64_t)transportNanos
{
    return _settings.targetBitrateKbps > 0 ? self.startTimeWallClockNanos + transportNanos : transportNanos;
}

/// How far ahead of the wall clock, read when it is muxed, a first access unit's timestamp may be
/// before it is taken for a stamp on another clock. A stamp on the muxer's own clock is never ahead
/// of it, however long the ticks were starved (in CBR the transport time can trail the wall clock
/// by that long, so the lead itself can be the delay plus more than a second); a stamp on another
/// clock (another epoch) is off by far more. A clock less than this ahead is not told from the
/// muxer's own: it gives a first lead of at most the delay plus this, still far from a wrap (26.5 h).
static const int64_t kForeignClockAheadNanos = 1000000000;

/// The anchor subtracted from every PTS and DTS, given the first access unit's DTS (or PTS) and
/// the transport time it is muxed at, which becomes PCR 0.
/// With a presentation delay, the anchor is the wall-clock time the delay before PCR 0, so that an
/// access unit stamped on the wall clock is presented the delay after its stamp, whatever comes
/// first (audio with a short latency, or video with a long one). It is kept a whole number of
/// 90 kHz ticks from the first timestamp, so frame-grid stamps convert with the same rounding as
/// with the first timestamp as anchor. The first access unit's lead is clamped, with a warning:
/// - one muxed later than the delay after its stamp (or stamped on a clock that is behind) anchors
///   at itself, as without a delay, rather than give a PTS behind the PCR;
/// - one stamped more than kForeignClockAheadNanos ahead of the wall clock read now (on another
///   clock) leads by the delay, rather than by the delay plus the clock's offset, which could wrap.
/// The test for another clock is against the wall clock, not the transport time: in CBR the
/// transport time trails the wall clock by up to the time since the last tick, and a first unit
/// that seems ahead only by that (the pacer's lag, even of more than a second) is not clamped:
/// clamping it would take the lag off every later access unit's lead.
-(CMTime)ptsAnchorForFirstTimestamp:(CMTime)first transportNanos:(uint64_t)transportNanos
{
    if (_settings.presentationDelayMs == 0) {
        return first;
    }
    const int64_t wallNanos = (int64_t)[self wallClockNanosOfTransportTime:transportNanos];
    const int64_t firstNanos = CMTimeConvertScale(first, 1000000000, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value;
    const int64_t latencyNanos = wallNanos - firstNanos;
    const int64_t delayNanos = (int64_t)_settings.presentationDelayMs * 1000000;
    int64_t leadNanos = delayNanos - latencyNanos;
    const int64_t aheadOfNowNanos = firstNanos - (int64_t)self.wallClockNanos();
    if (leadNanos < 0) {
        TSLogWarn(@"The first access unit was muxed %lld ms after its timestamp, later than the presentation delay"
                  " (%lu ms), or it is stamped on another clock: timestamps are anchored at it",
                  latencyNanos / 1000000, (unsigned long)_settings.presentationDelayMs);
        leadNanos = 0;
    } else if (aheadOfNowNanos > kForeignClockAheadNanos) {
        TSLogWarn(@"The first access unit's timestamp is %lld ms ahead of the wall clock, so it is stamped on another"
                  " clock: it leads PCR 0 by the presentation delay (%lu ms)",
                  aheadOfNowNanos / 1000000, (unsigned long)_settings.presentationDelayMs);
        leadNanos = delayNanos;
    }
    const int64_t leadTicks = (leadNanos * 9 + 50000) / 100000; // nanoseconds to 90 kHz, rounded
    return CMTimeSubtract(first, CMTimeMake(leadTicks, 90000));
}

/// Whether a standalone PCR should be emitted now.
/// Checks both timing (PCR interval elapsed) and readiness (payload must have been emitted on shared PIDs).
/// CC is always _pcr.lastEmittedCc (zero-initialized for dedicated PIDs, updated by emitPacket: for shared PIDs).
-(BOOL)shouldSendStandalonePcr:(uint64_t)nowNanos
{
    if (![self isTimeToSendPcr:nowNanos]) {
        return NO;
    }
    const BOOL isSharedPid = (_pcr.pid == _settings.videoPid || _pcr.pid == _settings.audioPid);
    if (isSharedPid && _pcr.lastEmissionTimeNanos == kNeverSent) {
        // PCR PID is shared with a payload stream but no AU has arrived on it yet.
        // Defer — the first AU on this PID will piggyback inline PCR.
        return NO;
    }
    return YES;
}

/// Whether the PCR interval has elapsed and a PCR should be emitted.
/// Deferred until the PCR anchor (pcr time when first AU was processed) is established,
/// so that PCR=0 aligns with the timestamps' anchor in the output stream.
-(BOOL)isTimeToSendPcr:(uint64_t)nowNanos
{
    if (_pcr.pcrAnchorNanos == 0) return NO;
    if (_pcr.discontinuityPending) return YES;
    return isIntervalElapsed(_pcr.lastEmissionTimeNanos, _settings.pcrIntervalMs * 1000000ULL, nowNanos);
}

-(void)emitStandalonePcr:(uint64_t)nowNanos
{
    uint64_t pcrBase;
    uint16_t pcrExt;
    [self calculatePcr:nowNanos base:&pcrBase ext:&pcrExt];

    const uint8_t cc = _pcr.lastEmittedCc;
    NSData *data = [TSPacket pcrPacketDataWithPid:_pcr.pid
                                continuityCounter:cc
                                          pcrBase:pcrBase
                                           pcrExt:pcrExt
                                discontinuityFlag:_pcr.discontinuityPending];
    _pcr.discontinuityPending = NO;
    _pcr.lastEmissionTimeNanos = nowNanos;
    [self emitPacket:[TSPacketizedPacket packetWithData:data pid:_pcr.pid cc:cc]];
}

/// Computes PCR base (90 kHz, 33-bit) and extension (27 MHz remainder, 0-299)
/// from the transport time elapsed since the PCR epoch.
/// Transport time is virtual (byte-position-derived) in CBR, wall-clock in VBR.
-(void)calculatePcr:(uint64_t)nowNanos
               base:(uint64_t *)outBase
                ext:(uint16_t *)outExt
{
    const uint64_t elapsedNanos = nowNanos - _pcr.pcrAnchorNanos;
    // Convert nanoseconds to 27 MHz ticks: nanos * 27,000,000 / 1,000,000,000 = nanos * 27 / 1000.
    // Overflow safe for streams up to ~21 years.
    const uint64_t pcr27MHz = elapsedNanos * 27 / 1000;
    *outBase = (pcr27MHz / 300) & 0x1FFFFFFFFULL; // which 90 kHz tick (33-bits)
    *outExt  = pcr27MHz % 300;                     // where (0-299) within that tick
}

@end
