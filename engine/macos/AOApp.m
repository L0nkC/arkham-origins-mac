#include <mach-o/dyld.h>
#include <unistd.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <CommonCrypto/CommonDigest.h>
#import <os/lock.h>
#import "AOGameView.h"
#import "AOOptions.h"
#import "AOSurface.h"
#import "AOPad.h"
#import "AOLSFG.h"
#include "AODisplay.h"
#include <IOKit/graphics/IOGraphicsTypes.h>
#include "AONativeMedia.h"
#include "input.h"
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static CAMetalLayer *screenLayer;
static CGSize lockedDrawableSize;

extern void ao_display_configure_scaled(unsigned out_w, unsigned out_h, unsigned scale_pct);
extern unsigned ao_output_width(void);
extern unsigned ao_output_height(void);
extern void ao_display_set_refresh(int hz);
extern void ao_graphics_configure(int upscaler, int aa);

@interface AOMetalView : NSView
@end
@implementation AOMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)applyLockedDrawableSize {
    if (lockedDrawableSize.width > 0 && lockedDrawableSize.height > 0 &&
        [self.layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *ml = (CAMetalLayer *)self.layer;
        if (!CGSizeEqualToSize(ml.drawableSize, lockedDrawableSize)) {
            ml.drawableSize = lockedDrawableSize;
        }
    }
}
- (void)layout {
    [super layout];
    [self applyLockedDrawableSize];
}
- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self applyLockedDrawableSize];
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self applyLockedDrawableSize];
}
@end

static NSWindow *mainWindow;
static pthread_mutex_t activeLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t activeChanged = PTHREAD_COND_INITIALIZER;
static BOOL active = YES;

static pthread_mutex_t fullscreenLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t fullscreenDone = PTHREAD_COND_INITIALIZER;
static BOOL fullscreenTransitionPending = NO;

static void setFullscreenTransitionPending(BOOL pending) {
    pthread_mutex_lock(&fullscreenLock);
    fullscreenTransitionPending = pending;
    if (!pending) pthread_cond_broadcast(&fullscreenDone);
    pthread_mutex_unlock(&fullscreenLock);
}

static void waitForFullscreenTransition(void) {
    if (NSThread.isMainThread) return;
    pthread_mutex_lock(&fullscreenLock);
    if (fullscreenTransitionPending) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_sec += 3;
        while (fullscreenTransitionPending) {
            if (pthread_cond_timedwait(&fullscreenDone, &fullscreenLock, &ts) == ETIMEDOUT) break;
        }
    }
    pthread_mutex_unlock(&fullscreenLock);
}

static void setActive(BOOL value) {
    pthread_mutex_lock(&activeLock);
    active = value;
    pthread_cond_broadcast(&activeChanged);
    pthread_mutex_unlock(&activeLock);
}

void ao_wait_active(void) {
    pthread_mutex_lock(&activeLock);
    while (!active) pthread_cond_wait(&activeChanged, &activeLock);
    pthread_mutex_unlock(&activeLock);
}

static void onMain(dispatch_block_t work) {
    if (NSThread.isMainThread) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
}

CAMetalLayer *ao_surface(id<MTLDevice> device, CGSize size) {
    waitForFullscreenTransition();
    onMain(^{
        if (mainWindow) [mainWindow layoutIfNeeded];
        lockedDrawableSize = size;
        screenLayer.device = device;
        screenLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        screenLayer.framebufferOnly = NO;
        screenLayer.drawableSize = size;
        screenLayer.contentsGravity = kCAGravityResizeAspect;
        screenLayer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        int maxFps = ao_display_max_fps();
        BOOL wantVsync = ao_display_vsync() && (maxFps > 0 && maxFps <= ao_display_refresh());
        screenLayer.displaySyncEnabled = wantVsync;
        screenLayer.maximumDrawableCount = 3;

        // Present one initial black frame on the main thread so injected Metal hooks (such as
        // Valve's Steam Overlay CMetalRenderer) run UpdateWindowBounds() synchronously before
        // their first RenderOverlay() instead of starting with hardcoded 1920x1200 bounds
        // off-thread and jumping DPI mid-notification.
        id<MTLCommandQueue> primeQueue = [device newCommandQueue];
        id<CAMetalDrawable> drawable = [screenLayer nextDrawable];
        if (primeQueue && drawable && drawable.texture) {
            id<MTLCommandBuffer> cmd = [primeQueue commandBuffer];
            if (cmd) {
                MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd.colorAttachments[0].texture = drawable.texture;
                rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
                if (enc) [enc endEncoding];
                [cmd presentDrawable:drawable];
                [cmd commit];
                [cmd waitUntilScheduled];
            }
        }
    });
    return screenLayer;
}

void ao_resize_surface(CGSize size) {
    onMain(^{
        lockedDrawableSize = size;
        screenLayer.drawableSize = size;
    });
}

// Query the physical panel pixel dimensions for the target NSScreen even when
// macOS uses a scaled HiDPI backing buffer (e.g. 1440x900@2x = 2880x1800 on
// a 2560x1600 physical Retina panel). Supports AO_OUTPUT_WIDTH/HEIGHT.
static void detectPhysicalDisplayPixels(NSScreen *screen,
                                        unsigned *outPanelW, unsigned *outPanelH,
                                        unsigned *outBackingW, unsigned *outBackingH) {
    CGFloat scale = screen ? screen.backingScaleFactor : 2.0;
    NSRect screenFrame = screen ? screen.frame : NSMakeRect(0, 0, 1280, 720);
    unsigned backW = (unsigned)llround(screenFrame.size.width * scale);
    unsigned backH = (unsigned)llround(screenFrame.size.height * scale);
    if (backW < 640) backW = 1280;
    if (backH < 480) backH = 720;

    unsigned panelW = backW;
    unsigned panelH = backH;

    if (screen) {
        NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
        CGDirectDisplayID did = num ? (CGDirectDisplayID)num.unsignedIntValue : CGMainDisplayID();
        double curAspect = 0.0;
        CGDisplayModeRef curMode = CGDisplayCopyDisplayMode(did);
        if (curMode) {
            size_t cw = CGDisplayModeGetPixelWidth(curMode);
            size_t ch = CGDisplayModeGetPixelHeight(curMode);
            if (cw >= 640 && ch >= 480) curAspect = (double)cw / (double)ch;
            CGDisplayModeRelease(curMode);
        }

        NSDictionary *opts = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
        CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)opts);
        if (modes) {
            uint64_t bestAspectPixels = 0;
            unsigned bestAspectW = 0, bestAspectH = 0;
            uint64_t bestAnyPixels = 0;
            unsigned bestAnyW = 0, bestAnyH = 0;

            CFIndex count = CFArrayGetCount(modes);
            for (CFIndex i = 0; i < count; i++) {
                CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                if (!m || !(CGDisplayModeGetIOFlags(m) & kDisplayModeNativeFlag)) continue;
                size_t pw = CGDisplayModeGetPixelWidth(m);
                size_t ph = CGDisplayModeGetPixelHeight(m);
                if (pw < 640 || ph < 480 || pw > 16384 || ph > 16384) continue;
                uint64_t pixels = (uint64_t)pw * (uint64_t)ph;
                if (pixels > bestAnyPixels) {
                    bestAnyPixels = pixels;
                    bestAnyW = (unsigned)pw;
                    bestAnyH = (unsigned)ph;
                }
                if (curAspect > 0.0) {
                    double ma = (double)pw / (double)ph;
                    if (fabs(ma - curAspect) <= 0.05 && pixels > bestAspectPixels) {
                        bestAspectPixels = pixels;
                        bestAspectW = (unsigned)pw;
                        bestAspectH = (unsigned)ph;
                    }
                }
            }
            CFRelease(modes);

            if (bestAspectW > 0 && bestAspectH > 0) {
                panelW = bestAspectW;
                panelH = bestAspectH;
            } else if (bestAnyW > 0 && bestAnyH > 0) {
                panelW = bestAnyW;
                panelH = bestAnyH;
            }
        }
    }

    const char *envW = getenv("AO_OUTPUT_WIDTH");
    const char *envH = getenv("AO_OUTPUT_HEIGHT");
    if (envW && envH) {
        unsigned ow = (unsigned)strtoul(envW, NULL, 10);
        unsigned oh = (unsigned)strtoul(envH, NULL, 10);
        if (ow >= 640 && ow <= 16384 && oh >= 480 && oh <= 16384) {
            panelW = ow;
            panelH = oh;
        }
    }

    if (outPanelW) *outPanelW = panelW;
    if (outPanelH) *outPanelH = panelH;
    if (outBackingW) *outBackingW = backW;
    if (outBackingH) *outBackingH = backH;
}

