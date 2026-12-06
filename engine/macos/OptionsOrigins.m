// Launcher window for Batman: Arkham Origins. Only settings this port implements: window mode, the game's
// render resolution (UE3 receives it via ORIGINS_RES; the Metal output stage scales it to the window), the
// upscaler / post-process anti-aliasing, frame limit and vsync. In-game graphics options stay in the game.
#import "AOOptions.h"
#import "AOLSFG.h"


#include "AODisplay.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSString *prefKey(NSString *suffix) { return [GAME_PREF_PREFIX stringByAppendingString:suffix]; }

typedef struct {
    unsigned resW, resH;         // game render resolution
    int quality;                 // 0 = keep the in-game settings, 1..4 = low/medium/high/ultra (ORIGINS_QUALITY)
    int upscaler;                // 0 = bilinear, 1 = MetalFX spatial
    int antiAliasing;            // 0 = off, 1 = SMAA, 2 = FXAA
    AODisplayMode displayMode;
    int maxFps;                  // 0 = unlocked (VSync then has no effect)
    BOOL vsync;
    int renderer;                // 11 = DirectX 11 (Metal), 9 = DirectX 9 (the v1.x renderer)
    BOOL metalHUD;
    BOOL skipLauncher;
    int language;                // index into kLangCodes; 0 = keep the game's own setting (UserEngine.ini)
} OriginsOptions;

// Languages the game ships text for (BMGame/Localization); dubbed speech exists for deu/fra/ita/esn/esm/por.
static const char *const kLangCodes[] = {NULL, "int", "deu", "fra", "ita", "esn", "esm", "pol", "por", "rus", "kor"};
#define NLANG (int)(sizeof kLangCodes / sizeof *kLangCodes)

static int intPref(NSString *k, int def) { id o = [NSUserDefaults.standardUserDefaults objectForKey:prefKey(k)]; return o ? [o intValue] : def; }

static OriginsOptions loadOptions(void) {
    OriginsOptions o;
    o.resW = (unsigned)intPref(@"GameResW", 1920); o.resH = (unsigned)intPref(@"GameResH", 1080);
    if (o.resW < 640 || o.resH < 480 || o.resW > 7680 || o.resH > 4320) { o.resW = 1920; o.resH = 1080; }
    o.quality = intPref(@"Quality", 0);
    if (o.quality < 0 || o.quality > 4) o.quality = 0;
    o.upscaler = intPref(@"Upscaler", 1) ? 1 : 0;
    o.antiAliasing = intPref(@"AntiAliasing", 0);
    if (o.antiAliasing < 0 || o.antiAliasing > 2) o.antiAliasing = 0;
    int dm = intPref(@"DisplayMode", AODisplayModeWindowed);
    o.displayMode = (dm >= AODisplayModeWindowed && dm <= AODisplayModeBorderlessFullscreen) ? (AODisplayMode)dm : AODisplayModeWindowed;
    o.maxFps = intPref(@"MaxFPS", 60);
    if (o.maxFps != 0 && o.maxFps != 30 && o.maxFps != 60 && o.maxFps != 90 && o.maxFps != 120) o.maxFps = 60;
    o.vsync = intPref(@"VSync", 1) != 0;
    o.renderer = intPref(@"Renderer", 11) == 9 ? 9 : 11;
    o.metalHUD = intPref(@"MetalHUD", 0) != 0;
    o.skipLauncher = intPref(@"SkipLauncher", 0) != 0;
    o.language = intPref(@"Language", 0);
    if (o.language < 0 || o.language >= NLANG) o.language = 0;
    return o;
}

