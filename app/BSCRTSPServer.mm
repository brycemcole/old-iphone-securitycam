#import "BSCRTSPServer.h"
#import "BSCVideoEncoder.h"
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <signal.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

// Media and RTSP responses for a client are written on its own serial sendQueue,
// never on the encoder's callback thread: a client that stops reading must not be
// able to stall video encoding. The fd is only closed on sendQueue, after every
// queued write, so a recycled fd number can never receive stray bytes.
static BOOL BSCWriteAll(int fd, const void *bytes, size_t length);
static const NSUInteger kBSCMaxPendingBytes = 1024 * 1024;

@interface BSCRTSPClient : NSObject
@property (atomic, assign) int fd;
@property (atomic, assign) BOOL playing;
@property (atomic, assign) BOOL closing;
@property (nonatomic, assign) uint16_t sequence;
@property (nonatomic, assign) uint32_t ssrc;
@property (atomic, assign) int videoChannel;
@property (atomic, assign) int audioChannel; // -1 until the client sets up the audio track
@property (nonatomic, assign) uint16_t audioSequence;
@property (nonatomic, assign) uint32_t audioSSRC;
@property (nonatomic, copy) NSString *session;
@property (nonatomic, strong) dispatch_queue_t sendQueue;
@property (nonatomic, assign) NSUInteger pendingBytes;
@end

@implementation BSCRTSPClient
@end

@interface BSCRTSPServer ()
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, assign) int fps;
@property (nonatomic, assign) int listenFD;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, strong) NSMutableArray<BSCRTSPClient *> *clients;
@property (nonatomic, strong) NSData *sps;
@property (nonatomic, strong) NSData *pps;
@property (nonatomic, assign) CMTime basePTS;
@property (nonatomic, assign) BOOL hasBasePTS;
@property (nonatomic, assign) uint32_t timestampOffset;
@property (nonatomic, assign) uint32_t lastTimestamp;
@property (nonatomic, assign) uint32_t audioTimestamp;
@end

@implementation BSCRTSPServer

static NSString *BSCLocalWiFiAddress(void) {
	struct ifaddrs *interfaces = NULL;
	if (getifaddrs(&interfaces) != 0) {
		return @"0.0.0.0";
	}

	NSString *address = @"0.0.0.0";
	for (struct ifaddrs *interface = interfaces; interface; interface = interface->ifa_next) {
		if (!interface->ifa_addr || interface->ifa_addr->sa_family != AF_INET) {
			continue;
		}
		if (strcmp(interface->ifa_name, "en0") != 0) {
			continue;
		}
		char buffer[INET_ADDRSTRLEN] = {0};
		struct sockaddr_in *socketAddress = (struct sockaddr_in *)interface->ifa_addr;
		if (inet_ntop(AF_INET, &socketAddress->sin_addr, buffer, sizeof(buffer))) {
			address = [NSString stringWithUTF8String:buffer];
			break;
		}
	}
	freeifaddrs(interfaces);
	return address;
}

static void BSCConfigureClientSocket(int fd) {
	int yes = 1;
#ifdef SO_NOSIGPIPE
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
	struct timeval timeout;
	timeout.tv_sec = 2;
	timeout.tv_usec = 0;
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

- (instancetype)initWithPort:(uint16_t)port fps:(int)fps {
	self = [super init];
	if (self) {
		_port = port;
		_fps = MAX(1, fps);
		_listenFD = -1;
		_clients = [NSMutableArray array];
		_audioTimestamp = arc4random();
	}
	return self;
}

- (BOOL)start:(NSError **)error {
	signal(SIGPIPE, SIG_IGN);
	self.listenFD = socket(AF_INET, SOCK_STREAM, 0);
	if (self.listenFD < 0) {
		return [self fail:error message:@"RTSP socket() failed"];
	}

	int yes = 1;
	setsockopt(self.listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
	BSCConfigureClientSocket(self.listenFD);

	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_ANY);
	addr.sin_port = htons(self.port);

	if (bind(self.listenFD, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		return [self fail:error message:@"RTSP bind() failed"];
	}
	if (listen(self.listenFD, 4) < 0) {
		return [self fail:error message:@"RTSP listen() failed"];
	}

	self.running = YES;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		[self acceptLoop];
	});
	return YES;
}