// Native macOS fullscreen (toggleFullScreen:) confines the window below the camera housing
// (screen.frame.size.height - safeAreaInsets.top) on notched MacBooks. Rendering at the full
// panel height causes CAMetalLayer's aspect-fit gravity to add left/right pillarbox bars. Matching the usable
// below-notch aspect for all games eliminates side bars at any display scaling and keeps top HUD
// elements clear while leaving the housing strip black. AO_NOTCH_SAFE=0/1 overrides.
static BOOL notchSafeWanted(void) {
    const char *env = getenv("AO_NOTCH_SAFE");
    if (env && env[0]) return env[0] != '0';
    return YES;
}

// An explicit output resolution (AO_OUTPUT_WIDTH/HEIGHT) is a deliberate choice; leave it alone.
static BOOL outputSizeOverridden(void) {
    const char *w = getenv("AO_OUTPUT_WIDTH");
    const char *h = getenv("AO_OUTPUT_HEIGHT");
    return (w && w[0]) || (h && h[0]);
}

// Height of the camera housing in points: the screen's safe-area inset, or AO_NOTCH_SIM_PX
// (pixels) on Macs without a notch, so the layout can be exercised and screenshotted everywhere.
static CGFloat notchTopInsetPoints(NSScreen *screen) {
    if (!screen) return 0;
    const char *sim = getenv("AO_NOTCH_SIM_PX");
    if (sim && sim[0]) {
        double px = strtod(sim, NULL);
        CGFloat scale = screen.backingScaleFactor > 0 ? screen.backingScaleFactor : 2.0;
        return px > 0 ? (CGFloat)(px / scale) : 0;
    }
    CGFloat top = 0;
    if (@available(macOS 12.0, *)) top = screen.safeAreaInsets.top;
    if (!(top >= 4)) return 0;
    return ceil(MIN(top, (CGFloat)80));
}

// macOS virtual key code -> DirectInput scancode (DIK_*)
static const uint8_t mac2dik[128] = {
    [0x00] = 0x1E, [0x01] = 0x1F, [0x02] = 0x20, [0x03] = 0x21, [0x04] = 0x23, [0x05] = 0x22, [0x06] = 0x2C, [0x07] = 0x2D,
    [0x08] = 0x2E, [0x09] = 0x2F, [0x0B] = 0x30, [0x0C] = 0x10, [0x0D] = 0x11, [0x0E] = 0x12, [0x0F] = 0x13, [0x10] = 0x15,
    [0x11] = 0x14, [0x12] = 0x02, [0x13] = 0x03, [0x14] = 0x04, [0x15] = 0x05, [0x16] = 0x07, [0x17] = 0x06, [0x18] = 0x0D,
    [0x19] = 0x0A, [0x1A] = 0x08, [0x1B] = 0x0C, [0x1C] = 0x09, [0x1D] = 0x0B, [0x1E] = 0x1B, [0x1F] = 0x18, [0x20] = 0x16,
    [0x21] = 0x1A, [0x22] = 0x17, [0x23] = 0x19, [0x24] = 0x1C, [0x25] = 0x26, [0x26] = 0x24, [0x27] = 0x28, [0x28] = 0x25,
    [0x29] = 0x27, [0x2A] = 0x2B, [0x2B] = 0x33, [0x2C] = 0x35, [0x2D] = 0x31, [0x2E] = 0x32, [0x2F] = 0x34, [0x30] = 0x0F,
    [0x31] = 0x39, [0x32] = 0x29, [0x33] = 0x0E, [0x35] = 0x01, [0x37] = 0xDB, [0x38] = 0x2A, [0x39] = 0x3A, [0x3A] = 0x38,
    [0x3B] = 0x1D, [0x3C] = 0x36, [0x3D] = 0xB8, [0x3E] = 0x9D, [0x41] = 0x53, [0x43] = 0x37, [0x45] = 0x4E, [0x4B] = 0xB5,
    [0x4C] = 0x9C, [0x4E] = 0x4A, [0x52] = 0x52, [0x53] = 0x4F, [0x54] = 0x50, [0x55] = 0x51, [0x56] = 0x4B, [0x57] = 0x4C,
    [0x58] = 0x4D, [0x59] = 0x47, [0x5B] = 0x48, [0x5C] = 0x49, [0x60] = 0x3F, [0x61] = 0x40, [0x62] = 0x41, [0x63] = 0x3D,
    [0x64] = 0x42, [0x65] = 0x43, [0x67] = 0x57, [0x6D] = 0x44, [0x6F] = 0x58, [0x72] = 0xD2, [0x73] = 0xC7, [0x74] = 0xC9,
    [0x75] = 0xD3, [0x76] = 0x3E, [0x77] = 0xCF, [0x78] = 0x3C, [0x79] = 0xD1, [0x7A] = 0x3B, [0x7B] = 0xCB, [0x7C] = 0xCD,
    [0x7D] = 0xD0, [0x7E] = 0xC8,
};

void AOApplyIniSettings(NSMutableArray<NSString *> *lines,
                         NSDictionary<NSString *, NSDictionary *> *settings) {
    for (NSString *section in settings) {
        NSDictionary *keys = settings[section];
        NSMutableSet *pending = [NSMutableSet setWithArray:keys.allKeys];
        BOOL inside = NO;
        NSInteger insert = -1;
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSString *line = [lines[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if ([line hasPrefix:@"["] && [line hasSuffix:@"]"]) {
                if (inside && insert < 0) insert = (NSInteger)i;
                inside = [[[line substringWithRange:NSMakeRange(1, line.length - 2)] lowercaseString] isEqualToString:section];
            } else if (inside) {
                NSRange equal = [line rangeOfString:@"="];
                if (equal.location != NSNotFound) {
                    NSString *key = [[[line substringToIndex:equal.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
                    NSArray *value = keys[key];
                    if (value) {
                        lines[i] = [NSString stringWithFormat:@"%@=%@", value[0], value[1]];
                        [pending removeObject:key];
                    }
                }
            }
        }
        if (pending.count > 0) {
            if (insert < 0) {
                insert = (NSInteger)lines.count;
                if (!inside) {
                    [lines addObject:[NSString stringWithFormat:@"[%@]", section]];
                    insert++;
                }
            }
            for (NSString *key in pending) {
                NSArray *value = keys[key];
                [lines insertObject:[NSString stringWithFormat:@"%@=%@", value[0], value[1]] atIndex:(NSUInteger)insert++];
            }
        }
    }
}

static NSString *exeHash(NSURL *url) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    [stream open];
    uint8_t buffer[16384];
    NSInteger n;
    while ((n = [stream read:buffer maxLength:sizeof buffer]) > 0)
        CC_SHA256_Update(&hash, buffer, (CC_LONG)n);
    [stream close];
    if (n < 0) return nil;
    uint8_t bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(bytes, &hash);
    NSMutableString *result = [NSMutableString string];
    for (size_t i = 0; i < sizeof bytes; ++i) [result appendFormat:@"%02x", bytes[i]];
    return result;
}

@interface AOHapticMotor : NSObject {
    os_unfair_lock _stateLock;
    BOOL _engineStarted;
    BOOL _playing;
    BOOL _needsRebuild;
}
@property (nonatomic, strong) CHHapticEngine *engine;
@property (nonatomic, strong) CHHapticPattern *pattern;
@property (nonatomic, strong) id<CHHapticPatternPlayer> player;
@property (nonatomic, copy) GCHapticsLocality locality;
@property (nonatomic) BOOL loggedRuntimeError;
- (instancetype)initWithController:(GCController *)controller
                          locality:(GCHapticsLocality)locality
                         sharpness:(float)sharpness;
- (void)setIntensity:(float)intensity;
- (void)shutdown;
@end

@implementation AOHapticMotor
- (instancetype)initWithController:(GCController *)controller
                          locality:(GCHapticsLocality)locality
                         sharpness:(float)sharpness {
    self = [super init];
    if (!self) return nil;
    _stateLock = OS_UNFAIR_LOCK_INIT;
    if (!controller.haptics) return nil;
    const char *locName = locality.UTF8String ?: "unknown";
    CHHapticEngine *engine = [controller.haptics createEngineWithLocality:locality];
    if (!engine) {
        fprintf(stderr, "[haptics] createEngineWithLocality(%s) returned nil\n", locName);
        return nil;
    }
    engine.playsHapticsOnly = YES;
    __weak typeof(self) weakSelf = self;
    engine.resetHandler = ^{
        AOHapticMotor *s = weakSelf;
        if (!s) return;
        os_unfair_lock_lock(&s->_stateLock);
        s->_engineStarted = NO;
        s->_playing = NO;
        s->_needsRebuild = YES;
        os_unfair_lock_unlock(&s->_stateLock);
    };
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        (void)reason;
        AOHapticMotor *s = weakSelf;
        if (!s) return;
        os_unfair_lock_lock(&s->_stateLock);
        s->_engineStarted = NO;
        s->_playing = NO;
        os_unfair_lock_unlock(&s->_stateLock);
    };
    CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
    CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
    CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                      parameters:@[pInt, pShp]
                                                    relativeTime:0.0
                                                        duration:GCHapticDurationInfinite];
    NSError *err = nil;
    CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
    if (!pat) {
        fprintf(stderr, "[haptics] CHHapticPattern(%s) failed: %s\n",
                locName, err ? err.localizedDescription.UTF8String : "unknown");
        return nil;
    }
    id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pat error:&err];
    if (!player) {
        fprintf(stderr, "[haptics] createPlayerWithPattern(%s) failed: %s\n",
                locName, err ? err.localizedDescription.UTF8String : "unknown");
        return nil;
    }
    _engine = engine;
    _pattern = pat;
    _player = player;
    _locality = [locality copy];
    return self;
}

