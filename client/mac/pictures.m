#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <stdint.h>

// The pixels of a picture a message carries in itself, for the reader to draw. Its bytes come
// from mail, so they are only ever handed to ImageIO in memory, as the one format Blood read
// in their own header (PNG, JPEG, GIF or WebP), and decoded as that or not at all. Nothing in them
// is opened, fetched or run; no path or address is formed from them. Only the first frame is
// decoded, straight to the size it is drawn at.

// The longest side and the most pixels a picture may hold as sent (pictures_sniff.blood).
enum { MaxSide = 16384, MaxPixels = 16777216, MaxBytes = 64 * 1024 * 1024 };

// What Blood sniffed, as ImageIO names it.
static CFStringRef typeOf(uint64_t kind) {
    switch (kind) {
        case 1: return CFSTR("public.png");
        case 2: return CFSTR("public.jpeg");
        case 3: return CFSTR("com.compuserve.gif");
        case 4: return CFSTR("org.webmproject.webp");
        default: return NULL;
    }
}

// A whole number the source states about its first frame, or 0.
static uint64_t stated(CFDictionaryRef properties, CFStringRef key) {
    CFTypeRef value = CFDictionaryGetValue(properties, key);
    int64_t number = 0;
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID() ||
        !CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &number) || number < 0) return 0;
    return (uint64_t)number;
}

// The first frame, read down to at most `side` pixels a side and turned the way its metadata
// says it stands. NULL for bytes that are not a whole picture of `type` within the bounds.
static CGImageRef firstFrame(CFDataRef bytes, CFStringRef type, uint64_t side) {
    const void *hintKeys[] = { kCGImageSourceTypeIdentifierHint, kCGImageSourceShouldCache };
    const void *hintValues[] = { type, kCFBooleanFalse };
    CFDictionaryRef hint = CFDictionaryCreate(kCFAllocatorDefault, hintKeys, hintValues, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CGImageSourceRef source = hint ? CGImageSourceCreateWithData(bytes, hint) : NULL;
    if (hint) CFRelease(hint);
    if (!source) return NULL;
    CGImageRef image = NULL;
    // The hint is only a hint: what ImageIO found must be the format Blood sniffed.
    CFStringRef found = CGImageSourceGetType(source);
    CFDictionaryRef properties = NULL;
    if (found && CFEqual(found, type) && CGImageSourceGetCount(source) >= 1 &&
        CGImageSourceGetStatus(source) == kCGImageStatusComplete &&
        CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete) {
        properties = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    }
    if (properties) {
        const uint64_t w = stated(properties, kCGImagePropertyPixelWidth);
        const uint64_t h = stated(properties, kCGImagePropertyPixelHeight);
        CFRelease(properties);
        if (w >= 1 && h >= 1 && w <= MaxSide && h <= MaxSide && w * h <= MaxPixels) {
            const int64_t longest = (int64_t)side;
            CFNumberRef most = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &longest);
            const void *keys[] = {
                kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceCreateThumbnailWithTransform,
                kCGImageSourceShouldCacheImmediately, kCGImageSourceShouldAllowFloat,
                kCGImageSourceThumbnailMaxPixelSize,
            };
            const void *values[] = { kCFBooleanTrue, kCFBooleanTrue, kCFBooleanTrue, kCFBooleanFalse, most };
            CFDictionaryRef options = most ? CFDictionaryCreate(kCFAllocatorDefault, keys, values, 5,
                &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) : NULL;
            if (options) {
                image = CGImageSourceCreateThumbnailAtIndex(source, 0, options);
                CFRelease(options);
            }
            if (most) CFRelease(most);
        }
    }
    CFRelease(source);
    return image;
}

// The same for the print view (printing_page.m), which draws it itself: the first frame, or NULL.
CGImageRef blood_crypt_picture_frame(uint64_t kind, const uint8_t *data, uint64_t length, uint64_t side) CF_RETURNS_RETAINED;
CGImageRef blood_crypt_picture_frame(uint64_t kind, const uint8_t *data, uint64_t length, uint64_t side) {
    CFStringRef type = typeOf(kind);
    if (!type || !data || length == 0 || length > MaxBytes || side == 0 || side > MaxSide) return NULL;
    CGImageRef image = NULL;
    @autoreleasepool {
        CFDataRef bytes = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, data, (CFIndex)length, kCFAllocatorNull);
        if (bytes) {
            image = firstFrame(bytes, type, side);
            CFRelease(bytes);
        }
    }
    return image;
}

// Writes the picture's first frame into `rgba` as straight-alpha sRGB RGBA8 rows, top row
// first, and answers its width in the high half and its height in the low half; 0 when it is
// refused, with nothing promised about `rgba`.
uint64_t blood_crypt_picture(uint64_t kind, const uint8_t *data, uint64_t length, uint64_t side,
                             uint8_t *rgba, uint64_t capacity) {
    CFStringRef type = typeOf(kind);
    if (!type || !data || !rgba || length == 0 || length > MaxBytes || side == 0 || side > MaxSide) return 0;
    uint64_t size = 0;
    @autoreleasepool {
        CFDataRef bytes = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, data, (CFIndex)length, kCFAllocatorNull);
        CGImageRef image = bytes ? firstFrame(bytes, type, side) : NULL;
        const uint64_t w = image ? CGImageGetWidth(image) : 0;
        const uint64_t h = image ? CGImageGetHeight(image) : 0;
        if (w >= 1 && h >= 1 && w <= side && h <= side && w * h * 4 <= capacity) {
            CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef page = space ? CGBitmapContextCreate(rgba, w, h, 8, w * 4, space,
                (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big) : NULL;
            if (page) {
                CGContextSetBlendMode(page, kCGBlendModeCopy);
                CGContextSetInterpolationQuality(page, kCGInterpolationHigh);
                CGContextDrawImage(page, CGRectMake(0, 0, w, h), image);
                CGContextRelease(page);
                // Core Graphics draws premultiplied; the renderer takes straight alpha.
                uint64_t seen = 0;
                uint8_t *p = rgba;
                for (uint64_t i = 0; i < w * h; i++, p += 4) {
                    const uint32_t a = p[3];
                    if (a == 0) { p[0] = p[1] = p[2] = 0; continue; }
                    seen++;
                    if (a == 255) continue;
                    for (int c = 0; c < 3; c++) {
                        const uint32_t v = (p[c] * 255u + a / 2u) / a;
                        p[c] = v > 255u ? 255u : (uint8_t)v;
                    }
                }
                // A decoder that gave up on damaged bytes leaves a clear page. Nothing to see
                // is no picture: its description stays instead.
                if (seen) size = (w << 32) | h;
            }
            if (space) CGColorSpaceRelease(space);
        }
        if (image) CGImageRelease(image);
        if (bytes) CFRelease(bytes);
    }
    return size;
}
