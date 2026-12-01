//
//  TSTableConcurrentReadTests.m
//  TSMuxDemuxTests
//
//  A parsed PAT or PMT is handed to other threads (a demuxer delegate typically hops to the
//  main thread while the demuxer keeps using the table on its own queue). Reading its
//  programmes or elementary streams from several threads at once must be safe, and every
//  reader gets the one decoded value.
//
//  A table that decodes on first read and caches the result without a lock fails here: readers
//  that start together each decode and get different objects, and the unsynchronised stores
//  can over-release one (a crash or a wrong value). Under Thread Sanitizer
//  (swift test --sanitize=thread) a reader that uses a collection another reader built is
//  also reported (race on NSMutableDictionary / NSMutableSet); the cache's pointer store
//  itself isn't, since objc_storeStrong is in the uninstrumented Objective-C runtime.
//

#import <XCTest/XCTest.h>
@import TSMuxDemux;

static const NSUInteger kReaders = 16;
static const int kRounds = 200;

@interface TSTableConcurrentReadTests : XCTestCase
@end

@implementation TSTableConcurrentReadTests

/// Calls `read` on kReaders threads at once (released together) and returns what each got.
/// Not dispatch_apply: Thread Sanitizer doesn't see its block hand-over and reports races on
/// the block's captures.
static NSArray *readConcurrently(id (^read)(void))
{
    dispatch_queue_t queue = dispatch_queue_create("TSTableConcurrentReadTests", DISPATCH_QUEUE_CONCURRENT);
    dispatch_group_t ready = dispatch_group_create();
    dispatch_group_t done = dispatch_group_create();
    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    NSMutableArray *seen = [NSMutableArray arrayWithCapacity:kReaders];
    NSLock *lock = [NSLock new];

    for (NSUInteger i = 0; i < kReaders; ++i) {
        dispatch_group_enter(ready);
        dispatch_group_async(done, queue, ^{
            dispatch_group_leave(ready);
            dispatch_semaphore_wait(go, DISPATCH_TIME_FOREVER);
            id value = read();
            // Use the content here, as the demuxer does on its queue: Thread Sanitizer then
            // reports a collection built on another thread without synchronisation.
            for (__unused id element in value) {}
            [lock lock];
            [seen addObject:value ?: [NSNull null]];
            [lock unlock];
        });
    }
    dispatch_group_wait(ready, DISPATCH_TIME_FOREVER);
    for (NSUInteger i = 0; i < kReaders; ++i) dispatch_semaphore_signal(go);
    dispatch_group_wait(done, DISPATCH_TIME_FOREVER);
    return seen;
}

-(void)testPlainTablesHaveEmptyCollections
{
    XCTAssertEqualObjects([TSProgramAssociationTable new].programmes, @{});
    XCTAssertEqualObjects([TSProgramMapTable new].elementaryStreams, [NSSet set]);
}

-(void)testPublishedTablesKeepTheirSectionSnapshot
{
    TSProgramAssociationTable *source = [[TSProgramAssociationTable alloc] initWithTransportStreamId:7 programmes:@{@1: @256}];
    TSProgramSpecificInformationTable *input = source.psi;
    NSMutableData *bytes = [input.sectionDataExcludingCrc mutableCopy];
    input.sectionDataExcludingCrc = bytes;
    TSProgramAssociationTable *pat = [[TSProgramAssociationTable alloc] initWithPSI:input];
    NSData *payload = pat.toTsPacketPayload;
    [bytes resetBytesInRange:NSMakeRange(0, bytes.length)];
    XCTAssertEqual(pat.transportStreamId, 7);
    pat.psi.sectionDataExcludingCrc = nil;
    XCTAssertEqualObjects(pat.toTsPacketPayload, payload);
    XCTAssertEqualObjects(pat.programmes, (@{@1: @256}));

    TSProgramMapTable *map = [[TSProgramMapTable alloc] initWithProgramNumber:1 versionNumber:2 pcrPid:257
                                                             elementaryStreams:[NSSet set]];
    input = map.psi;
    TSProgramMapTable *pmt = [[TSProgramMapTable alloc] initWithPSI:input];
    payload = pmt.toTsPacketPayload;
    input.sectionDataExcludingCrc = nil;
    pmt.psi.crc = 42;
    XCTAssertEqual(pmt.pcrPid, 257);
    XCTAssertEqual(pmt.psi.crc, 0u);
    XCTAssertEqualObjects(pmt.toTsPacketPayload, payload);
}