- (void)setIntensity:(float)intensity {
    if (intensity < 0.0f) intensity = 0.0f;
    if (intensity > 1.0f) intensity = 1.0f;
    if (!self.engine) return;

    os_unfair_lock_lock(&_stateLock);
    BOOL started = _engineStarted;
    BOOL playing = _playing;
    BOOL needsRebuild = _needsRebuild;
    _needsRebuild = NO;
    os_unfair_lock_unlock(&_stateLock);

    if (needsRebuild) {
        self.player = nil;
        playing = NO;
    }

    if (intensity <= 0.001f) {
        if (playing && self.player) {
            [self.player stopAtTime:CHHapticTimeImmediate error:nil];
        }
        os_unfair_lock_lock(&_stateLock);
        _playing = NO;
        os_unfair_lock_unlock(&_stateLock);
        return;
    }

    const char *locName = self.locality.UTF8String ?: "unknown";
    for (int attempt = 0; attempt < 2; ++attempt) {
        NSError *err = nil;
        if (!started) {
            if (![self.engine startAndReturnError:&err]) {
                if (!self.loggedRuntimeError) {
                    fprintf(stderr, "[haptics] startAndReturnError(%s) failed: %s\n",
                            locName, err ? err.localizedDescription.UTF8String : "unknown");
                    self.loggedRuntimeError = YES;
                }
                return;
            }
            started = YES;
            os_unfair_lock_lock(&_stateLock);
            _engineStarted = YES;
            os_unfair_lock_unlock(&_stateLock);
        }
        if (!self.player) {
            self.player = [self.engine createPlayerWithPattern:self.pattern error:&err];
            if (!self.player) {
                if (!self.loggedRuntimeError) {
                    fprintf(stderr, "[haptics] recreate player(%s) failed: %s\n",
                            locName, err ? err.localizedDescription.UTF8String : "unknown");
                    self.loggedRuntimeError = YES;
                }
                return;
            }
            playing = NO;
        }
        CHHapticDynamicParameter *dyn = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                                                        value:intensity
                                                                                 relativeTime:0.0];
        BOOL ok = YES;
        if (!playing) {
            // Set intensity before starting to avoid a full-strength initial burst, then reinforce
            // right after start in case startAtTime resets dynamic parameters.
            ok = [self.player sendParameters:@[dyn] atTime:CHHapticTimeImmediate error:&err] &&
                 [self.player startAtTime:CHHapticTimeImmediate error:&err] &&
                 [self.player sendParameters:@[dyn] atTime:CHHapticTimeImmediate error:&err];
            if (ok) {
                os_unfair_lock_lock(&_stateLock);
                _playing = YES;
                os_unfair_lock_unlock(&_stateLock);
                self.loggedRuntimeError = NO;
                return;
            }
        } else {
            ok = [self.player sendParameters:@[dyn] atTime:CHHapticTimeImmediate error:&err];
            if (ok) {
                self.loggedRuntimeError = NO;
                return;
            }
        }

        os_unfair_lock_lock(&_stateLock);
        _engineStarted = NO;
        _playing = NO;
        os_unfair_lock_unlock(&_stateLock);
        started = NO;
        playing = NO;
        self.player = nil;
        if (attempt == 1 && !self.loggedRuntimeError) {
            fprintf(stderr, "[haptics] playback(%s) failed: %s\n",
                    locName, err ? err.localizedDescription.UTF8String : "unknown");
            self.loggedRuntimeError = YES;
        }
    }
}

- (void)shutdown {
    os_unfair_lock_lock(&_stateLock);
    BOOL started = _engineStarted;
    BOOL playing = _playing;
    _engineStarted = NO;
    _playing = NO;
    _needsRebuild = NO;
    os_unfair_lock_unlock(&_stateLock);

    self.engine.resetHandler = nil;
    self.engine.stoppedHandler = nil;
    if (playing && self.player) {
        [self.player stopAtTime:CHHapticTimeImmediate error:nil];
    }
    if (started && self.engine) {
        [self.engine stopWithCompletionHandler:nil];
    }
    self.player = nil;
    self.pattern = nil;
    self.engine = nil;
}
@end

@interface AOGameWindow : NSWindow
@property (nonatomic) BOOL allowUnconstrainedFrame;
@end

@implementation AOGameWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    if (self.allowUnconstrainedFrame) return frameRect;
    return [super constrainFrameRect:frameRect toScreen:screen];
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate> {
    double _mouseAccumX;
    double _mouseAccumY;
    NSPoint _capturedAnchor;
    BOOL _hasCapturedAnchor;
    BOOL _swallowNextLeftMouseUp;
    BOOL _suppressActivationClick;
    CFTimeInterval _activationTime;
}
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) AOMetalView *metalView;
@property (nonatomic, strong) AOGameView *gameContainer;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTimer *padTimer;
@property (nonatomic, strong) GCController *hapticController;
@property (nonatomic, strong) AOHapticMotor *leftMotor;
@property (nonatomic, strong) AOHapticMotor *rightMotor;
@property (nonatomic) BOOL hapticDualMotor;
@property (nonatomic) BOOL cursorCaptured;
@property (nonatomic) BOOL borderlessFullscreen;
@property (nonatomic) id eventMonitor;
@property (nonatomic, strong) AOOptionsController *optionsController;
@property (nonatomic, strong) NSWindow *optionsWindow;
@property (nonatomic) unsigned nativeW;
@property (nonatomic) unsigned nativeH;
@property (nonatomic) unsigned fullPanelH;
@property (nonatomic) CGFloat screenScale;
@property (nonatomic, strong) NSURL *logDir;
@property (nonatomic, strong) NSURL *logURL;
@property (nonatomic) BOOL gameLaunched;
@end

@implementation AppDelegate

