//
//  TSMuxerTimelineTests.m
//  TSMuxDemuxTests
//
//  The muxer's timeline: a resume after the caller stopped ticking, and the presentation delay
//  (PTS against PCR). Driven by a mock wall clock, so a pause of a minute takes no time.
//

#import <XCTest/XCTest.h>
@import TSMuxDemux;

#pragma mark - Recording and parsing

@interface TSTimelineRecorder : NSObject <TSMuxerDelegate>
@property(nonatomic, readonly, nonnull) NSMutableArray<NSData*> *packets;
@end

@implementation TSTimelineRecorder
-(instancetype)init
{
    self = [super init];
    if (self) {
        _packets = [NSMutableArray array];
    }
    return self;
}
-(void)muxer:(TSMuxer *)muxer didMuxTSPacketData:(NSData *)tsPacketData
{
    [self.packets addObject:tsPacketData];
}
@end

/// A PCR in the output: the packet it was in, its value (27 MHz) and whether that packet
/// carried the discontinuity indicator.
@interface TSTimelinePcr : NSObject
@property(nonatomic) NSUInteger index;
@property(nonatomic) uint64_t value;
@property(nonatomic) BOOL discontinuity;
@end
@implementation TSTimelinePcr
@end

/// A PES start in the output: its packet, PID and timestamps (90 kHz; DTS -1 when absent).
@interface TSTimelinePes : NSObject
@property(nonatomic) NSUInteger index;
@property(nonatomic) uint16_t pid;
@property(nonatomic) int64_t pts;
@property(nonatomic) int64_t dts;
@end
@implementation TSTimelinePes
@end

@interface TSTimeline : NSObject
@property(nonatomic, readonly) NSMutableArray<TSTimelinePcr*> *pcrs;
@property(nonatomic, readonly) NSMutableArray<TSTimelinePes*> *pes;
/// Continuity-counter gaps on a PID without the discontinuity indicator.
@property(nonatomic) NSUInteger unflaggedContinuityErrors;
@end

@implementation TSTimeline

static int64_t TimelineReadTimestamp(const uint8_t *b)
{
    return ((int64_t)(b[0] & 0x0E) << 29) | ((int64_t)b[1] << 22) | ((int64_t)(b[2] & 0xFE) << 14)
         | ((int64_t)b[3] << 7) | ((int64_t)b[4] >> 1);
}

-(instancetype)initWithPackets:(NSArray<NSData*> *)packets
{
    self = [super init];
    if (!self) return nil;
    _pcrs = [NSMutableArray array];
    _pes = [NSMutableArray array];
    int lastCc[8192];
    for (int i = 0; i < 8192; i++) lastCc[i] = -1;
    for (NSUInteger index = 0; index < packets.count; index++) {
        const uint8_t *p = packets[index].bytes;
        const uint16_t pid = (uint16_t)(((p[1] & 0x1F) << 8) | p[2]);
        if (pid == 0x1FFF) continue;
        const BOOL pusi = (p[1] & 0x40) != 0;
        const uint8_t afc = (p[3] >> 4) & 0x3;
        const uint8_t cc = p[3] & 0x0F;
        NSUInteger payload = 4;
        BOOL discontinuity = NO;
        if (afc & 0x2) {
            const uint8_t afLength = p[4];
            if (afLength > 0) {
                const uint8_t flags = p[5];
                discontinuity = (flags & 0x80) != 0;
                if (flags & 0x10) {
                    const uint64_t base = ((uint64_t)p[6] << 25) | ((uint64_t)p[7] << 17) | ((uint64_t)p[8] << 9)
                                        | ((uint64_t)p[9] << 1) | (p[10] >> 7);
                    const uint64_t ext = ((uint64_t)(p[10] & 0x01) << 8) | p[11];
                    TSTimelinePcr *pcr = [[TSTimelinePcr alloc] init];
                    pcr.index = index;
                    pcr.value = base * 300 + ext;
                    pcr.discontinuity = discontinuity;
                    [_pcrs addObject:pcr];
                }
            }
            payload = 5 + afLength;
        }
        // An adaptation-only packet repeats the previous counter; a payload packet increments it.
        const int expected = (afc & 0x1) ? ((lastCc[pid] + 1) & 0xF) : lastCc[pid];
        if (lastCc[pid] >= 0 && cc != expected && !discontinuity) {
            _unflaggedContinuityErrors++;
        }
        lastCc[pid] = cc;
        if (!(afc & 0x1) || !pusi || payload + 19 > 188) continue;
        const uint8_t *pl = p + payload;
        if (pl[0] != 0 || pl[1] != 0 || pl[2] != 1 || pl[3] < 0xC0) continue; // PES of audio/video
        const uint8_t ptsDts = pl[7] >> 6;
        if (!(ptsDts & 0x2)) continue;
        TSTimelinePes *pes = [[TSTimelinePes alloc] init];
        pes.index = index;
        pes.pid = pid;
        pes.pts = TimelineReadTimestamp(pl + 9);
        pes.dts = ptsDts == 0x3 ? TimelineReadTimestamp(pl + 14) : -1;
        [_pes addObject:pes];
    }
    return self;
}

@end

#pragma mark - Helpers

static const uint16_t kVideoPid = 256;
static const uint16_t kAudioPid = 257;

static TSMuxerSettings *makeTimelineSettings(NSUInteger targetBitrateKbps, NSUInteger presentationDelayMs)
{
    TSMuxerSettings *settings = [[TSMuxerSettings alloc] initWithPresentationDelayMs:presentationDelayMs];
    settings.pmtPid = 4096;
    settings.pcrPid = kVideoPid;
    settings.videoPid = kVideoPid;
    settings.audioPid = kAudioPid;
    settings.psiIntervalMs = 250;
    settings.pcrIntervalMs = 30;
    settings.targetBitrateKbps = targetBitrateKbps;
    return settings;
}

