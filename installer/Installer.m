// Arkham Origins Installer: drop your Steam or GOG copy of Batman: Arkham Origins on the window and it builds a native
// Apple Silicon app from it (engine/tools/install_game.py does the work; this is the window around it).
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *const kTitle = @"Arkham Origins Installer";
static NSString *const kSetupGlob = @"setup_batman_arkham_origins";

static NSString *ToolPath(void) {
    return @"/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
}

// ---------------------------------------------------------------------------------------------- drop zone
@class DropView;
@protocol DropViewDelegate <NSObject>
- (void)dropView:(DropView *)view receivedURL:(NSURL *)url;
@end

@interface DropView : NSView
@property (weak) id<DropViewDelegate> delegate;
@property (nonatomic, copy) NSString *message;
@property (nonatomic) BOOL highlighted, enabled;
@end

@implementation DropView
- (instancetype)initWithFrame:(NSRect)r {
    if ((self = [super initWithFrame:r])) {
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        _enabled = YES;
    }
    return self;
}
- (void)setMessage:(NSString *)m { _message = [m copy]; self.needsDisplay = YES; }
- (void)setHighlighted:(BOOL)h { _highlighted = h; self.needsDisplay = YES; }
- (void)drawRect:(NSRect)dirty {
    NSRect r = NSInsetRect(self.bounds, 2, 2);
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:14 yRadius:14];
    [(self.highlighted ? [NSColor.controlAccentColor colorWithAlphaComponent:0.12] : [NSColor.labelColor colorWithAlphaComponent:0.04]) setFill];
    [p fill];
    CGFloat dash[] = {8, 5};
    [p setLineDash:dash count:2 phase:0];
    p.lineWidth = 2;
    [(self.highlighted ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor) setStroke];
    [p stroke];
    NSImage *sym = [NSImage imageWithSystemSymbolName:@"square.and.arrow.down" accessibilityDescription:nil];
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:34 weight:NSFontWeightRegular];
    sym = [sym imageWithSymbolConfiguration:cfg];
    NSRect ir = NSMakeRect(NSMidX(r) - sym.size.width / 2, NSMidY(r) + 4, sym.size.width, sym.size.height);
    [sym lockFocus];
    [NSColor.secondaryLabelColor set];
    NSRectFillUsingOperation(NSMakeRect(0, 0, sym.size.width, sym.size.height), NSCompositingOperationSourceAtop);
    [sym unlockFocus];
    [sym drawInRect:ir];
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment = NSTextAlignmentCenter;
    NSDictionary *a = @{NSFontAttributeName: [NSFont systemFontOfSize:13], NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
                        NSParagraphStyleAttributeName: ps};
    [self.message drawInRect:NSMakeRect(r.origin.x + 16, NSMidY(r) - 48, r.size.width - 32, 44) withAttributes:a];
}
- (NSURL *)urlFrom:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                                                    options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    return urls.firstObject;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    if (!self.enabled || ![self urlFrom:info]) return NSDragOperationNone;
    self.highlighted = YES;
    return NSDragOperationCopy;
}
- (void)draggingExited:(id<NSDraggingInfo>)info { (void)info; self.highlighted = NO; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    self.highlighted = NO;
    NSURL *u = [self urlFrom:info];
    if (!u || !self.enabled) return NO;
    [self.delegate dropView:self receivedURL:u];
    return YES;
}
- (void)mouseDown:(NSEvent *)e {
    (void)e;
    if (!self.enabled) return;
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseFiles = YES; op.canChooseDirectories = YES; op.allowsMultipleSelection = NO;
    op.message = @"Choose your Batman: Arkham Origins game folder (Steam or GOG), or the GOG installer (setup_batman_arkham_origins….exe).";
    if ([op runModal] == NSModalResponseOK && op.URL) [self.delegate dropView:self receivedURL:op.URL];
}
@end

// ---------------------------------------------------------------------------------------------- app
@interface AppDelegate : NSObject <NSApplicationDelegate, DropViewDelegate>
@property (strong) NSWindow *window;
@property (strong) DropView *drop;
@property (strong) NSTextField *status, *destLabel, *toolsLabel;
@property (strong) NSButton *destButton, *toolsButton, *openButton, *cancelButton, *logToggle, *steamButton;
@property (strong) NSStackView *steamRow;
@property (strong) NSURL *steamURL;
@property (strong) NSProgressIndicator *progress;
@property (strong) NSTextView *logView;
@property (strong) NSScrollView *logScroll;
@property (strong) NSURL *destURL;
@property (strong) NSTask *task;
@property (strong) id activity;
@property (copy) NSString *builtApp;
@property (nonatomic) int stepIndex, stepCount;
@property (strong) NSMutableString *lineBuf;
@end

