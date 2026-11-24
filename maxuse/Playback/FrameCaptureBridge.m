#import "FrameCaptureBridge.h"
#import <TargetConditionals.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wquoted-include-in-framework-header"
#pragma clang diagnostic ignored "-Wdocumentation"
#if TARGET_OS_IPHONE
#import <MobileVLCKit/MobileVLCKit.h>
#include <MobileVLCKit/vlc/libvlc.h>
#include <MobileVLCKit/vlc/libvlc_picture.h>
#include <MobileVLCKit/vlc/libvlc_media.h>
#include <MobileVLCKit/vlc/libvlc_events.h>
#include <MobileVLCKit/vlc/libvlc_renderer_discoverer.h>
#include <MobileVLCKit/vlc/libvlc_media_player.h>
#else
#import <VLCKit/VLCKit.h>
#include <VLCKit/vlc/libvlc.h>
#include <VLCKit/vlc/libvlc_picture.h>
#include <VLCKit/vlc/libvlc_media.h>
#include <VLCKit/vlc/libvlc_events.h>
#include <VLCKit/vlc/libvlc_renderer_discoverer.h>
#include <VLCKit/vlc/libvlc_media_player.h>
#endif
#pragma clang diagnostic pop

static NSData * _Nullable DCEncodeJPEGData(NSData *pixels, unsigned width, unsigned height, unsigned pitch, double quality) {
    if (!pixels || width == 0 || height == 0 || pitch == 0) { return nil; }
    @autoreleasepool {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
        CGImageRef image = provider ? CGImageCreate(width, height, 8, 32, pitch, space,
            (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault, provider, NULL, false, kCGRenderingIntentDefault) : NULL;
        CGDataProviderRelease(provider);
        CGColorSpaceRelease(space);
        if (!image) { return nil; }
        NSMutableData *data = [NSMutableData data];
        CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, NULL);
        BOOL encoded = NO;
        if (destination) {
            CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(quality)});
            encoded = CGImageDestinationFinalize(destination);
            CFRelease(destination);
        }
        CGImageRelease(image);
        return encoded ? data : nil;
    }
}

static libvlc_media_t * _Nullable DCCreateMedia(libvlc_instance_t *instance,
                                                NSURL * _Nullable url,
                                                NSInputStream * _Nullable stream,
                                                libvlc_media_open_cb openCb,
                                                libvlc_media_read_cb readCb,
                                                libvlc_media_seek_cb seekCb,
                                                libvlc_media_close_cb closeCb,
                                                void *opaque) {
    if (stream) {
        return libvlc_media_new_callbacks(instance, openCb, readCb, seekCb, closeCb, opaque);
    }
    if (url.isFileURL) {
        const char *path = url.path.fileSystemRepresentation;
        return path ? libvlc_media_new_path(instance, path) : NULL;
    }
    if (url.absoluteString.UTF8String) {
        return libvlc_media_new_location(instance, url.absoluteString.UTF8String);
    }
    return NULL;
}

@interface DCVideoFrameCapture () {
    libvlc_media_player_t *_player;
    void *_pixels;
    unsigned _width, _height, _pitch;
    uint64_t _length;
    BOOL _finished;
    NSLock *_lock;
    dispatch_semaphore_t _pixelLock;
    dispatch_queue_t _control;
    NSInputStream *_stream;
    void (^_completion)(NSData *, NSError *);
    NSData *_best;
    unsigned _bestWidth, _bestHeight, _bestPitch;
    double _bestLuma;
    unsigned _frames;
    CFAbsoluteTime _firstFrameAt;
    BOOL _thumbnail;
    NSTimeInterval _targetSeconds;
}
- (int)openStreamWithSize:(uint64_t *)size;
- (ssize_t)readStream:(unsigned char *)buffer length:(size_t)length;
- (int)seekStream:(uint64_t)offset;
- (unsigned)configureFormat:(char *)chroma width:(unsigned *)width height:(unsigned *)height pitches:(unsigned *)pitches lines:(unsigned *)lines;
- (void *)lockPixels:(void **)planes;
- (void)unlockPixels:(void *)picture;
- (void)freePixels;
- (void)deliverFrame;
- (void)finishWithData:(NSData *)data error:(NSError *)error;
@end

/// Mean Rec. 601 luma below which an opening frame counts as black or fading in.
static const double DCMinimumLuma = 36;
/// Bounds how far into a dark opening the capture decodes (about 6 s of 24 fps video, so Drive reads stay
/// small even at 4× rate) before settling for the brightest frame.
static const unsigned DCMaximumFrames = 150;
static const CFAbsoluteTime DCMaximumSeconds = 6;