/// An access unit stamped on the wall clock (nanoseconds), as a capture on the host clock is.
static TSAccessUnit *makeAU(uint16_t pid, uint64_t ptsNanos, int64_t dtsOffsetNanos, NSUInteger size)
{
    NSMutableData *data = [NSMutableData dataWithLength:size];
    memset(data.mutableBytes, pid == kVideoPid ? 0xAA : 0xBB, size);
    const CMTime pts = CMTimeMake((int64_t)ptsNanos, 1000000000);
    const CMTime dts = pid == kVideoPid ? CMTimeMake((int64_t)ptsNanos - dtsOffsetNanos, 1000000000) : kCMTimeInvalid;
    return [[TSAccessUnit alloc] initWithPid:pid
                                         pts:pts
                                         dts:dts
                             isDiscontinuous:NO
                          isRandomAccessPoint:NO
                                  streamType:pid == kVideoPid ? kRawStreamTypeH264 : kRawStreamTypeADTSAAC
                                  descriptors:nil
                              compressedData:data];
}

static NSUInteger packetsFor(NSUInteger bitrateKbps, double seconds)
{
    return (NSUInteger)((double)bitrateKbps * 1e3 / 8.0 * seconds / 188.0);
}

static const uint64_t kMs = 1000000ULL;

/// Feeds a muxer like a contributor: video every 40 ms that leaves its encoder `videoLatency`
/// after capture, audio every 20 ms `audioLatency` after capture, a tick every 10 ms. Runs from
/// `*clock` for `duration`, capturing from `captureStart` on, and advances `*clock`.
static void feedLiveStamped(TSMuxer *muxer, uint64_t *clock, uint64_t captureStart, uint64_t duration,
                            uint64_t videoLatency, uint64_t audioLatency, NSUInteger videoBytes,
                            int64_t videoDtsOffset, int64_t stampOffset)
{
    const uint64_t end = *clock + duration;
    uint64_t nextVideo = captureStart, nextAudio = captureStart;
    while (*clock < end) {
        *clock += 10 * kMs;
        while (audioLatency != UINT64_MAX && nextAudio + audioLatency <= *clock) {
            [muxer enqueueAccessUnit:makeAU(kAudioPid, nextAudio + stampOffset, 0, 300)];
            nextAudio += 20 * kMs;
        }
        while (nextVideo + videoLatency <= *clock) {
            [muxer enqueueAccessUnit:makeAU(kVideoPid, nextVideo + stampOffset, videoDtsOffset, videoBytes)];
            nextVideo += 40 * kMs;
        }
        [muxer tick];
    }
}

static void feedLive(TSMuxer *muxer, uint64_t *clock, uint64_t captureStart, uint64_t duration,
                     uint64_t videoLatency, uint64_t audioLatency, NSUInteger videoBytes)
{
    feedLiveStamped(muxer, clock, captureStart, duration, videoLatency, audioLatency, videoBytes, 0, 0);
}

/// The PCR (90 kHz) at a packet: the first PCR at or after it. A packet's own PCR time lies
/// before that by at most one PCR interval, so a lead measured against it errs on the low side.
/// -1 for a packet before the first PCR (the PCR rides the video PID, so it starts with the first
/// video access unit), after the last, or before a discontinuity (whose PCR is on a new time base).
static int64_t pcrAtOrAfter(TSTimeline *timeline, NSUInteger index)
{
    if (timeline.pcrs.count == 0 || timeline.pcrs.firstObject.index > index) return -1;
    for (TSTimelinePcr *pcr in timeline.pcrs) {
        if (pcr.index >= index) return pcr.discontinuity && pcr.index > index ? -1 : (int64_t)(pcr.value / 300);
    }
    return -1;
}

/// Checks that every PES's PTS leads the PCR at its packet by the delay less its latency (video
/// 400 ms, audio 30 ms here). Measured against the next PCR, a lead may come out up to one PCR
/// interval (30 ms), a tick (10 ms) and the pacer's few packets low. In CBR it may also come out
/// up to a tick and a packet high: a tick paces out the time since the previous one (to whole
/// packets), so an access unit enqueued at a tick can be packetized at a transport time up to
/// that much before its arrival.
/// The 33-bit 90 kHz clock of PTS, DTS and the PCR base wraps every 2^33 ticks (about 26.5 h).
static const int64_t kWrap33 = 1LL << 33;

/// a - b on the 33-bit clock, in -2^32 ..< 2^32: a timestamp that has wrapped while the PCR has not
/// yet still leads it.
static int64_t diff33(int64_t a, int64_t b)
{
    const int64_t d = (a - b) & (kWrap33 - 1);
    return d >= kWrap33 / 2 ? d - kWrap33 : d;
}

/// Returns how many PES were checked, by PID. Checks the PES from packet `fromIndex` on.
static NSDictionary<NSNumber*, NSNumber*> *checkLeadsFrom(TSTimeline *timeline, int64_t delayMs, NSString *what,
                                                          NSUInteger fromIndex)
{
    NSUInteger video = 0, audio = 0;
    for (TSTimelinePes *pes in timeline.pes) {
        if (pes.index < fromIndex) continue;
        const int64_t pcr = pcrAtOrAfter(timeline, pes.index);
        if (pcr < 0) continue;
        const int64_t lead = diff33(pes.pts, pcr);
        const int64_t expected = (delayMs - (pes.pid == kVideoPid ? 400 : 30)) * 90;
        XCTAssertLessThanOrEqual(lead, expected + 11 * 90, @"%@: PID %u PTS %lld leads the PCR by %.1f ms",
                                 what, pes.pid, pes.pts, lead / 90.0);
        XCTAssertGreaterThanOrEqual(lead, expected - 50 * 90, @"%@: PID %u PTS %lld leads the PCR by %.1f ms",
                                    what, pes.pid, pes.pts, lead / 90.0);
        if (pes.dts >= 0) {
            XCTAssertGreaterThanOrEqual(diff33(pes.dts, pcr), 0, @"%@: DTS %lld behind the PCR", what, pes.dts);
        }
        if (pes.pid == kVideoPid) video++; else audio++;
    }
    return @{ @(kVideoPid): @(video), @(kAudioPid): @(audio) };
}

static NSDictionary<NSNumber*, NSNumber*> *checkLeads(TSTimeline *timeline, int64_t delayMs, NSString *what)
{
    return checkLeadsFrom(timeline, delayMs, what, 0);
}