@implementation AppDelegate

- (NSURL *)defaultDest {
    return [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications/Batman Arkham Origins"] isDirectory:YES];
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    [self buildMenu];
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"DestinationFolder"];
    self.destURL = saved.length ? [NSURL fileURLWithPath:saved isDirectory:YES] : [self defaultDest];

    NSTextField *title = [NSTextField labelWithString:@"Batman: Arkham Origins for Apple Silicon"];
    title.font = [NSFont systemFontOfSize:20 weight:NSFontWeightBold];
    NSTextField *intro = [NSTextField wrappingLabelWithString:
        @"This builds a native Mac version of the game from your own Steam or GOG copy. No game files are included or downloaded: "
        @"everything is made on this Mac from your copy. It takes about 45–90 minutes."];
    intro.textColor = NSColor.secondaryLabelColor;
    [intro.widthAnchor constraintEqualToConstant:560].active = YES;

    self.drop = [[DropView alloc] initWithFrame:NSZeroRect];
    self.drop.delegate = self;
    self.drop.message = @"Drop your game here: the Steam or GOG game folder (Batman Arkham Origins),\nor the GOG installer (setup_batman_arkham_origins….exe with its .bin files). Or click to choose.";

    // Steam keeps the game in a hidden Library folder: offer it directly when it is there
    NSString *steamGame = [NSHomeDirectory() stringByAppendingPathComponent:
                           @"Library/Application Support/Steam/steamapps/common/Batman Arkham Origins"];
    BOOL steamDir = NO;
    if ([NSFileManager.defaultManager fileExistsAtPath:steamGame isDirectory:&steamDir] && steamDir) {
        self.steamURL = [NSURL fileURLWithPath:steamGame isDirectory:YES];
        NSTextField *l = [NSTextField labelWithString:@"Found the Steam version on this Mac."];
        self.steamButton = [NSButton buttonWithTitle:@"Use Steam Copy" target:self action:@selector(useSteam:)];
        self.steamRow = [NSStackView stackViewWithViews:@[l, self.steamButton]];
    }
    [self.drop.widthAnchor constraintEqualToConstant:560].active = YES;
    [self.drop.heightAnchor constraintEqualToConstant:170].active = YES;

    self.toolsLabel = [NSTextField wrappingLabelWithString:@"Checking the build tools…"];
    [self.toolsLabel.widthAnchor constraintEqualToConstant:430].active = YES;
    self.toolsButton = [NSButton buttonWithTitle:@"Install Tools" target:self action:@selector(installTools:)];
    self.toolsButton.hidden = YES;
    NSStackView *toolsRow = [NSStackView stackViewWithViews:@[self.toolsLabel, self.toolsButton]];

    self.destLabel = [NSTextField labelWithString:@""];
    self.destLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.destLabel.widthAnchor constraintEqualToConstant:430].active = YES;
    self.destButton = [NSButton buttonWithTitle:@"Change…" target:self action:@selector(chooseDest:)];
    NSStackView *destRow = [NSStackView stackViewWithViews:@[self.destLabel, self.destButton]];
    [self updateDestLabel];

    self.progress = [NSProgressIndicator new];
    self.progress.style = NSProgressIndicatorStyleBar;
    self.progress.indeterminate = NO; self.progress.minValue = 0; self.progress.maxValue = 100;
    [self.progress.widthAnchor constraintEqualToConstant:560].active = YES;
    self.progress.hidden = YES;
    self.status = [NSTextField wrappingLabelWithString:@""];
    [self.status.widthAnchor constraintEqualToConstant:560].active = YES;

    self.logView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 560, 160)];
    self.logView.editable = NO;
    self.logView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.logView.autoresizingMask = NSViewWidthSizable;
    self.logScroll = [NSScrollView new];
    self.logScroll.documentView = self.logView;
    self.logScroll.hasVerticalScroller = YES;
    self.logScroll.borderType = NSBezelBorder;
    [self.logScroll.widthAnchor constraintEqualToConstant:560].active = YES;
    [self.logScroll.heightAnchor constraintEqualToConstant:160].active = YES;
    self.logScroll.hidden = YES;

    self.logToggle = [NSButton buttonWithTitle:@"Show Details" target:self action:@selector(toggleLog:)];
    self.cancelButton = [NSButton buttonWithTitle:@"Stop" target:self action:@selector(cancel:)];
    self.cancelButton.hidden = YES;
    self.openButton = [NSButton buttonWithTitle:@"Play" target:self action:@selector(openGame:)];
    self.openButton.keyEquivalent = @"\r";
    self.openButton.hidden = YES;
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *buttons = [NSStackView stackViewWithViews:@[self.logToggle, spacer, self.cancelButton, self.openButton]];
    [buttons.widthAnchor constraintEqualToConstant:560].active = YES;

    NSMutableArray *rows = [NSMutableArray arrayWithObjects:title, intro, self.drop, toolsRow, destRow, self.progress,
                                                           self.status, self.logScroll, buttons, nil];
    if (self.steamRow) [rows insertObject:self.steamRow atIndex:3];
    NSStackView *root = [NSStackView stackViewWithViews:rows];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 14;
    root.edgeInsets = NSEdgeInsetsMake(24, 24, 20, 24);
    [root setCustomSpacing:6 afterView:title];

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 608, 520)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.title = kTitle;
    self.window.releasedWhenClosed = NO;
    self.window.contentView = root;
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self checkTools];
}

