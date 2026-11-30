//
//  TSPacket.h
//  TSMuxDemux
//
//  Created by Magnus G Eriksson on 2021-04-07.
//  Copyright © 2021 Magnus Makes Software. All rights reserved.
//

#import <Foundation/Foundation.h>
@class TSElementaryStream;

/// See "Rec. ITU-T H.222.0 (03/2017)"
/// section "2.4.3.2 Transport stream packet layer" page 24

#pragma mark - TSPacketHeader

typedef NS_ENUM(uint8_t, TSAdaptationMode) {
    TSAdaptationModeReserved = 0x00,
    TSAdaptationModePayloadOnly = 0x01,
    TSAdaptationModeAdaptationOnly = 0x02,
    TSAdaptationModeAdaptationAndPayload = 0x03,
};

@interface TSPacketHeader : NSObject

@property(nonatomic, readonly) uint8_t syncByte;
@property(nonatomic, readonly) BOOL transportErrorIndicator;
@property(nonatomic, readonly) BOOL payloadUnitStartIndicator;
@property(nonatomic, readonly) BOOL transportPriority;
@property(nonatomic, readonly) BOOL isScrambled;
@property(nonatomic, readonly) TSAdaptationMode adaptationMode;

/// A 13-bit value indicating the type of the data stored in the packet payload.
@property(nonatomic, readonly) uint16_t pid;

/// A 4-bit (per pid) packet counter.
@property(nonatomic, readonly) uint8_t continuityCounter;

-(instancetype _Nonnull)initWithSyncByte:(uint8_t)syncByte
                                     tei:(BOOL)tei
                                    pusi:(BOOL)pusi
                       transportPriority:(BOOL)transportPriority
                                     pid:(uint16_t)pid
                             isScrambled:(BOOL)isScrambled
                          adaptationMode:(TSAdaptationMode)adaptationMode
                       continuityCounter:(uint8_t)continuityCounter;

// Returns the byte representation of the TSPacketHeader.
-(NSData* _Nonnull)getBytes;

@end

#pragma mark - TSPacketAdaptationField

@interface TSAdaptationField : NSObject

/// Specifies the number of bytes in the adaptation_field immediately following the adaptation_field_length
@property(nonatomic, readonly) uint8_t adaptationFieldLength;
@property(nonatomic, readonly) BOOL discontinuityFlag;
@property(nonatomic, readonly) BOOL randomAccessFlag;
@property(nonatomic, readonly) BOOL esPriorityFlag;
@property(nonatomic, readonly) BOOL pcrFlag;
@property(nonatomic, readonly) BOOL oPcrFlag;
@property(nonatomic, readonly) BOOL splicingPointFlag;
@property(nonatomic, readonly) BOOL transportPrivateDataFlag;
@property(nonatomic, readonly) BOOL adaptationFieldExtensionFlag;
@property(nonatomic, readonly) NSUInteger numberOfStuffedBytes;


@property(nonatomic, readonly) uint64_t pcrBase;
@property(nonatomic, readonly) uint16_t pcrExt;

+(instancetype _Nonnull)initWithPcrBase:(uint64_t)pcrBase
                                 pcrExt:(uint16_t)pcrExt
                      discontinuityFlag:(BOOL)discontinuityFlag
                       randomAccessFlag:(BOOL)randomAccessFlag
                   remainingPayloadSize:(NSUInteger)remainingPayloadSize;


-(instancetype _Nonnull)initWithAdaptationFieldLength:(uint8_t)adaptationFieldLength
                                    discontinuityFlag:(BOOL)discontinuityFlag
                                     randomAccessFlag:(BOOL)randomAccessFlag
                                       esPriorityFlag:(BOOL)esPriorityFlag
                                              pcrFlag:(BOOL)pcrFlag
                                             oPcrFlag:(BOOL)oPcrFlag
                                    splicingPointFlag:(BOOL)splicingPointFlag
                             transportPrivateDataFlag:(BOOL)transportPrivateDataFlag
                         adaptationFieldExtensionFlag:(BOOL)adaptationFieldExtensionFlag
                                              pcrBase:(uint64_t)pcrBase
                                               pcrExt:(uint16_t)pcrExt
                                 numberOfStuffedBytes:(NSUInteger)numberOfStuffedBytes;

