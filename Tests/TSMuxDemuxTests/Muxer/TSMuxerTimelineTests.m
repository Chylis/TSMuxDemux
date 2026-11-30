//
//  TSMuxerTimelineTests.m
//  TSMuxDemuxTests
//
//  The muxer's timeline across a pause: a resume after the caller stopped ticking.
//  Driven by a mock wall clock, so a pause of a minute takes no time.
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

static TSMuxerSettings *makeTimelineSettings(NSUInteger targetBitrateKbps)
{
    TSMuxerSettings *settings = [[TSMuxerSettings alloc] init];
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
static void feedLive(TSMuxer *muxer, uint64_t *clock, uint64_t captureStart, uint64_t duration,
                     uint64_t videoLatency, uint64_t audioLatency, NSUInteger videoBytes)
{
    const uint64_t end = *clock + duration;
    uint64_t nextVideo = captureStart, nextAudio = captureStart;
    while (*clock < end) {
        *clock += 10 * kMs;
        while (nextAudio + audioLatency <= *clock) {
            [muxer enqueueAccessUnit:makeAU(kAudioPid, nextAudio, 0, 300)];
            nextAudio += 20 * kMs;
        }
        while (nextVideo + videoLatency <= *clock) {
            [muxer enqueueAccessUnit:makeAU(kVideoPid, nextVideo, 0, videoBytes)];
            nextVideo += 40 * kMs;
        }
        [muxer tick];
    }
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
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(5000)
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
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(5000)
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
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(5000)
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

/// VBR has no pacing to catch up, but its PCR jumps by the pause too: the first PCR after a
/// resume carries the discontinuity indicator.
-(void)test_vbr_resumeAfterPause_flagsThePcrJump
{
    TSTimelineRecorder *recorder = [[TSTimelineRecorder alloc] init];
    __block uint64_t clock = 5000 * kMs;
    TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(0)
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
        TSMuxer *muxer = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(rate.unsignedIntegerValue)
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
        TSMuxer *a = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(rate.unsignedIntegerValue)
                                        wallClockNanos:^{ return clockA; } delegate:plain];
        TSMuxer *b = [[TSMuxer alloc] initWithSettings:makeTimelineSettings(rate.unsignedIntegerValue)
                                        wallClockNanos:^{ return clockB; } delegate:resumed];
        [b resumeAfterPause];
        feedLive(a, &clockA, clockA, 300 * kMs, 100 * kMs, 30 * kMs, 2000);
        feedLive(b, &clockB, clockB, 300 * kMs, 100 * kMs, 30 * kMs, 2000);
        XCTAssertEqualObjects(plain.packets, resumed.packets, @"rate %@", rate);
    }
}

@end
