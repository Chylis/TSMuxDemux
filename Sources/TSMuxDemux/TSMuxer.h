//
//  TSMuxer.h
//  TSMuxDemux
//
//  Created by Magnus G Eriksson on 2021-04-01.
//  Copyright © 2021 Magnus Makes Software. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "TSConstants.h"
#import "TSAccessUnit.h"
@class TSMuxer;

@protocol TSMuxerDelegate
-(void)muxer:(TSMuxer * _Nonnull)muxer didMuxTSPacketData:(NSData* _Nonnull)tsPacketData;
@end

@interface TSMuxerSettings : NSObject <NSCopying>

/// PID for the PMT. Must be a valid custom PID (not reserved/occupied).
@property(nonatomic) uint16_t pmtPid;

/// PID that carries the PCR for program 1. Must be a valid custom PID.
/// Typically set to the same value as videoPid.
@property(nonatomic) uint16_t pcrPid;

/// PID for the video elementary stream. Must be a valid custom PID.
@property(nonatomic) uint16_t videoPid;

/// PID for the audio elementary stream. Must be a valid custom PID.
/// Must differ from videoPid.
@property(nonatomic) uint16_t audioPid;

/// How often to send PSI tables (PAT, PMT, etc), in milliseconds. Must be > 0.
/// The PAT should, according to TR101290, occur at least every 0.5 sec.
@property(nonatomic) NSUInteger psiIntervalMs;

/// How often to emit PCR, in milliseconds. Must be > 0.
/// ISO 13818-1 §2.7.2 recommends at most 40ms between PCRs.
@property(nonatomic) NSUInteger pcrIntervalMs;

/// Target total TS output bitrate in kilobits per second.
/// This is the wire-level rate including all TS overhead (packet headers, PES headers,
/// adaptation fields, PSI tables, null stuffing) — not the content payload rate.
/// Callers should configure their encoder bitrate below this value to leave room
/// for TS overhead; otherwise the muxer's AU queue will overflow and drop access units.
/// When set to 0, the muxer operates in VBR mode (no pacing, no null packets).
/// When > 0, the muxer operates in CBR mode: tick paces output at this rate, inserting
/// null packets (PID 0x1FFF) when no content is available to maintain a constant bitrate.
@property(nonatomic) NSUInteger targetBitrateKbps;

/// Maximum number of queued access units before oldest are dropped.
/// When 0, the queue is unlimited.
@property(nonatomic) NSUInteger maxNumQueuedAccessUnits;

/// How long after its timestamp an access unit is presented, on the PCR's clock, in milliseconds.
/// Required: set by -initWithPresentationDelayMs:, there is no default. At most 1000: a PTS leads
/// the PCR by up to the delay, and the T-STD lets data stay in its buffers for at most a second
/// (ISO/IEC 13818-1 §2.4.2.6). The muxer's initialiser throws TSMuxerInvalidSettingsException for more.
/// Every PTS and DTS then leads the PCR at its packet by this delay less the time from the access
/// unit's timestamp to that packet (its encode latency, then the queue and, in CBR, the pacer),
/// so choose it above that, with a margin. Requires access-unit timestamps on the wall clock
/// (wallClockNanos's timebase), as a capture on the host clock is. For a receiver that follows the
/// PCR, it is the delay from capture to presentation.
/// Anchored when the first access unit is muxed: PCR 0 then, and that access unit leads it by the
/// delay less its own latency (to whole 90 kHz ticks, so frame-grid timestamps keep even steps).
/// A first access unit muxed later than the delay after its timestamp (or stamped on a clock that
/// is behind) is anchored at itself, as with 0: its DTS is PTS 0 at PCR 0. One stamped on a clock
/// more than a second ahead of the wall clock when it is muxed leads PCR 0 by the delay: its DTS is
/// PTS delay at PCR 0. Both log a warning. One that is ahead of the transport time but not of the
/// wall clock (in CBR, transport time trails the wall clock by up to the time since the last tick,
/// a second or more if the ticks were starved) leads PCR 0 by the delay plus that lag, as does one
/// less than a second ahead of the wall clock, by the delay plus its offset.
/// 0 is a valid, explicit choice: timestamps are anchored at the first access unit muxed, whatever
/// its latency: its DTS (or PTS) is PTS 0 at PCR 0, so an access unit with a longer latency than
/// the first one's (video after audio, say) is muxed after its PTS.
@property(nonatomic, readonly) NSUInteger presentationDelayMs;

