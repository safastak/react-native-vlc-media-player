#import "RCTVLCPlayerManager.h"
#import "RCTVLCPlayer.h"
#import "React/RCTBridge.h"
#import "React/RCTUIManager.h"

@implementation RCTVLCPlayerManager

RCT_EXPORT_MODULE();

@synthesize bridge = _bridge;

- (UIView *)view
{
    return [[RCTVLCPlayer alloc] initWithEventDispatcher:self.bridge.eventDispatcher];
}

/* Should support: onLoadStart, onLoad, and onError to stay consistent with Image */
RCT_EXPORT_VIEW_PROPERTY(onVideoProgress, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoPaused, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoStopped, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoAudioInterrupted, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(keepAudioSession, BOOL);
RCT_EXPORT_VIEW_PROPERTY(onVideoBuffering, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoPlaying, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoEnded, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoError, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoOpen, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoLoadStart, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onVideoLoad, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onRecordingState, RCTDirectEventBlock);
RCT_EXPORT_VIEW_PROPERTY(onSnapshot, RCTDirectEventBlock);
// Opt-in: emit onVideoProgress from libVLC's live clock every N ms while playing (0 = off).
RCT_EXPORT_VIEW_PROPERTY(progressUpdateInterval, float);

- (dispatch_queue_t)methodQueue
{
    return dispatch_get_main_queue();
}

RCT_EXPORT_VIEW_PROPERTY(source, NSDictionary);
RCT_EXPORT_VIEW_PROPERTY(subtitleUri, NSString);
RCT_EXPORT_VIEW_PROPERTY(paused, BOOL);
RCT_EXPORT_VIEW_PROPERTY(seek, float);
RCT_EXPORT_VIEW_PROPERTY(rate, float);
RCT_EXPORT_VIEW_PROPERTY(resume, BOOL);
RCT_EXPORT_VIEW_PROPERTY(videoAspectRatio, NSString);
RCT_EXPORT_VIEW_PROPERTY(snapshotPath, NSString);
RCT_CUSTOM_VIEW_PROPERTY(muted, BOOL, RCTVLCPlayer)
{
    BOOL isMuted = [RCTConvert BOOL:json];
    [view setMuted:isMuted];
};
RCT_EXPORT_VIEW_PROPERTY(audioTrack, int);
RCT_EXPORT_VIEW_PROPERTY(textTrack, int);
RCT_EXPORT_VIEW_PROPERTY(autoplay, BOOL);
RCT_EXPORT_VIEW_PROPERTY(acceptInvalidCertificates, BOOL);
RCT_EXPORT_VIEW_PROPERTY(volume, float);
RCT_EXPORT_VIEW_PROPERTY(adjustEnabled, BOOL);
RCT_EXPORT_VIEW_PROPERTY(contrast, float);
RCT_EXPORT_VIEW_PROPERTY(brightness, float);
RCT_EXPORT_VIEW_PROPERTY(saturation, float);

RCT_EXPORT_METHOD(startRecording:(nonnull NSNumber*) reactTag withPath:(NSString *)path) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view startRecording:path];
    }];
}

RCT_EXPORT_METHOD(stopRecording:(nonnull NSNumber*) reactTag) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view stopRecording];
    }];
}

RCT_EXPORT_METHOD(stopPlayer:(nonnull NSNumber*) reactTag) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view stopPlayer];
    }];
}

RCT_EXPORT_METHOD(snapshot:(nonnull NSNumber*) reactTag withPath:(NSString *)path) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view snapshot:path];
    }];
}

RCT_EXPORT_METHOD(setSource:(nonnull NSNumber*) reactTag withSource:(NSDictionary *)source) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view setSource:source];
    }];
}

RCT_EXPORT_METHOD(play:(nonnull NSNumber*) reactTag) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view play];
    }];
}

RCT_EXPORT_METHOD(playAfterSeek:(nonnull NSNumber*) reactTag) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view playAfterSeek];
    }];
}

RCT_EXPORT_METHOD(pause:(nonnull NSNumber*) reactTag) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view pause];
    }];
}

RCT_EXPORT_METHOD(setVolume:(nonnull NSNumber*) reactTag volume:(nonnull NSNumber*) volumeValue) {
    [self.bridge.uiManager addUIBlock:^(RCTUIManager *uiManager, NSDictionary<NSNumber *,UIView *> *viewRegistry) {
        RCTVLCPlayer *view = viewRegistry[reactTag];
        if (!view || ![view isKindOfClass:[RCTVLCPlayer class]]) {
            RCTLogError(@"Cannot find RCTVLCPlayer with tag #%@", reactTag);
            return;
        }
        [view setVolume:[volumeValue floatValue]];
    }];
}

@end