/// The muxer's warnings about the presentation delay while `block` runs.
static NSArray<NSString*> *delayWarningsDuring(void (^block)(void))
{
    NSMutableArray<NSString*> *warnings = [NSMutableArray array];
    NSLock *lock = [[NSLock alloc] init];
    const TSLogLevel level = [TSLog currentLevel];
    if (level < TSLogLevelWarn) [TSLog setLevel:TSLogLevelWarn];
    [TSLog setLogSinkBlock:^(TSLogLevel logLevel, NSString *className, NSString *message, NSTimeInterval timestamp) {
        if (logLevel == TSLogLevelWarn && [message containsString:@"presentation delay"]) {
            [lock lock];
            [warnings addObject:message];
            [lock unlock];
        }
    }];
    block();
    [TSLog setLogSinkBlock:nil];
    if (level < TSLogLevelWarn) [TSLog setLevel:level];
    [lock lock];
    NSArray<NSString*> *result = [warnings copy];
    [lock unlock];
    return result;
}

#pragma mark - Tests

@interface TSMuxerTimelineTests : XCTestCase
@end

@implementation TSMuxerTimelineTests

#pragma mark Resume after a pause

/// A CBR muxer that stops being ticked for a minute and resumes sends at the target rate
/// afterwards, not the minute's worth of null packets in one go.
-(void)test_cbr_resumeAfterPause_doesNotPadThePause
{
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(5000, 0)
                                        wallClockNanos:^{ return clock; } delegate:recorder];
    [muxer tick];
    feedLive(muxer, &clock, clock, 500 * kMs, 100 * kMs, 30 * kMs, 2000);
    const NSUInteger beforePause = recorder.packets.count;
    XCTAssertEqualWithAccuracy((double)beforePause, (double)packetsFor(5000, 0.5), 2);

    clock += 60000 * kMs;
    [muxer resumeAfterPause];
    clock += 10 * kMs;
    [muxer tick];

    const NSUInteger firstWindow = recorder.packets.count - beforePause;
    XCTAssertLessThanOrEqual(firstWindow, packetsFor(5000, 0.01) + 3,
                             @"the first 10 ms after the restart: %lu packets (%.1f MB)",
                             (unsigned long)firstWindow, firstWindow * 188 / 1e6);
    XCTAssertGreaterThanOrEqual(firstWindow, packetsFor(5000, 0.01) - 1);

    // And it goes on at the rate.
    const NSUInteger beforeSecond = recorder.packets.count;
    feedLive(muxer, &clock, clock, 1000 * kMs, 100 * kMs, 30 * kMs, 2000);
    XCTAssertEqualWithAccuracy((double)(recorder.packets.count - beforeSecond), (double)packetsFor(5000, 1.0), 3);
}

/// After the pause the PCR moves on by the pause, so it stays in step with timestamps taken
/// from the same clock, and the first PCR after it says so with the discontinuity indicator.
/// The PIDs stay continuous otherwise.
-(void)test_cbr_resumeAfterPause_pcrJumpsByThePauseWithTheDiscontinuityIndicator
{
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(5000, 0)
                                        wallClockNanos:^{ return clock; } delegate:recorder];
    [muxer tick];
    feedLive(muxer, &clock, clock, 500 * kMs, 100 * kMs, 30 * kMs, 2000);
    const NSUInteger beforePause = recorder.packets.count;

    clock += 60000 * kMs;
    [muxer resumeAfterPause];
    feedLive(muxer, &clock, clock, 500 * kMs, 100 * kMs, 30 * kMs, 2000);

    TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
    TSTimelinePcr *lastBefore = nil, *firstAfter = nil;
    for (TSTimelinePcr *pcr in timeline.pcrs) {
        if (pcr.index < beforePause) {
            lastBefore = pcr;
            XCTAssertFalse(pcr.discontinuity);
        } else if (!firstAfter) {
            firstAfter = pcr;
        } else {
            XCTAssertFalse(pcr.discontinuity, @"only the first PCR after the pause");
        }
    }
    XCTAssertNotNil(lastBefore);
    XCTAssertNotNil(firstAfter);
    XCTAssertTrue(firstAfter.discontinuity, @"the first PCR after the pause carries the discontinuity indicator");
    // The PCR before the pause is up to one PCR interval (30 ms) plus a tick before it began.
    const double jumpMs = (double)(firstAfter.value - lastBefore.value) / 27000.0;
    XCTAssertGreaterThanOrEqual(jumpMs, 60000.0);
    XCTAssertLessThanOrEqual(jumpMs, 60000.0 + 30 + 10 + 1);
    XCTAssertEqual(timeline.unflaggedContinuityErrors, 0u);
}

/// What was still queued when the ticks stopped belongs before the pause: it is dropped at the
/// resume, not sent a pause late, and the PIDs it was on carry the discontinuity indicator.
-(void)test_cbr_resumeAfterPause_dropsWhatWasQueuedBeforeIt
{
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(5000, 0)
                                        wallClockNanos:^{ return clock; } delegate:recorder];
    [muxer tick];
    feedLive(muxer, &clock, clock, 200 * kMs, 100 * kMs, 30 * kMs, 2000);
    // Just before the pause: a frame too big to go out in the last tick (it is part sent), then
    // a frame and a sound that arrive after that tick.
    const uint64_t staleCapture = clock - 100 * kMs;
    [muxer enqueueAccessUnit:makeAU(kVideoPid, staleCapture, 0, 50000)];
    clock += 1 * kMs;
    [muxer tick];
    [muxer enqueueAccessUnit:makeAU(kVideoPid, staleCapture + 40 * kMs, 0, 2000)];
    [muxer enqueueAccessUnit:makeAU(kAudioPid, staleCapture, 0, 300)];
    const NSUInteger beforePause = recorder.packets.count;

    clock += 60000 * kMs;
    [muxer resumeAfterPause];
    feedLive(muxer, &clock, clock, 500 * kMs, 100 * kMs, 30 * kMs, 2000);

    TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
    TSTimelinePes *firstVideo = nil, *firstVideoAfter = nil;
    for (TSTimelinePes *pes in timeline.pes) {
        if (pes.pid != kVideoPid) continue;
        if (!firstVideo) firstVideo = pes;
        if (!firstVideoAfter && pes.index >= beforePause) firstVideoAfter = pes;
    }
    NSData *firstAudioPacketAfter = nil;
    for (NSUInteger i = beforePause; i < recorder.packets.count && !firstAudioPacketAfter; i++) {
        const uint8_t *p = recorder.packets[i].bytes;
        if ((((p[1] & 0x1F) << 8) | p[2]) == kAudioPid) firstAudioPacketAfter = recorder.packets[i];
    }
    // Nothing captured before the pause comes after it: the first video PES after it is a frame
    // captured after it (PTS from the first frame captured before the pause: 60 s on).
    XCTAssertNotNil(firstVideoAfter);
    XCTAssertGreaterThan(firstVideoAfter.pts - firstVideo.pts, (int64_t)60 * 90000);
    // The audio PID lost an access unit (or the rest of one): its next packet says so.
    XCTAssertNotNil(firstAudioPacketAfter);
    const uint8_t *a = firstAudioPacketAfter.bytes;
    XCTAssertTrue((a[3] & 0x20) && a[4] > 0 && (a[5] & 0x80), @"the audio PID's discontinuity indicator");
    XCTAssertEqual(timeline.unflaggedContinuityErrors, 0u);
}

