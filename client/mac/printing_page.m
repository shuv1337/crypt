// A message's page on paper: the list libs/page/print.blood writes, drawn with Core Graphics
// and Core Text. Boxes, borders, gradients and type stay what they are, so a page is sharp at any
// size and its words can be selected in a PDF; only its pictures are pixels.
//
// The bytes come from this app but what they say comes from mail, so every length is checked once,
// when the page is read, and the list is then only walked. Its pictures are the ones the reader has
// loaded, handed over as they were sent and decoded in memory (pictures.m). Nothing here reads a
// file, follows an address or asks for anything.
//
// printing.m sets a page into a conversation's column, asks it where the column may be cut
// (`crypt_page_bands`) and has it drawn. Lengths here are the page's own CSS pixels, y down.

#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>

// A picture's first frame, at most `side` pixels a side (pictures.m).
extern CGImageRef blood_crypt_picture_frame(uint64_t kind, const uint8_t *data, uint64_t length, uint64_t side) CF_RETURNS_RETAINED;

enum { kClip = 1, kFill, kBorder, kBlend, kPicture, kText, kFace };
enum { kSolid = 0, kDashed = 1, kDotted = 2 };
enum { kAcross = 1, kDown = 2, kBehind = 4 };
// What the last thing in a part of a page is (`Part`): anything else is plain.
enum { kPlain = 0, kHeading = 1, kImage = 2 };

// Pixels a picture gets for each of the page's own: 300 to the inch at the size mail is printed.
static const CGFloat kSharp = 3.0;
// A box no taller than this (a button, a row of a table, a small card) goes to one sheet whole.
static const CGFloat kWhole = 240.0;
// The most lines a heading has.
static const NSUInteger kHeadingLines = 3;
// The most a border between two cells is high, and what is drawn on it apart from it.
static const CGFloat kEdge = 3.0;
// What stands for a picture that is not here.
static const uint32_t kMissing = UINT32_MAX;
static const uint32_t kFaint = 0x14808080;
static const CGFloat kLongest = 1.0e7;

typedef struct { CGFloat tl, tr, br, bl; } Turns;
typedef struct { CGFloat width; uint32_t ink; uint8_t kind; } Pen;

typedef struct {
    uint8_t op;
    CGRect at;
    Turns turns;
    uint32_t ink;
    Pen pens[4];
    // A clip's rectangles, a gradient's stops, a text's or a name's bytes.
    const uint8_t *more;
    uint32_t count;
    CGFloat angle;
    BOOL round;
    CGRect copy;
    uint8_t repeats;
    CGFloat opacity;
    uint32_t picture;
    uint8_t face, weight;
    BOOL head;
    CGFloat base, size, spacing, width;
} Item;

typedef struct {
    const uint8_t *bytes;
    uint64_t length, at;
    BOOL bad;
} List;

typedef struct {
    uint32_t kind, length;
    const uint8_t *bytes;
    // The most pixels it is shown with, on its longer side.
    CGFloat side;
    CGImageRef image;
    BOOL tried;
} Loaded;

typedef struct {
    CFStringRef name;
    uint8_t weight;
    BOOL known;
} Face;

// Something a sheet should not end in: from `top` to `bottom`, and what of it may not be cut at
// all. A line's font box is taller than its letters, and those of tight lines overlap.
typedef struct {
    CGFloat top, bottom, from, to;
    // Where the last words or picture in it end, and what those are.
    CGFloat last;
    uint8_t ends;
    BOOL text, behind;
} Wall;

// A part of a page: where it starts, where the last thing in it ends, and what that is. A heading
// stays with the part under it.
typedef struct { CGFloat top, bottom, ends; } Part;

// A box, a picture or a gradient, by its height alone.
typedef struct {
    CGFloat top, bottom;
    BOOL picture;
} Paint;

static const uint8_t *take(List *l, uint64_t count) {
    if (l->bad || l->length - l->at < count) {
        l->bad = YES;
        return NULL;
    }
    const uint8_t *at = l->bytes + l->at;
    l->at += count;
    return at;
}

static uint8_t take_u8(List *l) {
    const uint8_t *b = take(l, 1);
    return b ? b[0] : 0;
}

static uint32_t take_u32(List *l) {
    const uint8_t *b = take(l, 4);
    return b ? (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24) : 0;
}

static CGFloat take_px(List *l) {
    uint32_t bits = take_u32(l);
    float value;
    memcpy(&value, &bits, sizeof value);
    if (!(value > -kLongest && value < kLongest)) l->bad = YES;
    return l->bad ? 0.0 : (CGFloat)value;
}

// A length. MAX may evaluate its operands more than once: no field is read inside one.
static CGFloat take_side(List *l) {
    const CGFloat value = take_px(l);
    return value > 0.0 ? value : 0.0;
}