- (void)setupMenus {
    NSMenu *bar = [NSMenu new];
    NSMenuItem *appMenuItem = [NSMenuItem new];
    [bar addItem:appMenuItem];

    NSMenu *appMenu = [NSMenu new];
    NSString *title = GAME_TITLE;
    [appMenu addItemWithTitle:[@"About " stringByAppendingString:title]
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:[@"Hide " stringByAppendingString:title]
                       action:@selector(hide:)
                keyEquivalent:@"h"];
    [appMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *optItem = [appMenu addItemWithTitle:@"Show Options on Next Launch"
                                             action:@selector(enableOptionsOnNextLaunch:)
                                      keyEquivalent:@""];
    optItem.target = self;
    NSMenuItem *quitItem = [appMenu addItemWithTitle:[@"Quit " stringByAppendingString:title]
                                              action:@selector(terminate:)
                                       keyEquivalent:@"q"];
    quitItem.target = NSApp;
    appMenuItem.submenu = appMenu;

    NSMenuItem *viewMenuItem = [NSMenuItem new];
    [bar addItem:viewMenuItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    NSMenuItem *fsItem = [viewMenu addItemWithTitle:@"Toggle Full Screen"
                                             action:@selector(toggleFullScreen:)
                                      keyEquivalent:@"f"];
    fsItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
    viewMenuItem.submenu = viewMenu;

    NSApp.mainMenu = bar;
}

- (BOOL)shouldCaptureCursor {
    if (host_cursor_shown()) return NO;   // the game shows a Windows pointer (menus): leave the Mac cursor free
    return self.window != nil && self.window.isKeyWindow && NSApp.isActive && !self.window.isMiniaturized;
}

// Pointer position in the game's client pixels; returns NO when outside the game view.
- (BOOL)reportCursorForEvent:(NSEvent *)e {
    if (!self.metalView || e.window != self.window) return NO;
    NSPoint p = [self.metalView convertPoint:e.locationInWindow fromView:nil];
    NSRect b = self.metalView.bounds;
    if (b.size.width <= 0 || b.size.height <= 0) return NO;
    double fx = (p.x - b.origin.x) / b.size.width, fy = (p.y - b.origin.y) / b.size.height;
    if (!self.metalView.isFlipped) fy = 1.0 - fy;
    BOOL inside = fx >= 0 && fx < 1 && fy >= 0 && fy < 1;
    fx = fmin(fmax(fx, 0), 0.9999); fy = fmin(fmax(fy, 0), 0.9999);
    input_cursor_pos((int)(fx * ao_client_width()), (int)(fy * ao_client_height()));
    return inside;
}

- (void)warpCursorToWindowCenter {
    if (!self.window) return;
    NSRect wf = self.window.frame;
    NSPoint centerAppKit = NSMakePoint(NSMidX(wf), NSMidY(wf));
    CGFloat primaryH = CGDisplayBounds(CGMainDisplayID()).size.height;
    CGPoint centerCG = CGPointMake(centerAppKit.x, primaryH - centerAppKit.y);
    CGWarpMouseCursorPosition(centerCG);
    _capturedAnchor = NSEvent.mouseLocation;
    _hasCapturedAnchor = YES;
}

- (void)setCursorCapture:(BOOL)capture {
    if (_cursorCaptured == capture) return;
    _cursorCaptured = capture;
    _mouseAccumX = 0.0;
    _mouseAccumY = 0.0;
    if (capture) {
        [self warpCursorToWindowCenter];
        CGAssociateMouseAndMouseCursorPosition(false);
        [NSCursor hide];
    } else {
        _hasCapturedAnchor = NO;
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
    }
}

- (void)teardownHaptics {
    [self.leftMotor shutdown];
    [self.rightMotor shutdown];
    self.leftMotor = nil;
    self.rightMotor = nil;
    self.hapticController = nil;
    self.hapticDualMotor = NO;
}

- (void)ensureHapticsForController:(GCController *)controller {
    if (controller == self.hapticController) return;
    [self teardownHaptics];
    if (!controller) return;
    const char *vendor = controller.vendorName.UTF8String ?: "unknown";
    const char *cat = controller.productCategory.UTF8String ?: "unknown";
    if (!controller.haptics) {
        fprintf(stderr, "[haptics] controller '%s' (%s) reports no haptics support\n", vendor, cat);
        self.hapticController = controller;
        return;
    }
    NSSet<GCHapticsLocality> *locs = controller.haptics.supportedLocalities;
    if ([locs containsObject:GCHapticsLocalityLeftHandle] && [locs containsObject:GCHapticsLocalityRightHandle]) {
        AOHapticMotor *lm = [[AOHapticMotor alloc] initWithController:controller locality:GCHapticsLocalityLeftHandle sharpness:0.2f];
        AOHapticMotor *rm = [[AOHapticMotor alloc] initWithController:controller locality:GCHapticsLocalityRightHandle sharpness:0.85f];
        if (lm && rm) {
            self.leftMotor = lm;
            self.rightMotor = rm;
            self.hapticDualMotor = YES;
        } else {
            [lm shutdown];
            [rm shutdown];
        }
    }
    if (!self.hapticDualMotor) {
        self.leftMotor = [[AOHapticMotor alloc] initWithController:controller locality:GCHapticsLocalityDefault sharpness:0.4f];
    }
    if (self.hapticDualMotor) {
        fprintf(stderr, "[haptics] dual-motor haptics ready for '%s' (%s)\n", vendor, cat);
    } else if (self.leftMotor) {
        fprintf(stderr, "[haptics] single-motor haptics ready for '%s' (%s)\n", vendor, cat);
    } else {
        fprintf(stderr, "[haptics] failed to initialize haptics for '%s' (%s)\n", vendor, cat);
    }
    self.hapticController = controller;
}

- (void)updateRumbleForController:(GCController *)controller {
    if (!controller) {
        if (self.hapticController) [self teardownHaptics];
        return;
    }
    if (self.hapticController && controller != self.hapticController) {
        [self teardownHaptics];
    }
    uint16_t l = 0, r = 0;
    if (!ao_pad_consume_rumble(&l, &r)) return;
    if (l == 0 && r == 0 && !self.hapticController) return;
    [self ensureHapticsForController:controller];
    float lf = (float)l / 65535.0f;
    float rf = (float)r / 65535.0f;
    if (self.hapticDualMotor) {
        [self.leftMotor setIntensity:lf];
        [self.rightMotor setIntensity:rf];
    } else {
        [self.leftMotor setIntensity:fmaxf(lf, rf)];
    }
}

- (void)releaseAllInputs {
    _mouseAccumX = 0.0;
    _mouseAccumY = 0.0;
    for (int i = 0; i < 8; ++i) input_mouse_button(i, 0);
    for (int dik = 1; dik < 256; ++dik) input_key(dik, 0);
    ao_pad_reset();
    [self.leftMotor setIntensity:0.0f];
    [self.rightMotor setIntensity:0.0f];
}

- (void)handleEvent:(NSEvent *)e {
    switch (e.type) {
    case NSEventTypeKeyDown:
    case NSEventTypeKeyUp: {
        if (e.modifierFlags & NSEventModifierFlagCommand) return;
        // F12: request a renderer frame capture (developer aid; only when Logs/<game>/f12-capture exists)
        if (e.type == NSEventTypeKeyDown && e.keyCode == 0x6F && !e.isARepeat &&
            [NSFileManager.defaultManager fileExistsAtPath:[NSHomeDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"Library/Logs/%@/f12-capture", GAME_DIR]]]) {
            NSString *f = [NSHomeDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"Library/Logs/%@/capture-now", GAME_DIR]];
            [NSData.data writeToFile:f atomically:NO];
            fprintf(stderr, "[app] F12: frame capture requested\n");
        }
        if (e.keyCode < 128 && mac2dik[e.keyCode]) {
            input_key(mac2dik[e.keyCode], e.type == NSEventTypeKeyDown);
        }
        return;
    }
    case NSEventTypeFlagsChanged: {
        NSEventModifierFlags f = e.modifierFlags;
        // Left/right from the device-dependent bits (NX_DEVICE*KEYMASK); plain flag alone counts as left.
        unsigned long d = (unsigned long)f;
        int sh = (f & NSEventModifierFlagShift) != 0, ct = (f & NSEventModifierFlagControl) != 0, op = (f & NSEventModifierFlagOption) != 0;
        int rsh = sh && (d & 0x4), lsh = sh && ((d & 0x2) || !rsh);
        int rct = ct && (d & 0x2000), lct = ct && ((d & 0x1) || !rct);
        int rop = op && (d & 0x40), lop = op && ((d & 0x20) || !rop);
        input_key(0x2A, lsh); input_key(0x36, rsh);
        input_key(0x1D, lct); input_key(0x9D, rct);
        input_key(0x38, lop); input_key(0xB8, rop);
        input_key(0x3A, (f & NSEventModifierFlagCapsLock) != 0);
        return;
    }
    case NSEventTypeMouseMoved:
    case NSEventTypeLeftMouseDragged:
    case NSEventTypeRightMouseDragged:
    case NSEventTypeOtherMouseDragged:
        if (host_cursor_shown()) {
            if (_cursorCaptured) [self setCursorCapture:NO];
            [self reportCursorForEvent:e];
            return;
        }
        if (!_cursorCaptured && [self shouldCaptureCursor]) {
            // Re-capture automatically if a transient system overlay/notification dismissed
            // without re-firing windowDidBecomeKey (in windowed mode, only inside the game view).
            if (self.gameContainer.fullscreenMode ||
                (self.metalView && NSPointInRect(e.locationInWindow, self.metalView.frame))) {
                [self setCursorCapture:YES];
            }
        }
        if (_cursorCaptured) {
            // Self-heal if macOS WindowServer silently broke cursor dissociation (e.g. notification banner).
            if (_hasCapturedAnchor && [self shouldCaptureCursor]) {
                NSPoint cur = NSEvent.mouseLocation;
                if (fabs(cur.x - _capturedAnchor.x) > 4.0 || fabs(cur.y - _capturedAnchor.y) > 4.0) {
                    [self warpCursorToWindowCenter];
                    CGAssociateMouseAndMouseCursorPosition(false);
                }
            }
            _mouseAccumX += (double)e.deltaX;
            _mouseAccumY += (double)e.deltaY;
            int dx = (int)trunc(_mouseAccumX);
            int dy = (int)trunc(_mouseAccumY);
            if (dx != 0 || dy != 0) {
                _mouseAccumX -= (double)dx;
                _mouseAccumY -= (double)dy;
                input_mouse_move(dx, dy);
            }
        }
        return;
    case NSEventTypeLeftMouseDown:
        if (host_cursor_shown()) {
            if (_cursorCaptured) [self setCursorCapture:NO];
            if (self.window.isKeyWindow && [self reportCursorForEvent:e]) input_mouse_button(0, 1);
            return;
        }
        if (!_cursorCaptured) {
            if (self.window.isKeyWindow || (NSApp.isActive && self.gameContainer.fullscreenMode)) {
                [self setCursorCapture:YES];
                _swallowNextLeftMouseUp = YES;
            }
            return;
        }
        if (_suppressActivationClick) {
            _suppressActivationClick = NO;
            if (CACurrentMediaTime() - _activationTime < 0.08) {
                _swallowNextLeftMouseUp = YES;
                return;
            }
        }
        input_mouse_button(0, 1);
        return;
    case NSEventTypeLeftMouseUp:
        if (_swallowNextLeftMouseUp) {
            _swallowNextLeftMouseUp = NO;
            return;
        }
        input_mouse_button(0, 0);
        return;
    case NSEventTypeRightMouseDown:
        if (host_cursor_shown()) [self reportCursorForEvent:e];
        input_mouse_button(1, 1);
        return;
    case NSEventTypeRightMouseUp:
        input_mouse_button(1, 0);
        return;
    case NSEventTypeOtherMouseDown:
        if (host_cursor_shown()) [self reportCursorForEvent:e];
        input_mouse_button((int)e.buttonNumber, 1);
        return;
    case NSEventTypeOtherMouseUp:
        input_mouse_button((int)e.buttonNumber, 0);
        return;
    case NSEventTypeScrollWheel: {
        if (host_cursor_shown()) [self reportCursorForEvent:e];
        CGFloat dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 10.0 : e.scrollingDeltaY * 120.0;
        input_mouse_wheel((int)lround(dy));
        return;
    }
    default:
        return;
    }
}