- (void)buildMenu {
    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new];
    [bar addItem:appItem];
    NSMenu *m = [NSMenu new];
    [m addItemWithTitle:[@"Quit " stringByAppendingString:kTitle] action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = m;
    NSMenuItem *editItem = [NSMenuItem new];
    [bar addItem:editItem];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = edit;
    NSApp.mainMenu = bar;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { (void)a; return YES; }

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    if (!self.task.running) return NSTerminateNow;
    NSAlert *a = [NSAlert new];
    a.messageText = @"Stop building?";
    a.informativeText = @"The build is still running. If you quit now you can start again later; finished steps are not kept.";
    [a addButtonWithTitle:@"Keep Building"];
    [a addButtonWithTitle:@"Quit"];
    if ([a runModal] == NSAlertFirstButtonReturn) return NSTerminateCancel;
    [self.task terminate];
    return NSTerminateNow;
}

// ---------------------------------------------------------------------------------------------- tools
- (NSString *)brew {
    for (NSString *p in @[@"/opt/homebrew/bin/brew", @"/usr/local/bin/brew"])
        if ([NSFileManager.defaultManager isExecutableFileAtPath:p]) return p;
    return nil;
}

- (NSString *)runQuick:(NSString *)path args:(NSArray *)args {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:path];
    t.arguments = args;
    NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
    env[@"PATH"] = ToolPath(); env[@"HOMEBREW_NO_AUTO_UPDATE"] = @"1";
    t.environment = env;
    NSPipe *p = [NSPipe pipe];
    t.standardOutput = p; t.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![t launchAndReturnError:nil]) return nil;
    NSData *d = [p.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    return t.terminationStatus == 0 ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}

- (NSArray<NSString *> *)missingFormulas {
    NSString *brew = [self brew];
    if (!brew) return nil;
    NSString *list = [self runQuick:brew args:@[@"list", @"--formula", @"-1"]] ?: @"";
    NSSet *have = [NSSet setWithArray:[list componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]];
    NSMutableArray *miss = [NSMutableArray array];
    for (NSString *f in @[@"unicorn", @"ghidra", @"openjdk", @"innoextract"])
        if (![have containsObject:f] && !([f isEqualToString:@"openjdk"] && ([have containsObject:@"openjdk@21"] || [have containsObject:@"openjdk@25"])))
            [miss addObject:f];
    return miss;
}

- (BOOL)hasCLT {
    // a developer directory must exist first: xcrun without one pops up Apple's install dialog
    NSString *p = [[self runQuick:@"/usr/bin/xcode-select" args:@[@"-p"]] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!p.length || ![NSFileManager.defaultManager fileExistsAtPath:p]) return NO;
    NSString *clang = [[self runQuick:@"/usr/bin/xcrun" args:@[@"--find", @"clang"]] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return clang.length && [NSFileManager.defaultManager isExecutableFileAtPath:clang];
}

- (void)checkTools {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL clt = [self hasCLT];
        NSString *brew = [self brew];
        NSArray *miss = brew ? [self missingFormulas] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.toolsButton.hidden = YES;
            if (!clt) {
                self.toolsLabel.stringValue = @"⚠︎ Apple's Command Line Tools are needed to build the game.";
                self.toolsButton.title = @"Install…"; self.toolsButton.action = @selector(installCLT:); self.toolsButton.hidden = NO;
            } else if (!brew) {
                self.toolsLabel.stringValue = @"⚠︎ Homebrew is needed for the build tools. Install it from brew.sh, then reopen this window.";
                self.toolsButton.title = @"Open brew.sh"; self.toolsButton.action = @selector(openBrew:); self.toolsButton.hidden = NO;
            } else if (miss.count) {
                self.toolsLabel.stringValue = [NSString stringWithFormat:@"⚠︎ Missing build tools: %@", [miss componentsJoinedByString:@", "]];
                self.toolsButton.title = @"Install Tools"; self.toolsButton.action = @selector(installTools:); self.toolsButton.hidden = NO;
            } else {
                self.toolsLabel.stringValue = @"✓ Build tools are ready.";
            }
        });
    });
}