static int streamOpen(void *opaque, void **data, uint64_t *size) {
    DCVideoFrameCapture *capture = (__bridge DCVideoFrameCapture *)opaque;
    *data = opaque;
    // Implemented below so C callbacks can access state without exposing it publicly.
    return (int)[capture openStreamWithSize:size];
}
static ssize_t streamRead(void *opaque, unsigned char *buffer, size_t length) {
    return [(__bridge DCVideoFrameCapture *)opaque readStream:buffer length:length];
}
static int streamSeek(void *opaque, uint64_t offset) {
    return [(__bridge DCVideoFrameCapture *)opaque seekStream:offset];
}
static void streamClose(void *opaque) { /* The owner closes the stream after all VLC workers stop. */ }
static unsigned setupVideo(void **opaque, char *chroma, unsigned *width, unsigned *height, unsigned *pitches, unsigned *lines) {
    return [(__bridge DCVideoFrameCapture *)*opaque configureFormat:chroma width:width height:height pitches:pitches lines:lines];
}
static void cleanupVideo(void *opaque) { [(__bridge DCVideoFrameCapture *)opaque freePixels]; }
static void *lockVideo(void *opaque, void **planes) {
    return [(__bridge DCVideoFrameCapture *)opaque lockPixels:planes];
}
static void unlockVideo(void *opaque, void *picture, void *const *planes) {
    [(__bridge DCVideoFrameCapture *)opaque unlockPixels:picture];
}
static void displayVideo(void *opaque, void *picture) { [(__bridge DCVideoFrameCapture *)opaque deliverFrame]; }

@implementation DCVideoFrameCapture
- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        _pixelLock = dispatch_semaphore_create(1);
        _control = dispatch_queue_create("DriveCinema.first-frame", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}