// One-time setup for a newly seen controller: keep macOS from grabbing the Create / Share and PS / Home
// buttons (screenshot, Launchpad) while the game is in front, and on a DualSense light the bar.
- (void)prepareController:(GCController *)controller {
    static NSHashTable<GCController *> *prepared;
    if (!prepared) prepared = [NSHashTable weakObjectsHashTable];
    if ([prepared containsObject:controller]) return;
    [prepared addObject:controller];
    GCExtendedGamepad *pad = controller.extendedGamepad;
    if (@available(macOS 11.0, *)) {
        for (GCControllerElement *el in @[pad.buttonOptions ?: (id)NSNull.null, pad.buttonHome ?: (id)NSNull.null, pad.buttonMenu ?: (id)NSNull.null]) {
            if ((id)el != NSNull.null && el.boundToSystemGesture) el.preferredSystemGestureState = GCSystemGestureStateDisabled;
        }
    }
    if (controller.light) controller.light.color = [[GCColor alloc] initWithRed:0.05f green:0.25f blue:0.85f];
    fprintf(stderr, "[pad] connected: %s (%s)%s\n", controller.vendorName.UTF8String ?: "controller",
            controller.productCategory.UTF8String ?: "?",
            is_nintendo_pad(controller) ? (nintendo_swap_enabled() ? ", Nintendo layout: A/B and X/Y swapped to Xbox positions"
                                                                   : ", Nintendo layout kept by label (nintendo-by-label file)") : "");
}

