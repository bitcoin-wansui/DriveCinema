#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Captures the first non-dark frame libVLC delivers from the opening, without thumbnailer's automatic seeking.
/// Black or fading openings are decoded past; if none is bright enough, the brightest frame seen is used.
@interface DCVideoFrameCapture : NSObject
- (void)startWithURL:(nullable NSURL *)url
             stream:(nullable NSInputStream *)stream
             length:(uint64_t)length
         completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion;
/// Decode a frame at a scrub position without needing a visible video view.
- (void)captureFrameWithURL:(nullable NSURL *)url
                    stream:(nullable NSInputStream *)stream
                    length:(uint64_t)length
                      time:(NSTimeInterval)time
                completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion
    NS_SWIFT_NAME(capture(url:stream:length:time:completion:));
/// Delivers the brightest frame seen so far, or fails when no frame has been decoded.
- (void)finishWithBestFrame;
- (void)cancel;
@end

/// Reusable headless libVLC session for scrub-preview decoding across seeks without reopening the container.
@interface DCVideoScrubSession : NSObject
- (instancetype)initWithURL:(nullable NSURL *)url
                     stream:(nullable NSInputStream *)stream
                     length:(uint64_t)length NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (void)captureAtTime:(NSTimeInterval)time
             fastSeek:(BOOL)fastSeek
           completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion
    NS_SWIFT_NAME(capture(at:fastSeek:completion:));
- (void)cancelCurrent;
- (void)invalidate;
@end
NS_ASSUME_NONNULL_END