- (void)dealloc {
    free(_pixels);
    _pixels = NULL;
}
- (void)startWithURL:(NSURL *)url stream:(NSInputStream *)stream length:(uint64_t)length completion:(void (^)(NSData *, NSError *))completion {
    [_lock lock];
    if (_finished) {
        [_lock unlock];
        [stream close];
        completion(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]);
        return;
    }
    _stream = stream; _length = length; _completion = [completion copy];
    [_lock unlock];
    dispatch_async(_control, ^{
        [self->_lock lock]; BOOL finished = self->_finished; [self->_lock unlock];
        if (finished) { return; }
        libvlc_instance_t *instance = [VLCLibrary sharedLibrary].instance;
        libvlc_media_t *media = DCCreateMedia(instance, url, stream, streamOpen, streamRead, streamSeek, streamClose, (__bridge void *)self);
        if (!media) { [self fail]; return; }
        if (self->_thumbnail) {
            const char *options[] = {":no-audio", ":no-spu", ":no-osd", ":avcodec-hw=none", ":avcodec-threads=0", ":no-drop-late-frames", ":no-skip-frames", ":file-caching=50", ":network-caching=100"};
            for (unsigned i = 0; i < sizeof(options) / sizeof(options[0]); ++i) { libvlc_media_add_option(media, options[i]); }
        } else {
            const char *options[] = {":no-audio", ":no-spu", ":avcodec-hw=none", ":avcodec-threads=1", ":no-drop-late-frames", ":no-skip-frames"};
            for (unsigned i = 0; i < sizeof(options) / sizeof(options[0]); ++i) { libvlc_media_add_option(media, options[i]); }
        }
        NSString *start = [NSString stringWithFormat:@":start-time=%.3f", self->_targetSeconds];
        libvlc_media_add_option(media, start.UTF8String);
        libvlc_media_player_t *player = libvlc_media_player_new_from_media(media);
        libvlc_media_release(media);
        if (!player) { [self fail]; return; }
        [self->_lock lock];
        if (self->_finished) {
            [self->_lock unlock];
            libvlc_media_player_release(player);
            return;
        }
        self->_player = player;
        [self->_lock unlock];
        // Pass through dark openings quickly; thumbnails use `:start-time` preroll at 1x rate so libVLC doesn't stall.
        if (!self->_thumbnail) {
            libvlc_media_player_set_rate(player, 4);
        }
        libvlc_video_set_callbacks(player, lockVideo, unlockVideo, displayVideo, (__bridge void *)self);
        libvlc_video_set_format_callbacks(player, setupVideo, cleanupVideo);
        if (libvlc_media_player_play(player) != 0) { [self fail]; }
    });
}
- (void)captureFrameWithURL:(NSURL *)url stream:(NSInputStream *)stream length:(uint64_t)length time:(NSTimeInterval)time completion:(void (^)(NSData *, NSError *))completion {
    _thumbnail = YES; _targetSeconds = MAX(0, time);
    [self startWithURL:url stream:stream length:length completion:completion];
}
- (int)openStreamWithSize:(uint64_t *)size {
    [_stream open]; *size = _length;
    return _stream.streamStatus == NSStreamStatusOpen ? 0 : -1;
}
- (ssize_t)readStream:(unsigned char *)buffer length:(size_t)length { return [_stream read:buffer maxLength:length]; }
- (int)seekStream:(uint64_t)offset { return [_stream setProperty:@(offset) forKey:NSStreamFileCurrentOffsetKey] ? 0 : -1; }
- (unsigned)configureFormat:(char *)chroma width:(unsigned *)width height:(unsigned *)height pitches:(unsigned *)pitches lines:(unsigned *)lines {
    if (!*width || !*height) { return 0; }
    double scale = MIN(1.0, (_thumbnail ? 320.0 : 640.0) / MAX(*width, *height));
    unsigned w = MAX(1, (unsigned)lrint(*width * scale));
    unsigned h = MAX(1, (unsigned)lrint(*height * scale));
    unsigned pitch = ((w * 4) + 31) & ~31u;
    void *buf = calloc(h, pitch);
    if (!buf) { return 0; }
    dispatch_semaphore_wait(_pixelLock, DISPATCH_TIME_FOREVER);
    free(_pixels);
    _width = w; _height = h; _pitch = pitch; _pixels = buf;
    dispatch_semaphore_signal(_pixelLock);
    memcpy(chroma, "RGBA", 4);
    *width = w; *height = h; *pitches = pitch; *lines = h;
    return 1;
}
- (void *)lockPixels:(void **)planes {
    dispatch_semaphore_wait(_pixelLock, DISPATCH_TIME_FOREVER);
    void *p = _pixels;
    *planes = p;
    if (!p) {
        dispatch_semaphore_signal(_pixelLock);
        return NULL;
    }
    return p;
}
- (void)unlockPixels:(void *)picture {
    if (picture != NULL) {
        dispatch_semaphore_signal(_pixelLock);
    }
}
- (void)freePixels {
    dispatch_semaphore_wait(_pixelLock, DISPATCH_TIME_FOREVER);
    free(_pixels); _pixels = NULL;
    _width = 0; _height = 0; _pitch = 0;
    dispatch_semaphore_signal(_pixelLock);
}
- (double)meanLumaForPixels:(const unsigned char *)pixels width:(unsigned)width height:(unsigned)height pitch:(unsigned)pitch {
    double total = 0; unsigned count = 0;
    for (unsigned y = 0; y < height; y += 4) {
        const unsigned char *row = pixels + (size_t)y * pitch;
        for (unsigned x = 0; x < width; x += 4) {
            const unsigned char *p = row + x * 4;
            total += 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]; count += 1;
        }
    }
    return count ? total / count : 0;
}
- (void)deliverFrame {
    [_lock lock];
    BOOL finished = _finished;
    libvlc_media_player_t *player = (!finished && _thumbnail) ? _player : NULL;
    if (player) { libvlc_media_player_retain(player); }
    [_lock unlock];
    if (finished) { return; }
    @autoreleasepool {
        if (_thumbnail) {
            int64_t nowMs = -1;
            if (player) {
                nowMs = libvlc_media_player_get_time(player);
                libvlc_media_player_release(player);
            }
            // Precise seeks decode from an earlier keyframe; wait until the requested position.
            if (nowMs + 120 < _targetSeconds * 1000) { return; }
            dispatch_semaphore_wait(_pixelLock, DISPATCH_TIME_FOREVER);
            if (!_pixels || _width == 0 || _height == 0 || _pitch == 0) {
                dispatch_semaphore_signal(_pixelLock);
                return;
            }
            NSData *snapshot = [NSData dataWithBytes:_pixels length:(size_t)_height * _pitch];
            unsigned w = _width, h = _height, pitch = _pitch;
            dispatch_semaphore_signal(_pixelLock);
            [self finishWithPixels:snapshot width:w height:h pitch:pitch];
            return;
        }
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (_frames++ == 0) { _firstFrameAt = now; }
        dispatch_semaphore_wait(_pixelLock, DISPATCH_TIME_FOREVER);
        if (!_pixels || _width == 0 || _height == 0 || _pitch == 0) {
            dispatch_semaphore_signal(_pixelLock);
            return;
        }
        unsigned w = _width, h = _height, pitch = _pitch;
        double luma = [self meanLumaForPixels:(const unsigned char *)_pixels width:w height:h pitch:pitch];
        NSData *snapshot = [NSData dataWithBytes:_pixels length:(size_t)h * pitch];
        dispatch_semaphore_signal(_pixelLock);
        if (luma >= DCMinimumLuma) {
            [self finishWithPixels:snapshot width:w height:h pitch:pitch];
            return;
        }
        [_lock lock];
        if (!_best || luma > _bestLuma) {
            _best = snapshot;
            _bestWidth = w;
            _bestHeight = h;
            _bestPitch = pitch;
            _bestLuma = luma;
        }
        [_lock unlock];
        if (_frames >= DCMaximumFrames || now - _firstFrameAt >= DCMaximumSeconds) { [self finishWithBestFrame]; }
    }
}
- (void)finishWithBestFrame {
    [_lock lock];
    NSData *best = _best;
    unsigned w = _bestWidth, h = _bestHeight, pitch = _bestPitch;
    [_lock unlock];
    if (best && w > 0 && h > 0 && pitch > 0) { [self finishWithPixels:best width:w height:h pitch:pitch]; }
    else { [self fail]; }
}
- (void)finishWithPixels:(NSData *)pixels width:(unsigned)width height:(unsigned)height pitch:(unsigned)pitch {
    NSData *data = DCEncodeJPEGData(pixels, width, height, pitch, _thumbnail ? 0.78 : 0.85);
    if (data) { [self finishWithData:data error:nil]; } else { [self fail]; }
}
- (void)fail {
    [self finishWithData:nil error:[NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]];
}
- (void)cancel {
    [_lock lock]; NSInputStream *stream = _stream; [_lock unlock];
    [stream close]; // Unblock a pending Drive read before joining VLC's workers.
    [self finishWithData:nil error:[NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]];
}
- (void)finishWithData:(NSData *)data error:(NSError *)error {
    [_lock lock];
    if (_finished) { [_lock unlock]; return; }
    _finished = YES;
    [_lock unlock];
    // The block retains the callback context until libVLC has stopped. Never join on its video callback or main queue.
    dispatch_async(_control, ^{
        [self->_lock lock];
        libvlc_media_player_t *player = self->_player;
        self->_player = NULL;
        [self->_lock unlock];
        if (player) {
            libvlc_media_player_stop(player);
            libvlc_media_player_release(player);
        }
        [self->_stream close];
        [self->_lock lock]; self->_stream = nil; [self->_lock unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^completion)(NSData *, NSError *) = self->_completion;
            self->_completion = nil;
            if (completion) { completion(data, error); }
        });
    });
}
@end