- (BOOL)fail:(NSError **)error message:(NSString *)message {
	if (error) {
		*error = [NSError errorWithDomain:@"BSCRTSPServer" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
	}
	[self stop];
	return NO;
}

- (void)stop {
	self.running = NO;
	if (self.listenFD >= 0) {
		close(self.listenFD);
		self.listenFD = -1;
	}
	@synchronized (self.clients) {
		for (BSCRTSPClient *client in self.clients) {
			[self closeClient:client reason:nil];
		}
		[self.clients removeAllObjects];
	}
}

// Stops media to the client and unblocks its reader; the fd itself is closed on
// the client's sendQueue once queued writes (which now fail fast) have drained.
- (void)closeClient:(BSCRTSPClient *)client reason:(nullable NSString *)reason {
	@synchronized (client) {
		client.playing = NO;
		if (client.closing) {
			return;
		}
		client.closing = YES;
	}
	if (reason.length) {
		NSLog(@"[SecurityCam] dropping RTSP client: %@", reason);
		[BSCVideoEncoder recordEvent:[NSString stringWithFormat:@"rtsp client dropped: %@", reason]];
	}
	int fd = client.fd;
	if (fd >= 0) {
		shutdown(fd, SHUT_RDWR);
	}
	dispatch_async(client.sendQueue, ^{
		if (client.fd >= 0) {
			close(client.fd);
			client.fd = -1;
		}
	});
}

// Queues bytes for the client without blocking the caller.
- (void)enqueueData:(NSData *)data client:(BSCRTSPClient *)client {
	NSUInteger length = data.length;
	BOOL overflow = NO;
	@synchronized (client) {
		if (client.closing) {
			return;
		}
		if (client.pendingBytes + length > kBSCMaxPendingBytes) {
			overflow = YES;
		} else {
			client.pendingBytes += length;
		}
	}
	if (overflow) {
		[self closeClient:client reason:[NSString stringWithFormat:@"send backlog over %lu bytes", (unsigned long)kBSCMaxPendingBytes]];
		return;
	}
	dispatch_async(client.sendQueue, ^{
		BOOL ok = NO;
		int fd = client.fd;
		if (fd >= 0 && !client.closing) {
			ok = BSCWriteAll(fd, data.bytes, data.length);
		}
		@synchronized (client) {
			client.pendingBytes -= length;
		}
		if (!ok && !client.closing) {
			[self closeClient:client reason:@"send failed or timed out"];
		}
	});
}

- (void)acceptLoop {
	while (self.running) {
		int fd = accept(self.listenFD, NULL, NULL);
		if (fd < 0) {
			continue;
		}
		BSCConfigureClientSocket(fd);
		BSCRTSPClient *client = [BSCRTSPClient new];
		client.fd = fd;
		client.sendQueue = dispatch_queue_create("com.github.bryce.securitycam.rtsp-client", DISPATCH_QUEUE_SERIAL);
		client.session = [NSString stringWithFormat:@"%u", arc4random()];
		client.sequence = (uint16_t)(arc4random() & 0xffff);
		client.ssrc = arc4random();
		client.videoChannel = 0;
		client.audioChannel = -1;
		client.audioSequence = (uint16_t)(arc4random() & 0xffff);
		client.audioSSRC = arc4random();
		@synchronized (self.clients) {
			[self.clients addObject:client];
		}
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
			[self handleClient:client];
		});
	}
}

- (void)handleClient:(BSCRTSPClient *)client {
	@autoreleasepool {
		NSMutableData *buffer = [NSMutableData data];
		while (self.running && client.fd >= 0) {
			char chunk[2048];
			ssize_t count = recv(client.fd, chunk, sizeof(chunk), 0);
			if (count <= 0) {
				break;
			}
			[buffer appendBytes:chunk length:(NSUInteger)count];
			// Handle every complete request in the buffer: a client may pipeline
			// several in one packet.
			BOOL keepGoing = YES;
			while (keepGoing) {
				NSRange end = [buffer rangeOfData:[NSData dataWithBytes:"\r\n\r\n" length:4] options:0 range:NSMakeRange(0, buffer.length)];
				if (end.location == NSNotFound) {
					break;
				}
				NSUInteger requestLength = end.location + 4;
				NSString *request = [[NSString alloc] initWithData:[buffer subdataWithRange:NSMakeRange(0, requestLength)] encoding:NSUTF8StringEncoding];
				[buffer replaceBytesInRange:NSMakeRange(0, requestLength) withBytes:NULL length:0];
				if (request && ![self handleRequest:request client:client]) {
					keepGoing = NO;
				}
			}
			if (!keepGoing) {
				break;
			}
		}
		[self closeClient:client reason:nil];
		@synchronized (self.clients) {
			[self.clients removeObject:client];
		}
	}
}