-(void)test_vbr_resumeBeforeVideoDropsPrePauseAudio
{
    TSTimelineRecorder *recorder = [TSTimelineRecorder new];
    __block uint64_t clock = 5000 * kMs;
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(0, 0)
                                        wallClockNanos:^{ return clock; } delegate:recorder];
    [muxer enqueueAccessUnit:makeAU(kAudioPid, clock, 0, 300)];
    [muxer resumeAfterPause]; // first start preserves queued audio
    [muxer tick];
    TSTimeline *before = [[TSTimeline alloc] initWithPackets:recorder.packets];
    XCTAssertEqual(before.pes.count, 1u);
    XCTAssertEqual(before.pcrs.count, 0u);
    clock += 20 * kMs;
    [muxer enqueueAccessUnit:makeAU(kAudioPid, clock, 0, 300)];
    clock += 60000 * kMs;
    [muxer resumeAfterPause];
    [muxer tick];
    TSTimeline *after = [[TSTimeline alloc] initWithPackets:recorder.packets];
    XCTAssertEqual(after.pes.count, 1u);
}

/// VBR has no pacing to catch up, but its PCR jumps by the pause too: the first PCR after a
/// resume carries the discontinuity indicator.
-(void)test_vbr_resumeAfterPause_flagsThePcrJump
{
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(0, 0)
                                        wallClockNanos:^{ return clock; } delegate:recorder];
    feedLive(muxer, &clock, clock, 500 * kMs, 100 * kMs, 30 * kMs, 2000);
    const NSUInteger beforePause = recorder.packets.count;

    clock += 60000 * kMs;
    [muxer resumeAfterPause];
    feedLive(muxer, &clock, clock, 500 * kMs, 100 * kMs, 30 * kMs, 2000);

    TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
    NSUInteger flagged = 0;
    TSTimelinePcr *firstAfter = nil;
    for (TSTimelinePcr *pcr in timeline.pcrs) {
        if (pcr.discontinuity) flagged++;
        if (!firstAfter && pcr.index >= beforePause) firstAfter = pcr;
    }
    XCTAssertTrue(firstAfter.discontinuity);
    XCTAssertEqual(flagged, 1u);
    XCTAssertEqual(timeline.unflaggedContinuityErrors, 0u);
}

/// The PCR that announces the new time base goes out before any PES stamped in it (ISO 13818-1
/// §2.4.3.5), in both modes, even when an access unit on another PID than the PCR's (audio here)
/// is waiting at the first tick after the resume.
-(void)test_resumeAfterPause_thePcrWithTheDiscontinuityGoesBeforeAnyPes
{
    for (NSNumber *rate in @[@0, @5000]) {
        TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
        __block uint64_t clock = 5000 * kMs;
        TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(rate.unsignedIntegerValue, 0)
                                            wallClockNanos:^{ return clock; } delegate:recorder];
        [muxer tick];
        feedLive(muxer, &clock, clock, 500 * kMs, 100 * kMs, 30 * kMs, 2000);
        const NSUInteger beforePause = recorder.packets.count;

        clock += 60000 * kMs;
        [muxer resumeAfterPause];
        // A sound captured just after the resume is waiting at the first tick.
        [muxer enqueueAccessUnit:makeAU(kAudioPid, clock, 0, 300)];
        clock += 10 * kMs;
        [muxer tick];
        feedLive(muxer, &clock, clock, 200 * kMs, 100 * kMs, 30 * kMs, 2000);

        TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
        TSTimelinePcr *firstPcrAfter = nil;
        for (TSTimelinePcr *pcr in timeline.pcrs) {
            if (pcr.index >= beforePause) { firstPcrAfter = pcr; break; }
        }
        TSTimelinePes *firstPesAfter = nil;
        for (TSTimelinePes *pes in timeline.pes) {
            if (pes.index >= beforePause) { firstPesAfter = pes; break; }
        }
        XCTAssertNotNil(firstPcrAfter, @"rate %@", rate);
        XCTAssertNotNil(firstPesAfter, @"rate %@", rate);
        XCTAssertEqual(firstPesAfter.pid, kAudioPid, @"rate %@", rate);
        XCTAssertTrue(firstPcrAfter.discontinuity, @"rate %@", rate);
        XCTAssertLessThan(firstPcrAfter.index, firstPesAfter.index,
                          @"rate %@: the PCR with the discontinuity indicator (packet %lu) goes before the first PES"
                          " after the resume (packet %lu, PID %u)", rate, (unsigned long)firstPcrAfter.index,
                          (unsigned long)firstPesAfter.index, firstPesAfter.pid);
        XCTAssertEqual(timeline.unflaggedContinuityErrors, 0u, @"rate %@", rate);
    }
}

