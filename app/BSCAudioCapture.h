#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Sample rate of the captured audio (G.711 is defined at 8 kHz).
extern const double BSCAudioSampleRate;
/// Samples per RTP packet: 20 ms at 8 kHz.
extern const uint32_t BSCAudioSamplesPerPacket;

@protocol BSCAudioCaptureDelegate <NSObject>
/// One packet of G.711 mu-law (PCMU), 1 byte per sample. Called on the audio queue's thread.
- (void)audioCaptureDidCapturePCMU:(NSData *)pcmu;
@end

/// Records the built-in microphone (rear mic where the phone has one) as 8 kHz
/// mono and hands out 20 ms G.711 mu-law packets for the RTSP audio track.
@interface BSCAudioCapture : NSObject

@property (nonatomic, weak) id<BSCAudioCaptureDelegate> delegate;
@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) NSUInteger packetCount;
@property (nonatomic, readonly) NSTimeInterval lastPacketAt;
/// RMS level of the last ~1 s of audio, dBFS (-120 for silence or no audio yet).
@property (nonatomic, readonly) float levelDB;
@property (nonatomic, readonly, copy) NSString *permission;
@property (nonatomic, readonly, copy) NSString *lastEvent;
@property (nonatomic, readonly, copy) NSString *inputDescription;

/// Configures the shared audio session for recording plus the silent keepalive.
+ (void)configureSharedAudioSession;
+ (BOOL)isEnabledInState:(NSDictionary *)state;

- (void)start;
- (void)stop;
/// Restarts capture if it should be running but has produced nothing for a while.
- (void)checkHealth;

@end

NS_ASSUME_NONNULL_END
