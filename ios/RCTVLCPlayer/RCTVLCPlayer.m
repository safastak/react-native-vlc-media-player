#import "React/RCTConvert.h"
#import "RCTVLCPlayer.h"
#import "React/RCTBridgeModule.h"
#import "React/RCTEventDispatcher.h"
#import "React/UIView+React.h"
#if TARGET_OS_TV
#import <TVVLCKit/TVVLCKit.h>
#else
#import <MobileVLCKit/MobileVLCKit.h>
#endif
#import <AVFoundation/AVFoundation.h>
#import <math.h>
#import <objc/runtime.h>
#import <objc/message.h>

// libVLC's live playback clock. VLCKit's `time` is a value cached from its (throttled) time-changed
// notifications, so it can trail the picture by a large fraction of a second; the libVLC call reads
// the clock itself. VLCKit keeps the libVLC player behind a method it doesn't declare publicly.
extern int64_t libvlc_media_player_get_time(void *p_mi);
@interface VLCMediaPlayer (RCTLiveClock)
- (void *)libVLCMediaPlayer;
@end

// libVLC's iOS audio output handles interruptions (a call, Siri, an alarm) itself, and gets the end
// wrong: it marks its output as running again without restarting the audio unit iOS stopped. The
// audio decoder then waits for ever for that unit, the picture stalls behind it, and pause, play and
// seek no longer do anything. Its handler is kept for the start (which releases a waiting decoder)
// and skipped for the end; this view pauses at the start and plays again afterwards, and libVLC
// restarts its unit on that play.
//
// Whether one is on is known for all views, also those made during it.
static BOOL RCTVLCInterrupted = NO;
static void RCTVLCHandleInterruptions(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:nil usingBlock:^(NSNotification *notification) {
            NSNumber *type = notification.userInfo[AVAudioSessionInterruptionTypeKey];
            BOOL began = type.unsignedIntegerValue == AVAudioSessionInterruptionTypeBegan;
            dispatch_async(dispatch_get_main_queue(), ^{ RCTVLCInterrupted = began; });
        }];
        SEL selector = NSSelectorFromString(@"handleInterruption:");
        Method method = class_getInstanceMethod(NSClassFromString(@"AoutWrapper"), selector);
        if (!method) return;
        void (*original)(id, SEL, NSNotification *) = (void (*)(id, SEL, NSNotification *))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id wrapper, NSNotification *notification) {
            NSNumber *type = notification.userInfo[AVAudioSessionInterruptionTypeKey];
            if (type && type.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) return;
            original(wrapper, selector, notification);
        }));
    });
}

static NSString *const statusKeyPath = @"status";
static NSString *const playbackLikelyToKeepUpKeyPath = @"playbackLikelyToKeepUp";
static NSString *const playbackBufferEmptyKeyPath = @"playbackBufferEmpty";
static NSString *const readyForDisplayKeyPath = @"readyForDisplay";
static NSString *const playbackRate = @"rate";


#if !defined(DEBUG) || !(TARGET_IPHONE_SIMULATOR)
    #define NSLog(...)
#endif


// Debug file logger: every libVLC message plus the player's own markers, each stamped with
// milliseconds since the logger was created. Enabled per source via `source.debugLog`.
@interface RCTVLCDebugLogger : NSObject<VLCLogging>
@property (nonatomic, readwrite) VLCLogLevel level;
@property (nonatomic, strong) NSFileHandle *fileHandle;
@property (nonatomic, assign) CFAbsoluteTime t0;
- (void)mark:(NSString *)message;
@end

