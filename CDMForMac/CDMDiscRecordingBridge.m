#import "CDMDiscRecordingBridge.h"
#import <DiscRecording/DiscRecording.h>
#import <fcntl.h>
#import <unistd.h>

static NSString * const CDMBridgeErrorDomain = @"com.oreoreapps.CDMForMac.DiscRecordingBridge";

static void CDMSetError(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:CDMBridgeErrorDomain code:code
                                        userInfo:@{NSLocalizedDescriptionKey: message}];
}

@interface CDMRawTrackProducer : NSObject <DRTrackDataProduction>
@property(nonatomic, copy) NSString *imagePath;
@property(nonatomic, copy) NSString *subchannelPath;
@property(nonatomic) uint64_t sourceStartSector;
@property(nonatomic) uint64_t sectorCount;
@property(nonatomic) uint32_t outputBlockSize;
@property(nonatomic) uint32_t outputOffset;
@property(nonatomic) int imageFD;
@property(nonatomic) int subchannelFD;
@end

@implementation CDMRawTrackProducer

- (instancetype)initWithImage:(NSString *)image subchannel:(NSString *)subchannel
                         start:(uint64_t)start count:(uint64_t)count
                     blockSize:(uint32_t)blockSize outputOffset:(uint32_t)outputOffset {
    self = [super init];
    if (self) {
        _imagePath = [image copy]; _subchannelPath = [subchannel copy];
        _sourceStartSector = start; _sectorCount = count;
        _outputBlockSize = blockSize; _outputOffset = outputOffset;
        _imageFD = -1; _subchannelFD = -1;
    }
    return self;
}

- (void)dealloc { [self closeFiles]; }
- (uint64_t)estimateLengthOfTrack:(DRTrack *)track { return self.sectorCount; }

- (BOOL)prepareTrack:(DRTrack *)track forBurn:(DRBurn *)burn toMedia:(NSDictionary *)mediaInfo {
    [self closeFiles];
    self.imageFD = open(self.imagePath.fileSystemRepresentation, O_RDONLY);
    self.subchannelFD = open(self.subchannelPath.fileSystemRepresentation, O_RDONLY);
    return self.imageFD >= 0 && self.subchannelFD >= 0;
}

- (void)cleanupTrackAfterBurn:(DRTrack *)track { [self closeFiles]; }

- (BOOL)prepareTrackForVerification:(DRTrack *)track {
    if (self.imageFD < 0) self.imageFD = open(self.imagePath.fileSystemRepresentation, O_RDONLY);
    if (self.subchannelFD < 0) self.subchannelFD = open(self.subchannelPath.fileSystemRepresentation, O_RDONLY);
    return self.imageFD >= 0 && self.subchannelFD >= 0;
}

- (BOOL)cleanupTrackAfterVerification:(DRTrack *)track { return YES; }

- (uint32_t)produceDataForTrack:(DRTrack *)track intoBuffer:(char *)buffer
                         length:(uint32_t)bufferLength atAddress:(uint64_t)address
                      blockSize:(uint32_t)blockSize ioFlags:(uint32_t *)flags {
    return [self produceIntoBuffer:buffer length:bufferLength atAddress:address blockSize:blockSize ioFlags:flags];
}

- (uint32_t)producePreGapForTrack:(DRTrack *)track intoBuffer:(char *)buffer
                            length:(uint32_t)bufferLength atAddress:(uint64_t)address
                         blockSize:(uint32_t)blockSize ioFlags:(uint32_t *)flags {
    memset(buffer, 0, bufferLength);
    return bufferLength;
}

- (BOOL)verifyDataForTrack:(DRTrack *)track inBuffer:(const char *)buffer
                    length:(uint32_t)bufferLength atAddress:(uint64_t)address
                 blockSize:(uint32_t)blockSize ioFlags:(uint32_t *)flags {
    NSMutableData *expected = [NSMutableData dataWithLength:bufferLength];
    uint32_t produced = [self produceIntoBuffer:expected.mutableBytes length:bufferLength
                                      atAddress:address blockSize:blockSize ioFlags:flags];
    return produced == bufferLength && memcmp(expected.bytes, buffer, bufferLength) == 0;
}