static void saveOptions(OriginsOptions o) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:o.resW forKey:prefKey(@"GameResW")];
    [ud setInteger:o.resH forKey:prefKey(@"GameResH")];
    [ud setInteger:o.quality forKey:prefKey(@"Quality")];
    [ud setInteger:o.upscaler forKey:prefKey(@"Upscaler")];
    [ud setInteger:o.antiAliasing forKey:prefKey(@"AntiAliasing")];
    [ud setInteger:o.displayMode forKey:prefKey(@"DisplayMode")];
    [ud setInteger:o.maxFps forKey:prefKey(@"MaxFPS")];
    [ud setBool:o.vsync forKey:prefKey(@"VSync")];
    [ud setInteger:o.renderer forKey:prefKey(@"Renderer")];
    [ud setBool:o.metalHUD forKey:prefKey(@"MetalHUD")];
    [ud setBool:o.skipLauncher forKey:prefKey(@"SkipLauncher")];
    [ud setInteger:o.language forKey:prefKey(@"Language")];
    [ud synchronize];
}

static AOLaunchSettings launchSettings(OriginsOptions o) {
    // the window/output stage runs at full display size; the game's own resolution goes through ORIGINS_RES
    setenv("ORIGINS_D3D11", o.renderer == 9 ? "0" : "1", 0);   // read by d3d11.m when the game starts
    return (AOLaunchSettings){100, o.upscaler, o.antiAliasing, o.displayMode, o.maxFps, o.vsync, 0, o.metalHUD};
}

@interface AOOptionsController ()
@property (nonatomic) unsigned nativeW, nativeH, fullPanelH;
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, copy) void (^onPlay)(AOLaunchSettings);
@property (nonatomic, strong) NSPopUpButton *rendererPopup, *displayPopup, *resPopup, *qualityPopup, *upscalerPopup, *aaPopup, *fpsPopup, *langPopup;
@property (nonatomic) OriginsOptions chosen;
@property (nonatomic) BOOL hasChosen;
@property (nonatomic, strong) NSButton *vsyncCheck, *hudCheck, *skipCheck;
@end

@implementation AOOptionsController

- (instancetype)initWithNativeW:(unsigned)nativeW nativeH:(unsigned)nativeH fullPanelH:(unsigned)fullPanelH
                       backingW:(unsigned)backingW backingH:(unsigned)backingH refreshHz:(int)refreshHz {
    (void)backingW; (void)backingH; (void)refreshHz;
    if ((self = [super init])) { _nativeW = nativeW; _nativeH = nativeH; _fullPanelH = fullPanelH ?: nativeH; }
    return self;
}

- (BOOL)shouldShowLauncher {
    const char *headless = getenv("AO_HEADLESS");
    if ((headless && headless[0] && headless[0] != '0') || getenv("AO_SKIP_LAUNCHER")) return NO;
    BOOL optionHeld = (NSEvent.modifierFlags & NSEventModifierFlagOption) != 0;
    return !loadOptions().skipLauncher || optionHeld;
}

- (void)enableOptionsOnNextLaunch {
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:prefKey(@"SkipLauncher")];
    [NSUserDefaults.standardUserDefaults synchronize];
}

- (AOLaunchSettings)currentLaunchSettings {
    OriginsOptions o = loadOptions();
    if (getenv("AO_WINDOWED")) o.displayMode = AODisplayModeWindowed;
    return launchSettings(o);
}

static NSPopUpButton *popup(NSArray<NSString *> *titles, NSArray<NSNumber *> *tags, NSInteger selected, id target, SEL action) {
    NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    for (NSUInteger i = 0; i < titles.count; i++) { [p addItemWithTitle:titles[i]]; p.lastItem.tag = tags[i].integerValue; }
    if (![p selectItemWithTag:selected]) [p selectItemAtIndex:0];
    p.target = target; p.action = action;
    return p;
}
static NSTextField *label(NSString *s) { NSTextField *l = [NSTextField labelWithString:s]; l.alignment = NSTextAlignmentRight; return l; }