@implementation RCTVLCDebugLogger
- (instancetype)initWithPath:(NSString *)path
{
    if ((self = [super init])) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        _fileHandle = [NSFileHandle fileHandleForWritingAtPath:path];
        _level = kVLCLogLevelDebug;
        _t0 = CFAbsoluteTimeGetCurrent();
    }
    return self;
}
- (void)writeLine:(NSString *)line
{
    NSString *stamped = [NSString stringWithFormat:@"%9.3f %@\n", CFAbsoluteTimeGetCurrent() - _t0, line];
    @synchronized (self) {
        [_fileHandle writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
    }
}
- (void)mark:(NSString *)message
{
    [self writeLine:[NSString stringWithFormat:@">>> %@", message]];
}
- (void)handleMessage:(NSString *)message logLevel:(VLCLogLevel)level context:(VLCLogContext *)context
{
    static const char *levels[] = {"E", "W", "I", "D"};
    [self writeLine:[NSString stringWithFormat:@"%s %@/%@: %@",
                     levels[MIN(MAX(level, 0), 3)], context.objectType ?: @"?", context.module ?: @"?", message]];
}
@end

@interface RCTVLCPlayer ()
- (void)dbg:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
@end

@implementation RCTVLCPlayer
{
    RCTVLCDebugLogger *_debugLogger;

    /* Required to publish events */
    RCTEventDispatcher *_eventDispatcher;
    VLCMediaPlayer *_player;

    NSDictionary * _videoInfo;
    NSString * _subtitleUri;

    BOOL _paused;
    BOOL _autoplay;
    BOOL _acceptInvalidCertificates;
    float _pendingVolume;
    // An audio interruption: whether playback goes on once it is over; whether it came while the player
    // was opening, to be paused once it plays; and whether its pause is on its way, with playing on to
    // be tried once that has landed.
    BOOL _resumeAfterInterruption;
    BOOL _pauseOncePlaying;
    BOOL _pausingForInterruption;
    BOOL _resumeOncePaused;
    // Held in libVLC's count of audio outputs while `keepAudioSession` is on.
    NSObject *_audioSessionToken;
    // The last seek sent and the last buffering report after it (0 = none yet), and the
    // playAfterSeek waiting for that seek: any play, pause or release takes a new number.
    CFAbsoluteTime _seekSentAt;
    CFAbsoluteTime _seekBufferedAt;
    NSUInteger _playRequest;

    // Colour adjustment (VLC's adjust video filter). Held here and re-applied to every new player,
    // since a source change creates a fresh VLCMediaPlayer. Neutral values are 1.
    BOOL _adjustEnabled;
    // Opt-in progress cadence (progressUpdateInterval, ms): while playing, a timer emits
    // onVideoProgress from the live clock this often. 0 = only VLCKit's own notifications.
    float _progressUpdateIntervalMs;
    NSTimer *_progressTimer;
    float _adjustContrast;
    float _adjustBrightness;
    float _adjustSaturation;
}

- (instancetype)initWithEventDispatcher:(RCTEventDispatcher *)eventDispatcher
{
    if ((self = [super init])) {
        _eventDispatcher = eventDispatcher;

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(applicationWillResignActive:)
                                                     name:UIApplicationWillResignActiveNotification
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(applicationWillEnterForeground:)
                                                     name:UIApplicationWillEnterForegroundNotification
                                                   object:nil];

        RCTVLCHandleInterruptions();
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(audioInterruption:)
                                                     name:AVAudioSessionInterruptionNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(audioRouteChange:)
                                                     name:AVAudioSessionRouteChangeNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(applicationDidBecomeActive:)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];

        _pendingVolume = NAN;

        _adjustEnabled = NO;
        _adjustContrast = 1;
        _adjustBrightness = 1;
        _adjustSaturation = 1;
    }

    return self;
}

- (void)applicationWillEnterForeground:(NSNotification *)notification
{
    if (!_paused)
        [self play];
}

- (void)applicationWillResignActive:(NSNotification *)notification
{
    if (!_paused)
        [self play];
}

