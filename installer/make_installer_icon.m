// Draws the installer's icon (original artwork): a dark rounded square with a download arrow into a tray.
#import <AppKit/AppKit.h>
int main(int argc, char **argv) { @autoreleasepool {
    if (argc != 2) return 2;
    const int S = 1024; const CGFloat box = 824, o = (S - box) / 2;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:S pixelsHigh:S bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:rep]];
    NSRect rect = NSMakeRect(o, o + 10, box, box);
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:185 yRadius:185];
    NSShadow *sh = [NSShadow new]; sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.35];
    sh.shadowOffset = NSMakeSize(0, -10); sh.shadowBlurRadius = 28;
    [NSGraphicsContext saveGraphicsState]; [sh set]; [NSColor.blackColor setFill]; [bg fill]; [NSGraphicsContext restoreGraphicsState];
    NSGradient *g = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithSRGBRed:0.20 green:0.26 blue:0.36 alpha:1]
                                                  endingColor:[NSColor colorWithSRGBRed:0.05 green:0.07 blue:0.11 alpha:1]];
    [g drawInBezierPath:bg angle:-90];
    NSColor *fg = [NSColor colorWithSRGBRed:0.96 green:0.78 blue:0.20 alpha:1];   // amber
    [fg set];
    // tray
    NSBezierPath *tray = [NSBezierPath bezierPath];
    tray.lineWidth = 46; tray.lineCapStyle = NSLineCapStyleRound; tray.lineJoinStyle = NSLineJoinStyleRound;
    [tray moveToPoint:NSMakePoint(312, 470)]; [tray lineToPoint:NSMakePoint(312, 330)];
    [tray lineToPoint:NSMakePoint(712, 330)]; [tray lineToPoint:NSMakePoint(712, 470)];
    [tray stroke];
    // arrow
    NSBezierPath *shaft = [NSBezierPath bezierPath];
    shaft.lineWidth = 46; shaft.lineCapStyle = NSLineCapStyleRound;
    [shaft moveToPoint:NSMakePoint(512, 760)]; [shaft lineToPoint:NSMakePoint(512, 430)]; [shaft stroke];
    NSBezierPath *head = [NSBezierPath bezierPath];
    head.lineWidth = 46; head.lineCapStyle = NSLineCapStyleRound; head.lineJoinStyle = NSLineJoinStyleRound;
    [head moveToPoint:NSMakePoint(392, 540)]; [head lineToPoint:NSMakePoint(512, 420)]; [head lineToPoint:NSMakePoint(632, 540)];
    [head stroke];
    [NSGraphicsContext restoreGraphicsState];
    return [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
}}