#pragma mark - Persistent Headless Scrub Session

@interface DCScrubCore : NSObject {
    @public
    libvlc_media_player_t *_player;
    libvlc_event_manager_t *_events;
    void *_pixels;
    unsigned _width, _height, _pitch;
    NSURL *_url;
    NSInputStream *_stream;
    uint64_t _length;
    BOOL _retired;
    BOOL _openedFastSeek;
    BOOL _isInitialOpen;
    BOOL _seekApplied;
    BOOL _fastSeek;
    BOOL _sawSeekTimeEvent;
    int64_t _prevTimeMs;
    int64_t _lastAppliedTargetMs;
    int64_t _targetMs;
    NSTimeInterval _targetSeconds;
    CFAbsoluteTime _seekIssuedAt;
    unsigned _seekEpochFrames;
    uint64_t _token;
    uint64_t _activeToken;
    void (^_completion)(NSData *, NSError *);
    NSMutableData *_latestPixels;
    NSData *_lastDeliveredPixels;
    unsigned _latestW, _latestH, _latestPitch;
    int64_t _latestTimeMs;
    NSLock *_lock;
    dispatch_semaphore_t _pixelLock;
    dispatch_queue_t _control;
    dispatch_queue_t _encodeQueue;
}
- (instancetype)initWithURL:(nullable NSURL *)url stream:(nullable NSInputStream *)stream length:(uint64_t)length;
- (void)captureAtTime:(NSTimeInterval)time fastSeek:(BOOL)fastSeek completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion;
- (void)cancelCurrent;
- (void)retire;
@end