// Both audio session notifications can arrive off the main thread.
- (void)audioInterruption:(NSNotification *)notification
{
    NSDictionary *info = notification.userInfo;
    BOOL began = [info[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan;
    BOOL shouldResume = ([info[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue] & AVAudioSessionInterruptionOptionShouldResume) != 0;
    // Before iOS 16, an app that was suspended gets this on its return, with no end to follow.
    BOOL wasSuspended = NO;
    if (@available(iOS 14.5, *)) {
        NSNumber *reason = info[AVAudioSessionInterruptionReasonKey];
        wasSuspended = reason && reason.unsignedIntegerValue == 1; // AVAudioSessionInterruptionReasonAppWasSuspended
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (began) {
            [self dbg:@"interruption began (state=%d paused=%d suspended=%d)", (int)self->_player.state, self->_paused, wasSuspended];
            if (!self->_player) return;
            // A player still opening is left alone (libVLC stops one it can't pause): it is paused once
            // it plays, see VLCMediaPlayerStatePlaying.
            VLCMediaPlayerState state = self->_player.state;
            if (!self->_player.canPause) self->_pauseOncePlaying = state != VLCMediaPlayerStateStopped && state != VLCMediaPlayerStateEnded;
            else if (self->_paused) return;
            else if (!self->_player.isPlaying) self->_pauseOncePlaying = YES; // its play is on its way
            else if ([self usesAudioOutput]) [self pauseForInterruption:wasSuspended];
            // An editor's video without sound plays on, but the host's other sound was taken.
            else if (self->_audioSessionToken) [self sendAudioInterrupted:@"began"];
        } else {
            [self dbg:@"interruption ended (resume=%d shouldResume=%d)", self->_resumeAfterInterruption, shouldResume];
            if (!shouldResume && self->_resumeAfterInterruption) {
                self->_resumeAfterInterruption = NO;
                [self sendAudioInterrupted:@"notResumed"];
                return;
            }
            [self resumeAfterInterruption];
        }
    });
}

// A video without sound, or with libVLC's own mute on, has no running audio unit to lose or wait for.
- (BOOL)usesAudioOutput
{
    return _player.numberOfAudioTracks > 0 && !_player.audio.isMuted;
}

// `tryAtOnce`: the interruption may be over already, so playing on is tried as soon as the pause has
// landed.
- (void)pauseForInterruption:(BOOL)tryAtOnce
{
    _resumeAfterInterruption = YES;
    _resumeOncePaused = tryAtOnce;
    _pausingForInterruption = YES;
    _pauseOncePlaying = NO;
    [_player pause];
    // At once, not with libVLC's report: leaving the app plays whatever isn't paused.
    _paused = YES;
    if (!tryAtOnce) [self sendAudioInterrupted:@"began"];
}

- (void)sendAudioInterrupted:(NSString *)reason
{
    if (self.onVideoAudioInterrupted) self.onVideoAudioInterrupted(@{ @"target": self.reactTag, @"reason": reason });
}

// Runs at the interruption's end and whenever the app becomes active: iOS doesn't always send the
// end (an app suspended during a call). While the session can't be activated the interruption is
// still on (back in the app during the call), and the next of the two tries again. With nothing to
// play on, the session is left alone: taking it would stop the music another app is playing.
- (void)resumeAfterInterruption
{
    if (!_resumeAfterInterruption) return;
    if (_pausingForInterruption) {
        // A short interruption: libVLC drops a pause that a play follows directly, and only a real pause
        // makes it restart its audio unit.
        _resumeOncePaused = YES;
        return;
    }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (![[AVAudioSession sharedInstance] setActive:YES error:nil]) return;
    RCTVLCInterrupted = NO;
    [self play];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification
{
    if (_resumeAfterInterruption && [AVAudioSession sharedInstance].isOtherAudioPlaying) {
        // The user started another app's sound meanwhile: that one goes on.
        _resumeAfterInterruption = NO;
        [self sendAudioInterrupted:@"notResumed"];
        return;
    }
    [self resumeAfterInterruption];
}

- (void)audioRouteChange:(NSNotification *)notification
{
    NSUInteger reason = [notification.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    if (reason != AVAudioSessionRouteChangeReasonOldDeviceUnavailable) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        // Headphones unplugged or a Bluetooth device gone: the host decides whether to pause. During a
        // call, the video doesn't come back through the speaker afterwards.
        if (!self->_player || (self->_paused && !self->_resumeAfterInterruption)) return;
        BOOL held = self->_resumeAfterInterruption;
        self->_resumeAfterInterruption = NO;
        [self sendAudioInterrupted:held ? @"notResumed" : @"deviceLost"];
    });
}

// libVLC turns the shared audio session off when the last of its outputs pauses or stops. It keeps
// count of them in its SessionManager; a token of our own in there keeps the session on.
- (void)setKeepAudioSession:(BOOL)keep
{
    [self holdAudioSession:keep];
}

- (void)holdAudioSession:(BOOL)hold
{
    if (hold == (_audioSessionToken != nil)) return;
    Class managerClass = NSClassFromString(@"SessionManager");
    if (![managerClass respondsToSelector:@selector(sharedInstance)]) return;
    id manager = [managerClass performSelector:@selector(sharedInstance)];
    SEL add = NSSelectorFromString(@"addAoutInstance:");
    SEL remove = NSSelectorFromString(@"removeAoutInstance:");
    if (![manager respondsToSelector:add] || ![manager respondsToSelector:remove]) return;
    if (hold) {
        _audioSessionToken = [NSObject new];
        ((void (*)(id, SEL, id))objc_msgSend)(manager, add, _audioSessionToken);
    } else {
        ((NSInteger (*)(id, SEL, id))objc_msgSend)(manager, remove, _audioSessionToken);
        _audioSessionToken = nil;
    }
}

- (void)dbg:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2)
{
    if (!_debugLogger) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [_debugLogger mark:message];
}

// libVLC reports a seek's new position at once, before anything is decoded there; what shows that it
// has landed is its buffering reports, which run until the pipeline is filled again.
static const CFTimeInterval RCTVLCSeekQuiet = 0.06;
static const CFTimeInterval RCTVLCSeekLimit = 0.5;

- (void)playAfterSeek
{
    NSUInteger request = ++_playRequest;
    [self playOnceSeekLanded:request];
}

- (void)playOnceSeekLanded:(NSUInteger)request
{
    if (request != _playRequest || !_player) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL landed = _seekBufferedAt > 0 && now - _seekBufferedAt >= RCTVLCSeekQuiet;
    if (!_paused || landed || now - _seekSentAt >= RCTVLCSeekLimit) {
        [self dbg:@"play after seek: %.0f ms after it (landed=%d)", (now - _seekSentAt) * 1000, landed];
        [self play];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [weakSelf playOnceSeekLanded:request];
    });
}