- (BOOL)handleRequest:(NSString *)request client:(BSCRTSPClient *)client {
	NSArray<NSString *> *lines = [request componentsSeparatedByString:@"\r\n"];
	NSString *first = lines.firstObject ?: @"";
	NSString *method = [[first componentsSeparatedByString:@" "] firstObject] ?: @"";
	NSString *cseq = [self header:@"CSeq" lines:lines] ?: @"1";

	if ([method isEqualToString:@"OPTIONS"]) {
		return [self writeString:[NSString stringWithFormat:@"RTSP/1.0 200 OK\r\nCSeq: %@\r\nPublic: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n\r\n", cseq] client:client];
	}
	if ([method isEqualToString:@"DESCRIBE"]) {
		NSString *sdp = [self sdp];
		NSString *response = [NSString stringWithFormat:
							  @"RTSP/1.0 200 OK\r\nCSeq: %@\r\nContent-Type: application/sdp\r\nContent-Length: %lu\r\n\r\n%@",
							  cseq, (unsigned long)[sdp dataUsingEncoding:NSUTF8StringEncoding].length, sdp];
		return [self writeString:response client:client];
	}
	if ([method isEqualToString:@"SETUP"]) {
		NSArray<NSString *> *requestLine = [first componentsSeparatedByString:@" "];
		NSString *url = requestLine.count > 1 ? requestLine[1] : @"";
		BOOL audio = [url hasSuffix:@"trackID=1"];
		if (audio && !self.audioEnabled) {
			return [self writeString:[NSString stringWithFormat:@"RTSP/1.0 404 Not Found\r\nCSeq: %@\r\n\r\n", cseq] client:client];
		}
		// Use the interleaved channels the client asked for, else 0-1 / 2-3.
		int channel = audio ? 2 : 0;
		NSString *transport = [self header:@"Transport" lines:lines] ?: @"";
		NSRange interleaved = [transport rangeOfString:@"interleaved="];
		if (interleaved.location != NSNotFound) {
			channel = [[transport substringFromIndex:NSMaxRange(interleaved)] intValue];
		}
		if (audio) {
			client.audioChannel = channel;
		} else {
			client.videoChannel = channel;
		}
		NSString *response = [NSString stringWithFormat:
							  @"RTSP/1.0 200 OK\r\nCSeq: %@\r\nTransport: RTP/AVP/TCP;unicast;interleaved=%d-%d;ssrc=%08x\r\nSession: %@\r\n\r\n",
							  cseq, channel, channel + 1, audio ? client.audioSSRC : client.ssrc, client.session];
		return [self writeString:response client:client];
	}
	if ([method isEqualToString:@"PLAY"]) {
		NSString *base = [NSString stringWithFormat:@"rtsp://%@:%u/live", BSCLocalWiFiAddress(), self.port];
		NSString *rtpInfo = [NSString stringWithFormat:@"url=%@/trackID=0", base];
		if (client.audioChannel >= 0) {
			rtpInfo = [rtpInfo stringByAppendingFormat:@",url=%@/trackID=1", base];
		}
		NSString *response = [NSString stringWithFormat:@"RTSP/1.0 200 OK\r\nCSeq: %@\r\nSession: %@\r\nRTP-Info: %@\r\n\r\n", cseq, client.session, rtpInfo];
		// Reply first so no RTP packet can precede the PLAY response on the wire.
		if (![self writeString:response client:client]) {
			return NO;
		}
		client.playing = YES;
		return YES;
	}
	if ([method isEqualToString:@"TEARDOWN"]) {
		[self writeString:[NSString stringWithFormat:@"RTSP/1.0 200 OK\r\nCSeq: %@\r\nSession: %@\r\n\r\n", cseq, client.session] client:client];
		return NO;
	}

	return [self writeString:[NSString stringWithFormat:@"RTSP/1.0 405 Method Not Allowed\r\nCSeq: %@\r\n\r\n", cseq] client:client];
}