static int scrubStreamOpen(void *opaque, void **data, uint64_t *size) {
    DCScrubCore *core = (__bridge DCScrubCore *)opaque;
    *data = opaque;
    if (core->_stream.streamStatus == NSStreamStatusNotOpen) {
        [core->_stream open];
    } else if (core->_stream.streamStatus == NSStreamStatusOpen || core->_stream.streamStatus == NSStreamStatusAtEnd) {
        [core->_stream setProperty:@0 forKey:NSStreamFileCurrentOffsetKey];
    }
    *size = core->_length;
    NSStreamStatus status = core->_stream.streamStatus;
    return (status == NSStreamStatusOpen || status == NSStreamStatusAtEnd) ? 0 : -1;
}
static ssize_t scrubStreamRead(void *opaque, unsigned char *buffer, size_t length) {
    return [((__bridge DCScrubCore *)opaque)->_stream read:buffer maxLength:length];
}
static int scrubStreamSeek(void *opaque, uint64_t offset) {
    return [((__bridge DCScrubCore *)opaque)->_stream setProperty:@(offset) forKey:NSStreamFileCurrentOffsetKey] ? 0 : -1;
}
static void scrubStreamClose(void *opaque) { /* Closed on retire after libVLC workers stop. */ }
static unsigned scrubSetupVideo(void **opaque, char *chroma, unsigned *width, unsigned *height, unsigned *pitches, unsigned *lines) {
    DCScrubCore *core = (__bridge DCScrubCore *)*opaque;
    if (!*width || !*height) { return 0; }
    double scale = MIN(1.0, 320.0 / MAX(*width, *height));
    unsigned w = MAX(1, (unsigned)lrint(*width * scale));
    unsigned h = MAX(1, (unsigned)lrint(*height * scale));
    unsigned pitch = ((w * 4) + 31) & ~31u;
    void *buf = calloc(h, pitch);
    if (!buf) { return 0; }
    dispatch_semaphore_wait(core->_pixelLock, DISPATCH_TIME_FOREVER);
    free(core->_pixels);
    core->_width = w; core->_height = h; core->_pitch = pitch; core->_pixels = buf;
    dispatch_semaphore_signal(core->_pixelLock);
    memcpy(chroma, "RGBA", 4);
    *width = w; *height = h; *pitches = pitch; *lines = h;
    return 1;
}
static void scrubCleanupVideo(void *opaque) {
    DCScrubCore *core = (__bridge DCScrubCore *)opaque;
    dispatch_semaphore_wait(core->_pixelLock, DISPATCH_TIME_FOREVER);
    free(core->_pixels); core->_pixels = NULL;
    core->_width = 0; core->_height = 0; core->_pitch = 0;
    dispatch_semaphore_signal(core->_pixelLock);
}
static void *scrubLockVideo(void *opaque, void **planes) {
    DCScrubCore *core = (__bridge DCScrubCore *)opaque;
    dispatch_semaphore_wait(core->_pixelLock, DISPATCH_TIME_FOREVER);
    void *p = core->_pixels;
    *planes = p;
    if (!p) {
        dispatch_semaphore_signal(core->_pixelLock);
        return NULL;
    }
    return p;
}
static void scrubUnlockVideo(void *opaque, void *picture, void *const *planes) {
    if (picture != NULL) {
        DCScrubCore *core = (__bridge DCScrubCore *)opaque;
        dispatch_semaphore_signal(core->_pixelLock);
    }
}
static void scrubDisplayVideo(void *opaque, void *picture);
static void scrubEventCallback(const libvlc_event_t *event, void *opaque);

@implementation DCScrubCore
- (instancetype)initWithURL:(NSURL *)url stream:(NSInputStream *)stream length:(uint64_t)length {
    if ((self = [super init])) {
        _url = url;
        _stream = stream;
        _length = length;
        _prevTimeMs = -1;
        _lastAppliedTargetMs = -1;
        _latestTimeMs = -1;
        _lock = [NSLock new];
        _pixelLock = dispatch_semaphore_create(1);
        _control = dispatch_queue_create("DriveCinema.scrub-control", DISPATCH_QUEUE_SERIAL);
        _encodeQueue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    }
    return self;
}

- (void)detachAndStopPlayerOnControl {
    if (_events) {
        libvlc_event_detach(_events, libvlc_MediaPlayerTimeChanged, scrubEventCallback, (__bridge void *)self);
        libvlc_event_detach(_events, libvlc_MediaPlayerEndReached, scrubEventCallback, (__bridge void *)self);
        libvlc_event_detach(_events, libvlc_MediaPlayerEncounteredError, scrubEventCallback, (__bridge void *)self);
        _events = NULL;
    }
    [_lock lock];
    libvlc_media_player_t *player = _player;
    _player = NULL;
    _prevTimeMs = -1;
    _lastAppliedTargetMs = -1;
    [_lock unlock];
    if (player) {
        libvlc_media_player_stop(player);
        libvlc_media_player_release(player);
    }
}

- (void)completeToken:(uint64_t)token data:(NSData * _Nullable)data error:(NSError * _Nullable)error {
    [_lock lock];
    if (_activeToken != token || !_completion) { [_lock unlock]; return; }
    void (^completion)(NSData *, NSError *) = _completion;
    _completion = nil;
    _activeToken = 0;
    _seekApplied = NO;
    _latestPixels = nil;
    [_lock unlock];
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(data, error);
    });
}

- (void)deliverPixels:(NSData *)pixels width:(unsigned)w height:(unsigned)h pitch:(unsigned)pitch token:(uint64_t)token timeMs:(int64_t)nowMs {
    [_lock lock];
    if (_retired || _activeToken != token || !_completion) { [_lock unlock]; return; }
    void (^completion)(NSData *, NSError *) = _completion;
    _completion = nil;
    _activeToken = 0;
    _seekApplied = NO;
    _prevTimeMs = nowMs >= 0 ? nowMs : _targetMs;
    _lastDeliveredPixels = pixels;
    _latestPixels = nil;
    [_lock unlock];

    dispatch_async(_control, ^{
        [self->_lock lock];
        BOOL shouldPause = !self->_retired && self->_activeToken == 0 && self->_player != NULL;
        libvlc_media_player_t *player = shouldPause ? self->_player : NULL;
        [self->_lock unlock];
        if (player) {
            libvlc_media_player_set_pause(player, 1);
        }
    });

    dispatch_async(_encodeQueue, ^{
        NSData *jpeg = DCEncodeJPEGData(pixels, w, h, pitch, 0.78);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (jpeg) {
                completion(jpeg, nil);
            } else {
                completion(nil, [NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]);
            }
        });
    });
}