// Nintendo pads (Switch Pro Controller, Joy-Con pair, Nintendo Switch Online pads) print the face-button letters in
// other places than Xbox: A right, B bottom, X top, Y left. macOS reports them by letter, so the game (which expects
// the Xbox layout by position) would get e.g. counter from the left button. Swap A<->B and X<->Y so the buttons act by
// position like on every other controller. File ~/Library/Logs/<GAME_DIR>/nintendo-by-label (read at launch) turns this off.
static BOOL is_nintendo_pad(GCController *controller) {
    NSString *s = [NSString stringWithFormat:@"%@ %@", controller.vendorName ?: @"", controller.productCategory ?: @""];
    for (NSString *k in @[@"Switch", @"Joy-Con", @"Nintendo", @"Pro Controller", @"NES", @"N64"])
        if ([s rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}
static BOOL nintendo_swap_enabled(void) {
    static int v = -1;
    if (v < 0) {
        NSString *f = [NSString stringWithFormat:@"%@/Library/Logs/%@/nintendo-by-label", NSHomeDirectory(), GAME_DIR];
        v = ![NSFileManager.defaultManager fileExistsAtPath:f];
    }
    return v;
}

- (void)pollControllers {
    GCController *activeController = nil;
    GCExtendedGamepad *pad = nil;
    // the controller last used (GCController.current), else the first DualSense, else any gamepad
    GCController *current = GCController.current;
    for (GCController *controller in GCController.controllers) {
        if (!controller.extendedGamepad) continue;
        [self prepareController:controller];
        if (controller == current || !activeController ||
            (activeController != current && [controller.extendedGamepad isKindOfClass:GCDualSenseGamepad.class] &&
             ![activeController.extendedGamepad isKindOfClass:GCDualSenseGamepad.class])) {
            activeController = controller;
        }
    }
    pad = activeController.extendedGamepad;
    AOPadState state = {0};
    if (pad) {
        state.lx = (int16_t)lround(pad.leftThumbstick.xAxis.value * 32767.0);
        state.ly = (int16_t)lround(pad.leftThumbstick.yAxis.value * 32767.0);
        state.rx = (int16_t)lround(pad.rightThumbstick.xAxis.value * 32767.0);
        state.ry = (int16_t)lround(pad.rightThumbstick.yAxis.value * 32767.0);
        state.left_trigger = (uint8_t)lround(pad.leftTrigger.value * 255.0);
        state.right_trigger = (uint8_t)lround(pad.rightTrigger.value * 255.0);
        if (pad.dpad.up.isPressed) state.buttons |= 0x0001;
        if (pad.dpad.down.isPressed) state.buttons |= 0x0002;
        if (pad.dpad.left.isPressed) state.buttons |= 0x0004;
        if (pad.dpad.right.isPressed) state.buttons |= 0x0008;
        if (pad.buttonMenu.isPressed) state.buttons |= 0x0010;
        if (pad.buttonOptions.isPressed) state.buttons |= 0x0020;           // DualSense Create / Xbox View -> Back
        if ([pad isKindOfClass:GCDualSenseGamepad.class] && ((GCDualSenseGamepad *)pad).touchpadButton.isPressed)
            state.buttons |= 0x0020;                                         // touchpad click -> Back (map), as on PlayStation
        if (pad.leftThumbstickButton.isPressed) state.buttons |= 0x0040;
        if (pad.rightThumbstickButton.isPressed) state.buttons |= 0x0080;
        if (pad.leftShoulder.isPressed) state.buttons |= 0x0100;
        if (pad.rightShoulder.isPressed) state.buttons |= 0x0200;
        BOOL swap = is_nintendo_pad(activeController) && nintendo_swap_enabled();
        if (pad.buttonA.isPressed) state.buttons |= swap ? 0x2000 : 0x1000;   // Nintendo A is on the right = Xbox B
        if (pad.buttonB.isPressed) state.buttons |= swap ? 0x1000 : 0x2000;
        if (pad.buttonX.isPressed) state.buttons |= swap ? 0x8000 : 0x4000;   // Nintendo X is on top = Xbox Y
        if (pad.buttonY.isPressed) state.buttons |= swap ? 0x4000 : 0x8000;
    }
    // Controller in use: hide the Mac pointer until the mouse moves again. Without this it stays over the
    // game, since only mouse movement or a click inside the window captures (and hides) it.
    if (pad && NSApp.isActive) {
        static AOPadState last;
        int active = state.buttons != last.buttons || state.left_trigger > 40 || state.right_trigger > 40 ||
                     abs(state.lx) > 9000 || abs(state.ly) > 9000 || abs(state.rx) > 9000 || abs(state.ry) > 9000;
        last = state;
        if (active) [NSCursor setHiddenUntilMouseMoves:YES];
    }
    ao_pad_physical_state(&state, pad != nil);
    [self updateRumbleForController:activeController];
}

- (void)showStatus:(NSString *)message {
    self.statusLabel.stringValue = message ?: @"";
    self.statusLabel.hidden = (message == nil || message.length == 0);
}

- (void)enableOptionsOnNextLaunch:(id)sender {
    (void)sender;
    [self.optionsController enableOptionsOnNextLaunch];
}

- (void)setupGameWindowWithDisplayMode:(AODisplayMode)mode scale:(CGFloat)scale screen:(NSScreen *)screen {
    const char *headlessEnv = getenv("AO_HEADLESS");
    BOOL isHeadless = (headlessEnv && headlessEnv[0] && headlessEnv[0] != '0');
    BOOL borderless = (mode == AODisplayModeBorderlessFullscreen && !isHeadless);
    BOOL nativeFullscreen = (mode == AODisplayModeFullscreen && !isHeadless);
    self.borderlessFullscreen = borderless;

    NSRect winRect;
    NSWindowStyleMask style;
    if (borderless) {
        winRect = screen ? screen.frame : NSMakeRect(0, 0, 1280, 720);
        style = NSWindowStyleMaskBorderless;
    } else {
        NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1280, 720);
        unsigned outW = ao_output_width() ?: ao_display_width();
        unsigned outH = ao_output_height() ?: ao_display_height();
        CGFloat w = outW / scale;
        CGFloat h = outH / scale;
        CGFloat fit = MIN(0.88, MIN(vis.size.width / w, (vis.size.height - 28.0) / h));
        winRect = NSMakeRect(0, 0, floor(w * fit), floor(h * fit));
        style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    }

    AOGameWindow *win = [[AOGameWindow alloc] initWithContentRect:winRect
                                                          styleMask:style
                                                            backing:NSBackingStoreBuffered
                                                              defer:NO];
    win.allowUnconstrainedFrame = borderless;
    self.window = win;
    self.window.title = GAME_TITLE;
    self.window.delegate = self;
    self.window.backgroundColor = NSColor.blackColor;
    self.window.acceptsMouseMovedEvents = YES;
    if (borderless) {
        self.window.level = NSNormalWindowLevel;
        self.window.hasShadow = NO;
        self.window.collectionBehavior = NSWindowCollectionBehaviorManaged | NSWindowCollectionBehaviorFullScreenNone;
    } else {
        self.window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    }
    mainWindow = self.window;

    unsigned outW = ao_output_width() ?: ao_display_width();
    unsigned outH = ao_output_height() ?: ao_display_height();
    self.gameContainer = [[AOGameView alloc] initWithFrame:NSMakeRect(0, 0, winRect.size.width, winRect.size.height)];
    self.gameContainer.contentPixelSize = CGSizeMake(outW, outH);
    self.gameContainer.fullscreenMode = borderless;
    self.metalView = [[AOMetalView alloc] initWithFrame:self.gameContainer.bounds];
    self.metalView.wantsLayer = YES;
    self.gameContainer.gameView = self.metalView;
    [self.gameContainer addSubview:self.metalView];
    [self.gameContainer layoutGameView];
    self.window.contentView = self.gameContainer;
    screenLayer = (CAMetalLayer *)self.metalView.layer;
    screenLayer.contentsScale = scale;

    self.statusLabel = [NSTextField labelWithString:@""];
    self.statusLabel.textColor = NSColor.whiteColor;
    self.statusLabel.backgroundColor = [NSColor.blackColor colorWithAlphaComponent:0.7];
    self.statusLabel.drawsBackground = YES;
    self.statusLabel.font = [NSFont systemFontOfSize:14];
    self.statusLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.hidden = YES;
    [self.metalView addSubview:self.statusLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.metalView.leadingAnchor constant:16],
        [self.statusLabel.topAnchor constraintEqualToAnchor:self.metalView.topAnchor constant:16],
        [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.metalView.trailingAnchor constant:-16],
    ]];

    if (borderless) {
        [self.window setFrame:winRect display:YES];
    } else {
        [self.window center];
    }
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self.metalView];
    [NSApp activateIgnoringOtherApps:YES];

    if (borderless) {
        NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    } else if (nativeFullscreen && !(self.window.styleMask & NSWindowStyleMaskFullScreen)) {
        setFullscreenTransitionPending(YES);
        [self.window toggleFullScreen:nil];
    }

    __weak typeof(self) weakSelf = self;
    self.eventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:
        (NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged |
         NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged |
         NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskRightMouseDown | NSEventMaskRightMouseUp |
         NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp | NSEventMaskScrollWheel)
        handler:^NSEvent *(NSEvent *event) {
            AppDelegate *strongSelf = weakSelf;
            if (!strongSelf) return event;
            BOOL isMouseMove = (event.type == NSEventTypeMouseMoved ||
                                event.type == NSEventTypeLeftMouseDragged ||
                                event.type == NSEventTypeRightMouseDragged ||
                                event.type == NSEventTypeOtherMouseDragged);
            BOOL matchesWindow = (event.window == strongSelf.window ||
                                  event.type == NSEventTypeFlagsChanged ||
                                  (isMouseMove && event.window == nil));
            BOOL windowActive = strongSelf.window.isKeyWindow ||
                                (NSApp.isActive && strongSelf.gameContainer.fullscreenMode);
            if (matchesWindow && windowActive) {
                if (!strongSelf.window.isKeyWindow && NSApp.isActive && strongSelf.gameContainer.fullscreenMode) {
                    [strongSelf.window makeKeyWindow];
                }
                // Let macOS Metal Performance HUD shortcuts (Shift+Fn+F9 / Shift+Fn+F7)
                // pass through to the system instead of swallowing them or triggering F9.
                if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) &&
                    (event.modifierFlags & NSEventModifierFlagShift) &&
                    (event.keyCode == 0x65 || event.keyCode == 0x62)) {
                    return event;
                }
                [strongSelf handleEvent:event];
                if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) &&
                    !(event.modifierFlags & NSEventModifierFlagCommand)) {
                    return nil; // suppress system beep for game keys
                }
            }
            return event;
        }];

    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { (void)n; [weakSelf pollControllers]; }];
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidDisconnectNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { (void)n; [weakSelf pollControllers]; }];
    self.padTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 120.0
                                                     repeats:YES
                                                       block:^(NSTimer *t) { (void)t; [weakSelf pollControllers]; }];
    [self pollControllers];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    // A game must not be App-Napped or have its timers coalesced: the engine paces movies and loading with
    // Sleep(1)/short waits, which macOS otherwise stretches to tens of milliseconds (intro videos at ~10 fps).
    static id gameActivity;
    if (!gameActivity)
        gameActivity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical
                                                                     reason:@"Running game"];
    (void)note;
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 4096) {
        rl.rlim_cur = (rl.rlim_max == RLIM_INFINITY || rl.rlim_max >= 4096) ? 4096 : rl.rlim_max;
        setrlimit(RLIMIT_NOFILE, &rl);
    }
    [self setupMenus];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *libURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *logDir = [libURL URLByAppendingPathComponent:[@"Logs/" stringByAppendingString:GAME_DIR] isDirectory:YES];
    [fm createDirectoryAtURL:logDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSURL *logURL = [logDir URLByAppendingPathComponent:GAME_LOG];
    if (!getenv("AO_STDERR") && !isatty(STDERR_FILENO)) {
        // keep the previous run's log (a crash is often followed by a relaunch that would overwrite it)
        NSURL *prevURL = [logDir URLByAppendingPathComponent:[GAME_LOG stringByAppendingString:@".prev"]];
        rename(logURL.fileSystemRepresentation, prevURL.fileSystemRepresentation);
        freopen(logURL.fileSystemRepresentation, "w", stderr);
        setvbuf(stderr, NULL, _IONBF, 0);
    }

    NSString *revision = [NSBundle.mainBundle objectForInfoDictionaryKey:@"AOBuildSourceCommit"] ?: @"unknown";
    NSString *buildVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown";
    fprintf(stderr, "[build] source=%s version=%s\n", revision.UTF8String, buildVersion.UTF8String);

    NSScreen *screen = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    CGFloat scale = screen ? screen.backingScaleFactor : 2.0;
    unsigned nativeW = 0, nativeH = 0, backingW = 0, backingH = 0;
    detectPhysicalDisplayPixels(screen, &nativeW, &nativeH, &backingW, &backingH);
    unsigned fullPanelH = nativeH;

    CGFloat notchInset = 0;
    if (notchSafeWanted() && !outputSizeOverridden()) {
        CGFloat points = notchTopInsetPoints(screen);
        CGFloat screenH = screen ? screen.frame.size.height : 0;
        unsigned adjustedH = AONotchAdjustedPanelHeight(nativeH, screenH, points);
        if (adjustedH < nativeH) {
            nativeH = adjustedH;
            notchInset = points;
        }
    }

    int hz = (screen && [screen respondsToSelector:@selector(maximumFramesPerSecond)]) ? (int)screen.maximumFramesPerSecond : 60;
    if (hz <= 0) hz = 60;
    ao_display_set_refresh(hz);
    ao_display_configure(nativeW, nativeH);
    if (backingW != nativeW || backingH != nativeH) {
        fprintf(stderr, "[display] physical panel %ux%u (desktop backing %ux%u)\n",
                nativeW, nativeH, backingW, backingH);
    }
    if (notchInset > 0) {
        fprintf(stderr, "[display] camera housing: %.0fpt reserved at the top, output %ux%u\n",
                notchInset, nativeW, nativeH);
    }

    self.nativeW = nativeW;
    self.nativeH = nativeH;
    self.fullPanelH = fullPanelH;
    self.screenScale = scale;
    self.logDir = logDir;
    self.logURL = logURL;
    self.optionsController = [[AOOptionsController alloc] initWithNativeW:nativeW
                                                                   nativeH:nativeH
                                                                fullPanelH:fullPanelH
                                                                  backingW:backingW
                                                                  backingH:backingH
                                                                 refreshHz:hz];
    BOOL hudRestart = getenv("ORIGINS_HUD_RESTARTED") != NULL;   // already chose in the launcher before restart
    unsetenv("ORIGINS_HUD_RESTARTED");
    if (!hudRestart && [self.optionsController shouldShowLauncher]) {
        __weak typeof(self) weakSelf = self;
        self.optionsWindow = [self.optionsController presentWindowWithDelegate:self
                                                                        onPlay:^(AOLaunchSettings settings) {
            [weakSelf launchWithSettings:settings];
        }];
        return;
    }
    [self launchWithSettings:[self.optionsController currentLaunchSettings]];
}