- (NSWindow *)presentWindowWithDelegate:(id<NSWindowDelegate>)delegate onPlay:(void (^)(AOLaunchSettings))onPlay {
    self.onPlay = onPlay;
    OriginsOptions o = loadOptions();

    NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    [icon.widthAnchor constraintEqualToConstant:96].active = YES;
    [icon.heightAnchor constraintEqualToConstant:96].active = YES;
    NSTextField *title = [NSTextField labelWithString:GAME_TITLE];
    title.font = [NSFont systemFontOfSize:22 weight:NSFontWeightBold];
    NSTextField *subtitle = [NSTextField labelWithString:@"Native Apple Silicon port"];
    subtitle.textColor = NSColor.secondaryLabelColor;
    NSStackView *titles = [NSStackView stackViewWithViews:@[title, subtitle]];
    titles.orientation = NSUserInterfaceLayoutOrientationVertical; titles.alignment = NSLayoutAttributeLeading; titles.spacing = 2;
    NSStackView *header = [NSStackView stackViewWithViews:@[icon, titles]];
    header.spacing = 16;

    self.displayPopup = popup(@[@"Windowed", @"Fullscreen", @"Fullscreen (use whole display, incl. notch area)"],
                              @[@(AODisplayModeWindowed), @(AODisplayModeFullscreen), @(AODisplayModeBorderlessFullscreen)],
                              o.displayMode, nil, NULL);
    // Resolutions the game's own mode list offers (d3d9.c), plus this display's native size.
    static const unsigned res[][2] = {{1280, 720}, {1600, 900}, {1920, 1080}, {1920, 1200}, {2560, 1440}, {2560, 1600}, {3840, 2160}};
    NSMutableArray *rt = [NSMutableArray array], *rg = [NSMutableArray array];
    unsigned nh = self.nativeH;
    BOOL nativeListed = NO, savedListed = NO;
    for (size_t i = 0; i < sizeof res / sizeof *res; i++) {
        BOOL isNative = res[i][0] == self.nativeW && res[i][1] == nh;
        nativeListed |= isNative; savedListed |= res[i][0] == o.resW && res[i][1] == o.resH;
        [rt addObject:[NSString stringWithFormat:@"%u × %u%@%@", res[i][0], res[i][1],
                       res[i][0] == 1920 && res[i][1] == 1080 ? @" (recommended)" : @"", isNative ? @" (this display)" : @""]];
        [rg addObject:@(res[i][0] << 16 | res[i][1])];
    }
    if (!nativeListed && self.nativeW >= 640 && nh >= 480) {
        [rt addObject:[NSString stringWithFormat:@"%u × %u (this display)", self.nativeW & ~1u, nh & ~1u]];
        [rg addObject:@((self.nativeW & ~1u) << 16 | (nh & ~1u))];
        savedListed |= (self.nativeW & ~1u) == o.resW && (nh & ~1u) == o.resH;
    }
    if (!savedListed) { [rt addObject:[NSString stringWithFormat:@"%u × %u", o.resW, o.resH]]; [rg addObject:@(o.resW << 16 | o.resH)]; }
    self.resPopup = popup(rt, rg, o.resW << 16 | o.resH, nil, NULL);
    NSTextField *resHint = [NSTextField labelWithString:@"Higher looks sharper but costs frame rate."];
    resHint.textColor = NSColor.secondaryLabelColor;
    resHint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    self.qualityPopup = popup(@[@"Use in-game settings", @"Low", @"Medium", @"High", @"Very High"], @[@0, @1, @2, @3, @4],
                              o.quality, nil, NULL);
    NSTextField *qualityHint = [NSTextField labelWithString:@"Overrides the game's menu, which stops at Medium."];
    qualityHint.textColor = NSColor.secondaryLabelColor;
    qualityHint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    self.rendererPopup = popup(@[@"DirectX 11 (recommended)", @"DirectX 9 (v1.x renderer)"], @[@11, @9], o.renderer, nil, NULL);
    NSTextField *rendererHint = [NSTextField labelWithString:@"DirectX 11 adds the cape, snow and NVIDIA effects."];
    rendererHint.textColor = NSColor.secondaryLabelColor;
    rendererHint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    self.upscalerPopup = popup(@[@"MetalFX (sharper)", @"Bilinear"], @[@1, @0], o.upscaler, nil, NULL);
    self.aaPopup = popup(@[@"Off (use the game's own)", @"SMAA", @"FXAA"], @[@0, @1, @2], o.antiAliasing, nil, NULL);
    self.fpsPopup = popup(@[@"60 FPS (recommended)", @"30 FPS", @"90 FPS", @"120 FPS", @"Unlocked (no VSync)"], @[@60, @30, @90, @120, @0],
                          o.maxFps, self, @selector(fpsChanged:));
    self.langPopup = popup(@[@"Use game setting", @"English", @"Deutsch", @"Français", @"Italiano", @"Español (España)",
                             @"Español (Latinoamérica)", @"Polski", @"Português (Brasil)", @"Русский", @"한국어"],
                           @[@0, @1, @2, @3, @4, @5, @6, @7, @8, @9, @10], o.language, nil, NULL);
    NSTextField *langHint = [NSTextField labelWithString:@"Menus and subtitles; voices too where the game has a dub."];
    langHint.textColor = NSColor.secondaryLabelColor;
    langHint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    self.vsyncCheck = [NSButton checkboxWithTitle:@"VSync" target:nil action:NULL];
    self.vsyncCheck.state = o.vsync ? NSControlStateValueOn : NSControlStateValueOff;
    [self fpsChanged:nil];
    self.hudCheck = [NSButton checkboxWithTitle:@"Show performance overlay (Metal HUD)" target:nil action:NULL];
    self.hudCheck.state = o.metalHUD ? NSControlStateValueOn : NSControlStateValueOff;
    self.skipCheck = [NSButton checkboxWithTitle:@"Don't show this window again (hold ⌥ Option while opening to bring it back)" target:nil action:NULL];
    self.skipCheck.state = o.skipLauncher ? NSControlStateValueOn : NSControlStateValueOff;

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[label(@"Display:"), self.displayPopup],
        @[label(@"Game resolution:"), self.resPopup],
        @[[NSGridCell emptyContentView], resHint],
        @[label(@"Graphics quality:"), self.qualityPopup],
        @[[NSGridCell emptyContentView], qualityHint],
        @[label(@"Renderer:"), self.rendererPopup],
        @[[NSGridCell emptyContentView], rendererHint],
        @[label(@"Upscaling:"), self.upscalerPopup],
        @[label(@"Extra anti-aliasing:"), self.aaPopup],
        @[label(@"Frame limit:"), self.fpsPopup],
        @[[NSGridCell emptyContentView], self.vsyncCheck],
        @[[NSGridCell emptyContentView], self.hudCheck],
        @[label(@"Language:"), self.langPopup],
        @[[NSGridCell emptyContentView], langHint],
    ]];
    grid.rowSpacing = 10; grid.columnSpacing = 10;
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    [grid rowAtIndex:2].topPadding = -6;
    [grid rowAtIndex:4].topPadding = -6;
    [grid rowAtIndex:6].topPadding = -6;
    [grid rowAtIndex:grid.numberOfRows - 1].topPadding = -6;

    NSButton *quit = [NSButton buttonWithTitle:@"Quit" target:self action:@selector(quitClicked:)];
    quit.keyEquivalent = @"\033";
    NSButton *play = [NSButton buttonWithTitle:@"Play" target:self action:@selector(playClicked:)];
    play.keyEquivalent = @"\r";
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *buttons = [NSStackView stackViewWithViews:@[spacer, quit, play]];

    NSStackView *root = [NSStackView stackViewWithViews:@[header, grid, self.skipCheck, buttons]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical; root.alignment = NSLayoutAttributeLeading; root.spacing = 18;
    root.edgeInsets = NSEdgeInsetsMake(24, 24, 20, 24);
    [buttons.widthAnchor constraintEqualToAnchor:grid.widthAnchor].active = YES;

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 520)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.title = GAME_TITLE;
    self.window.releasedWhenClosed = NO;
    self.window.contentView = root;
    self.window.delegate = delegate;
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    return self.window;
}