/// A resume before anything was sent (the first start) changes nothing.
-(void)test_resumeBeforeTheFirstTick_changesNothing
{
    for (NSNumber *rate in @[@0, @5000]) {
        TSTimelineRecorder *plain = [[TSTimelineRecorder alloc] init];
        TSTimelineRecorder *resumed = [[TSTimelineRecorder alloc] init];
        __block uint64_t clockA = 5000 * kMs, clockB = 5000 * kMs;
        TSMuxer *a = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(rate.unsignedIntegerValue, 0)
                                        wallClockNanos:^{ return clockA; } delegate:plain];
        TSMuxer *b = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(rate.unsignedIntegerValue, 0)
                                        wallClockNanos:^{ return clockB; } delegate:resumed];
        [b resumeAfterPause];
        feedLive(a, &clockA, clockA, 300 * kMs, 100 * kMs, 30 * kMs, 2000);
        feedLive(b, &clockB, clockB, 300 * kMs, 100 * kMs, 30 * kMs, 2000);
        XCTAssertEqualObjects(plain.packets, resumed.packets, @"rate %@", rate);
    }
}

#pragma mark Presentation delay

/// With a presentation delay, an access unit is presented that long after its capture on the
/// PCR's clock, whatever comes first: every PTS leads the PCR at its packet by the delay less
/// the time from capture to that packet (its encode latency, plus the queue and the pacer).
/// Here video leaves its encoder 400 ms after capture and audio 30 ms after; the first access
/// unit muxed is audio. (checkLeads says how close the measurement gets.)
-(void)assertLeadsWithDelay:(NSUInteger)delayMs rateKbps:(NSUInteger)rate
{
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxerSettings *settings = makeTimelineSettings(rate, delayMs);
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
    [muxer tick];
    // Video with a DTS 40 ms before its PTS, as with B-frames.
    feedLiveStamped(muxer, &clock, clock, 2000 * kMs, 400 * kMs, 30 * kMs, 2000, 40 * (int64_t)kMs, 0);

    TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
    NSDictionary<NSNumber*, NSNumber*> *checked = checkLeads(timeline, (int64_t)delayMs,
                                                             [NSString stringWithFormat:@"rate %lu", (unsigned long)rate]);
    XCTAssertGreaterThan(checked[@(kVideoPid)].unsignedIntegerValue, 35u);
    XCTAssertGreaterThan(checked[@(kAudioPid)].unsignedIntegerValue, 60u);
    for (TSTimelinePes *pes in timeline.pes) {
        if (pes.pid == kVideoPid) XCTAssertEqual(pes.pts - pes.dts, 40 * 90);
    }
}

-(void)test_presentationDelay_everyTimestampLeadsThePcrByTheDelayLessItsLatency_cbr
{
    [self assertLeadsWithDelay:800 rateKbps:5000];
}

-(void)test_presentationDelay_everyTimestampLeadsThePcrByTheDelayLessItsLatency_vbr
{
    [self assertLeadsWithDelay:800 rateKbps:0];
}

/// The anchor follows the delay, not the order: video first gives the same leads.
-(void)test_presentationDelay_videoFirst_sameLeads
{
    for (NSNumber *rate in @[@0, @5000]) {
        TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
        __block uint64_t clock = 5000 * kMs;
        TSMuxerSettings *settings = makeTimelineSettings(rate.unsignedIntegerValue, 800);
        TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
        [muxer tick];
        // Video only for its first 400 ms, so the first access unit muxed is video, with a DTS 40 ms
        // before its PTS (B-frames): the anchor's candidate is that DTS.
        const uint64_t captureStart = clock;
        feedLiveStamped(muxer, &clock, captureStart, 600 * kMs, 400 * kMs, UINT64_MAX, 2000, 40 * (int64_t)kMs, 0);
        feedLiveStamped(muxer, &clock, clock, 600 * kMs, 400 * kMs, 30 * kMs, 2000, 40 * (int64_t)kMs, 0);
        TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
        XCTAssertEqual(timeline.pes.firstObject.pid, kVideoPid);
        for (TSTimelinePes *pes in timeline.pes) {
            if (pes.pid == kVideoPid) XCTAssertEqual(pes.pts - pes.dts, 40 * 90, @"rate %@", rate);
        }
        NSDictionary<NSNumber*, NSNumber*> *checked = checkLeads(timeline, 800, [NSString stringWithFormat:@"rate %@", rate]);
        XCTAssertGreaterThanOrEqual(checked[@(kVideoPid)].unsignedIntegerValue, 10u);
        XCTAssertGreaterThanOrEqual(checked[@(kAudioPid)].unsignedIntegerValue, 20u);
    }
}

/// A first access unit that comes later than the delay after its capture, or stamped on a clock
/// that is behind, can't be presented that long after its capture: the muxer anchors at it, as
/// without a delay (its DTS is PTS 0 at PCR 0, here with the PTS 40 ms on), and says so, rather
/// than send a PTS behind the PCR, or one that wraps.
-(void)test_presentationDelay_aFirstAccessUnitLaterThanTheDelay_anchorsAtIt
{
    for (NSNumber *rate in @[@0, @5000]) {
        for (NSNumber *stampOffset in @[@0, @(-5000 * (int64_t)kMs)]) {
            NSString *what = [NSString stringWithFormat:@"rate %@, stamps offset by %@ ns", rate, stampOffset];
            TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
            __block uint64_t clock = 5000 * kMs;
            const NSUInteger delayMs = stampOffset.longLongValue == 0 ? 100 : 800;
            TSMuxerSettings *settings = makeTimelineSettings(rate.unsignedIntegerValue, delayMs);
            TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
            NSArray<NSString*> *warnings = delayWarningsDuring(^{
                feedLiveStamped(muxer, &clock, clock, 1000 * kMs, 400 * kMs, UINT64_MAX, 2000, 40 * (int64_t)kMs,
                                stampOffset.longLongValue);
            });
            TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
            XCTAssertEqual(timeline.pes.firstObject.dts, 0, @"%@", what);
            XCTAssertEqual(timeline.pes.firstObject.pts, 40 * 90, @"%@", what);
            XCTAssertEqual(timeline.pcrs.firstObject.value, 0u, @"%@", what);
            for (TSTimelinePes *pes in timeline.pes) {
                XCTAssertLessThan(pes.pts, 2 * 90000, @"%@: no wrap", what);
            }
            XCTAssertEqual(warnings.count, 1u, @"%@: %@", what, warnings);
        }
    }
}