// Returns the byte representation of the TSAdaptationField.
-(NSData* _Nonnull)getBytes;

@end


#pragma mark - TSPacket

typedef void (^OnTsPacketDataCallback)(NSData * _Nonnull, uint16_t pid, uint8_t cc);

@interface TSPacket: NSObject

@property(nonatomic, nonnull, readonly) TSPacketHeader *header;
@property(nonatomic, nullable, readonly) TSAdaptationField *adaptationField;
// Does not copy the data.
@property(nonatomic, nullable, readonly) NSData *payload;

/// Creates TSPackets from the received raw ts packet data.
/// For 204-byte packets, the 16-byte RS parity suffix is stripped from each packet.
///
/// @warning Memory ownership: The returned TSPacket objects reference memory owned by `chunk`.
/// Callers must ensure `chunk` remains valid for the lifetime of the returned packets.
/// If packets need to outlive `chunk`, copy the payload data explicitly.
+(NSArray<TSPacket*>* _Nonnull)packetsFromChunkedTsData:(NSData* _Nonnull)chunk
                                             packetSize:(NSUInteger)packetSize;

/// Creates a single TSPacket from one raw 188-byte ts packet.
/// Returns nil for malformed packets and packets with the transport error
/// indicator set.
///
/// @warning Memory ownership: same as packetsFromChunkedTsData:packetSize:.
+(TSPacket* _Nullable)packetWithTsPacketData:(NSData* _Nonnull)tsPacketData;

/// Packetizes the received payload in N 188-byte long raw ts-data chunks and passes each chunk individually to the callback.
/// @param discontinuityFlag If YES, the discontinuity_indicator will be set in the adaptation field of the first TS packet.
/// @param randomAccessFlag If YES, the random_access_indicator will be set in the adaptation field of the first TS packet.
+(void)packetizePayload:(NSData* _Nonnull)payload
                  track:(TSElementaryStream* _Nonnull)track
                pcrBase:(uint64_t)pcrBase
                 pcrExt:(uint16_t)pcrExt
      discontinuityFlag:(BOOL)discontinuityFlag
       randomAccessFlag:(BOOL)randomAccessFlag
         onTsPacketData:(OnTsPacketDataCallback _Nonnull)onTsPacketDataCb;

/// Returns a pre-built 188-byte null packet (PID 0x1FFF, payload-only, all-0xFF payload).
/// The returned NSData is a singleton — safe to call repeatedly without allocation overhead.
+(NSData* _Nonnull)nullPacketData;

/// Returns a 188-byte adaptation-field-only packet carrying a PCR on the given PID.
/// Used to maintain PCR continuity during null-packet stretches in CBR mode.
+(NSData* _Nonnull)pcrPacketDataWithPid:(uint16_t)pid
                          continuityCounter:(uint8_t)continuityCounter
                                    pcrBase:(uint64_t)pcrBase
                                     pcrExt:(uint16_t)pcrExt;

/// The same, with the discontinuity indicator set when `discontinuityFlag` is YES: this PCR
/// starts a new time base (ISO 13818-1 §2.4.3.5), as after a pause (TSMuxer resumeAfterPause).
+(NSData* _Nonnull)pcrPacketDataWithPid:(uint16_t)pid
                          continuityCounter:(uint8_t)continuityCounter
                                    pcrBase:(uint64_t)pcrBase
                                     pcrExt:(uint16_t)pcrExt
                          discontinuityFlag:(BOOL)discontinuityFlag;

@end
