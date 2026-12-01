//
//  TSProgramAssociationTable.m
//  TSMuxDemux
//
//  Created by Magnus G Eriksson on 2021-04-07.
//  Copyright © 2021 Magnus Makes Software. All rights reserved.
//

#import "TSProgramAssociationTable.h"
#import "../TSLog.h"
#import "../TSBitReader.h"

#define PROGRAM_BYTE_LENGTH 4

@implementation TSProgramAssociationTable
{
    NSDictionary<ProgramNumber, PmtPid> *_programmes;
}

@synthesize psi = _psi;

-(instancetype)init
{
    return [self initWithTransportStreamId:0 programmes:@{}];
}

// The builder's PSI type has public setters. Give callers their own copy.
-(TSProgramSpecificInformationTable *)psi
{
    return [_psi copy];
}

#pragma mark - Muxer

-(instancetype _Nullable)initWithTransportStreamId:(uint16_t)transportStreamId
                                        programmes:(NSDictionary<ProgramNumber, PmtPid> * _Nonnull)programmes
{
    self = [super init];
    if (self) {
        
        NSData *sectionDataExcludingCrc = [TSProgramAssociationTable makeSectionDataFromTransportStreamId:transportStreamId
                                                                                            versionNumber:0
                                                                                     currentNextIndicator:YES
                                                                                            sectionNumber:0
                                                                                        lastSectionNumber:0
                                                                                               programmes:programmes];
        _psi = [[TSProgramSpecificInformationTable alloc]
                initWithTableId:TABLE_ID_PAT
                sectionSyntaxIndicator:PSI_SECTION_SYNTAX_INDICATOR
                reservedBit1:PSI_PRIVATE_BIT
                reservedBits2:PSI_RESERVED_BITS
                sectionLength:sectionDataExcludingCrc.length + PSI_CRC_LEN
                sectionDataExcludingCrc:[sectionDataExcludingCrc copy]
                crc:0];
        _programmes = [TSProgramAssociationTable programmesFromPSI:_psi];
    }
    return self;
}

-(NSData* _Nonnull)toTsPacketPayload
{
    return [_psi toTsPacketPayload:_psi.sectionDataExcludingCrc];
}

+(NSData*)makeSectionDataFromTransportStreamId:(uint16_t)transportStreamId
                                 versionNumber:(uint8_t)versionNumber
                          currentNextIndicator:(BOOL)currentNextIndicator
                                 sectionNumber:(uint8_t)sectionNumber
                             lastSectionNumber:(uint8_t)lastSectionNumber
                                    programmes:(NSDictionary<ProgramNumber, PmtPid> * _Nonnull)programmes
{
    NSData *commonSectionData = [TSProgramSpecificInformationTable makeCommonSectionDataFromFirstTwoBytes:transportStreamId
                                                                                            versionNumber:versionNumber
                                                                                     currentNextIndicator:currentNextIndicator
                                                                                            sectionNumber:sectionNumber
                                                                                        lastSectionNumber:lastSectionNumber];
    NSMutableData *sectionDataExcludingCrc = [NSMutableData dataWithCapacity:commonSectionData.length + (programmes.count * PROGRAM_BYTE_LENGTH)];
    [sectionDataExcludingCrc appendData:commonSectionData];
    
    for (ProgramNumber programNumber in programmes) {
        // Program byte 1 + 2:
        // 16 bits, 1-16:   Program_number. 0 is reserved for the network pid). It specifies the program to which the program_map_PID is applicable.
        uint16_t programByte1And2 = CFSwapInt16HostToBig(programNumber.unsignedShortValue);
        [sectionDataExcludingCrc appendBytes:&programByte1And2 length:2];
        
        // byte 3
        // 3 bits, 17-19:   reserved (111)
        // 5 bits: 20-24:   5 MSB of PMT Pid
        const uint16_t pmtPid = [programmes objectForKey:programNumber].unsignedShortValue;
        const uint8_t programByte3 = (((1 << 3) - 1) << 5) | ((pmtPid >> 8) & 0xff);
        [sectionDataExcludingCrc appendBytes:&programByte3 length:1];
        
        // byte 4:
        // 8 bits, 25-32:   8 LSB of PMT pid
        const uint8_t programByte4 = pmtPid & 0xff;
        [sectionDataExcludingCrc appendBytes:&programByte4 length:1];
    }
    
    return sectionDataExcludingCrc;
}

