// Plays streamed Opus or PCM (signed 16-bit little-endian, interleaved) with a small jitter buffer.
#import <Foundation/Foundation.h>

@interface IPDAudioPlayer : NSObject
// (Re)starts output for the given format and codec (IPD_CODEC_PCM / IPD_CODEC_OPUS); a no-op if it is
// already running with them.
- (void)configureRate:(uint32_t)rate channels:(uint32_t)channels codec:(uint8_t)codec;
// Queues one packet (PCM or Opus, as configured); call from a single producer thread.
- (void)push:(const void *)packet length:(size_t)bytes;
// `count` packets were lost on the way (UDP): Opus conceals them, PCM leaves the gap.
- (void)pushLost:(int)count;
// What happened since the last call (packets, losses, underruns, skips, buffer), nil if no audio played.
- (NSString *)takeStats;
- (void)stop;
// The app went to the background: stop output but keep the format (pushes are dropped meanwhile);
// -resume starts it again. A format configured while paused is kept for -resume.
- (void)pause;
- (void)resume;
@end