/// A first access unit stamped on a clock that is clearly ahead (more than a second) leads PCR 0
/// by the delay, not by the delay plus the clock's offset, and the muxer says so: its DTS is PTS
/// delay at PCR 0.
-(void)test_presentationDelay_aFirstAccessUnitStampedOnAClockAhead_leadsByTheDelay
{
    for (NSNumber *rate in @[@0, @5000]) {
        NSString *what = [NSString stringWithFormat:@"rate %@", rate];
        TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
        __block uint64_t clock = 5000 * kMs;
        TSMuxerSettings *settings = makeTimelineSettings(rate.unsignedIntegerValue, 800);
        TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
        NSArray<NSString*> *warnings = delayWarningsDuring(^{
            feedLiveStamped(muxer, &clock, clock, 1000 * kMs, 400 * kMs, UINT64_MAX, 2000, 0, 5000 * (int64_t)kMs);
        });
        TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
        XCTAssertEqual(timeline.pes.firstObject.pts, 800 * 90, @"%@", what);
        XCTAssertEqual(timeline.pcrs.firstObject.value, 0u, @"%@", what);
        XCTAssertEqual(timeline.pcrs.firstObject.index, timeline.pes.firstObject.index, @"%@", what);
        for (TSTimelinePes *pes in timeline.pes) {
            XCTAssertLessThan(pes.pts, 2 * 90000, @"%@: no wrap", what);
        }
        XCTAssertEqual(warnings.count, 1u, @"%@: %@", what, warnings);
    }
}

/// In CBR the transport time trails the wall clock by up to the time since the last tick, so a
/// first access unit stamped after the last tick seems to come before its stamp. That is not a
/// foreign clock, however long the ticks were starved: when they were starved for `starvedMs` just
/// before it, the first unit leads PCR 0 by the delay plus the starvation, and every later access
/// unit still leads the PCR by the delay less its latency. (Clamping the first lead to the delay
/// took the starvation off every lead.)
-(void)assertTicksStarvedBeforeTheFirstUnitKeepTheMargin:(uint64_t)starvedMs
{
    NSString *what = [NSString stringWithFormat:@"starved %llu ms", starvedMs];
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxerSettings *settings = makeTimelineSettings(5000, 800);
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
    [muxer tick];
    // No tick for `starvedMs`; then a sound captured 40 ms ago, out of its encoder 30 ms after capture.
    clock += starvedMs * kMs;
    const uint64_t capture = clock - 40 * kMs;
    [muxer enqueueAccessUnit:makeAU(kAudioPid, capture, 0, 300)];
    NSArray<NSString*> *warnings = delayWarningsDuring(^{
        clock += 10 * kMs;
        [muxer tick];
    });
    const NSUInteger caughtUp = recorder.packets.count;
    feedLive(muxer, &clock, capture + 20 * kMs, 2000 * kMs, 400 * kMs, 30 * kMs, 2000);

    TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
    TSTimelinePes *first = timeline.pes.firstObject;
    XCTAssertEqual(first.pid, kAudioPid, @"%@", what);
    // Muxed at transport time 0.6 ms (after the PAT and PMT) of a pacer that started at the first
    // tick, starvedMs - 40 ms before the unit's capture: it leads PCR 0 by 800 + that - 0.6 ms.
    XCTAssertEqualWithAccuracy((double)first.pts / 90.0, 800.0 + (double)starvedMs - 40.0 - 0.6, 0.1, @"%@", what);
    XCTAssertEqual(warnings.count, 0u, @"%@: %@", what, warnings);
    NSDictionary<NSNumber*, NSNumber*> *checked = checkLeadsFrom(timeline, 800, what, caughtUp);
    XCTAssertGreaterThan(checked[@(kVideoPid)].unsignedIntegerValue, 35u, @"%@", what);
    XCTAssertGreaterThan(checked[@(kAudioPid)].unsignedIntegerValue, 60u, @"%@", what);
}

-(void)test_presentationDelay_cbr_ticksStarvedBeforeTheFirstUnit_keepTheMargin
{
    [self assertTicksStarvedBeforeTheFirstUnitKeepTheMargin:200];
}

/// Starved for more than a second: the first unit's timestamp is then more than a second ahead of
/// the transport time, but not of the wall clock, so it is still not taken for a foreign clock.
-(void)test_presentationDelay_cbr_ticksStarvedOverASecondBeforeTheFirstUnit_keepTheMargin
{
    [self assertTicksStarvedBeforeTheFirstUnitKeepTheMargin:1200];
}

/// Muxes one video access unit stamped `aheadMs` ahead of the wall clock at the tick that muxes it,
/// with an 800 ms delay, and returns the timeline and the delay warnings.
-(TSTimeline *)muxFirstUnitAhead:(uint64_t)aheadMs rateKbps:(NSUInteger)rate warnings:(NSArray<NSString*> **)warningsOut
{
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(rate, 800)
                                        wallClockNanos:^{ return clock; } delegate:recorder];
    *warningsOut = delayWarningsDuring(^{
        if (rate > 0) {
            // The first tick starts the pacer; the unit is muxed at the next one.
            [muxer tick];
            clock += 10 * kMs;
        }
        [muxer enqueueAccessUnit:makeAU(kVideoPid, clock + aheadMs * kMs, 0, 2000)];
        [muxer tick];
        clock += 10 * kMs;
        [muxer tick];
    });
    return [[TSTimeline alloc] initWithPackets:recorder.packets];
}