- (void)play
{
    _playRequest++;
    if (_player) {
        [self dbg:@"play (state=%d time=%d audioTracks=%d volume=%d muted=%d)", (int)_player.state,
         [[_player time] intValue], _player.numberOfAudioTracks, _player.audio.volume, _player.audio.isMuted];
        if (_pausingForInterruption) {
            _resumeAfterInterruption = YES;
            _resumeOncePaused = YES;
            return;
        }
        if (RCTVLCInterrupted && [self usesAudioOutput] && ![[AVAudioSession sharedInstance] setActive:YES error:nil]) {
            // During a call there is no sound to play with: plays once it is over.
            // The host is told: the editor has a clock to stop.
            if (_player.isPlaying && _player.canPause) {
                [self pauseForInterruption:NO];
                return;
            }
            if (!_player.canPause) _pauseOncePlaying = YES;
            _resumeAfterInterruption = YES;
            [self sendAudioInterrupted:@"began"];
            return;
        }
        if ([self usesAudioOutput]) RCTVLCInterrupted = NO;
        _resumeAfterInterruption = NO;
        [_player play];
        _paused = NO;
    }
}

- (void)pause
{
    _playRequest++;
    _resumeAfterInterruption = NO;
    _resumeOncePaused = NO;
    if (_player) {
        [self dbg:@"pause (state=%d time=%d)", (int)_player.state, [[_player time] intValue]];
        [_player pause];
        _paused = YES;
    }
}