- (NSString *)header:(NSString *)name lines:(NSArray<NSString *> *)lines {
	NSString *prefix = [[name stringByAppendingString:@":"] lowercaseString];
	for (NSString *line in lines) {
		if ([[line lowercaseString] hasPrefix:prefix]) {
			return [[line substringFromIndex:name.length + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
		}
	}
	return nil;
}

- (NSString *)sdp {
	NSString *fmtp = @"a=fmtp:96 packetization-mode=1;profile-level-id=42e01f\r\n";
	if (self.sps.length && self.pps.length) {
		fmtp = [NSString stringWithFormat:@"a=fmtp:96 packetization-mode=1;profile-level-id=42e01f;sprop-parameter-sets=%@,%@\r\n",
				[self.sps base64EncodedStringWithOptions:0],
				[self.pps base64EncodedStringWithOptions:0]];
	}
	// Audio is G.711 mu-law (static payload type 0): WebRTC plays it as is,
	// so Home Assistant's live view needs no transcoding.
	NSString *audio = self.audioEnabled
		? @"m=audio 0 RTP/AVP/TCP 0\r\n"
		  "a=rtpmap:0 PCMU/8000\r\n"
		  "a=control:trackID=1\r\n"
		: @"";
	return [NSString stringWithFormat:
			@"v=0\r\n"
			"o=- 0 0 IN IP4 0.0.0.0\r\n"
			"s=Old iPhone SecurityCam\r\n"
			"t=0 0\r\n"
			"a=control:*\r\n"
			"m=video 0 RTP/AVP/TCP 96\r\n"
			"a=rtpmap:96 H264/90000\r\n"
			"%@"
			"a=control:trackID=0\r\n"
			"%@", fmtp, audio];
}

- (BOOL)writeString:(NSString *)string client:(BSCRTSPClient *)client {
	NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
	__block BOOL ok = NO;
	dispatch_sync(client.sendQueue, ^{
		int fd = client.fd;
		ok = fd >= 0 && !client.closing && BSCWriteAll(fd, data.bytes, data.length);
	});
	return ok;
}

static BOOL BSCWriteAll(int fd, const void *bytes, size_t length) {
	const uint8_t *cursor = (const uint8_t *)bytes;
	size_t remaining = length;
	while (remaining > 0) {
		ssize_t wrote = send(fd, cursor, remaining, 0);
		if (wrote <= 0) {
			return NO;
		}
		cursor += wrote;
		remaining -= (size_t)wrote;
	}
	return YES;
}

- (void)updateSPS:(NSData *)sps pps:(NSData *)pps {
	@synchronized (self) {
		self.sps = sps;
		self.pps = pps;
	}
}

- (void)broadcastNALUnits:(NSArray<NSData *> *)nalUnits keyframe:(BOOL)keyframe pts:(CMTime)pts {
	NSMutableArray<NSData *> *units = [NSMutableArray array];
	@synchronized (self) {
		if (keyframe && self.sps.length && self.pps.length) {
			[units addObject:self.sps];
			[units addObject:self.pps];
		}
	}
	[units addObjectsFromArray:nalUnits];
	if (!units.count) {
		return;
	}

	// pts runs on the capture clock (seconds since the phone booted). Times
	// 90 kHz that passes UINT32_MAX after 13.26 h of phone uptime, and the
	// double -> uint32_t cast then saturates on ARM: every frame got
	// 0xFFFFFFFF, so clients saw "No dts" and could not play. Count from the
	// first frame instead and let the 32-bit value wrap, as RTP expects.
	uint32_t timestamp = 0;
	if (CMTIME_IS_NUMERIC(pts)) {
		if (!self.hasBasePTS) {
			self.basePTS = pts;
			self.hasBasePTS = YES;
		}
		double elapsed = CMTimeGetSeconds(CMTimeSubtract(pts, self.basePTS));
		if (elapsed < 0) {
			// The capture clock moved back (capture restarted): rebase.
			self.basePTS = pts;
			self.timestampOffset = self.lastTimestamp + (uint32_t)(90000 / MAX(1, self.fps));
			elapsed = 0;
		}
		uint64_t ticks = (uint64_t)llround(elapsed * 90000.0);
		timestamp = self.timestampOffset + (uint32_t)(ticks & 0xFFFFFFFFull);
	} else {
		timestamp = self.lastTimestamp + (uint32_t)(90000 / MAX(1, self.fps));
	}
	self.lastTimestamp = timestamp;

	NSArray<BSCRTSPClient *> *clients = nil;
	@synchronized (self.clients) {
		clients = [self.clients copy];
	}
	for (BSCRTSPClient *client in clients) {
		if (!client.playing || client.closing || client.fd < 0) {
			continue;
		}
		for (NSUInteger i = 0; i < units.count; i++) {
			BOOL marker = (i == units.count - 1);
			[self sendNALUnit:units[i] timestamp:timestamp marker:marker client:client];
		}
	}
}

- (void)sendNALUnit:(NSData *)nalu timestamp:(uint32_t)timestamp marker:(BOOL)marker client:(BSCRTSPClient *)client {
	const uint8_t *bytes = (const uint8_t *)nalu.bytes;
	NSUInteger length = nalu.length;
	if (length <= 0) {
		return;
	}

	const NSUInteger maxPayload = 1200;
	if (length <= maxPayload) {
		[self sendVideoPayload:bytes length:length timestamp:timestamp marker:marker client:client];
		return;
	}

	uint8_t nalHeader = bytes[0];
	uint8_t fuIndicator = (nalHeader & 0xe0) | 28;
	uint8_t nalType = nalHeader & 0x1f;
	NSUInteger offset = 1;
	while (offset < length) {
		NSUInteger chunk = MIN(maxPayload - 2, length - offset);
		BOOL start = (offset == 1);
		BOOL end = (offset + chunk >= length);
		uint8_t header[2] = {
			fuIndicator,
			(uint8_t)((start ? 0x80 : 0x00) | (end ? 0x40 : 0x00) | nalType)
		};
		NSMutableData *payload = [NSMutableData dataWithBytes:header length:2];
		[payload appendBytes:bytes + offset length:chunk];
		[self sendVideoPayload:(const uint8_t *)payload.bytes length:payload.length timestamp:timestamp marker:(marker && end) client:client];
		offset += chunk;
	}
}

- (void)broadcastAudioPCMU:(NSData *)pcmu {
	if (!pcmu.length) {
		return;
	}
	uint32_t timestamp = self.audioTimestamp;
	self.audioTimestamp = timestamp + (uint32_t)pcmu.length; // 1 byte per sample at 8 kHz

	NSArray<BSCRTSPClient *> *clients = nil;
	@synchronized (self.clients) {
		clients = [self.clients copy];
	}
	for (BSCRTSPClient *client in clients) {
		int channel = client.audioChannel;
		if (!client.playing || client.closing || client.fd < 0 || channel < 0) {
			continue;
		}
		[self sendRTPPayload:(const uint8_t *)pcmu.bytes length:pcmu.length payloadType:0 timestamp:timestamp
					  marker:NO sequence:client.audioSequence++ ssrc:client.audioSSRC channel:(uint8_t)channel client:client];
	}
}

- (void)sendVideoPayload:(const uint8_t *)payload length:(NSUInteger)payloadLength timestamp:(uint32_t)timestamp marker:(BOOL)marker client:(BSCRTSPClient *)client {
	[self sendRTPPayload:payload length:payloadLength payloadType:96 timestamp:timestamp
				  marker:marker sequence:client.sequence++ ssrc:client.ssrc channel:(uint8_t)client.videoChannel client:client];
}

- (void)sendRTPPayload:(const uint8_t *)payload length:(NSUInteger)payloadLength payloadType:(uint8_t)payloadType timestamp:(uint32_t)timestamp
				marker:(BOOL)marker sequence:(uint16_t)sequence ssrc:(uint32_t)ssrcValue channel:(uint8_t)channel client:(BSCRTSPClient *)client {
	uint8_t header[12];
	memset(header, 0, sizeof(header));
	header[0] = 0x80;
	header[1] = (uint8_t)(payloadType | (marker ? 0x80 : 0x00));
	uint16_t seq = htons(sequence);
	uint32_t ts = htonl(timestamp);
	uint32_t ssrc = htonl(ssrcValue);
	memcpy(header + 2, &seq, sizeof(seq));
	memcpy(header + 4, &ts, sizeof(ts));
	memcpy(header + 8, &ssrc, sizeof(ssrc));

	uint16_t packetLength = (uint16_t)(sizeof(header) + payloadLength);
	uint8_t interleaved[4] = {'$', channel, (uint8_t)(packetLength >> 8), (uint8_t)(packetLength & 0xff)};
	NSMutableData *packet = [NSMutableData dataWithBytes:interleaved length:sizeof(interleaved)];
	[packet appendBytes:header length:sizeof(header)];
	[packet appendBytes:payload length:payloadLength];

	[self enqueueData:packet client:client];
}

- (void)dealloc {
	[self stop];
}

@end