- (void)installCLT:(id)s { (void)s; [self runQuick:@"/usr/bin/xcode-select" args:@[@"--install"]];
    self.toolsLabel.stringValue = @"Follow Apple's installer window, then reopen this window."; }
- (void)openBrew:(id)s { (void)s; [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://brew.sh"]]; }

- (void)installTools:(id)sender {
    (void)sender;
    NSArray *miss = [self missingFormulas];
    if (!miss.count) { [self checkTools]; return; }
    self.logScroll.hidden = NO; self.logToggle.title = @"Hide Details";
    [self startTask:[self brew] args:[@[@"install"] arrayByAddingObjectsFromArray:miss] status:@"Installing the build tools with Homebrew…"
         completion:^(int rc) {
        self.status.stringValue = rc == 0 ? @"Build tools installed." : @"Installing the tools failed; see the details below.";
        [self checkTools];
    }];
}

// ---------------------------------------------------------------------------------------------- destination
- (void)updateDestLabel {
    self.destLabel.stringValue = [@"Install to: " stringByAppendingString:[self.destURL.path stringByAbbreviatingWithTildeInPath]];
}
- (void)chooseDest:(id)s {
    (void)s;
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseDirectories = YES; op.canChooseFiles = NO; op.canCreateDirectories = YES;
    op.message = @"Choose where to put the game (it needs about 20 GB if you drop the installer).";
    if ([op runModal] != NSModalResponseOK) return;
    self.destURL = [op.URL URLByAppendingPathComponent:@"Batman Arkham Origins" isDirectory:YES];
    [NSUserDefaults.standardUserDefaults setObject:self.destURL.path forKey:@"DestinationFolder"];
    [self updateDestLabel];
}

// ---------------------------------------------------------------------------------------------- build
- (NSURL *)normalizedSource:(NSURL *)u {
    // dropping a .bin part means its installer .exe
    if ([u.pathExtension.lowercaseString isEqualToString:@"bin"]) {
        NSURL *dir = u.URLByDeletingLastPathComponent;
        for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir.path error:nil])
            if ([f.lowercaseString hasPrefix:kSetupGlob] && [f.lowercaseString hasSuffix:@".exe"])
                return [dir URLByAppendingPathComponent:f];
    }
    return u;
}

- (void)useSteam:(id)s { (void)s; if (self.drop.enabled && self.steamURL) [self dropView:self.drop receivedURL:self.steamURL]; }
- (void)dropView:(DropView *)v receivedURL:(NSURL *)url {
    (void)v;
    if (self.task.running) return;
    if (!self.toolsButton.hidden) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"Install the build tools first";
        a.informativeText = self.toolsLabel.stringValue;
        [a runModal];
        return;
    }
    url = [self normalizedSource:url];
    NSString *engineSrc = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"engine"];
    NSString *support = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/ArkhamOriginsInstaller"];
    NSString *engine = [support stringByAppendingPathComponent:@"engine"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:support withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:engine error:nil];                 // our own copy of the build scripts only
    NSError *e = nil;
    if (![fm copyItemAtPath:engineSrc toPath:engine error:&e]) {
        self.status.stringValue = [@"Could not prepare the build: " stringByAppendingString:e.localizedDescription];
        return;
    }
    self.builtApp = nil;
    self.openButton.hidden = YES;
    self.logView.string = @"";
    self.stepIndex = 0; self.stepCount = 9;
    self.progress.hidden = NO; self.progress.doubleValue = 0;
    self.drop.enabled = NO; self.destButton.enabled = NO; self.steamButton.enabled = NO;
    self.activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityIdleSystemSleepDisabled
                                                                 reason:@"Building the game"];
    NSString *script = [engine stringByAppendingPathComponent:@"tools/install_game.py"];
    [self startTask:@"/usr/bin/python3" args:@[@"-u", script, url.path, @"--dest", self.destURL.path]
             status:@"Starting…" completion:^(int rc) {
        [NSProcessInfo.processInfo endActivity:self.activity];
        self.activity = nil;
        self.drop.enabled = YES; self.destButton.enabled = YES; self.steamButton.enabled = YES;
        if (rc == 0 && self.builtApp) {
            self.progress.doubleValue = 100;
            self.status.stringValue = [NSString stringWithFormat:@"Done! The game is in %@.",
                                       [self.builtApp.stringByDeletingLastPathComponent stringByAbbreviatingWithTildeInPath]];
            self.openButton.hidden = NO;
            [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:self.builtApp]]];
        } else if (rc == 15 || rc == -15) {
            self.status.stringValue = @"Stopped.";
        } else if (![self.status.stringValue hasPrefix:@"⚠︎"]) {
            self.status.stringValue = @"⚠︎ The build failed. Show Details for the log.";
        }
    }];
}