static CGRect take_rect(List *l) {
    CGRect r;
    r.origin.x = take_px(l);
    r.origin.y = take_px(l);
    r.size.width = take_side(l);
    r.size.height = take_side(l);
    return r;
}

static Turns take_turns(List *l) {
    Turns t;
    t.tl = take_side(l);
    t.tr = take_side(l);
    t.br = take_side(l);
    t.bl = take_side(l);
    return t;
}

// The next item of the list; NO at its end and where it is not one.
static BOOL take_item(List *l, Item *out) {
    if (l->bad || l->at == l->length) return NO;
    *out = (Item){ .op = take_u8(l) };
    if (out->op == kClip) {
        out->count = take_u8(l);
        out->more = take(l, (uint64_t)out->count * 32);
        return !l->bad;
    }
    if (out->op == kFace) {
        out->face = take_u8(l);
        out->weight = take_u8(l);
        out->count = take_u8(l);
        out->more = take(l, out->count);
        return !l->bad;
    }
    out->at = take_rect(l);
    if (out->op == kText) {
        out->head = take_u8(l) != 0;
        out->face = take_u8(l);
        out->ink = take_u32(l);
        out->base = take_px(l);
        out->size = take_px(l);
        out->spacing = take_px(l);
        out->width = take_px(l);
        out->count = take_u32(l);
        out->more = take(l, out->count);
        return !l->bad;
    }
    out->turns = take_turns(l);
    switch (out->op) {
        case kFill:
            out->ink = take_u32(l);
            break;
        case kBorder:
            for (int i = 0; i < 4; i++) {
                out->pens[i].width = take_side(l);
                out->pens[i].ink = take_u32(l);
                out->pens[i].kind = take_u8(l);
            }
            break;
        case kBlend:
            out->angle = take_px(l);
            out->round = take_u8(l) != 0;
            out->count = take_u32(l);
            out->more = take(l, (uint64_t)out->count * 8);
            break;
        case kPicture:
            out->picture = take_u32(l);
            out->copy = take_rect(l);
            out->repeats = take_u8(l);
            out->opacity = take_px(l);
            break;
        default:
            l->bad = YES;
    }
    return !l->bad;
}

// ---- What a page is made of ----

// The path round `r`: its corners as they are, never more than half a side.
static void add_box(CGContextRef to, CGRect r, Turns t) {
    if (t.tl <= 0.0 && t.tr <= 0.0 && t.br <= 0.0 && t.bl <= 0.0) {
        CGContextAddRect(to, r);
        return;
    }
    const CGFloat most = MIN(r.size.width, r.size.height);
    // All of them half the longer side are an oval (`is_oval` in libs/page/display.blood).
    if (t.tl > most / 2.0 + 0.5 && fabs(t.tl * 2.0 - MAX(r.size.width, r.size.height)) < 0.5 && t.tl == t.tr && t.tr == t.br && t.br == t.bl) {
        CGContextAddEllipseInRect(to, r);
        return;
    }
    const CGFloat x0 = CGRectGetMinX(r), y0 = CGRectGetMinY(r), x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r);
    CGContextMoveToPoint(to, x0 + MIN(t.tl, most), y0);
    CGContextAddArcToPoint(to, x1, y0, x1, y1, MIN(t.tr, most));
    CGContextAddArcToPoint(to, x1, y1, x0, y1, MIN(t.br, most));
    CGContextAddArcToPoint(to, x0, y1, x0, y0, MIN(t.bl, most));
    CGContextAddArcToPoint(to, x0, y0, x1, y0, MIN(t.tl, most));
    CGContextClosePath(to);
}

static void set_ink(CGContextRef to, uint32_t c, BOOL line) {
    const CGFloat r = ((c >> 16) & 255) / 255.0, g = ((c >> 8) & 255) / 255.0, b = (c & 255) / 255.0, a = (c >> 24) / 255.0;
    if (line) CGContextSetRGBStrokeColor(to, r, g, b, a);
    else CGContextSetRGBFillColor(to, r, g, b, a);
}

static BOOL shows(Pen p) {
    return p.width > 0.0 && (p.ink >> 24) != 0;
}

// The gap that leaves a whole dash at both ends of `along` and is nearest to `gap`.
static CGFloat fitted(CGFloat along, CGFloat dash, CGFloat gap) {
    const CGFloat count = floor((along + gap) / (dash + gap));
    if (count < 2.0) return along;
    const CGFloat less = (along - count * dash) / (count - 1.0);
    const CGFloat more = (along - (count + 1.0) * dash) / count;
    return more <= 0.0 || fabs(less - gap) < fabs(more - gap) ? less : more;
}