- (void)setSource:(NSDictionary *)source
{
    // Store current autoplay state
    BOOL shouldAutoplay = _autoplay;
    float currentVolume = _pendingVolume;

    if (_player) {
        [self _release];
    }

    _videoInfo = nil;

    // [bavv edit start]
    NSString* uriString = [source objectForKey:@"uri"];
    NSURL* uri = [NSURL URLWithString:uriString];
    int initType = [source objectForKey:@"initType"];
    NSDictionary* initOptions = [source objectForKey:@"initOptions"];

    // Get acceptInvalidCertificates from source
    _acceptInvalidCertificates = [[source objectForKey:@"acceptInvalidCertificates"] boolValue];
    NSLog(@"iOS: Set acceptInvalidCertificates to %@", _acceptInvalidCertificates ? @"YES" : @"NO");

    if (initType == 1) {
        _player = [[VLCMediaPlayer alloc] init];
    } else {
        _player = [[VLCMediaPlayer alloc] initWithOptions:initOptions];
    }
    _player.delegate = self;
    _player.drawable = self;

    // VLCLibrary operations MUST happen on main thread to avoid deadlock
    VLCLibrary *library = _player.libraryInstance;

    // Disable logger to prevent deadlock - only enable in development if needed
    #if defined(DEBUG) && TARGET_IPHONE_SIMULATOR
    VLCConsoleLogger *consoleLogger = [[VLCConsoleLogger alloc] init];
    consoleLogger.level = kVLCLogLevelError; // Reduced from Debug to Error
    library.loggers = @[consoleLogger];
    #endif

    // Opt-in debug log file (`source.debugLog`: YES → tmp/vlc-player.log, or a string path).
    _debugLogger = nil;
    id debugLog = [source objectForKey:@"debugLog"];
    if ([debugLog isKindOfClass:[NSString class]] && [debugLog length] > 0) {
        _debugLogger = [[RCTVLCDebugLogger alloc] initWithPath:debugLog];
    } else if ([debugLog respondsToSelector:@selector(boolValue)] && [debugLog boolValue]) {
        // One file per player instance (tmp/vlc-player-<n>.log) so a later player never truncates
        // an earlier one's log.
        static int instanceCounter = 0;
        NSString *name = [NSString stringWithFormat:@"vlc-player-%d.log", ++instanceCounter];
        _debugLogger = [[RCTVLCDebugLogger alloc] initWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    }
    if (_debugLogger) {
        library.loggers = @[_debugLogger];
        [self dbg:@"setSource view=%p uri=%@ autoplay=%d volume=%.0f initOptions=%@", self, uriString, shouldAutoplay, currentVolume, initOptions];
    }

    // Create dialog provider with custom UI to handle dialogs programmatically
    self.dialogProvider = [[VLCDialogProvider alloc] initWithLibrary:library customUI:YES];
    self.dialogProvider.customRenderer = self;
    _player.media = [VLCMedia mediaWithURL:uri];

    // Configure audio session for playback
    NSError *error = nil;
    AVAudioSession *audioSession = [AVAudioSession sharedInstance];
    [audioSession setCategory:AVAudioSessionCategoryPlayback error:&error];
    if (error) {
        NSLog(@"Failed to set audio session category: %@", error);
    }
    [audioSession setActive:YES error:&error];
    if (error) {
        NSLog(@"Failed to activate audio session: %@", error);
    }

    if (shouldAutoplay) {
        [self dbg:@"autoplay play"];
        // Made during a call: held once it plays, until the call is over.
        _pauseOncePlaying = RCTVLCInterrupted;
        [_player play];
    }

    if (!isnan(currentVolume)) {
        [self setVolume:currentVolume];
    }

    [self applyAdjust];

    // [bavv edit end]
}

// Pushes the held colour adjustment to the current player's adjust filter. VLC's luma rule is
// `contrast × (y − 128) + 128 + (brightness − 1) × 255`, and saturation scales chroma around
// neutral; the filter is disabled entirely when the adjustment is off.
- (void)applyAdjust
{
    if (!_player) {
        return;
    }
    VLCAdjustFilter *filter = _player.adjustFilter;
    filter.contrast.value = @(_adjustContrast);
    filter.brightness.value = @(_adjustBrightness);
    filter.saturation.value = @(_adjustSaturation);
    filter.enabled = _adjustEnabled;
}

- (void)setAdjustEnabled:(BOOL)enabled
{
    _adjustEnabled = enabled;
    [self applyAdjust];
}

- (void)setContrast:(float)contrast
{
    _adjustContrast = contrast;
    [self applyAdjust];
}

- (void)setBrightness:(float)brightness
{
    _adjustBrightness = brightness;
    [self applyAdjust];
}

- (void)setSaturation:(float)saturation
{
    _adjustSaturation = saturation;
    [self applyAdjust];
}

- (void)setVolume:(float)volume
{
    _pendingVolume = volume;

    if (!_player) {
        return;
    }

    float clamped = MAX(0.f, MIN(volume, 200.f));
    if (clamped <= 1.f) {
        clamped = clamped * 100.f;
    }

    int vlcVolume = (int)lroundf(clamped);
    if (vlcVolume < 0) {
        vlcVolume = 0;
    } else if (vlcVolume > 200) {
        vlcVolume = 200;
    }

    if (_player.audio.volume != vlcVolume) {
        [self dbg:@"setVolume %d -> %d (state=%d)", _player.audio.volume, vlcVolume, (int)_player.state];
        _player.audio.volume = vlcVolume;
    }
}

- (void)setAutoplay:(BOOL)autoplay
{
    _autoplay = autoplay;

    if (autoplay)
        [self play];
}

- (void)setPaused:(BOOL)paused
{
    [self dbg:@"setPaused %d", paused];
    _paused = paused;

    if (!paused) {
        [self play];
    } else {
        [self pause];
    }
}

- (void)setResume:(BOOL)resume
{
    if (resume) {
        [self play];
    } else {
        [self pause];
    }
}

- (void)setSubtitleUri:(NSString *)subtitleUri
{
    NSURL *url = [NSURL URLWithString:subtitleUri];
    
    if (url.absoluteString.length != 0 && _player) {
        _subtitleUri = url;
        [_player addPlaybackSlave:_subtitleUri type:VLCMediaPlaybackSlaveTypeSubtitle enforce:YES];
    } else {
        NSLog(@"Invalid subtitle URI: %@", subtitleUri);
    }
}

// ==== player delegate methods ====

- (void)mediaPlayerTimeChanged:(NSNotification *)aNotification
{
    [self updateVideoProgress];
}

- (void)mediaPlayerStateChanged:(NSNotification *)aNotification
{

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSLog(@"userInfo %@",[aNotification userInfo]);
    NSLog(@"standardUserDefaults %@",defaults);
    if (_player) {
        VLCMediaPlayerState state = _player.state;
        [self dbg:@"state -> %d (time=%d audioTracks=%d)", (int)state, [[_player time] intValue], _player.numberOfAudioTracks];
        switch (state) {
            case VLCMediaPlayerStateOpening:
                 NSLog(@"VLCMediaPlayerStateOpening  %i", _player.numberOfAudioTracks);
                self.onVideoOpen(@{
                                     @"target": self.reactTag
                                     });
                self.onVideoLoadStart(@{
                                           @"target": self.reactTag
                                           });
                break;
            case VLCMediaPlayerStatePaused:
                _paused = YES;
                [self stopProgressTimer];
                [self emitPausedProgress];
                _pausingForInterruption = NO;
                if (_resumeOncePaused) {
                    _resumeOncePaused = NO;
                    [self resumeAfterInterruption];
                    if (!_paused) break;
                    if (_resumeAfterInterruption) [self sendAudioInterrupted:@"began"];
                }
                NSLog(@"VLCMediaPlayerStatePaused %i", _player.numberOfAudioTracks);
                // A player paused by libVLC itself (`--start-paused`) never reaches
                // updateVideoProgress, so emit onVideoLoad from here once the size is known.
                if (_player.videoSize.width > 0) {
                    [self updateVideoInfo];
                }
                self.onVideoPaused(@{
                                     @"target": self.reactTag
                                     });
                break;
            case VLCMediaPlayerStateStopped:
                [self stopProgressTimer];
                NSLog(@"VLCMediaPlayerStateStopped %i", _player.numberOfAudioTracks);
                self.onVideoStopped(@{
                                      @"target": self.reactTag
                                      });
                break;
            case VLCMediaPlayerStateBuffering:
                _seekBufferedAt = CFAbsoluteTimeGetCurrent();
                NSLog(@"VLCMediaPlayerStateBuffering %i", _player.numberOfAudioTracks);
                self.onVideoBuffering(@{
                                        @"target": self.reactTag
                                        });
                break;
            case VLCMediaPlayerStatePlaying:
                // Was opening when a call came: its audio output may be one that iOS has stopped.
                if (_pauseOncePlaying && _player.canPause) {
                    _pauseOncePlaying = NO;
                    if ([self usesAudioOutput]) {
                        [self pauseForInterruption:YES];
                        break;
                    }
                }
                _paused = NO;
                [self startProgressTimer];
                NSLog(@"VLCMediaPlayerStatePlaying %i", _player.numberOfAudioTracks);
                self.onVideoPlaying(@{
                                      @"target": self.reactTag,
                                      @"seekable": [NSNumber numberWithBool:[_player isSeekable]],
                                      @"duration":[NSNumber numberWithInt:[_player.media.length intValue]]
                                      });
                break;
            case VLCMediaPlayerStateEnded:
                [self stopProgressTimer];
                NSLog(@"VLCMediaPlayerStateEnded %i",  _player.numberOfAudioTracks);
                int currentTime   = [[_player time] intValue];
                int remainingTime = [[_player remainingTime] intValue];
                int duration      = [_player.media.length intValue];

                self.onVideoEnded(@{
                                    @"target": self.reactTag,
                                    @"currentTime": [NSNumber numberWithInt:currentTime],
                                    @"remainingTime": [NSNumber numberWithInt:remainingTime],
                                    @"duration":[NSNumber numberWithInt:duration],
                                    @"position":[NSNumber numberWithFloat:_player.position]
                                    });
                break;
            case VLCMediaPlayerStateError:
                NSLog(@"VLCMediaPlayerStateError %i", _player.numberOfAudioTracks);
                // This callback doesn't have any data about the error, we need to rely on the error dialog
                [self _release];
                break;
            default:
                break;
        }
    }
}


//   ===== media delegate methods =====

- (void)mediaDidFinishParsing:(VLCMedia *)aMedia {
    NSLog(@"VLCMediaDidFinishParsing %i", _player.numberOfAudioTracks);
}

- (void)mediaMetaDataDidChange:(VLCMedia *)aMedia{
    NSLog(@"VLCMediaMetaDataDidChange %i", _player.numberOfAudioTracks);
}

- (void)mediaPlayer:(VLCMediaPlayer *)player recordingStoppedAtPath:(NSString *)path {
    if (self.onRecordingState) {
        self.onRecordingState(@{
            @"target": self.reactTag,
            @"isRecording": @NO,
            @"recordPath": path ?: [NSNull null]
        });
    }
}

//   ===================================

- (int)liveTimeMs
{
    if (_player && [_player respondsToSelector:@selector(libVLCMediaPlayer)]) {
        void *mediaPlayer = [_player libVLCMediaPlayer];
        if (mediaPlayer) {
            int64_t time = libvlc_media_player_get_time(mediaPlayer);
            if (time >= 0) {
                return (int)time;
            }
        }
    }
    return [[_player time] intValue];
}

- (void)setProgressUpdateInterval:(float)intervalMs
{
    _progressUpdateIntervalMs = intervalMs;
    if (!_paused && _player.isPlaying) {
        [self startProgressTimer];
    } else {
        [self stopProgressTimer];
    }
}

- (void)startProgressTimer
{
    [self stopProgressTimer];
    if (_progressUpdateIntervalMs <= 0) return;
    __weak RCTVLCPlayer *weakSelf = self;
    _progressTimer = [NSTimer timerWithTimeInterval:_progressUpdateIntervalMs / 1000.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf updateVideoProgress];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_progressTimer forMode:NSRunLoopCommonModes];
}