- (void)launchWithSettings:(AOLaunchSettings)settings {
    // Metal reads MTL_HUD_ENABLED only once, early in the process (main() sets it from the saved pref; the
    // layer's developerHUDProperties has no effect). If the launcher choice differs, restart once with it.
    if (settings.metalHUD != (getenv("MTL_HUD_ENABLED") != NULL) && !getenv("ORIGINS_HUD_RESTARTED")) {
        if (settings.metalHUD) setenv("MTL_HUD_ENABLED", "1", 1); else unsetenv("MTL_HUD_ENABLED");
        setenv("ORIGINS_HUD_RESTARTED", "1", 1);
        [NSUserDefaults.standardUserDefaults synchronize];
        char exe[PATH_MAX]; uint32_t n = sizeof exe;
        if (_NSGetExecutablePath(exe, &n) == 0) { char *args[] = { exe, NULL }; execv(exe, args); }
        perror("[app] HUD restart failed");
    }
    NSScreen *screen = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    CGFloat scale = self.screenScale ?: 2.0;

    unsigned targetH = (settings.displayMode == AODisplayModeBorderlessFullscreen && self.fullPanelH > 0)
        ? self.fullPanelH
        : self.nativeH;
    ao_display_configure_scaled(self.nativeW, targetH, settings.renderScale);
    ao_display_set_max_fps(settings.maxFps);
    ao_display_set_vsync(settings.vsync ? 1 : 0);
    ao_lsfg_set_mode(settings.lsfgMode);
    ao_graphics_configure(settings.upscaler, settings.antiAliasing);
    unsigned outW = ao_output_width() ?: ao_display_width();
    unsigned outH = ao_output_height() ?: ao_display_height();

    self.gameLaunched = YES;
    [self setupGameWindowWithDisplayMode:settings.displayMode scale:scale screen:screen];

    // Show the game window before dismissing the options window (so AppKit never sees
    // the last visible window close and terminates the app), and keep the options
    // window alive until this button action has returned before releasing it.
    if (self.optionsWindow) {
        NSWindow *optionsWindow = self.optionsWindow;
        self.optionsWindow = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [optionsWindow close];
        });
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *appSupport = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    const char *envUserDir = getenv("AO_USER_DIR");
    NSURL *userDir = (envUserDir && envUserDir[0])
        ? [NSURL fileURLWithPath:@(envUserDir) isDirectory:YES]
        : [appSupport URLByAppendingPathComponent:[GAME_DIR stringByAppendingString:@"/UserDocuments"] isDirectory:YES];
    [fm createDirectoryAtURL:userDir withIntermediateDirectories:YES attributes:nil error:NULL];
    setenv("AO_USER_DIR", userDir.fileSystemRepresentation, 1);

    NSURL *root = nil;
    const char *envRoot = getenv("AO_ROOT");
    if (envRoot && envRoot[0]) {
        root = [NSURL fileURLWithPath:@(envRoot) isDirectory:YES];
    } else {
        NSURL *bundleGameData = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"GameData" isDirectory:YES];
        if ([fm fileExistsAtPath:[bundleGameData URLByAppendingPathComponent:GAME_ESM].path] &&
            [fm fileExistsAtPath:[bundleGameData URLByAppendingPathComponent:GAME_EXE].path]) {
            root = bundleGameData;
        } else {
            root = [NSURL fileURLWithPath:fm.currentDirectoryPath isDirectory:YES];
        }
        // Launched from Finder the working directory is "/", so look in the remembered folder and next to
        // the app (work/build -> work/game/SinglePlayer), and otherwise ask once and remember the answer.
        BOOL (^valid)(NSURL *) = ^BOOL(NSURL *u) {
            return u && [fm fileExistsAtPath:[u URLByAppendingPathComponent:GAME_ESM].path] &&
                   [fm fileExistsAtPath:[u URLByAppendingPathComponent:GAME_EXE].path];
        };
        if (!valid(root)) {
            NSURL *appDir = NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent;
            NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"OriginsGameRoot"];
            NSMutableArray<NSURL *> *cands = [NSMutableArray array];
            if (saved.length) [cands addObject:[NSURL fileURLWithPath:saved isDirectory:YES]];
            for (NSString *rel in @[@"../game/SinglePlayer", @"game/SinglePlayer", @"SinglePlayer", @"../SinglePlayer"])
                [cands addObject:[[appDir URLByAppendingPathComponent:rel isDirectory:YES] URLByStandardizingPath]];
            for (NSURL *u in cands) if (valid(u)) { root = u; break; }
        }
        while (!valid(root)) {
            NSOpenPanel *panel = [NSOpenPanel openPanel];
            panel.canChooseDirectories = YES; panel.canChooseFiles = NO; panel.allowsMultipleSelection = NO;
            panel.message = @"Choose the Batman: Arkham Origins game folder (the GOG install, or its SinglePlayer folder).";
            panel.prompt = @"Use This Folder";
            if ([panel runModal] != NSModalResponseOK || !panel.URL) break;
            NSURL *pick = panel.URL, *sp = [pick URLByAppendingPathComponent:@"SinglePlayer" isDirectory:YES];
            root = valid(pick) ? pick : valid(sp) ? sp : root;
            if (!valid(root)) {
                NSAlert *a = [NSAlert new]; a.messageText = @"That folder doesn't contain the game.";
                a.informativeText = [NSString stringWithFormat:@"Expected %@ inside it.", GAME_EXE]; [a runModal];
            }
        }
        if (valid(root)) [NSUserDefaults.standardUserDefaults setObject:root.path forKey:@"OriginsGameRoot"];
    }
    if (!getenv("ORIGINS_MODULES_DIR")) {
        NSURL *bundled = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"modules" isDirectory:YES];
        NSURL *sibling = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"../../modules/rebased" isDirectory:YES] URLByStandardizingPath];
        NSURL *m = [fm fileExistsAtPath:[bundled URLByAppendingPathComponent:@"msvcr100.dll"].path] ? bundled : sibling;   // (no common.dll on Steam)
        setenv("ORIGINS_MODULES_DIR", m.fileSystemRepresentation, 1);
    }

    NSURL *exe = [root URLByAppendingPathComponent:GAME_EXE];
    if (![fm fileExistsAtPath:[root URLByAppendingPathComponent:GAME_ESM].path] ||
        ![fm fileExistsAtPath:exe.path]) {
        [self showStatus:[NSString stringWithFormat:@"Missing game files. Expected %@ and %@ in:\n%@", GAME_EXE, GAME_ESM, root.path]];
        return;
    }
    if (chdir(root.fileSystemRepresentation)) {
        [self showStatus:@"Could not open the game directory."];
        return;
    }

    NSString *expected = [NSBundle.mainBundle objectForInfoDictionaryKey:@"AOExecutableSHA256"];
    if (expected.length > 0 && ![expected isEqualToString:exeHash(exe)]) {
        [self showStatus:[NSString stringWithFormat:@"%@ does not match this build.", GAME_EXE]];
        return;
    }

    setenv("AO_ROOT", root.fileSystemRepresentation, 1);
    setenv("AO_FALLBACK_LOG", [self.logDir URLByAppendingPathComponent:@"fallback_entries.txt"].fileSystemRepresentation, 1);

    [self.optionsController prepareGameFilesInRoot:root userDir:userDir outW:outW outH:outH];

    ao_audio_start();

    [self setCursorCapture:YES];

    NSURL *errLogURL = self.logURL;
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            ao_wait_active();
            extern int ao_run_game(int, char **);
            char *argv[] = {GAME_ARGV0, GAME_EXE_C, NULL};
            int rc = ao_run_game(2, argv);
            __block NSString *failureDetail = nil;
            if (rc) {
                NSString *diagnostic = [NSString stringWithContentsOfURL:errLogURL encoding:NSUTF8StringEncoding error:NULL];
                [diagnostic enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
                    if ([line hasPrefix:@"[host] TRAP"]) { failureDetail = line; *stop = YES; }
                }];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setCursorCapture:NO];
                if (rc == 0) {
                    [NSApp terminate:nil];
                } else {
                    [self showStatus:failureDetail ?: [NSString stringWithFormat:@"Host returned %d. See %@.", rc, errLogURL.path]];
                }
            });
        }
    }];
    thread.stackSize = 16 * 1024 * 1024;
    [thread start];
}

