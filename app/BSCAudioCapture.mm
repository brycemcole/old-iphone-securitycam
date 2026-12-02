#import "BSCAudioCapture.h"
#import "BSCVideoEncoder.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <math.h>

const double BSCAudioSampleRate = 8000.0;
const uint32_t BSCAudioSamplesPerPacket = 160;
static const int kBSCAudioBufferCount = 4;

// G.711 mu-law encoder (ITU-T G.711, the classic Sun g711.c algorithm).
static uint8_t BSCLinearToMuLaw(int16_t sample) {
	const int bias = 0x84;
	const int clip = 32635;
	int pcm = sample;
	int sign = (pcm >> 8) & 0x80;
	if (sign) {
		pcm = -pcm;
	}
	if (pcm > clip) {
		pcm = clip;
	}
	pcm += bias;
	int exponent = 7;
	for (int mask = 0x4000; (pcm & mask) == 0 && exponent > 0; mask >>= 1) {
		exponent--;
	}
	int mantissa = (pcm >> (exponent + 3)) & 0x0F;
	return (uint8_t)~(sign | (exponent << 4) | mantissa);
}

@interface BSCAudioCapture ()
@property (nonatomic, assign) AudioQueueRef queue;
@property (nonatomic, assign, readwrite, getter=isRunning) BOOL running;
@property (nonatomic, assign) BOOL wanted;
@property (nonatomic, assign, readwrite) NSUInteger packetCount;
@property (nonatomic, assign, readwrite) NSTimeInterval lastPacketAt;
@property (nonatomic, assign, readwrite) float levelDB;
@property (nonatomic, readwrite, copy) NSString *permission;
@property (nonatomic, readwrite, copy) NSString *lastEvent;
@property (nonatomic, readwrite, copy) NSString *inputDescription;
@property (nonatomic, assign) double levelSumSquares;
@property (nonatomic, assign) uint32_t levelSamples;
@property (nonatomic, assign) NSTimeInterval lastStartAttemptAt;
@property (nonatomic, strong) dispatch_queue_t controlQueue;
@end

@implementation BSCAudioCapture

// Opt-in: the RTSP server has no authentication, so anyone who can reach the
// phone could listen. Turn it on with `camera-mode set AudioEnabled 1`.
+ (BOOL)isEnabledInState:(NSDictionary *)state {
	return [state[@"AudioEnabled"] boolValue];
}

+ (void)configureSharedAudioSession {
	AVAudioSession *session = [AVAudioSession sharedInstance];
	NSError *error = nil;
	// MixWithOthers keeps the silent keepalive and capture from fighting other
	// audio; DefaultToSpeaker stops PlayAndRecord routing output to the earpiece.
	if (![session setCategory:AVAudioSessionCategoryPlayAndRecord
				  withOptions:AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDefaultToSpeaker
						error:&error]) {
		NSLog(@"[SecurityCam] audio session category error: %@", error);
	}
	[session setPreferredSampleRate:BSCAudioSampleRate * 6 error:nil];
	[session setPreferredIOBufferDuration:0.02 error:nil];
	error = nil;
	if (![session setActive:YES error:&error]) {
		NSLog(@"[SecurityCam] audio session activate error: %@", error);
	}
	[self preferRearMicrophone];
}

// The camera faces backwards, so listen with the mic next to it when there is one.
+ (void)preferRearMicrophone {
	AVAudioSession *session = [AVAudioSession sharedInstance];
	for (AVAudioSessionPortDescription *port in session.availableInputs) {
		if (![port.portType isEqualToString:AVAudioSessionPortBuiltInMic]) {
			continue;
		}
		[session setPreferredInput:port error:nil];
		for (AVAudioSessionDataSourceDescription *source in port.dataSources) {
			if ([source.orientation isEqualToString:AVAudioSessionOrientationBack]) {
				[port setPreferredDataSource:source error:nil];
				return;
			}
		}
		return;
	}
}