- (void)stopProgressTimer
{
    [_progressTimer invalidate];
    _progressTimer = nil;
}

- (NSDictionary *)audioStats
{
    VLCMedia *media = _player.media;
    return @{
        @"decodedBlocks": @(media.numberOfDecodedAudioBlocks),
        @"playedBuffers": @(media.numberOfPlayedAudioBuffers),
        @"lostBuffers": @(media.numberOfLostAudioBuffers),
    };
}

// The position a pause landed on, from the live clock (VLCKit's cached time can be stale here),
// and libVLC's audio counters for the current media (cumulative since it was opened): a caller
// compares two pauses to see whether the run between them produced any sound.
- (void)emitPausedProgress
{
    if (!_player || !self.onVideoProgress) return;
    VLCMedia *media = _player.media;
    self.onVideoProgress(@{
                           @"target": self.reactTag,
                           @"currentTime": [NSNumber numberWithInt:[self liveTimeMs]],
                           @"remainingTime": [NSNumber numberWithInt:[[_player remainingTime] intValue]],
                           @"duration": [NSNumber numberWithInt:[media.length intValue]],
                           @"position": [NSNumber numberWithFloat:_player.position],
                           @"paused": @YES,
                           @"audioStats": [self audioStats],
                           });
}

- (void)updateVideoProgress
{
    if (_player && !_paused) {
        int currentTime   = [self liveTimeMs];
        int remainingTime = [[_player remainingTime] intValue];
        int duration      = [_player.media.length intValue];
        [self updateVideoInfo];

        self.onVideoProgress(@{
                               @"target": self.reactTag,
                               @"currentTime": [NSNumber numberWithInt:currentTime],
                               @"remainingTime": [NSNumber numberWithInt:remainingTime],
                               @"duration":[NSNumber numberWithInt:duration],
                               @"position":[NSNumber numberWithFloat:_player.position],
                               @"audioStats": [self audioStats],
                               });
    }
}