// Strokes the path that is open in `to`, `along` long, in the dashes of `p`.
static void stroke_dashes(CGContextRef to, Pen p, CGFloat along, BOOL closed) {
    CGFloat dash = p.kind == kDotted ? p.width : p.width >= 3.0 ? p.width * 2.0 : p.width * 3.0;
    CGFloat gap = p.kind == kDotted ? p.width : p.width >= 3.0 ? p.width : p.width * 2.0;
    if (closed) gap = MAX(along / MAX(1.0, round(along / (dash + gap))) - dash, 0.0);
    else gap = fitted(along, dash, gap);
    CGContextSetLineWidth(to, p.width);
    set_ink(to, p.ink, YES);
    if (p.kind == kDotted && p.width > 3.0) {
        // Dots: dashes of no length with round ends, the first half a dot in.
        const CGFloat dots[2] = { 0.0, dash + gap };
        CGContextSetLineCap(to, kCGLineCapRound);
        CGContextSetLineDash(to, closed ? 0.0 : dash + gap - p.width / 2.0, dots, 2);
    } else {
        const CGFloat dashes[2] = { dash, gap };
        CGContextSetLineCap(to, kCGLineCapButt);
        CGContextSetLineDash(to, 0.0, dashes, 2);
    }
    CGContextStrokePath(to);
}

static void draw_border(CGContextRef to, const Item *it) {
    const Pen *p = it->pens;
    const CGRect r = it->at;
    const Turns t = it->turns;
    const CGFloat up = p[0].width, right = p[1].width, down = p[2].width, left = p[3].width;
    const CGRect hole = CGRectMake(r.origin.x + left, r.origin.y + up,
        MAX(r.size.width - left - right, 0.0), MAX(r.size.height - up - down, 0.0));
    const Turns inner = { MAX(t.tl - MAX(up, left), 0.0), MAX(t.tr - MAX(up, right), 0.0),
                          MAX(t.br - MAX(down, right), 0.0), MAX(t.bl - MAX(down, left), 0.0) };
    const BOOL turned = t.tl > 0.0 || t.tr > 0.0 || t.br > 0.0 || t.bl > 0.0;
    BOOL one = YES, same = YES;
    const Pen *any = NULL;
    for (int i = 0; i < 4; i++) {
        if (p[i].width <= 0.0) { same = NO; continue; }
        if (!any) any = &p[i];
        else if (any->ink != p[i].ink) one = same = NO;
        if (any->width != p[i].width || any->kind != p[i].kind) same = NO;
        if (p[i].kind != kSolid) one = NO;
    }
    if (!any) return;
    if (one) {
        if (!shows(*any)) return;
        CGContextBeginPath(to);
        add_box(to, r, t);
        if (hole.size.width > 0.0 && hole.size.height > 0.0) add_box(to, hole, inner);
        set_ink(to, any->ink, NO);
        CGContextEOFillPath(to);
        return;
    }
    const CGFloat half = any->width / 2.0;
    const Turns middle = { MAX(t.tl - half, 0.0), MAX(t.tr - half, 0.0), MAX(t.br - half, 0.0), MAX(t.bl - half, 0.0) };
    if (same && turned) {
        // Dashes all round go round once.
        if (!shows(*any)) return;
        CGFloat along = 2.0 * (r.size.width + r.size.height - 4.0 * half);
        along -= (2.0 - M_PI_2) * (middle.tl + middle.tr + middle.br + middle.bl);
        CGContextSaveGState(to);
        CGContextBeginPath(to);
        add_box(to, CGRectInset(r, half, half), middle);
        stroke_dashes(to, *any, along, YES);
        CGContextRestoreGState(to);
        return;
    }
    // Each side by itself, up to the slant that runs through the corners it ends in.
    const CGFloat x0 = CGRectGetMinX(r), y0 = CGRectGetMinY(r), x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r);
    const CGPoint corner[4] = { { x0, y0 }, { x1, y0 }, { x1, y1 }, { x0, y1 } };
    const CGPoint lean[4] = { { left, up }, { -right, up }, { -right, -down }, { left, -down } };
    const CGFloat turn[4] = { t.tl, t.tr, t.br, t.bl };
    for (int i = 0; i < 4; i++) {
        if (!shows(p[i])) continue;
        const int j = (i + 1) % 4;
        const BOOL level = i % 2 == 0;
        const CGFloat deep = MAX(MAX(turn[i], turn[j]), p[i].width) / p[i].width;
        CGPoint a = CGPointMake(corner[i].x + lean[i].x * deep, corner[i].y + lean[i].y * deep);
        CGPoint b = CGPointMake(corner[j].x + lean[j].x * deep, corner[j].y + lean[j].y * deep);
        // Slants that would cross meet instead.
        const CGFloat way = level ? (b.x - a.x) * (corner[j].x - corner[i].x) : (b.y - a.y) * (corner[j].y - corner[i].y);
        if (way < 0.0) {
            const CGPoint mid = CGPointMake((a.x + b.x) / 2.0, (a.y + b.y) / 2.0);
            a = b = mid;
        }
        CGContextSaveGState(to);
        CGContextBeginPath(to);
        CGContextMoveToPoint(to, corner[i].x, corner[i].y);
        CGContextAddLineToPoint(to, corner[j].x, corner[j].y);
        CGContextAddLineToPoint(to, b.x, b.y);
        CGContextAddLineToPoint(to, a.x, a.y);
        CGContextClosePath(to);
        CGContextClip(to);
        CGContextBeginPath(to);
        if (p[i].kind == kSolid) {
            add_box(to, r, t);
            if (hole.size.width > 0.0 && hole.size.height > 0.0) add_box(to, hole, inner);
            set_ink(to, p[i].ink, NO);
            CGContextEOFillPath(to);
        } else {
            const CGFloat in = p[i].width / 2.0;
            if (level) {
                const CGFloat y = i == 0 ? y0 + in : y1 - in;
                CGContextMoveToPoint(to, x0, y);
                CGContextAddLineToPoint(to, x1, y);
            } else {
                const CGFloat x = i == 1 ? x1 - in : x0 + in;
                CGContextMoveToPoint(to, x, y0);
                CGContextAddLineToPoint(to, x, y1);
            }
            stroke_dashes(to, p[i], level ? r.size.width : r.size.height, NO);
        }
        CGContextRestoreGState(to);
    }
}