#pragma mark - PAT

- (void)test_pat_programmesReadConcurrentlyOnAFreshlyParsedTable {
    NSDictionary *programmes = @{@1: @0x100, @2: @0x200, @3: @0x300};
    TSProgramAssociationTable *muxed = [[TSProgramAssociationTable alloc] initWithTransportStreamId:7
                                                                                         programmes:programmes];

    for (int round = 0; round < kRounds; ++round) {
        // A table as the demuxer makes it: from the PSI, nothing read yet.
        TSProgramAssociationTable *pat = [[TSProgramAssociationTable alloc] initWithPSI:muxed.psi];
        XCTAssertNotNil(pat);

        NSArray *seen = readConcurrently(^id{ return pat.programmes; });

        XCTAssertEqual(seen.count, kReaders);
        for (id read in seen) {
            XCTAssertEqualObjects(read, programmes);
            XCTAssertTrue(read == seen.firstObject, "Round %d: each reader got its own decoded table", round);
        }
    }
}

- (void)test_pat_malformedSectionGivesNoProgrammes {
    // Shorter than the five common section bytes.
    uint8_t bytes[3] = {0x00, 0x07, 0xC1};
    NSData *sectionData = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    TSProgramSpecificInformationTable *psi = [[TSProgramSpecificInformationTable alloc]
                                              initWithTableId:0x00
                                              sectionSyntaxIndicator:1
                                              reservedBit1:0
                                              reservedBits2:3
                                              sectionLength:sectionData.length + 4
                                              sectionDataExcludingCrc:sectionData
                                              crc:0];
    TSProgramAssociationTable *pat = [[TSProgramAssociationTable alloc] initWithPSI:psi];
    XCTAssertNotNil(pat);
    XCTAssertEqualObjects(pat.programmes, @{});
    XCTAssertNil([pat programNumberFromPid:0x100]);
}

#pragma mark - PMT

- (void)test_pmt_elementaryStreamsReadConcurrentlyOnAFreshlyParsedTable {
    NSSet *streams = [NSSet setWithObjects:
                      [[TSElementaryStream alloc] initWithPid:0x101 streamType:0x1B descriptors:nil],
                      [[TSElementaryStream alloc] initWithPid:0x102 streamType:0x0F descriptors:nil],
                      nil];
    TSProgramMapTable *muxed = [[TSProgramMapTable alloc] initWithProgramNumber:1
                                                                  versionNumber:0
                                                                         pcrPid:0x101
                                                              elementaryStreams:streams];

    for (int round = 0; round < kRounds; ++round) {
        TSProgramMapTable *pmt = [[TSProgramMapTable alloc] initWithPSI:muxed.psi];
        XCTAssertNotNil(pmt);

        NSArray *seen = readConcurrently(^id{ return pmt.elementaryStreams; });

        XCTAssertEqual(seen.count, kReaders);
        for (id read in seen) {
            XCTAssertEqualObjects(read, streams);
            XCTAssertTrue(read == seen.firstObject, "Round %d: each reader got its own decoded table", round);
        }
    }
}

- (void)test_pmt_sectionWithoutStreamsGivesNoElementaryStreams {
    // The common section bytes, PCR PID and a zero program info length, no stream entries.
    uint8_t bytes[9] = {0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x01, 0xF0, 0x00};
    NSData *sectionData = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    TSProgramSpecificInformationTable *psi = [[TSProgramSpecificInformationTable alloc]
                                              initWithTableId:0x02
                                              sectionSyntaxIndicator:1
                                              reservedBit1:0
                                              reservedBits2:3
                                              sectionLength:sectionData.length + 4
                                              sectionDataExcludingCrc:sectionData
                                              crc:0];
    TSProgramMapTable *pmt = [[TSProgramMapTable alloc] initWithPSI:psi];
    XCTAssertNotNil(pmt);
    XCTAssertEqualObjects(pmt.elementaryStreams, [NSSet set]);
    XCTAssertNil([pmt elementaryStreamWithPid:0x101]);
}

@end