- (void)updateVideoInfo
{
    NSMutableDictionary *info = [NSMutableDictionary new];
    info[@"duration"] = _player.media.length.value;
    int i;
    if (_player.videoSize.width > 0) {
        info[@"videoSize"] =  @{
            @"width":  @(_player.videoSize.width),
            @"height": @(_player.videoSize.height)
        };
    }

    if (_player.numberOfAudioTracks > 0) {
            NSMutableArray *tracks = [NSMutableArray new];
            for (i = 0; i < _player.numberOfAudioTracks; i++) {
                if (_player.audioTrackIndexes[i] && _player.audioTrackNames[i]) {
                    [tracks addObject:  @{
                        @"id": _player.audioTrackIndexes[i],
                        @"name":  _player.audioTrackNames[i]
                    }];
                }
            }
            info[@"audioTracks"] = tracks;
        }

        if (_player.numberOfSubtitlesTracks > 0) {
            NSMutableArray *tracks = [NSMutableArray new];
            for (i = 0; i < _player.numberOfSubtitlesTracks; i++) {
                if (_player.videoSubTitlesIndexes[i] && _player.videoSubTitlesNames[i]) {
                    [tracks addObject:  @{
                        @"id": _player.videoSubTitlesIndexes[i],
                        @"name":  _player.videoSubTitlesNames[i]
                    }];
                }
            }
            info[@"textTracks"] = tracks;
        }

        if (![_videoInfo isEqualToDictionary:info]) {
            self.onVideoLoad(info);
            _videoInfo = info;
        }
}

- (void)jumpBackward:(int)interval
{
    if (interval>=0 && interval <= [_player.media.length intValue])
        [_player jumpBackward:interval];
}

- (void)jumpForward:(int)interval
{
    if (interval>=0 && interval <= [_player.media.length intValue])
        [_player jumpForward:interval];
}

- (void)setSeek:(float)pos
{
    if ([_player isSeekable]) {
        if (pos>=0 && pos <= 1) {
            [self dbg:@"seek position=%.4f (state=%d time=%d)", pos, (int)_player.state, [[_player time] intValue]];
            _seekSentAt = CFAbsoluteTimeGetCurrent();
            _seekBufferedAt = 0;
            [_player setPosition:pos];
        }
    }
}

- (void)setSnapshotPath:(NSString*)path
{
    if (_player)
        [_player saveVideoSnapshotAt:path withWidth:0 andHeight:0];
}

- (void)setRate:(float)rate
{
    [_player setRate:rate];
}

- (void)setAudioTrack:(int)track
{
    [_player setCurrentAudioTrackIndex: track];
}

- (void)setTextTrack:(int)track
{
    [_player setCurrentVideoSubTitleIndex:track];
}

- (void)startRecording:(NSString*)path
{
    [_player startRecordingAtPath:path];
    if (self.onRecordingState) {
        self.onRecordingState(@{
            @"target": self.reactTag,
            @"isRecording": @YES
        });
    }
}

- (void)stopRecording
{
    [_player stopRecording];
}

- (void)stopPlayer
{
    [_player stop];
}

- (void)snapshot:(NSString*)path
{
    @try {
        if (_player) {
            [_player saveVideoSnapshotAt:path withWidth:_player.videoSize.width andHeight:_player.videoSize.height];
            self.onSnapshot(@{
                @"success": @YES,
                @"path": path,
                @"error": [NSNull null],
                @"target": self.reactTag
            });
        } else {
            @throw [NSException exceptionWithName:@"PlayerNotInitialized" reason:@"Player is not initialized" userInfo:nil];
        }
    } @catch (NSException *e) {
        NSLog(@"Error in snapshot: %@", e);
        self.onSnapshot(@{
            @"success": @NO,
            @"error": [e description],
            @"target": self.reactTag
        });
    }
}