- (instancetype)init {
	self = [super init];
	if (self) {
		_levelDB = -120.0f;
		_permission = @"unknown";
		_lastEvent = @"";
		_inputDescription = @"";
		_controlQueue = dispatch_queue_create("com.github.bryce.securitycam.audio", DISPATCH_QUEUE_SERIAL);
		NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
		[center addObserver:self selector:@selector(audioSessionInterrupted:) name:AVAudioSessionInterruptionNotification object:nil];
		[center addObserver:self selector:@selector(mediaServicesReset:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
	}
	return self;
}

- (void)recordEvent:(NSString *)event {
	self.lastEvent = event;
	NSLog(@"[SecurityCam] audio: %@", event);
	[BSCVideoEncoder recordEvent:[@"audio " stringByAppendingString:event]];
}

- (void)start {
	self.wanted = YES;
	AVAudioSession *session = [AVAudioSession sharedInstance];
	switch (session.recordPermission) {
		case AVAudioSessionRecordPermissionGranted:
			self.permission = @"granted";
			break;
		case AVAudioSessionRecordPermissionDenied:
			self.permission = @"denied";
			[self recordEvent:@"microphone permission denied"];
			return;
		default: {
			// Ask without blocking: the alert needs the main thread.
			self.permission = @"asking";
			[self recordEvent:@"awaiting microphone permission"];
			__weak __typeof(self) weakSelf = self;
			[session requestRecordPermission:^(BOOL granted) {
				__strong __typeof(weakSelf) strongSelf = weakSelf;
				strongSelf.permission = granted ? @"granted" : @"denied";
				if (granted && strongSelf.wanted) {
					dispatch_async(strongSelf.controlQueue, ^{
						[strongSelf startQueue];
					});
				}
			}];
			return;
		}
	}
	dispatch_async(self.controlQueue, ^{
		[self startQueue];
	});
}

- (void)stop {
	self.wanted = NO;
	dispatch_sync(self.controlQueue, ^{
		[self disposeQueue];
	});
}

- (void)checkHealth {
	if (!self.wanted || ![self.permission isEqualToString:@"granted"]) {
		return;
	}
	NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
	BOOL stalled = !self.running || (self.lastPacketAt > 0 && now - self.lastPacketAt > 5.0) ||
		(self.lastPacketAt == 0 && now - self.lastStartAttemptAt > 10.0);
	if (!stalled || now - self.lastStartAttemptAt < 10.0) {
		return;
	}
	dispatch_async(self.controlQueue, ^{
		[self recordEvent:@"no audio packets, restarting capture"];
		[self disposeQueue];
		[self startQueue];
	});
}

// controlQueue only.
- (void)startQueue {
	if (self.queue || !self.wanted) {
		return;
	}
	self.lastStartAttemptAt = [[NSDate date] timeIntervalSince1970];
	[BSCAudioCapture configureSharedAudioSession];

	AudioStreamBasicDescription format = {0};
	format.mSampleRate = BSCAudioSampleRate;
	format.mFormatID = kAudioFormatLinearPCM;
	format.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
	format.mChannelsPerFrame = 1;
	format.mBitsPerChannel = 16;
	format.mBytesPerFrame = 2;
	format.mFramesPerPacket = 1;
	format.mBytesPerPacket = 2;

	AudioQueueRef queue = NULL;
	OSStatus status = AudioQueueNewInput(&format, BSCAudioInputCallback, (__bridge void *)self, NULL, kCFRunLoopCommonModes, 0, &queue);
	if (status != noErr || !queue) {
		[self recordEvent:[NSString stringWithFormat:@"AudioQueueNewInput failed %d", (int)status]];
		return;
	}
	UInt32 bufferBytes = BSCAudioSamplesPerPacket * format.mBytesPerFrame;
	for (int i = 0; i < kBSCAudioBufferCount; i++) {
		AudioQueueBufferRef buffer = NULL;
		if (AudioQueueAllocateBuffer(queue, bufferBytes, &buffer) == noErr) {
			AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
		}
	}
	status = AudioQueueStart(queue, NULL);
	if (status != noErr) {
		[self recordEvent:[NSString stringWithFormat:@"AudioQueueStart failed %d", (int)status]];
		AudioQueueDispose(queue, true);
		return;
	}
	self.queue = queue;
	self.running = YES;

	AVAudioSessionPortDescription *input = [AVAudioSession sharedInstance].currentRoute.inputs.firstObject;
	self.inputDescription = [NSString stringWithFormat:@"%@%@%@",
							 input.portName ?: @"none",
							 input.selectedDataSource ? @" / " : @"",
							 input.selectedDataSource.dataSourceName ?: @""];
	[self recordEvent:[NSString stringWithFormat:@"capture started (%@)", self.inputDescription]];
}

// controlQueue only.
- (void)disposeQueue {
	AudioQueueRef queue = self.queue;
	self.queue = NULL;
	self.running = NO;
	if (queue) {
		AudioQueueStop(queue, true);
		AudioQueueDispose(queue, true);
	}
}

static void BSCAudioInputCallback(void *userData,
								  AudioQueueRef queue,
								  AudioQueueBufferRef buffer,
								  __unused const AudioTimeStamp *startTime,
								  UInt32 packetCount,
								  __unused const AudioStreamPacketDescription *packetDescriptions) {
	BSCAudioCapture *capture = (__bridge BSCAudioCapture *)userData;
	if (packetCount > 0) {
		[capture handleSamples:(const int16_t *)buffer->mAudioData count:buffer->mAudioDataByteSize / 2];
	}
	if (capture.queue == queue) {
		AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
	}
}

- (void)handleSamples:(const int16_t *)samples count:(UInt32)count {
	if (count == 0) {
		return;
	}
	NSMutableData *pcmu = [NSMutableData dataWithLength:count];
	uint8_t *out = (uint8_t *)pcmu.mutableBytes;
	double sumSquares = 0;
	for (UInt32 i = 0; i < count; i++) {
		out[i] = BSCLinearToMuLaw(samples[i]);
		double s = samples[i] / 32768.0;
		sumSquares += s * s;
	}

	self.levelSumSquares += sumSquares;
	self.levelSamples += count;
	if (self.levelSamples >= (uint32_t)BSCAudioSampleRate) {
		double rms = sqrt(self.levelSumSquares / self.levelSamples);
		self.levelDB = rms > 1e-6 ? (float)(20.0 * log10(rms)) : -120.0f;
		self.levelSumSquares = 0;
		self.levelSamples = 0;
	}

	self.packetCount += 1;
	self.lastPacketAt = [[NSDate date] timeIntervalSince1970];
	[self.delegate audioCaptureDidCapturePCMU:pcmu];
}

- (void)audioSessionInterrupted:(NSNotification *)notification {
	AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)[notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
	dispatch_async(self.controlQueue, ^{
		if (type == AVAudioSessionInterruptionTypeBegan) {
			[self recordEvent:@"interrupted"];
			[self disposeQueue];
		} else {
			[self recordEvent:@"interruption ended"];
			[self startQueue];
		}
	});
}

- (void)mediaServicesReset:(__unused NSNotification *)notification {
	dispatch_async(self.controlQueue, ^{
		[self recordEvent:@"media services reset"];
		self.queue = NULL; // the old queue died with mediaserverd
		self.running = NO;
		[self startQueue];
	});
}

- (void)dealloc {
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	AudioQueueRef queue = self.queue;
	if (queue) {
		AudioQueueStop(queue, true);
		AudioQueueDispose(queue, true);
	}
}

@end
