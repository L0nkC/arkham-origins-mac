#pragma once

#import <AppKit/AppKit.h>

// Root = the GOG install's SinglePlayer directory. UE3 runs from Binaries\Win32 (see shims_files.c).
#define GAME_TITLE       @"Batman: Arkham Origins"
#define GAME_EXE         @"Binaries/Win32/BatmanOrigins.exe"
#define GAME_ESM         @"BMGame/Config/DefaultEngine.ini"
#define GAME_DIR         @"ArkhamOrigins"
#define GAME_LOG         @"origins.log"
#define GAME_ARGV0       "origins-macos"
#define GAME_EXE_C       "Binaries/Win32/BatmanOrigins.exe"
#define GAME_PREF_PREFIX @"Origins"

typedef NS_ENUM(NSInteger, AODisplayMode) {
    AODisplayModeWindowed = 0,
    AODisplayModeFullscreen = 1,
    AODisplayModeBorderlessFullscreen = 2,
};

typedef struct {
    unsigned renderScale;
    int upscaler;
    int antiAliasing;
    AODisplayMode displayMode;
    int maxFps;
    BOOL vsync;
    int lsfgMode;
    BOOL metalHUD;               // Apple's Metal performance HUD
} AOLaunchSettings;

void AOApplyIniSettings(NSMutableArray<NSString *> *lines,
                         NSDictionary<NSString *, NSDictionary *> *settings);

@interface AOOptionsController : NSObject

- (instancetype)initWithNativeW:(unsigned)nativeW
                        nativeH:(unsigned)nativeH
                     fullPanelH:(unsigned)fullPanelH
                       backingW:(unsigned)backingW
                       backingH:(unsigned)backingH
                      refreshHz:(int)refreshHz;

- (BOOL)shouldShowLauncher;
- (void)enableOptionsOnNextLaunch;
- (NSWindow *)presentWindowWithDelegate:(id<NSWindowDelegate>)delegate
                                 onPlay:(void (^)(AOLaunchSettings settings))onPlay;
- (AOLaunchSettings)currentLaunchSettings;
- (void)prepareGameFilesInRoot:(NSURL *)root
                       userDir:(NSURL *)userDir
                          outW:(unsigned)outW
                          outH:(unsigned)outH;

@end