static void draw_blend(CGContextRef to, const Item *it) {
    if (!it->count || it->count > 4096) return;
    const CGFloat w = it->at.size.width, h = it->at.size.height;
    if (w <= 0.0 || h <= 0.0) return;
    CGFloat *parts = malloc(it->count * 5 * sizeof(CGFloat));
    if (!parts) return;
    CGFloat *places = parts + it->count * 4;
    List l = { .bytes = it->more, .length = (uint64_t)it->count * 8 };
    for (uint32_t i = 0; i < it->count; i++) {
        const CGFloat place = take_side(&l);
        places[i] = place < 1.0 ? place : 1.0;
        const uint32_t c = take_u32(&l);
        parts[i * 4] = ((c >> 16) & 255) / 255.0;
        parts[i * 4 + 1] = ((c >> 8) & 255) / 255.0;
        parts[i * 4 + 2] = (c & 255) / 255.0;
        parts[i * 4 + 3] = (c >> 24) / 255.0;
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGGradientRef blend = space ? CGGradientCreateWithColorComponents(space, parts, places, it->count) : NULL;
    if (blend) {
        const CGGradientDrawingOptions on = kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation;
        CGContextSaveGState(to);
        CGContextBeginPath(to);
        add_box(to, it->at, it->turns);
        CGContextClip(to);
        CGContextTranslateCTM(to, CGRectGetMidX(it->at), CGRectGetMidY(it->at));
        if (it->round) {
            // From the middle to the farthest corner.
            CGContextScaleCTM(to, w * M_SQRT1_2, h * M_SQRT1_2);
            CGContextDrawRadialGradient(to, blend, CGPointZero, 0.0, CGPointZero, 1.0, on);
        } else {
            const CGFloat turn = it->angle * M_PI / 180.0;
            const CGFloat x = sin(turn), y = -cos(turn);
            const CGFloat half = (fabs(w * x) + fabs(h * y)) / 2.0;
            CGContextDrawLinearGradient(to, blend, CGPointMake(-x * half, -y * half), CGPointMake(x * half, y * half), on);
        }
        CGContextRestoreGState(to);
        CGGradientRelease(blend);
    }
    if (space) CGColorSpaceRelease(space);
    free(parts);
}

static void draw_picture(CGContextRef to, const Item *it, CGImageRef image) {
    const CGRect copy = it->copy;
    if (!image || copy.size.width <= 0.0 || copy.size.height <= 0.0) return;
    CGContextSaveGState(to);
    CGContextBeginPath(to);
    add_box(to, it->at, it->turns);
    CGContextClip(to);
    CGContextSetAlpha(to, MIN(MAX(it->opacity, 0.0), 1.0));
    CGContextSetInterpolationQuality(to, kCGInterpolationHigh);
    // One way only: a band as wide or as tall as one copy.
    if ((it->repeats & (kAcross | kDown)) == kAcross) CGContextClipToRect(to, CGRectMake(it->at.origin.x, copy.origin.y, it->at.size.width, copy.size.height));
    if ((it->repeats & (kAcross | kDown)) == kDown) CGContextClipToRect(to, CGRectMake(copy.origin.x, it->at.origin.y, copy.size.width, it->at.size.height));
    // Images stand on their own foot, the page hangs from its top.
    CGContextTranslateCTM(to, copy.origin.x, CGRectGetMaxY(copy));
    CGContextScaleCTM(to, 1.0, -1.0);
    const CGRect here = CGRectMake(0.0, 0.0, copy.size.width, copy.size.height);
    if (it->repeats & (kAcross | kDown)) CGContextDrawTiledImage(to, here, image);
    else CGContextDrawImage(to, here, image);
    CGContextRestoreGState(to);
}

// The font a face of the window is: the same names and weights as the toolkit looks them up by
// (pkg/ui/mac/metal_mac.m), so that words are as wide as they were measured.
static NSFont *font_of(const Face *f, CGFloat size) {
    static const CGFloat weights[] = { 0.0, 0.23, 0.30, 0.40, 0.0, -0.40 };
    const CGFloat weight = weights[f->weight < 6 ? f->weight : 0];
    if (f->name) {
        NSString *name = (__bridge NSString *)f->name;
        NSFontDescriptor *family = [NSFontDescriptor fontDescriptorWithFontAttributes:@{
            NSFontFamilyAttribute: name, NSFontTraitsAttribute: @{ NSFontWeightTrait: @(weight) } }];
        NSFontDescriptor *found = [family matchingFontDescriptorWithMandatoryKeys:[NSSet setWithObject:NSFontFamilyAttribute]];
        if (!found) {
            NSFontDescriptor *face = [NSFontDescriptor fontDescriptorWithFontAttributes:@{ NSFontNameAttribute: name }];
            found = [face matchingFontDescriptorWithMandatoryKeys:[NSSet setWithObject:NSFontNameAttribute]];
        }
        NSFont *font = found ? [NSFont fontWithDescriptor:found size:size] : nil;
        if (font) return font;
    }
    return [NSFont systemFontOfSize:size weight:weight];
}

// ---- A page ----

@interface CryptPrintSheet : NSObject
@end

@implementation CryptPrintSheet {
    @public
    NSData *_bytes;
    CGFloat _width, _height;
    uint64_t _list;
    Loaded *_pictures;
    uint32_t _pictureCount;
    Face _faces[256];
    NSMutableDictionary<NSNumber *, NSFont *> *_fonts;
    // By where they start: what a sheet may not end in, and all that is painted but text.
    // By where they end: the borders that close a box.
    NSMutableData *_walls;
    NSMutableData *_paint;
    NSMutableData *_feet;
}

static int by_from(const void *a, const void *b) {
    const Wall *x = a, *y = b;
    return x->from < y->from ? -1 : x->from > y->from;
}

static int by_top(const void *a, const void *b) {
    const Paint *x = a, *y = b;
    return x->top < y->top ? -1 : x->top > y->top;
}

static int by_value(const void *a, const void *b) {
    const CGFloat x = *(const CGFloat *)a, y = *(const CGFloat *)b;
    return x < y ? -1 : x > y;
}

- (List)list {
    return (List){ .bytes = _bytes.bytes, .length = _bytes.length, .at = _list, .bad = NO };
}

// Reads a page and every item of its list. Nil for anything that is not exactly one.
- (instancetype)initWithBytes:(const uint8_t *)bytes length:(uint64_t)length {
    self = [super init];
    if (!self) return nil;
    _bytes = [NSData dataWithBytes:bytes length:length];
    _fonts = [NSMutableDictionary dictionary];
    _walls = [NSMutableData data];
    _paint = [NSMutableData data];
    _feet = [NSMutableData data];
    List l = { .bytes = _bytes.bytes, .length = length, .at = 0, .bad = NO };
    _width = take_px(&l);
    _height = take_px(&l);
    const uint32_t count = take_u32(&l);
    // Each picture takes eight bytes at least.
    if (l.bad || _width < 1.0 || _height < 0.0 || count > length / 8) return nil;
    _pictures = calloc(MAX(count, 1u), sizeof(Loaded));
    if (!_pictures) return nil;
    _pictureCount = count;
    for (uint32_t i = 0; i < count; i++) {
        _pictures[i].kind = take_u32(&l);
        _pictures[i].length = take_u32(&l);
        _pictures[i].bytes = take(&l, _pictures[i].length);
    }
    _list = l.at;
    CGRect cut = CGRectInfinite;
    Item it;
    while (take_item(&l, &it)) {
        if (it.op == kClip) {
            cut = CGRectInfinite;
            List inner = { .bytes = it.more, .length = (uint64_t)it.count * 32 };
            for (uint32_t i = 0; i < it.count; i++) {
                cut = CGRectIntersection(cut, take_rect(&inner));
                (void)take_turns(&inner);
            }
            if (inner.bad) return nil;
        } else if (it.op == kFace) {
            Face *f = &_faces[it.face];
            if (f->known) return nil;
            f->known = YES;
            f->weight = it.weight;
            if (it.count) {
                f->name = CFStringCreateWithBytes(NULL, it.more, it.count, kCFStringEncodingUTF8, false);
                if (!f->name) return nil;
            }
        } else {
            [self meet:&it cut:cut];
        }
    }
    if (l.bad || l.at != l.length) return nil;
    qsort(_walls.mutableBytes, _walls.length / sizeof(Wall), sizeof(Wall), by_from);
    qsort(_paint.mutableBytes, _paint.length / sizeof(Paint), sizeof(Paint), by_top);
    qsort(_feet.mutableBytes, _feet.length / sizeof(CGFloat), sizeof(CGFloat), by_value);
    return self;
}

- (void)dealloc {
    for (uint32_t i = 0; i < _pictureCount; i++) if (_pictures[i].image) CGImageRelease(_pictures[i].image);
    free(_pictures);
    for (int i = 0; i < 256; i++) if (_faces[i].name) CFRelease(_faces[i].name);
}

// Notes what an item means for where a sheet ends.
- (void)meet:(const Item *)it cut:(CGRect)cut {
    if (it->op == kPicture && it->picture < _pictureCount) {
        Loaded *p = &_pictures[it->picture];
        p->side = MAX(p->side, MAX(it->copy.size.width, it->copy.size.height) * kSharp);
    }
    const CGRect seen = CGRectIntersection(it->at, cut);
    if (CGRectIsNull(seen) || seen.size.height <= 0.0) return;
    const CGFloat top = CGRectGetMinY(seen), bottom = CGRectGetMaxY(seen);
    Wall wall = { .top = top, .bottom = bottom, .from = top, .to = bottom, .last = top, .text = it->op == kText };
    if (it->op == kText) {
        wall.from = top + seen.size.height * 0.15;
        wall.to = bottom - seen.size.height * 0.15;
        wall.last = bottom;
        wall.ends = it->head ? kHeading : kPlain;
        [_walls appendBytes:&wall length:sizeof wall];
        return;
    }
    if (it->op == kPicture) {
        wall.last = bottom;
        wall.ends = kImage;
    }
    wall.behind = it->op == kPicture && (it->repeats & kBehind);
    if (it->op == kPicture || seen.size.height <= kWhole) [_walls appendBytes:&wall length:sizeof wall];
    const Paint paint = { .top = top, .bottom = bottom, .picture = it->op == kPicture };
    [_paint appendBytes:&paint length:sizeof paint];
    if (it->op == kBorder && shows(it->pens[2])) [_feet appendBytes:&bottom length:sizeof bottom];
}

// Cuts the stretch from `from` to `to` between its lines, a `Part` for each. With `words` only lines of text
// keep a part whole, for a stretch that would not go on one sheet with its pictures and boxes. What is
// taller than `room` keeps nothing whole, nor does a picture behind a box that would leave most of a
// sheet empty.
- (void)split:(CGFloat)from to:(CGFloat)to room:(CGFloat)room words:(BOOL)words into:(NSMutableData *)out {
    const Wall *walls = _walls.bytes;
    const NSUInteger count = _walls.length / sizeof(Wall);
    const Paint *boxes = _paint.bytes;
    const NSUInteger boxCount = _paint.length / sizeof(Paint);
    const CGFloat *feet = _feet.bytes;
    const NSUInteger footCount = _feet.length / sizeof(CGFloat);
    NSUInteger box = 0, foot = 0;
    CGFloat start = from;
    BOOL open = NO;
    Wall now = { 0 };
    for (NSUInteger i = 0; i <= count; i++) {
        Wall w = { 0 };
        if (i < count) {
            w = walls[i];
            if (w.from < from - 0.01 || w.from >= to) continue;
            if (!w.text && (words || w.bottom - w.top > (w.behind ? room * 0.6 : room))) continue;
            if (!open) {
                now = w;
                open = YES;
                continue;
            }
            // A line of a table goes with what it is the edge of.
            const BOOL edge = now.bottom - now.top <= kEdge && w.from - now.to < kEdge;
            if (w.from < now.to - 0.5 || edge) {
                if (w.last >= now.last - 0.5) now.ends = w.ends;
                now.last = MAX(now.last, w.last);
                now.top = MIN(now.top, w.top);
                now.bottom = MAX(now.bottom, w.bottom);
                now.to = MAX(now.to, w.to);
                continue;
            }
        } else if (!open) {
            break;
        }
        // Between two lines whose font boxes overlap the cut runs through the middle of what they share.
        CGFloat cut = to;
        if (i < count) {
            cut = now.bottom <= w.top ? w.top : MIN(MAX((now.bottom + w.top) / 2.0, now.to), w.from);
            // A box that starts between the two goes with what is in it.
            const CGFloat high = MIN(now.bottom, cut) - 0.5;
            while (box < boxCount && boxes[box].top < high) box++;
            for (NSUInteger k = box; k < boxCount && boxes[k].top < cut; k++) {
                if (boxes[k].bottom > w.from) {
                    cut = MAX(boxes[k].top, now.to);
                    break;
                }
            }
        }
        // And the border that closes one stays with it.
        CGFloat ink = MIN(now.bottom, cut);
        while (foot < footCount && feet[foot] < ink) foot++;
        for (NSUInteger k = foot; k < footCount && feet[k] <= cut + 0.01; k++) ink = MIN(feet[k], cut);
        const Part part = { start, ink, now.ends };
        [out appendBytes:&part length:sizeof part];
        start = cut;
        now = w;
    }
    if (start == from && !open) {
        const Part part = { from, to, kPlain };
        [out appendBytes:&part length:sizeof part];
    }
}

- (NSData *)bandsForRoom:(CGFloat)room {
    NSMutableData *whole = [NSMutableData data];
    [self split:0.0 to:_height room:room words:NO into:whole];
    NSMutableData *out = [NSMutableData dataWithCapacity:whole.length];
    const Part *parts = whole.bytes;
    for (NSUInteger i = 0; i < whole.length / sizeof(Part); i++) {
        if (parts[i].bottom - parts[i].top <= room) [out appendBytes:&parts[i] length:sizeof(Part)];
        else [self split:parts[i].top to:parts[i].bottom room:room words:YES into:out];
    }
    Part *all = out.mutableBytes;
    const NSUInteger count = out.length / sizeof(Part);
    // Large type nearer to the picture over it than to what is under it is that picture's: a price, a name.
    for (NSUInteger i = 1; i + 1 < count; i++) {
        if (all[i].ends == kHeading && all[i - 1].ends == kImage && all[i].top - all[i - 1].bottom < all[i + 1].top - all[i].bottom) all[i].ends = kPlain;
    }
    // A heading is short. More lines of it than this are a message in large type.
    for (NSUInteger i = 0; i < count; i++) {
        NSUInteger end = i;
        while (end < count && all[end].ends == kHeading) end++;
        for (NSUInteger k = i; end - i > kHeadingLines && k < end; k++) all[k].ends = kPlain;
        i = end;
    }
    return out;
}

// Whether nothing is lost when what stands from `from` to `to` is not printed: no picture reaches into it and
// nothing starts in it, so it is empty or one ground.
- (BOOL)plain:(CGFloat)from to:(CGFloat)to {
    const Paint *paint = _paint.bytes;
    const NSUInteger count = _paint.length / sizeof(Paint);
    for (NSUInteger i = 0; i < count && paint[i].top < to - 0.5; i++) {
        if (paint[i].picture ? paint[i].bottom > from + 0.5 : paint[i].top > from + 0.5) return NO;
    }
    return YES;
}

- (NSFont *)font:(uint8_t)face size:(CGFloat)size {
    NSNumber *key = @(((uint64_t)face << 32) | (uint64_t)lround(size * 1024.0));
    NSFont *font = _fonts[key];
    if (!font) {
        font = font_of(&_faces[face], size);
        _fonts[key] = font;
    }
    return font;
}

- (void)drawText:(const Item *)it in:(CGContextRef)to scale:(CGFloat)scale {
    NSString *words = [[NSString alloc] initWithBytes:it->more length:it->count encoding:NSUTF8StringEncoding];
    if (!words.length || it->size <= 0.0) return;
    // The system's face is drawn, and was measured, for the size it has on paper; what is under 6
    // points as if it were 16, in sixteenths of a point (`fnt_asked` in libs/page/fonts.blood).
    const CGFloat meant = it->size * scale;
    const CGFloat size = meant < 6.0 ? 16.0 : floor(meant * 16.0 + 0.5) / 16.0;
    const CGFloat shrunk = it->size / size;
    NSMutableDictionary<NSString *, id> *look = [NSMutableDictionary dictionaryWithCapacity:4];
    look[(__bridge NSString *)kCTFontAttributeName] = [self font:it->face size:size];
    look[(__bridge NSString *)kCTForegroundColorFromContextAttributeName] = @YES;
    if (it->spacing != 0.0) {
        look[(__bridge NSString *)kCTKernAttributeName] = @(it->spacing / shrunk);
        look[(__bridge NSString *)kCTLigatureAttributeName] = @0;
    }
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:words attributes:look];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    if (!line) return;
    if (it->width > 0.0) {
        // Words that were set apart (a justified line, word-spacing) stand where they were laid out.
        const CGFloat left = it->width / shrunk - CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        NSUInteger spaces = 0;
        for (NSUInteger i = 0; i < words.length; i++) if ([words characterAtIndex:i] == ' ') spaces++;
        if (spaces && fabs(left) > 0.05) {
            const CGFloat each = it->spacing / shrunk + left / spaces;
            for (NSUInteger i = 0; i < words.length; i++) {
                if ([words characterAtIndex:i] == ' ') [text addAttribute:(__bridge NSString *)kCTKernAttributeName value:@(each) range:NSMakeRange(i, 1)];
            }
            CFRelease(line);
            line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
            if (!line) return;
        }
    }
    CGContextSaveGState(to);
    set_ink(to, it->ink, NO);
    CGContextTranslateCTM(to, it->at.origin.x, it->base);
    CGContextScaleCTM(to, shrunk, -shrunk);
    CGContextSetTextMatrix(to, CGAffineTransformIdentity);
    CGContextSetTextPosition(to, 0.0, 0.0);
    CTLineDraw(line, to);
    CGContextRestoreGState(to);
    CFRelease(line);
}