/// The settings with the presentation delay, which has no default (0 anchors at the first access
/// unit muxed). The other properties start at 0 and must be set before the muxer is made.
-(instancetype _Nonnull)initWithPresentationDelayMs:(NSUInteger)presentationDelayMs NS_DESIGNATED_INITIALIZER;
-(instancetype _Nonnull)init NS_UNAVAILABLE;
+(instancetype _Nonnull)new NS_UNAVAILABLE;

@end

/// A (basic) "single program" transport stream muxer.
/// Usage: Feed it with access units (in local/host timescale) and receive ts-packets via the delegate method.
/// PTS/DTS are epoch-relative (offset so the stream starts at zero, or at the presentation delay, see
/// TSMuxerSettings.presentationDelayMs).
/// PCR derives from virtual transport time in CBR (byte-position-driven) or wall clock in VBR.
@interface TSMuxer : NSObject

@property(nonatomic, weak, nullable) id<TSMuxerDelegate> delegate;

/// Initial muxer settings - cannot be modified after initialisation.
@property(nonatomic, readonly, nonnull) TSMuxerSettings *settings;

/// Wall clock for the muxer, in nanoseconds. Used for CBR pacing and VBR transport time.
/// Must be monotonic. In VBR mode, must be the same clock used for AU PTS/DTS timestamps
/// (PCR derives directly from it). In CBR mode, PCR derives from virtual transport time instead;
/// with a presentation delay, it must be the timestamps' clock in CBR as well (the delay is
/// anchored at the wall-clock time of the first access unit's transport time).
@property(nonatomic, copy, readonly, nonnull) uint64_t (^wallClockNanos)(void);

/// Throws upon validation error on other initialisation error.
-(instancetype _Nonnull)initWithSettings:(TSMuxerSettings * _Nonnull)settings
                         wallClockNanos:(uint64_t (^ _Nonnull)(void))wallClockNanos
                               delegate:(id<TSMuxerDelegate> _Nullable)delegate;

/// Enqueue an access unit. Does NOT emit any packets.
/// The PTS and DTS should be in the local/host timescale (i.e. do NOT convert to MPEGTS timescale).
/// Not thread safe — call from the same thread/queue as tick.
-(void)enqueueAccessUnit:(TSAccessUnit* _Nonnull)accessUnit;

/// Emit packets up to the current wall-clock time.
/// In CBR mode: paces content + null packets to maintain targetBitrateKbps.
/// In VBR mode: flushes all queued access units immediately.
/// The caller is responsible for calling this at a regular interval (e.g. every 10ms).
/// Not thread safe — call from the same thread/queue as enqueueAccessUnit:.
-(void)tick;

/// Call before ticking again after a pause: the caller stopped calling tick (its source stopped)
/// and now starts again. Not needed before the first tick.
/// - What is still queued or part-sent was captured before the pause, so it is dropped, not sent
///   a pause late; the PIDs it was on carry the discontinuity indicator on their next packet.
/// - CBR: the pacing clock is re-anchored, so the pause is not padded afterwards with null
///   packets (the pacer would otherwise catch it all up in one go: about 260 MB after a minute at
///   35 Mbps). Transport time moves on by the pause, so the PCR stays in step with the wall clock.
/// - In either mode, if a PCR was emitted before the pause, the next PCR precedes any PES stamped
///   in the resumed time base and carries the discontinuity indicator (ISO 13818-1 §2.4.3.5).
///   Before the first PCR, fresh audio can precede the first PCR on a video PID.
/// Not thread safe — call from the same thread/queue as tick.
-(void)resumeAfterPause;

@end