- (void)captureAtTime:(NSTimeInterval)time fastSeek:(BOOL)fastSeek completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion {
    NSTimeInterval clamped = MAX(0, time);
    int64_t targetMs = (int64_t)llround(clamped * 1000.0);
    void (^superseded)(NSData *, NSError *) = nil;

    [_lock lock];
    if (_retired) {
        [_lock unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]);
        });
        return;
    }
    if (_completion) {
        superseded = _completion;
    }
    _token += 1;
    uint64_t myToken = _token;
    _activeToken = myToken;
    _completion = [completion copy];
    _targetSeconds = clamped;
    _targetMs = targetMs;
    _fastSeek = fastSeek;
    _seekApplied = NO;
    _seekEpochFrames = 0;
    _sawSeekTimeEvent = NO;
    _seekIssuedAt = CFAbsoluteTimeGetCurrent();
    _latestPixels = nil;
    _latestTimeMs = -1;
    [_lock unlock];

    if (superseded) {
        dispatch_async(dispatch_get_main_queue(), ^{
            superseded(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]);
        });
    }

    dispatch_async(_control, ^{
        [self->_lock lock];
        BOOL stale = self->_retired || self->_activeToken != myToken;
        [self->_lock unlock];
        if (stale) { return; }

        if (self->_player) {
            libvlc_state_t st = libvlc_media_player_get_state(self->_player);
            if (st == libvlc_Ended || st == libvlc_Error || st == libvlc_Stopped || st == libvlc_NothingSpecial || self->_openedFastSeek != fastSeek) {
                [self detachAndStopPlayerOnControl];
            }
        }

        if (!self->_player) {
            if (self->_stream && (self->_stream.streamStatus == NSStreamStatusClosed || self->_stream.streamStatus == NSStreamStatusError)) {
                [self completeToken:myToken data:nil error:[NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]];
                return;
            }
            libvlc_instance_t *instance = [VLCLibrary sharedLibrary].instance;
            libvlc_media_t *media = DCCreateMedia(instance, self->_url, self->_stream,
                scrubStreamOpen, scrubStreamRead, scrubStreamSeek, scrubStreamClose, (__bridge void *)self);
            if (!media) {
                [self completeToken:myToken data:nil error:[NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]];
                return;
            }
            const char *options[] = {":no-audio", ":no-spu", ":no-osd", ":avcodec-hw=none", ":avcodec-threads=0", ":no-drop-late-frames", ":no-skip-frames", ":file-caching=50", ":network-caching=100"};
            for (unsigned i = 0; i < sizeof(options) / sizeof(options[0]); ++i) {
                libvlc_media_add_option(media, options[i]);
            }
            if (fastSeek) {
                libvlc_media_add_option(media, ":input-fast-seek");
                libvlc_media_add_option(media, ":avcodec-skiploopfilter=1");
            }
            NSString *start = [NSString stringWithFormat:@":start-time=%.3f", clamped];
            libvlc_media_add_option(media, start.UTF8String);
            libvlc_media_player_t *player = libvlc_media_player_new_from_media(media);
            libvlc_media_release(media);
            if (!player) {
                [self completeToken:myToken data:nil error:[NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]];
                return;
            }
            [self->_lock lock];
            if (self->_retired || self->_activeToken != myToken) {
                [self->_lock unlock];
                libvlc_media_player_release(player);
                return;
            }
            self->_player = player;
            self->_isInitialOpen = YES;
            self->_openedFastSeek = fastSeek;
            self->_lastAppliedTargetMs = targetMs;
            self->_seekEpochFrames = 0;
            self->_sawSeekTimeEvent = NO;
            self->_seekIssuedAt = CFAbsoluteTimeGetCurrent();
            self->_seekApplied = YES;
            [self->_lock unlock];
            self->_events = libvlc_media_player_event_manager(player);
            if (self->_events) {
                libvlc_event_attach(self->_events, libvlc_MediaPlayerTimeChanged, scrubEventCallback, (__bridge void *)self);
                libvlc_event_attach(self->_events, libvlc_MediaPlayerEndReached, scrubEventCallback, (__bridge void *)self);
                libvlc_event_attach(self->_events, libvlc_MediaPlayerEncounteredError, scrubEventCallback, (__bridge void *)self);
            }
            libvlc_video_set_callbacks(player, scrubLockVideo, scrubUnlockVideo, scrubDisplayVideo, (__bridge void *)self);
            libvlc_video_set_format_callbacks(player, scrubSetupVideo, scrubCleanupVideo);
            if (libvlc_media_player_play(player) != 0) {
                [self detachAndStopPlayerOnControl];
                [self completeToken:myToken data:nil error:[NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]];
            }
            return;
        }

        [self->_lock lock];
        if (self->_retired || self->_activeToken != myToken) {
            [self->_lock unlock];
            return;
        }
        int64_t fallbackPrevMs = self->_lastAppliedTargetMs;
        [self->_lock unlock];

        int64_t currentPlayerMs = libvlc_media_player_get_time(self->_player);
        int64_t updatedPrevMs = currentPlayerMs >= 0 ? currentPlayerMs : fallbackPrevMs;
        libvlc_media_player_set_time(self->_player, targetMs);

        [self->_lock lock];
        if (self->_retired || self->_activeToken != myToken) {
            [self->_lock unlock];
            return;
        }
        if (updatedPrevMs >= 0) {
            self->_prevTimeMs = updatedPrevMs;
        }
        self->_lastAppliedTargetMs = targetMs;
        self->_isInitialOpen = NO;
        self->_seekEpochFrames = 0;
        self->_sawSeekTimeEvent = NO;
        self->_seekIssuedAt = CFAbsoluteTimeGetCurrent();
        self->_seekApplied = YES;
        [self->_lock unlock];
        if (libvlc_media_player_get_state(self->_player) == libvlc_Paused || !libvlc_media_player_is_playing(self->_player)) {
            libvlc_media_player_set_pause(self->_player, 0);
        }
    });
}

