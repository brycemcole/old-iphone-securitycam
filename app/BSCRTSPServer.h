#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

@interface BSCRTSPServer : NSObject

/// Adds a G.711 mu-law audio track (trackID=1) to the SDP. Set before start.
@property (nonatomic, assign) BOOL audioEnabled;

- (instancetype)initWithPort:(uint16_t)port fps:(int)fps;
- (BOOL)start:(NSError **)error;
- (void)stop;
- (void)updateSPS:(NSData *)sps pps:(NSData *)pps;
- (void)broadcastNALUnits:(NSArray<NSData *> *)nalUnits keyframe:(BOOL)keyframe pts:(CMTime)pts;
/// One 20 ms packet of PCMU from the audio capture thread.
- (void)broadcastAudioPCMU:(NSData *)pcmu;

@end

NS_ASSUME_NONNULL_END