/// The threshold for a foreign clock is a second ahead of the wall clock. A first access unit
/// 0.9 s ahead is not clamped and not warned about: it leads PCR 0 by the delay plus 0.9 s (in
/// CBR plus the 9.4 ms the transport time trails the wall clock at that tick: 10 ms since the
/// first tick, less the PAT and PMT's 0.6 ms).
-(void)test_presentationDelay_aFirstAccessUnitLessThanASecondAhead_isNotClamped
{
    for (NSNumber *rate in @[@0, @5000]) {
        NSString *what = [NSString stringWithFormat:@"rate %@", rate];
        NSArray<NSString*> *warnings = nil;
        TSTimeline *timeline = [self muxFirstUnitAhead:900 rateKbps:rate.unsignedIntegerValue warnings:&warnings];
        XCTAssertEqual(timeline.pes.count, 1u, @"%@", what);
        XCTAssertEqual(timeline.pcrs.firstObject.value, 0u, @"%@", what);
        if (rate.unsignedIntegerValue == 0) {
            XCTAssertEqual(timeline.pes.firstObject.pts, (800 + 900) * 90, @"%@", what);
        } else {
            XCTAssertEqualWithAccuracy((double)timeline.pes.firstObject.pts / 90.0, 800.0 + 900.0 + 9.4, 0.1, @"%@", what);
        }
        XCTAssertEqual(warnings.count, 0u, @"%@: %@", what, warnings);
    }
}

/// 1.1 s ahead is a foreign clock: the first access unit leads PCR 0 by the delay, with one warning.
-(void)test_presentationDelay_aFirstAccessUnitMoreThanASecondAhead_isClamped
{
    for (NSNumber *rate in @[@0, @5000]) {
        NSString *what = [NSString stringWithFormat:@"rate %@", rate];
        NSArray<NSString*> *warnings = nil;
        TSTimeline *timeline = [self muxFirstUnitAhead:1100 rateKbps:rate.unsignedIntegerValue warnings:&warnings];
        XCTAssertEqual(timeline.pes.count, 1u, @"%@", what);
        XCTAssertEqual(timeline.pcrs.firstObject.value, 0u, @"%@", what);
        XCTAssertEqual(timeline.pes.firstObject.pts, 800 * 90, @"%@", what);
        XCTAssertEqual(warnings.count, 1u, @"%@: %@", what, warnings);
    }
}

/// The delay moves every timestamp by the same whole number of 90 kHz ticks: a 59.94 Hz frame
/// grid (1501.5 ticks a frame) behind an audio unit stamped at an odd nanosecond keeps exactly the
/// steps it has without a delay. Each timestamp is its offset from the first unit's, rounded half
/// away from zero to a tick, plus the first unit's lead.
-(void)test_presentationDelay_movesEveryTimestampByTheSameWholeTicks
{
    const uint64_t frameNanosNum = 1001ULL * 1000000000ULL; // a frame is frameNanosNum / 60000 ns
    for (NSNumber *rate in @[@0, @5000]) {
        NSMutableArray<TSTimeline*> *timelines = [NSMutableArray array];
        uint64_t firstAudio = 0, firstVideo = 0;
        for (NSNumber *delay in @[@0, @800]) {
            TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
            __block uint64_t clock = 5000 * kMs;
            TSMuxerSettings *settings = makeTimelineSettings(rate.unsignedIntegerValue, delay.unsignedIntegerValue);
            TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; }
                                                      delegate:recorder];
            [muxer tick];
            firstAudio = clock + 1234567;      // an odd nanosecond
            firstVideo = clock + 10 * kMs;
            uint64_t audioIndex = 0, videoIndex = 0;
            const uint64_t end = clock + 1500 * kMs;
            while (clock < end) {
                clock += 10 * kMs;
                while (firstAudio + audioIndex * 20 * kMs + 30 * kMs <= clock) {
                    [muxer enqueueAccessUnit:makeAU(kAudioPid, firstAudio + audioIndex * 20 * kMs, 0, 300)];
                    audioIndex++;
                }
                for (;;) {
                    const uint64_t stamp = firstVideo + (videoIndex * frameNanosNum + 30000) / 60000;
                    if (stamp + 100 * kMs > clock) break;
                    [muxer enqueueAccessUnit:makeAU(kVideoPid, stamp, 0, 2000)];
                    videoIndex++;
                }
                [muxer tick];
            }
            [timelines addObject:[[TSTimeline alloc] initWithPackets:recorder.packets]];
        }
        TSTimeline *plain = timelines[0], *delayed = timelines[1];
        XCTAssertEqual(plain.pes.count, delayed.pes.count, @"rate %@", rate);
        XCTAssertEqual(plain.pes.firstObject.pid, kAudioPid, @"rate %@", rate);
        XCTAssertEqual(plain.pes.firstObject.pts, 0, @"rate %@", rate);
        const int64_t lead = delayed.pes.firstObject.pts;
        XCTAssertGreaterThan(lead, 700 * 90, @"rate %@", rate);
        uint64_t videoIndex = 0;
        int64_t previousVideoPts = -1;
        NSUInteger steps1501 = 0, steps1502 = 0;
        for (NSUInteger i = 0; i < MIN(plain.pes.count, delayed.pes.count); i++) {
            TSTimelinePes *a = plain.pes[i], *b = delayed.pes[i];
            XCTAssertEqual(a.pid, b.pid, @"rate %@", rate);
            XCTAssertEqual(b.pts - a.pts, lead, @"rate %@: PES %lu moved by %lld ticks, not %lld",
                           rate, (unsigned long)i, b.pts - a.pts, lead);
            if (a.pid != kVideoPid) continue;
            const uint64_t stamp = firstVideo + (videoIndex * frameNanosNum + 30000) / 60000;
            const int64_t offsetNanos = (int64_t)(stamp - firstAudio);
            const int64_t expected = (offsetNanos * 9 + 50000) / 100000;
            XCTAssertEqual(a.pts, expected, @"rate %@: video %llu without a delay", rate, videoIndex);
            XCTAssertEqual(b.pts, expected + lead, @"rate %@: video %llu with the delay", rate, videoIndex);
            if (previousVideoPts >= 0) {
                const int64_t step = b.pts - previousVideoPts;
                if (step == 1501) steps1501++; else if (step == 1502) steps1502++;
                else XCTFail(@"rate %@: video step %lld", rate, step);
            }
            previousVideoPts = b.pts;
            videoIndex++;
        }
        XCTAssertGreaterThan(videoIndex, 60u, @"rate %@", rate);
        XCTAssertLessThanOrEqual(llabs((int64_t)steps1501 - (int64_t)steps1502), 1, @"rate %@: steps alternate", rate);
    }
}