- (void)handleDisplayFrame {
    [_lock lock];
    if (_retired || _activeToken == 0 || !_completion || !_seekApplied) { [_lock unlock]; return; }
    uint64_t token = _activeToken;
    BOOL isInitial = _isInitialOpen;
    BOOL fastSeek = _fastSeek;
    int64_t targetMs = _targetMs;
    int64_t prevMs = _prevTimeMs;
    BOOL sawTimeEvent = _sawSeekTimeEvent;
    CFAbsoluteTime issuedAt = _seekIssuedAt;
    NSData *lastDelivered = _lastDeliveredPixels;
    _seekEpochFrames += 1;
    unsigned epochFrame = _seekEpochFrames;
    libvlc_media_player_t *player = _player;
    if (player) { libvlc_media_player_retain(player); }
    [_lock unlock];

    int64_t nowMs = -1;
    if (player) {
        nowMs = libvlc_media_player_get_time(player);
        libvlc_media_player_release(player);
    }
    BOOL accept = NO;
    if (fastSeek) {
        BOOL looksStaleFast = !isInitial
            && epochFrame == 1
            && !sawTimeEvent
            && prevMs >= 0
            && nowMs >= 0
            && llabs(nowMs - prevMs) < 400
            && llabs(targetMs - prevMs) > 2000
            && (CFAbsoluteTimeGetCurrent() - issuedAt) < 0.25;
        accept = !looksStaleFast;
    } else if (isInitial) {
        accept = (nowMs + 120 >= targetMs);
    } else if (targetMs > prevMs) {
        BOOL closeTarget = prevMs >= 0 && (targetMs - prevMs) < 350;
        BOOL withinUpper = (nowMs <= targetMs + 500) || (sawTimeEvent && nowMs <= targetMs + 750);
        accept = (nowMs + 120 >= targetMs) && withinUpper && (!closeTarget || sawTimeEvent || epochFrame >= 2);
    } else {
        accept = (nowMs + 120 >= targetMs) && (nowMs <= targetMs + 250 || (sawTimeEvent && nowMs <= targetMs + 500));
    }

    BOOL shouldUpdateFallback = NO;
    if (!accept) {
        [_lock lock];
        shouldUpdateFallback = (!_latestPixels || nowMs < 0 || _latestTimeMs < 0 || nowMs >= _latestTimeMs + 150 || nowMs + 1000 >= targetMs);
        [_lock unlock];
    }

    dispatch_semaphore_wait(_pixelLock, DISPATCH_TIME_FOREVER);
    if (!_pixels || _width == 0 || _height == 0 || _pitch == 0) {
        dispatch_semaphore_signal(_pixelLock);
        return;
    }
    size_t byteLength = (size_t)_height * _pitch;
    BOOL isStaleRedraw = !isInitial
        && lastDelivered != nil
        && lastDelivered.length == byteLength
        && memcmp(_pixels, lastDelivered.bytes, byteLength) == 0
        && epochFrame <= 3
        && (CFAbsoluteTimeGetCurrent() - issuedAt) < 0.45;
    if (accept && !isStaleRedraw) {
        NSData *pixels = [NSData dataWithBytes:_pixels length:byteLength];
        unsigned w = _width, h = _height, pitch = _pitch;
        dispatch_semaphore_signal(_pixelLock);
        [self deliverPixels:pixels width:w height:h pitch:pitch token:token timeMs:nowMs];
        return;
    }
    // Keep one latest snapshot in case EOF arrives slightly before targetMs.
    if (shouldUpdateFallback) {
        NSMutableData *buf = [NSMutableData dataWithBytes:_pixels length:byteLength];
        unsigned w = _width, h = _height, pitch = _pitch;
        dispatch_semaphore_signal(_pixelLock);
        [_lock lock];
        if (_activeToken == token && !_retired) {
            _latestPixels = buf;
            _latestW = w; _latestH = h; _latestPitch = pitch;
            _latestTimeMs = nowMs;
        }
        [_lock unlock];
    } else {
        dispatch_semaphore_signal(_pixelLock);
    }
}