// Fullscreen keeps the image aspect-exact and bottom-anchored, so whatever height AppKit does not
// give the content (the camera-housing strip, when it is not already excluded) stays black.
- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    self.gameContainer.fullscreenMode = YES;
    [self.window layoutIfNeeded];
    [self.gameContainer layoutGameView];
    setFullscreenTransitionPending(NO);
    if ([self shouldCaptureCursor]) {
        if (_cursorCaptured) {
            [self warpCursorToWindowCenter];
            CGAssociateMouseAndMouseCursorPosition(false);
        } else {
            [self setCursorCapture:YES];
        }
    }
}

- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
    (void)window;
    setFullscreenTransitionPending(NO);
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    self.gameContainer.fullscreenMode = NO;
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == self.window) {
        setFullscreenTransitionPending(NO);
    }
    if (notification.object == self.optionsWindow && !self.gameLaunched) {
        [NSApp terminate:nil];
    }
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    if (notification.object != self.window) return;
    if (!_cursorCaptured) {
        _suppressActivationClick = YES;
        _activationTime = CACurrentMediaTime();
    }
    [self setCursorCapture:YES];
    ao_media_active(1);
    setActive(YES);
}

- (void)windowDidBecomeMain:(NSNotification *)notification {
    if (notification.object != self.window) return;
    if ([self shouldCaptureCursor]) [self setCursorCapture:YES];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    if (notification.object != self.window) return;
    // In fullscreen, transient system banners (Game Mode, Notification Center) can briefly
    // resign key status while NSApp is still active; keep cursor capture intact unless the
    // user actually switched away (which fires applicationWillResignActive:).
    if (NSApp.isActive && self.gameContainer.fullscreenMode) return;
    [self setCursorCapture:NO];
    [self releaseAllInputs];
}

- (void)applicationWillResignActive:(NSNotification *)notification {
    (void)notification;
    [self setCursorCapture:NO];
    [self releaseAllInputs];
    if (self.borderlessFullscreen) {
        NSApp.presentationOptions = NSApplicationPresentationDefault;
    }
    ao_media_active(0);
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    if (self.borderlessFullscreen) {
        NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    }
    if (self.window.isKeyWindow) [self setCursorCapture:YES];
    ao_media_active(1);
    setActive(YES);
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    fprintf(stderr, "[app] applicationWillTerminate (window closed or Quit from the menu)\n");
    if (self.borderlessFullscreen) {
        NSApp.presentationOptions = NSApplicationPresentationDefault;
    }
    setFullscreenTransitionPending(NO);
    [self teardownHaptics];
    [self setCursorCapture:NO];
    if (self.eventMonitor) {
        [NSEvent removeMonitor:self.eventMonitor];
        self.eventMonitor = nil;
    }
}

@end

int main(int argc, char **argv) {
    (void)argc; (void)argv;
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"ApplePersistenceIgnoreState"];
        // Metal performance HUD: must be in the environment before Metal is first used in this process
        if (!getenv("ORIGINS_HUD_RESTARTED")) {
            if ([NSUserDefaults.standardUserDefaults boolForKey:@"OriginsMetalHUD"]) setenv("MTL_HUD_ENABLED", "1", 1);
            else unsetenv("MTL_HUD_ENABLED");
        }
        [NSApplication sharedApplication];
        const char *headless = getenv("AO_HEADLESS");
        [NSApp setActivationPolicy:(headless && headless[0] && headless[0] != '0')
            ? NSApplicationActivationPolicyProhibited
            : NSApplicationActivationPolicyRegular];
        AppDelegate *delegate = [AppDelegate new];
        NSApp.delegate = delegate;
        [NSApp run];
    }
    return 0;
}