#pragma mark - Demuxer

-(instancetype _Nullable)initWithPSI:(TSProgramSpecificInformationTable* _Nonnull)psi
{
    if (!psi.sectionDataExcludingCrc || psi.sectionDataExcludingCrc.length == 0) {
        TSLogWarn(@"PAT received PSI with no section data");
        return nil;
    }
    
    self = [super init];
    if (self) {
        _psi = [psi copy];
        _programmes = [TSProgramAssociationTable programmesFromPSI:_psi];
    }
    
    return self;
}


#pragma mark - Common

-(uint16_t)transportStreamId
{
    return _psi.byte4And5;
}

-(ProgramNumber)programNumberFromPid:(uint16_t)pid
{
    for (ProgramNumber program in self.programmes) {
        uint16_t programPmtPid = self.programmes[program].unsignedShortValue;
        if (pid == programPmtPid) {
            return program;
        }
    }
    return nil;
}

-(NSDictionary*)programmes
{
    return _programmes;
}

/// Decoded once, in the initialiser: the table is immutable, so any thread may read it (the
/// demuxer's queue and a delegate's hop to another thread at the same time).
+(NSDictionary<ProgramNumber, PmtPid>*)programmesFromPSI:(TSProgramSpecificInformationTable*)psi
{
    NSUInteger baseOffset = 5;
    NSUInteger dataLength = psi.sectionDataExcludingCrc.length;

    // Validate minimum length to prevent unsigned underflow
    if (dataLength < baseOffset) {
        TSLogError(@"PAT section data too short: %lu bytes (need at least %lu)",
                   (unsigned long)dataLength, (unsigned long)baseOffset);
        return @{};
    }

    TSBitReader reader = TSBitReaderMakeWithBytes(
        (const uint8_t *)psi.sectionDataExcludingCrc.bytes + baseOffset,
        dataLength - baseOffset);

    const NSUInteger numberOfPrograms = (dataLength - baseOffset) / PROGRAM_BYTE_LENGTH;
    NSMutableDictionary *programPmtMap = [NSMutableDictionary dictionaryWithCapacity:numberOfPrograms];

    for (NSUInteger i = 0; i < numberOfPrograms; ++i) {
        // 16 bits: program number
        uint16_t programNumber = TSBitReaderReadUInt16BE(&reader);
        // 3 bits: reserved, 13 bits: PMT PID
        TSBitReaderSkipBits(&reader, 3);
        uint16_t programPmtPid = TSBitReaderReadBits(&reader, 13);

        if (reader.error) {
            TSLogWarn(@"PAT: read error while parsing program entry");
            break;
        }

        programPmtMap[@(programNumber)] = @(programPmtPid);
    }

    return [programPmtMap copy];
}


#pragma mark - Equatable

-(BOOL)isEqual:(id)object
{
    if (self == object) {
        return YES;
    }
    if (![object isKindOfClass:[TSProgramAssociationTable class]]) {
        return NO;
    }
    return [self isEqualToPat:(TSProgramAssociationTable*)object];
}

-(BOOL)isEqualToPat:(TSProgramAssociationTable *)pat
{
    return [self.programmes isEqual:pat.programmes];
}

-(NSUInteger)hash
{
    return self.transportStreamId ^ _psi.versionNumber ^ self.programmes.hash;
}

-(NSString*)description
{
    return [NSString stringWithFormat:@"{ v: %u, tsId: %hu, programmes: %@ }",
            _psi.versionNumber,
            self.transportStreamId,
            self.programmes];
}

@end