- (void)setVideoAspectRatio:(NSString *)ratio{
    char *char_content = [ratio cStringUsingEncoding:NSASCIIStringEncoding];
    [_player setVideoAspectRatio:char_content];
}

- (void)setMuted:(BOOL)value
{
    if (_player) {
        [self dbg:@"setMuted %d", value];
        [[_player audio] setMuted:value];
    }
}

#pragma mark - VLCCustomDialogRendererProtocol

- (void)showErrorWithTitle:(NSString *)title message:(NSString *)message {
    NSLog(@"VLC Error - Title: %@, Message: %@", title, message);
    if (self.onVideoError) {
        self.onVideoError(@{
            @"target": self.reactTag,
            @"title": title ?: [NSNull null],
            @"message": message ?: [NSNull null]
        });
    }
}

- (void)showLoginWithTitle:(NSString *)title
                   message:(NSString *)message
           defaultUsername:(NSString *)username
          askingForStorage:(BOOL)askingForStorage
             withReference:(NSValue *)reference {
    NSLog(@"VLC Login - Title: %@, Message: %@", title, message);
    if (self.onVideoError) {
        self.onVideoError(@{
            @"target": self.reactTag,
            @"title": title ?: [NSNull null],
            @"message": message ?: [NSNull null]
        });
    }
}

- (void)showQuestionWithTitle:(NSString *)title
                      message:(NSString *)message
                         type:(VLCDialogQuestionType)type
                 cancelString:(NSString *)cancel
               action1String:(NSString *)action1
               action2String:(NSString *)action2
               withReference:(NSValue *)reference {
    
    NSLog(@"VLC Question - Title: %@, Message: %@", title, message);
    
    // Check if this is a certificate-related dialog
    NSString *fullText = [NSString stringWithFormat:@"%@ %@", title ?: @"", message ?: @""];
    BOOL isCertificateDialog = [fullText containsString:@"certificate"] ||
                              [fullText containsString:@"SSL"] ||
                              [fullText containsString:@"TLS"] ||
                              [fullText containsString:@"cert"] ||
                              [fullText containsString:@"security"];
    
    if (isCertificateDialog) {
        if (_acceptInvalidCertificates) {
            // Accept certificate (usually action1)
            [self.dialogProvider postAction:1 forDialogReference:reference];
            NSLog(@"iOS: Auto-accepted certificate dialog");
        } else {
            // Reject certificate (cancel)
            [self.dialogProvider postAction:3 forDialogReference:reference]; // Cancel
            NSLog(@"iOS: Rejected certificate dialog");
        }
    } else {
        // For other dialogs, default to cancel
        [self.dialogProvider postAction:3 forDialogReference:reference];
    }
}

- (void)showProgressWithTitle:(NSString *)title
                      message:(NSString *)message
                isIndeterminate:(BOOL)indeterminate
                       position:(float)position
                 cancelString:(NSString *)cancel
                withReference:(NSValue *)reference {
    NSLog(@"VLC Progress - Title: %@, Message: %@, Position: %.2f", title, message, position);
    // Handle progress dialog if needed
}

- (void)updateProgressWithReference:(NSValue *)reference
                            message:(NSString *)message
                           position:(float)position {
    // Update progress dialog
}

- (void)cancelDialogWithReference:(NSValue *)reference {
    NSLog(@"VLC Dialog cancelled");
    // Handle dialog cancellation
}

- (void)setAcceptInvalidCertificates:(BOOL)accept
{
    _acceptInvalidCertificates = accept;
    NSLog(@"iOS: Set acceptInvalidCertificates to %@", accept ? @"YES" : @"NO");
}

- (void)_release
{
    _playRequest++;
    _seekSentAt = 0;
    _resumeOncePaused = NO;
    _pausingForInterruption = NO;
    _pauseOncePlaying = NO;
    _resumeAfterInterruption = NO;
    [self stopProgressTimer];
    // Don't remove notification observers here - they should persist for app lifecycle
    // [[NSNotificationCenter defaultCenter] removeObserver:self];

    if (_player) {
        if (_player.media) {
            [_player stop];
        }
        _player.delegate = nil;
        _player = nil;
    }

    if (self.dialogProvider) {
        self.dialogProvider = nil;
    }

    // Don't nil out eventDispatcher - it should persist
    // _eventDispatcher = nil;
}


#pragma mark - Lifecycle
- (void)removeFromSuperview
{
    NSLog(@"removeFromSuperview");
    // Clean up notification observers only when view is actually removed
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    // Before the player stops, so that its stop turns the session off and other apps' sound comes back.
    [self holdAudioSession:NO];
    [self _release];
    _eventDispatcher = nil;
    [super removeFromSuperview];
}

@end