- (void)fpsChanged:(id)sender { (void)sender; self.vsyncCheck.enabled = self.fpsPopup.selectedItem.tag != 0; }

- (void)quitClicked:(id)sender { (void)sender; [NSApp terminate:nil]; }

- (void)playClicked:(id)sender {
    (void)sender;
    OriginsOptions o;
    o.displayMode = (AODisplayMode)self.displayPopup.selectedItem.tag;
    o.resW = (unsigned)(self.resPopup.selectedItem.tag >> 16); o.resH = (unsigned)(self.resPopup.selectedItem.tag & 0xffff);
    o.quality = (int)self.qualityPopup.selectedItem.tag;
    o.upscaler = (int)self.upscalerPopup.selectedItem.tag;
    o.antiAliasing = (int)self.aaPopup.selectedItem.tag;
    o.maxFps = (int)self.fpsPopup.selectedItem.tag;
    o.language = (int)self.langPopup.selectedItem.tag;
    o.vsync = self.vsyncCheck.state == NSControlStateValueOn;
    o.renderer = (int)self.rendererPopup.selectedItem.tag;
    o.metalHUD = self.hudCheck.state == NSControlStateValueOn;
    o.skipLauncher = self.skipCheck.state == NSControlStateValueOn;
    saveOptions(o);
    self.chosen = o; self.hasChosen = YES;
    if (getenv("AO_WINDOWED")) o.displayMode = AODisplayModeWindowed;
    if (self.onPlay) self.onPlay(launchSettings(o));
}