/// The 33-bit wrap: PTS, DTS and the PCR base wrap every 2^33 ticks (about 26.5 h), all from the
/// same anchor, so the PTS wraps the lead before the PCR and still leads it. Reached by a resume
/// (the PCR moves on by the pause) a second before the PCR wraps.
-(void)test_presentationDelay_holdsAcrossThe33BitWrap
{
    const uint64_t wrapNanos = (uint64_t)kWrap33 * 100000ULL / 9ULL; // 2^33 ticks of 90 kHz
    for (NSNumber *rate in @[@0, @5000]) {
        NSString *what = [NSString stringWithFormat:@"rate %@", rate];
        TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
        const uint64_t start = 5000 * kMs;
        __block uint64_t clock = start;
        TSMuxerSettings *settings = makeTimelineSettings(rate.unsignedIntegerValue, 800);
        TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
        [muxer tick];
        feedLiveStamped(muxer, &clock, clock, 600 * kMs, 400 * kMs, 30 * kMs, 2000, 40 * (int64_t)kMs, 0);
        clock = start + wrapNanos - 1000 * kMs;
        [muxer resumeAfterPause];
        const NSUInteger resumed = recorder.packets.count;
        feedLiveStamped(muxer, &clock, clock, 2500 * kMs, 400 * kMs, 30 * kMs, 2000, 40 * (int64_t)kMs, 0);

        TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
        NSDictionary<NSNumber*, NSNumber*> *checked = checkLeadsFrom(timeline, 800, what, resumed);
        XCTAssertGreaterThan(checked[@(kVideoPid)].unsignedIntegerValue, 40u, @"%@", what);
        XCTAssertGreaterThan(checked[@(kAudioPid)].unsignedIntegerValue, 90u, @"%@", what);
        // Both wrapped within the window, the PTS first.
        NSUInteger ptsWrapIndex = NSNotFound, pcrWrapIndex = NSNotFound;
        int64_t previousPts = -1;
        for (TSTimelinePes *pes in timeline.pes) {
            if (pes.index < resumed || pes.pid != kVideoPid) continue;
            if (previousPts >= 0 && pes.pts < previousPts && ptsWrapIndex == NSNotFound) ptsWrapIndex = pes.index;
            previousPts = pes.pts;
        }
        uint64_t previousPcr = 0;
        BOOL seenAfter = NO;
        for (TSTimelinePcr *pcr in timeline.pcrs) {
            if (pcr.index < resumed) continue;
            if (seenAfter && pcr.value < previousPcr && pcrWrapIndex == NSNotFound) {
                XCTAssertFalse(pcr.discontinuity, @"%@: the wrap is no discontinuity", what);
                pcrWrapIndex = pcr.index;
            }
            previousPcr = pcr.value;
            seenAfter = YES;
        }
        XCTAssertNotEqual(ptsWrapIndex, (NSUInteger)NSNotFound, @"%@: the PTS wrapped", what);
        XCTAssertNotEqual(pcrWrapIndex, (NSUInteger)NSNotFound, @"%@: the PCR wrapped", what);
        XCTAssertLessThan(ptsWrapIndex, pcrWrapIndex, @"%@: the PTS wraps first", what);
        XCTAssertEqual(timeline.unflaggedContinuityErrors, 0u, @"%@", what);
    }
}

/// 0 is an explicit choice, not a default: timestamps anchor at the first access unit muxed,
/// whatever its latency (its DTS is PTS 0 at PCR 0), so video that leaves its encoder 400 ms
/// after capture, behind audio that took 30 ms, is muxed after its PTS. (The first PCR rides on
/// the video PID, so it comes with the first video, not at 0.)
-(void)test_presentationDelay_zero_anchorsAtTheFirstAccessUnit
{
    for (NSNumber *rate in @[@0, @5000]) {
        TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
        __block uint64_t clock = 5000 * kMs;
        TSMuxerSettings *settings = makeTimelineSettings(rate.unsignedIntegerValue, 0);
        XCTAssertEqual(settings.presentationDelayMs, 0u);
        TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
        [muxer tick];
        feedLive(muxer, &clock, clock, 1000 * kMs, 400 * kMs, 30 * kMs, 2000);
        TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
        TSTimelinePes *first = timeline.pes.firstObject;
        XCTAssertEqual(first.pid, kAudioPid, @"rate %@", rate);
        XCTAssertEqual(first.pts, 0, @"rate %@", rate);
        NSUInteger video = 0;
        for (TSTimelinePes *pes in timeline.pes) {
            const int64_t pcr = pcrAtOrAfter(timeline, pes.index);
            if (pes.pid != kVideoPid || pcr < 0) continue;
            XCTAssertLessThan(pes.pts - pcr, 0, @"rate %@: video PTS %lld is muxed after it", rate, pes.pts);
            video++;
        }
        XCTAssertGreaterThan(video, 10u, @"rate %@", rate);
    }
}

/// The delay holds across a resume: the PCR moves on by the pause, as the capture clock does.
-(void)test_presentationDelay_holdsAcrossAResume
{
    for (NSNumber *rate in @[@0, @5000]) {
        TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
        __block uint64_t clock = 5000 * kMs;
        TSMuxerSettings *settings = makeTimelineSettings(rate.unsignedIntegerValue, 800);
        TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:settings wallClockNanos:^{ return clock; } delegate:recorder];
        [muxer tick];
        feedLive(muxer, &clock, clock, 600 * kMs, 400 * kMs, 30 * kMs, 2000);
        clock += 60000 * kMs;
        [muxer resumeAfterPause];
        feedLive(muxer, &clock, clock, 600 * kMs, 400 * kMs, 30 * kMs, 2000);
        TSTimeline *timeline = [[TSTimeline alloc] initWithPackets:recorder.packets];
        NSDictionary<NSNumber*, NSNumber*> *checked = checkLeads(timeline, 800, [NSString stringWithFormat:@"rate %@", rate]);
        XCTAssertGreaterThanOrEqual(checked[@(kVideoPid)].unsignedIntegerValue, 10u);
        XCTAssertGreaterThanOrEqual(checked[@(kAudioPid)].unsignedIntegerValue, 30u);
    }
}

@end