// Draws what of the page meets `rect`. `to` is flipped, with the page's top left at its origin, and one of
// the page's pixels is `scale` points of the paper.
- (void)drawIn:(CGContextRef)to rect:(CGRect)rect scale:(CGFloat)scale {
    List l = [self list];
    Item it;
    CGContextSaveGState(to);
    BOOL clipped = NO;
    while (take_item(&l, &it)) {
        if (it.op == kFace) continue;
        if (it.op == kClip) {
            if (clipped) CGContextRestoreGState(to);
            clipped = it.count > 0;
            if (!clipped) continue;
            CGContextSaveGState(to);
            List inner = { .bytes = it.more, .length = (uint64_t)it.count * 32 };
            for (uint32_t i = 0; i < it.count; i++) {
                const CGRect r = take_rect(&inner);
                const Turns t = take_turns(&inner);
                CGContextBeginPath(to);
                add_box(to, r, t);
                CGContextClip(to);
            }
            continue;
        }
        // What only touches the edge would leave a hairline of itself there.
        if (CGRectGetMaxY(it.at) <= CGRectGetMinY(rect) + 0.5 || CGRectGetMinY(it.at) >= CGRectGetMaxY(rect) - 0.5) continue;
        switch (it.op) {
            case kFill:
                CGContextBeginPath(to);
                add_box(to, it.at, it.turns);
                set_ink(to, it.ink, NO);
                CGContextFillPath(to);
                break;
            case kBorder: draw_border(to, &it); break;
            case kBlend: draw_blend(to, &it); break;
            case kPicture: {
                if (it.picture == kMissing) {
                    CGContextBeginPath(to);
                    add_box(to, it.at, it.turns);
                    set_ink(to, kFaint, NO);
                    CGContextFillPath(to);
                }
                if (it.picture >= _pictureCount) break;
                Loaded *p = &_pictures[it.picture];
                if (!p->tried) {
                    p->tried = YES;
                    p->image = blood_crypt_picture_frame(p->kind, p->bytes, p->length, (uint64_t)MIN(MAX(ceil(p->side), 1.0), 4096.0));
                }
                draw_picture(to, &it, p->image);
                break;
            }
            case kText: @autoreleasepool { [self drawText:&it in:to scale:scale]; } break;
        }
    }
    if (clipped) CGContextRestoreGState(to);
    CGContextRestoreGState(to);
}
@end

// ---- For printing.m ----

// The page in `bytes`, or nil when they are not one.
id crypt_page_read(const uint8_t *bytes, uint64_t length) {
    return [[CryptPrintSheet alloc] initWithBytes:bytes length:length];
}

CGSize crypt_page_size(id page) {
    CryptPrintSheet *sheet = page;
    return CGSizeMake(sheet->_width, sheet->_height);
}

// Where a sheet of paper with `room` for the page may end: three CGFloats for each of its parts from its top to
// its foot (`Part`). No line of text is cut between two parts, and no picture, button or row of a table that a
// sheet has room for.
NSData *crypt_page_bands(id page, CGFloat room) {
    return [(CryptPrintSheet *)page bandsForRoom:room];
}

// Whether a sheet may end at `from` and the next one start at `to` with nothing lost between them.
BOOL crypt_page_plain(id page, CGFloat from, CGFloat to) {
    return [(CryptPrintSheet *)page plain:from to:to];
}

void crypt_page_draw(id page, CGContextRef to, CGRect rect, CGFloat scale) {
    [(CryptPrintSheet *)page drawIn:to rect:rect scale:scale];
}