- (void)dealloc {
    free(_pixels);
    _pixels = NULL;
}

- (void)handleVlcEvent:(const libvlc_event_t *)event {
    if (event->type == libvlc_MediaPlayerTimeChanged) {
        int64_t t = event->u.media_player_time_changed.new_time;
        [_lock lock];
        if (!_retired && _activeToken != 0 && _seekApplied && !_isInitialOpen) {
            if (_fastSeek) {
                if (_prevTimeMs < 0 || llabs(t - _prevTimeMs) > 300 || _seekEpochFrames > 0) { _sawSeekTimeEvent = YES; }
            } else if (_targetMs <= _prevTimeMs) {
                if (t <= _targetMs + 350) { _sawSeekTimeEvent = YES; }
            } else {
                if ((_prevTimeMs < 0 || t > _prevTimeMs + 150) && t <= _targetMs + 500) { _sawSeekTimeEvent = YES; }
            }
        }
        [_lock unlock];
        return;
    }
    if (event->type == libvlc_MediaPlayerEndReached) {
        [_lock lock];
        if (_retired || _activeToken == 0 || !_completion || !_seekApplied) { [_lock unlock]; return; }
        uint64_t token = _activeToken;
        NSData *fallback = _latestPixels;
        unsigned w = _latestW, h = _latestH, pitch = _latestPitch;
        int64_t timeMs = _latestTimeMs;
        [_lock unlock];
        if (fallback && w > 0 && h > 0 && pitch > 0) {
            [self deliverPixels:fallback width:w height:h pitch:pitch token:token timeMs:timeMs];
        } else {
            [self completeToken:token data:nil error:[NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]];
        }
        return;
    }
    if (event->type == libvlc_MediaPlayerEncounteredError) {
        [_lock lock];
        uint64_t token = _activeToken;
        [_lock unlock];
        if (token != 0) {
            [self completeToken:token data:nil error:[NSError errorWithDomain:@"DriveCinema.FrameCapture" code:1 userInfo:nil]];
        }
    }
}

- (void)cancelCurrent {
    [_lock lock];
    void (^completion)(NSData *, NSError *) = _completion;
    _completion = nil;
    _activeToken = 0;
    _seekApplied = NO;
    _token += 1;
    _latestPixels = nil;
    [_lock unlock];
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]);
        });
    }
    dispatch_async(_control, ^{
        [self->_lock lock];
        BOOL shouldPause = !self->_retired && self->_activeToken == 0 && self->_player != NULL;
        libvlc_media_player_t *player = shouldPause ? self->_player : NULL;
        [self->_lock unlock];
        if (player) {
            libvlc_media_player_set_pause(player, 1);
        }
    });
}

- (void)retire {
    [_lock lock];
    if (_retired) { [_lock unlock]; return; }
    _retired = YES;
    NSInputStream *stream = _stream;
    void (^completion)(NSData *, NSError *) = _completion;
    _completion = nil;
    _activeToken = 0;
    _seekApplied = NO;
    _token += 1;
    _latestPixels = nil;
    _lastDeliveredPixels = nil;
    [_lock unlock];

    [stream close]; // Unblock any pending Drive read before joining VLC's workers.
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]);
        });
    }
    // Captures self (DCScrubCore), never the outer DCVideoScrubSession, so dealloc is always safe.
    dispatch_async(_control, ^{
        [self detachAndStopPlayerOnControl];
        [self->_stream close];
        [self->_lock lock];
        self->_stream = nil;
        [self->_lock unlock];
    });
}
@end

static void scrubDisplayVideo(void *opaque, void *picture) {
    [(__bridge DCScrubCore *)opaque handleDisplayFrame];
}
static void scrubEventCallback(const libvlc_event_t *event, void *opaque) {
    [(__bridge DCScrubCore *)opaque handleVlcEvent:event];
}

@implementation DCVideoScrubSession {
    DCScrubCore *_core;
}

- (instancetype)initWithURL:(NSURL *)url stream:(NSInputStream *)stream length:(uint64_t)length {
    if ((self = [super init])) {
        _core = [[DCScrubCore alloc] initWithURL:url stream:stream length:length];
    }
    return self;
}

- (void)dealloc {
    [_core retire];
}

- (void)captureAtTime:(NSTimeInterval)time fastSeek:(BOOL)fastSeek completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion {
    [_core captureAtTime:time fastSeek:fastSeek completion:completion];
}

- (void)cancelCurrent {
    [_core cancelCurrent];
}

- (void)invalidate {
    [_core retire];
}
@end