- (BOOL)verifyPreGapForTrack:(DRTrack *)track inBuffer:(const char *)buffer
                       length:(uint32_t)bufferLength atAddress:(uint64_t)address
                    blockSize:(uint32_t)blockSize ioFlags:(uint32_t *)flags {
    for (uint32_t index = 0; index < bufferLength; index++) if (buffer[index] != 0) return NO;
    return YES;
}

- (uint32_t)produceIntoBuffer:(char *)buffer length:(uint32_t)bufferLength
                    atAddress:(uint64_t)address blockSize:(uint32_t)blockSize
                      ioFlags:(uint32_t *)flags {
    if (self.imageFD < 0 || address >= self.sectorCount || blockSize == 0) return 0;
    BOOL wantsSubchannel = flags && ((*flags & DRFlagSubchannelDataRequested) != 0);
    uint32_t expectedBlockSize = self.outputBlockSize + (wantsSubchannel ? 96 : 0);
    if (blockSize != expectedBlockSize) return 0;
    uint64_t requested = bufferLength / blockSize;
    uint64_t available = self.sectorCount - address;
    uint32_t blocks = (uint32_t)MIN(requested, available);
    uint8_t rawMain[2352], rawSub[96];
    for (uint32_t index = 0; index < blocks; index++) {
        uint64_t sourceSector = self.sourceStartSector + address + index;
        if (pread(self.imageFD, rawMain, sizeof(rawMain), (off_t)(sourceSector * 2352)) != sizeof(rawMain)) return 0;
        uint8_t *destination = (uint8_t *)buffer + ((size_t)index * blockSize);
        memcpy(destination, rawMain + self.outputOffset, self.outputBlockSize);
        if (wantsSubchannel) {
            if (self.subchannelFD < 0 ||
                pread(self.subchannelFD, rawSub, sizeof(rawSub), (off_t)(sourceSector * 96)) != sizeof(rawSub)) return 0;
            memcpy(destination + self.outputBlockSize, rawSub, sizeof(rawSub));
        }
    }
    return blocks * blockSize;
}

- (void)closeFiles {
    if (self.imageFD >= 0) { close(self.imageFD); self.imageFD = -1; }
    if (self.subchannelFD >= 0) { close(self.subchannelFD); self.subchannelFD = -1; }
}
@end

id CDMCreateAdvancedBurnLayout(NSString *imagePath, NSString *subchannelPath,
                               NSArray<NSDictionary<NSString *,id> *> *tracks, NSError **error) {
    if (tracks.count == 0) { CDMSetError(error, 1, @"トラック情報がありません"); return nil; }
    NSMutableDictionary<NSNumber *, NSMutableArray<DRTrack *> *> *sessions = [NSMutableDictionary dictionary];
    NSMutableArray<NSNumber *> *sessionOrder = [NSMutableArray array];
    for (NSDictionary *description in tracks) {
        NSInteger session = [description[@"session"] integerValue];
        uint64_t start = [description[@"startLBA"] unsignedLongLongValue];
        uint64_t end = [description[@"endLBA"] unsignedLongLongValue];
        NSString *mode = description[@"mode"];
        if (session < 1 || end <= start || mode.length == 0) {
            CDMSetError(error, 2, @"トラック範囲またはmodeが不正です"); return nil;
        }
        uint32_t blockSize, blockType, dataForm, trackMode, sessionFormat, outputOffset;
        if ([mode isEqualToString:@"Audio"]) {
            blockSize = kDRBlockSizeAudio; blockType = kDRBlockTypeAudio; dataForm = kDRDataFormAudio;
            trackMode = kDRTrackModeAudio; sessionFormat = kDRSessionFormatAudio; outputOffset = 0;
        } else if ([mode isEqualToString:@"Mode 1"]) {
            blockSize = kDRBlockSizeMode1Data; blockType = kDRBlockTypeMode1Data; dataForm = kDRDataFormMode1Data;
            trackMode = kDRTrackMode1Data; sessionFormat = kDRSessionFormatMode1Data; outputOffset = 16;
        } else if ([mode isEqualToString:@"Mode 2"]) {
            blockSize = kDRBlockSizeMode2Data; blockType = kDRBlockTypeMode2Data; dataForm = kDRDataFormMode2Data;
            trackMode = kDRTrackMode2Data; sessionFormat = kDRSessionFormatCDXA; outputOffset = 20;
        } else {
            CDMSetError(error, 3, [NSString stringWithFormat:@"未対応のtrack modeです: %@", mode]); return nil;
        }
        CDMRawTrackProducer *producer = [[CDMRawTrackProducer alloc]
            initWithImage:imagePath subchannel:subchannelPath start:start count:end - start
            blockSize:blockSize outputOffset:outputOffset];
        DRTrack *track = [[DRTrack alloc] initWithProducer:producer];
        [track setProperties:@{
            DRTrackLengthKey: @(end - start), DRBlockSizeKey: @(blockSize), DRBlockTypeKey: @(blockType),
            DRDataFormKey: @(dataForm), DRSessionFormatKey: @(sessionFormat), DRTrackModeKey: @(trackMode),
            DRSubchannelDataFormKey: DRSubchannelDataFormRaw, DRVerificationTypeKey: DRVerificationTypeReceiveData
        }];
        NSNumber *key = @(session);
        if (!sessions[key]) { sessions[key] = [NSMutableArray array]; [sessionOrder addObject:key]; }
        [sessions[key] addObject:track];
    }
    [sessionOrder sortUsingSelector:@selector(compare:)];
    NSMutableArray *layout = [NSMutableArray arrayWithCapacity:sessionOrder.count];
    for (NSNumber *session in sessionOrder) [layout addObject:[sessions[session] copy]];
    return [layout copy];
}

