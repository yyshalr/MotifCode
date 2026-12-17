#import <AppKit/AppKit.h>

static NSData *raster(NSImage *image, NSInteger size) {
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:size pixelsHigh:size bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
        isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
    [image drawInRect:NSMakeRect(0, 0, size, size)];
    [NSGraphicsContext restoreGraphicsState];
    return [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

static void appendChunk(NSMutableData *dest, const char type[4], NSData *body) {
    uint32_t length = CFSwapInt32HostToBig((uint32_t)body.length + 8);
    [dest appendBytes:type length:4];
    [dest appendBytes:&length length:4];
    [dest appendData:body];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 1;
        NSImage *image = [[NSImage alloc] initWithContentsOfFile:@(argv[1])];
        if (!image) return 1;
        const struct { char type[5]; int size; } formats[] = {
            {"icp4",16}, {"icp5",32}, {"icp6",64}, {"ic07",128}, {"ic08",256}, {"ic09",512},
            {"ic11",32}, {"ic12",64}, {"ic13",256}, {"ic14",512}, {"ic10",1024}
        };
        NSMutableData *chunks = [NSMutableData data], *file = [NSMutableData data];
        for (unsigned i = 0; i < sizeof(formats)/sizeof(*formats); ++i) {
            NSData *png = raster(image, formats[i].size);
            if (!png) return 1;
            appendChunk(chunks, formats[i].type, png);
        }
        appendChunk(file, "icns", chunks);
        return ![file writeToFile:@(argv[2]) atomically:YES];
    }
}
