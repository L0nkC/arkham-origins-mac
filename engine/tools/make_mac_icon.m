// make_mac_icon <in.png> <out.png>: place square artwork into the macOS app-icon grid
// (1024 canvas, 824 px continuous-corner rounded square, soft drop shadow).
#import <AppKit/AppKit.h>
int main(int argc, char **argv) { @autoreleasepool {
    if (argc != 3) { fprintf(stderr, "usage: make_mac_icon in.png out.png\n"); return 2; }
    NSImage *art = [[NSImage alloc] initWithContentsOfFile:@(argv[1])];
    if (!art) { fprintf(stderr, "cannot read %s\n", argv[1]); return 1; }
    const int S = 1024; const CGFloat box = 824, r = 185.4, o = (S - box) / 2;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:S pixelsHigh:S bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext setCurrentContext:g];
    g.imageInterpolation = NSImageInterpolationHigh;
    NSRect rect = NSMakeRect(o, o + 10, box, box);                 // slightly raised for the shadow
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:r yRadius:r];
    NSShadow *sh = [NSShadow new]; sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.35];
    sh.shadowOffset = NSMakeSize(0, -10); sh.shadowBlurRadius = 28;
    [NSGraphicsContext saveGraphicsState]; [sh set]; [NSColor.whiteColor setFill]; [path fill]; [NSGraphicsContext restoreGraphicsState];
    [path addClip];
    [art drawInRect:rect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
    [NSGraphicsContext restoreGraphicsState];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png writeToFile:@(argv[2]) atomically:YES] ? 0 : 1;
}}