static NSArray<NSString *> *CDMAllTextValues(NSDictionary *metadata) {
    NSMutableArray *values = [NSMutableArray array];
    for (id value in metadata.allValues) {
        if ([value isKindOfClass:NSString.class]) [values addObject:value];
        if ([value isKindOfClass:NSArray.class]) for (NSDictionary *track in value)
            for (id item in track.allValues) if ([item isKindOfClass:NSString.class]) [values addObject:item];
    }
    return values;
}

id CDMCreateCDTextBlock(NSDictionary<NSString *,id> *metadata, NSError **error) {
    NSArray<NSString *> *values = CDMAllTextValues(metadata);
    BOOL latin1 = YES;
    for (NSString *value in values) if (![value canBeConvertedToEncoding:NSISOLatin1StringEncoding]) { latin1 = NO; break; }
    NSStringEncoding encoding = latin1 ? NSISOLatin1StringEncoding : NSShiftJISStringEncoding;
    for (NSString *value in values) if (![value canBeConvertedToEncoding:encoding]) {
        CDMSetError(error, 10, [NSString stringWithFormat:@"CD-TEXTで表現できない文字があります: %@", value]); return nil;
    }
    DRCDTextBlock *block = [[DRCDTextBlock alloc] initWithLanguage:metadata[@"language"] ?: @"" encoding:encoding];
    NSDictionary *keys = @{
        @"title": DRCDTextTitleKey, @"performer": DRCDTextPerformerKey, @"songwriter": DRCDTextSongwriterKey,
        @"composer": DRCDTextComposerKey, @"arranger": DRCDTextArrangerKey,
        @"message": DRCDTextSpecialMessageKey, @"mcn": DRCDTextMCNISRCKey, @"isrc": DRCDTextMCNISRCKey
    };
    NSDictionary *disc = @{
        @"title": metadata[@"discTitle"] ?: @"", @"performer": metadata[@"discPerformer"] ?: @"",
        @"songwriter": metadata[@"songwriter"] ?: @"", @"composer": metadata[@"composer"] ?: @"",
        @"arranger": metadata[@"arranger"] ?: @"", @"message": metadata[@"message"] ?: @"",
        @"mcn": metadata[@"mcn"] ?: @""
    };
    for (NSString *name in disc) if ([disc[name] length]) [block setObject:disc[name] forKey:keys[name] ofTrack:0];
    NSArray<NSDictionary *> *tracks = metadata[@"tracks"] ?: @[];
    [tracks enumerateObjectsUsingBlock:^(NSDictionary *track, NSUInteger index, BOOL *stop) {
        for (NSString *name in @[@"title", @"performer", @"songwriter", @"composer", @"arranger", @"isrc"])
            if ([track[name] length]) [block setObject:track[name] forKey:keys[name] ofTrack:index + 1];
    }];
    NSUInteger truncated = [block flatten];
    if (truncated) { CDMSetError(error, 11, [NSString stringWithFormat:@"CD-TEXT容量を%lu bytes超過しています", (unsigned long)truncated]); return nil; }
    return block;
}