// UE3 gets its resolution from the host (ORIGINS_RES -> UserEngine.ini, the command line and the GSA store);
// the Metal output stage scales it to the window.
- (void)prepareGameFilesInRoot:(NSURL *)root userDir:(NSURL *)userDir outW:(unsigned)outW outH:(unsigned)outH {
    (void)root; (void)userDir; (void)outW; (void)outH;
    if (!getenv("ORIGINS_RES")) {          // an explicit ORIGINS_RES (debugging) wins
        OriginsOptions o = self.hasChosen ? self.chosen : loadOptions();
        char res[32]; snprintf(res, sizeof res, "%ux%u", o.resW, o.resH);
        setenv("ORIGINS_RES", res, 1);
    }
    if (!getenv("ORIGINS_QUALITY")) {      // likewise for the graphics preset (unset = the game's own settings)
        static const char *names[] = {NULL, "low", "medium", "high", "ultra"};
        OriginsOptions o = self.hasChosen ? self.chosen : loadOptions();
        if (names[o.quality]) setenv("ORIGINS_QUALITY", names[o.quality], 1);
    }
    if (!getenv("ORIGINS_LANGUAGE")) {     // unset = the game's own Language= in UserEngine.ini
        OriginsOptions o = self.hasChosen ? self.chosen : loadOptions();
        if (kLangCodes[o.language]) setenv("ORIGINS_LANGUAGE", kLangCodes[o.language], 1);
        // Steam installs only the voices of the language chosen in Steam; the game then plays in English (shims_origins.c)
        static const char *const dubs[][2] = {{"deu", "German"}, {"fra", "French(France)"}, {"ita", "Italian"}, {"esn", "Spanish(Spain)"},
                                              {"esm", "Spanish(Mexico)"}, {"por", "Portuguese(Brazil)"}};
        const char *code = kLangCodes[o.language];
        for (size_t i = 0; code && root && i < sizeof dubs / sizeof *dubs; i++) {
            if (strcmp(code, dubs[i][0])) continue;
            NSURL *dir = [root URLByAppendingPathComponent:[NSString stringWithFormat:@"BMGame/CookedPCConsole/%s", dubs[i][1]] isDirectory:YES];
            BOOL isDir = NO;
            if (![NSFileManager.defaultManager fileExistsAtPath:dir.path isDirectory:&isDir] || !isDir) {
                NSAlert *a = [NSAlert new];
                a.messageText = @"The voices for this language are not installed";
                a.informativeText = [NSString stringWithFormat:@"This copy of the game has no %s speech, so it will run in English. "
                                     "The Steam version downloads only the language chosen in Steam: set the game's language in Steam, "
                                     "let it download, then run the installer again.", dubs[i][1]];
                [a runModal];
            }
        }
    }
    fprintf(stderr, "[launcher] game resolution %s, quality %s\n", getenv("ORIGINS_RES"),
            getenv("ORIGINS_QUALITY") ? getenv("ORIGINS_QUALITY") : "in-game");
}

@end

