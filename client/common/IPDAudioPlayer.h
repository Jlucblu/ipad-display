// Plays streamed PCM (signed 16-bit little-endian, interleaved) with a small jitter buffer.
#import <Foundation/Foundation.h>

@interface IPDAudioPlayer : NSObject
// (Re)starts output for the given format; a no-op if it is already running with it.
- (void)configureRate:(uint32_t)rate channels:(uint32_t)channels;
// Queues samples; call from a single producer thread.
- (void)push:(const void *)pcm length:(size_t)bytes;
- (void)stop;
// The app went to the background: stop output but keep the format (pushes are dropped meanwhile);
// -resume starts it again. A format configured while paused is kept for -resume.
- (void)pause;
- (void)resume;
@end