- (void)startTask:(NSString *)exe args:(NSArray *)args status:(NSString *)status completion:(void (^)(int))done {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:exe];
    t.arguments = args;
    NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
    env[@"PATH"] = ToolPath(); env[@"HOMEBREW_NO_AUTO_UPDATE"] = @"1"; env[@"PYTHONDONTWRITEBYTECODE"] = @"1";
    t.environment = env;
    NSPipe *pipe = [NSPipe pipe];
    t.standardOutput = pipe; t.standardError = pipe;
    self.lineBuf = [NSMutableString string];
    __weak AppDelegate *weak = self;
    pipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *h) {
        NSData *d = h.availableData;
        if (!d.length) return;
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{ [weak consume:s]; });
    };
    t.terminationHandler = ^(NSTask *task) {
        pipe.fileHandleForReading.readabilityHandler = nil;
        int rc = task.terminationReason == NSTaskTerminationReasonUncaughtSignal ? -task.terminationStatus : task.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            weak.cancelButton.hidden = YES;
            done(rc);
        });
    };
    self.status.stringValue = status;
    NSError *e = nil;
    if (![t launchAndReturnError:&e]) { self.status.stringValue = e.localizedDescription; done(-1); return; }
    self.task = t;
    self.cancelButton.hidden = NO;
}

- (void)consume:(NSString *)chunk {
    [self.lineBuf appendString:chunk];
    NSRange nl;
    while ((nl = [self.lineBuf rangeOfString:@"\n"]).location != NSNotFound) {
        NSString *line = [self.lineBuf substringToIndex:nl.location];
        [self.lineBuf deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
        [self handleLine:line];
    }
}

- (void)handleLine:(NSString *)line {
    if ([line hasPrefix:@"PROGRESS "]) {                // build progress within the "Building the app" step
        double pct = [[line componentsSeparatedByString:@" "].lastObject doubleValue];
        self.progress.doubleValue = ((self.stepIndex - 1) + pct / 100.0) * 100.0 / self.stepCount;
        return;
    }
    [self.logView.textStorage appendAttributedString:[[NSAttributedString alloc] initWithString:[line stringByAppendingString:@"\n"]
        attributes:@{NSFontAttributeName: self.logView.font, NSForegroundColorAttributeName: NSColor.labelColor}]];
    [self.logView scrollToEndOfDocument:nil];
    if ([line hasPrefix:@"STEP "]) {
        NSArray *parts = [line componentsSeparatedByString:@" "];
        NSArray *nn = [parts[1] componentsSeparatedByString:@"/"];
        self.stepIndex = [nn[0] intValue]; self.stepCount = MAX(1, [nn[1] intValue]);
        self.progress.doubleValue = (self.stepIndex - 1) * 100.0 / self.stepCount;
        NSString *msg = [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@" "];
        self.status.stringValue = [NSString stringWithFormat:@"Step %d of %d: %@…", self.stepIndex, self.stepCount, msg];
    } else if ([line hasPrefix:@"ERROR "]) {
        self.status.stringValue = [@"⚠︎ " stringByAppendingString:[line substringFromIndex:6]];
    } else if ([line hasPrefix:@"DONE "]) {
        self.builtApp = [line substringFromIndex:5];
    }
}

- (void)cancel:(id)s { (void)s; [self.task terminate]; }
- (void)toggleLog:(id)s {
    (void)s;
    self.logScroll.hidden = !self.logScroll.hidden;
    self.logToggle.title = self.logScroll.hidden ? @"Show Details" : @"Hide Details";
}
- (void)openGame:(id)s { (void)s; if (self.builtApp) [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:self.builtApp]]; }
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        AppDelegate *d = [AppDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
