// Print…: the conversation being read, on paper. Blood hands over a plan
// (client/printing_wire.blood): paragraphs of text runs with their type, ink and
// spacing, and messages that are pages, laid out as wide as the paper has room. So
// Blood is asked for it (`PrintRelay`) once the paper is known, and again when the
// panel changes that width. This file lays the plan out with the system's own text
// layout, breaks it into pages and draws them in a view made for the job;
// printing_page.m draws a message's page. The plan's words are only ever drawn:
// nothing here reads a file, loads a picture, follows an address or writes anything.
//
// blood_crypt_print shows the system's print panel, and only over a real window the
// person is in. blood_crypt_print_pages lays the same pages out for a stated paper
// and says where they break, with no print job at all: a capture's stand-in for
// the panel, and the way to check a printout without printing it.

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

// The window behind a host handle; NULL for an offscreen host (pkg/ui).
extern void *blood_mac_nswindow(uint64_t host);

// A message's page (printing_page.m).
extern id crypt_page_read(const uint8_t *bytes, uint64_t length);
extern CGSize crypt_page_size(id page);
extern NSData *crypt_page_bands(id page, CGFloat room);
extern BOOL crypt_page_plain(id page, CGFloat from, CGFloat to);
extern void crypt_page_draw(id page, CGContextRef to, CGRect rect, CGFloat scale);

// Blood's answer to "the plan for a column `width` points wide": it hands the plan to
// blood_crypt_print_take before it returns; 0 when there is none.
typedef uint64_t (*PrintRelay)(uint64_t context, uint64_t width);

enum { kText = 0, kRule = 1, kCell = 2, kPage = 3 };
enum { kKeep = 1, kOneLine = 2, kJoin = 4 };
enum { kItalic = 1, kUnder = 2, kStrike = 4, kRaised = 8, kLowered = 16 };
enum { kPlanBytes = 67108864, kPlanParagraphs = 100000, kPlanTitle = 1024, kPlanPages = 20000 };

// The least margins of a page: 18 mm above and below, 16 mm beside.
static const CGFloat kMarginX = 16.0 * 72.0 / 25.4;
static const CGFloat kMarginY = 18.0 * 72.0 / 25.4;
static const CGFloat kHairline = 0.5;
static const CGFloat kBarWidth = 1.5;
static const CGFloat kBandRadius = 4.0;
static const CGFloat kCellX = 5.0;
static const CGFloat kCellY = 3.0;

typedef struct {
    uint8_t kind, flags, quote;
    uint32_t fill;
    // `skip`: the height of the empty line it opens with, under a table; 0 for any other.
    CGFloat indent, tail, skip, after, pad;
    // A page: 1 + its place in `_sheets`; 0 for any other.
    NSUInteger sheet;
    // Its characters in the text, the line end that closes it included.
    NSUInteger start, length;
} PrintParagraph;

typedef struct {
    CGFloat top, bottom;
    NSUInteger paragraph;
} PrintLine;

// Lines that stand beside one another (a table's row) go to a page together.
typedef struct {
    CGFloat top, ink;
    NSUInteger line;
    BOOL held;
} PrintBand;

typedef struct {
    CGFloat top, height;
    NSUInteger paragraph, line;
} PrintPage;

// What is drawn under the words: a band, a quotation's bar, a rule.
typedef struct {
    NSRect rect;
    uint32_t rgb;
    uint8_t round;
} PrintMark;

typedef struct {
    const uint8_t *bytes;
    uint64_t length, at;
    BOOL bad;
} PlanReader;

static const uint8_t *plan_take(PlanReader *r, uint64_t count) {
    if (r->bad || r->length - r->at < count) {
        r->bad = YES;
        return NULL;
    }
    const uint8_t *at = r->bytes + r->at;
    r->at += count;
    return at;
}

static uint8_t plan_u8(PlanReader *r) {
    const uint8_t *b = plan_take(r, 1);
    return b ? b[0] : 0;
}

static uint16_t plan_u16(PlanReader *r) {
    const uint8_t *b = plan_take(r, 2);
    return b ? (uint16_t)(b[0] | (b[1] << 8)) : 0;
}

static uint32_t plan_u32(PlanReader *r) {
    const uint8_t *b = plan_take(r, 4);
    return b ? (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24) : 0;
}

static CGFloat plan_points(PlanReader *r) {
    return plan_u16(r) / 4.0;
}

static NSColor *plan_color(uint32_t rgb) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255) / 255.0 green:((rgb >> 8) & 255) / 255.0
                                blue:(rgb & 255) / 255.0 alpha:1.0];
}

// A run's words as the layout may hold them. A line end inside a run breaks the
// line and stays in its paragraph; a character that would end a page, a container
// or the text is left out, so no message can cut a printout short.
static NSString *plan_text(const uint8_t *bytes, NSUInteger length) {
    if (!length) return @"";
    NSString *raw = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (!raw) return nil;
    NSUInteger count = raw.length;
    if (!count) return @"";
    unichar *units = malloc(count * sizeof(unichar));
    if (!units) return nil;
    [raw getCharacters:units range:NSMakeRange(0, count)];
    NSUInteger kept = 0;
    for (NSUInteger i = 0; i < count; i++) {
        unichar c = units[i];
        if (c == '\r') {
            if (i + 1 < count && units[i + 1] == '\n') continue;
            c = 0x2028;
        } else if (c == '\n' || c == 0x000B || c == 0x000C || c == 0x0085 || c == 0x2029) {
            c = 0x2028;
        } else if ((c < 0x20 && c != '\t') || c == 0x7F || c == 0xFFFC || c == 0xFFFE || c == 0xFFFF) {
            continue;
        }
        units[kept++] = c;
    }
    return [[NSString alloc] initWithCharactersNoCopy:units length:kept freeWhenDone:YES];
}

static NSFont *plan_font(NSMutableDictionary<NSNumber *, NSFont *> *fonts, uint8_t face, CGFloat size, BOOL italic) {
    NSNumber *key = @(((uint64_t)face << 24) | ((uint64_t)lround(size * 4.0) << 1) | (italic ? 1u : 0u));
    NSFont *font = fonts[key];
    if (font) return font;
    NSFontWeight weight = NSFontWeightRegular;
    if (face == 1) weight = NSFontWeightMedium;
    else if (face == 2) weight = NSFontWeightSemibold;
    else if (face == 3 || face == 5) weight = NSFontWeightBold;
    font = face >= 4 ? [NSFont monospacedSystemFontOfSize:size weight:weight] : [NSFont systemFontOfSize:size weight:weight];
    if (italic) {
        NSFontDescriptor *upright = font.fontDescriptor;
        NSFontDescriptor *slanted = [upright fontDescriptorWithSymbolicTraits:upright.symbolicTraits | NSFontDescriptorTraitItalic];
        font = [NSFont fontWithDescriptor:slanted size:size] ?: font;
    }
    fonts[key] = font;
    return font;
}

static void plan_store(uint8_t *out, CGFloat value) {
    uint32_t v = value <= 0 ? 0 : value >= 1.0e9 ? UINT32_MAX : (uint32_t)llround(value);
    out[0] = (uint8_t)v;
    out[1] = (uint8_t)(v >> 8);
    out[2] = (uint8_t)(v >> 16);
    out[3] = (uint8_t)(v >> 24);
}

// A plan, laid out. One text storage holds every paragraph; one tall container is
// its only column, and the pages are cut from that column between lines.
@interface CryptPrintPages : NSObject
@property(nonatomic, readonly) NSString *title;
@property(nonatomic, readonly) NSUInteger pageCount;
@property(nonatomic, readonly) NSSize size;
@property(nonatomic, readonly) CGFloat width;
- (instancetype)initWithPlan:(const uint8_t *)plan length:(uint64_t)length;
- (void)layoutWidth:(CGFloat)width pageHeight:(CGFloat)height;
- (PrintPage)page:(NSUInteger)index;
- (void)drawIn:(NSRect)rect;
@end

@implementation CryptPrintPages {
    NSTextStorage *_storage;
    NSLayoutManager *_layout;
    NSTextContainer *_container;
    NSData *_paragraphs;
    NSUInteger _count;
    NSData *_pages;
    NSData *_marks;
    // The messages' pages, and how high in the column each one starts.
    NSMutableArray *_sheets;
    NSMutableArray<NSNumber *> *_tops;
    CGFloat _bar;
    uint32_t _barColor;
    uint32_t _gridColor;
    CGFloat _width;
    CGFloat _pageHeight;
}

// Reads the plan, every length checked against what is left of it. Nil for
// anything that is not exactly a plan.
- (instancetype)initWithPlan:(const uint8_t *)plan length:(uint64_t)length {
    self = [super init];
    if (!self || !plan || length < 20 || length > kPlanBytes) return nil;
    PlanReader r = { .bytes = plan, .length = length, .at = 0, .bad = NO };
    const uint8_t *magic = plan_take(&r, 4);
    if (!magic || memcmp(magic, "CPL1", 4) != 0) return nil;
    uint32_t count = plan_u32(&r);
    _bar = plan_points(&r);
    uint16_t titleLength = plan_u16(&r);
    _barColor = plan_u32(&r) & 0xFFFFFF;
    _gridColor = plan_u32(&r) & 0xFFFFFF;
    const uint8_t *title = plan_take(&r, titleLength);
    if (r.bad || !count || count > kPlanParagraphs || titleLength > kPlanTitle) return nil;
    NSString *name = plan_text(title, titleLength);
    if (!name) return nil;
    _title = [name stringByReplacingOccurrencesOfString:@"\u2028" withString:@" "];

    NSMutableAttributedString *text = [NSMutableAttributedString new];
    NSMutableData *paragraphs = [NSMutableData dataWithLength:count * sizeof(PrintParagraph)];
    PrintParagraph *out = paragraphs.mutableBytes;
    NSMutableDictionary<NSNumber *, NSFont *> *fonts = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSTextTable *> *tables = [NSMutableDictionary dictionary];
    _sheets = [NSMutableArray array];
    _tops = [NSMutableArray array];
    // A cell's own spacing would only grow its row: the space under a table is an
    // empty line of exactly that height, opening the paragraph after it.
    CGFloat carried = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint8_t kind = plan_u8(&r);
        uint8_t align = plan_u8(&r);
        uint8_t flags = plan_u8(&r);
        uint8_t quote = plan_u8(&r);
        CGFloat indent = plan_points(&r);
        CGFloat hang = plan_points(&r);
        CGFloat tail = plan_points(&r);
        CGFloat after = plan_points(&r);
        CGFloat lead = plan_points(&r);
        uint16_t table = plan_u16(&r);
        uint16_t row = plan_u16(&r);
        uint8_t col = plan_u8(&r);
        uint8_t cols = plan_u8(&r);
        uint32_t fill = plan_u32(&r);
        uint16_t runs = plan_u16(&r);
        CGFloat pad = plan_points(&r);
        if (r.bad || kind > kPage || align > 2 || quote > 6) return nil;
        NSUInteger sheet = 0;
        if (kind == kPage) {
            uint32_t byteCount = plan_u32(&r);
            const uint8_t *bytes = plan_take(&r, byteCount);
            if (r.bad) return nil;
            id page = byteCount ? crypt_page_read(bytes, byteCount) : nil;
            if (byteCount && !page) return nil;
            if (page) {
                [_sheets addObject:page];
                [_tops addObject:@0];
                sheet = _sheets.count;
            } else {
                kind = kText;
            }
        }
        if (kind == kCell && (!table || !cols || col >= cols)) kind = kText;

        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.alignment = align == 1 ? NSTextAlignmentCenter : align == 2 ? NSTextAlignmentRight : NSTextAlignmentLeft;
        style.baseWritingDirection = NSWritingDirectionLeftToRight;
        style.lineBreakMode = (flags & kOneLine) ? NSLineBreakByTruncatingTail : NSLineBreakByWordWrapping;
        style.lineSpacing = lead;
        style.defaultTabInterval = 28.0;
        style.headIndent = indent;
        style.firstLineHeadIndent = MAX(0.0, indent - hang);
        style.tailIndent = tail > 0 ? -tail : 0;
        // A marker or a key stands in the hang; the words after its tab start on the paragraph's edge.
        style.tabStops = hang > 0 ? @[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:indent options:@{}]] : @[];
        NSUInteger start = text.length;
        CGFloat skip = 0;
        if (kind == kCell) {
            NSTextTable *grid = tables[@(table)];
            if (!grid) {
                grid = [NSTextTable new];
                grid.numberOfColumns = cols;
                grid.collapsesBorders = YES;
                grid.hidesEmptyCells = NO;
                tables[@(table)] = grid;
            }
            NSTextTableBlock *block = [[NSTextTableBlock alloc] initWithTable:grid startingRow:row rowSpan:1
                                                               startingColumn:col columnSpan:1];
            [block setWidth:kHairline type:NSTextBlockAbsoluteValueType forLayer:NSTextBlockBorder];
            [block setWidth:kCellX type:NSTextBlockAbsoluteValueType forLayer:NSTextBlockPadding edge:NSRectEdgeMinX];
            [block setWidth:kCellX type:NSTextBlockAbsoluteValueType forLayer:NSTextBlockPadding edge:NSRectEdgeMaxX];
            [block setWidth:kCellY type:NSTextBlockAbsoluteValueType forLayer:NSTextBlockPadding edge:NSRectEdgeMinY];
            [block setWidth:kCellY type:NSTextBlockAbsoluteValueType forLayer:NSTextBlockPadding edge:NSRectEdgeMaxY];
            [block setBorderColor:plan_color(_gridColor)];
            block.verticalAlignment = NSTextBlockTopAlignment;
            if (fill >> 24) block.backgroundColor = plan_color(fill);
            style.textBlocks = @[block];
            carried = after;
            after = 0;
        } else {
            style.paragraphSpacing = after;
            if (carried > 0) {
                NSMutableParagraphStyle *gap = [NSMutableParagraphStyle new];
                gap.minimumLineHeight = carried;
                gap.maximumLineHeight = carried;
                [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                                                                             attributes:@{NSFontAttributeName: plan_font(fonts, 0, 1.0, NO),
                                                                                          NSParagraphStyleAttributeName: gap}]];
                skip = carried;
                carried = 0;
            }
        }
        if (kind == kRule) {
            // A rule is a line of its own, a point high: its mark is drawn in it.
            style.lineSpacing = 0;
            style.minimumLineHeight = 1.0;
            style.maximumLineHeight = 1.0;
        }
        // So is a page, as high as it comes out in the column (`layoutWidth:`).
        if (kind == kPage) style.lineSpacing = 0;

        NSFont *last = nil;
        for (uint16_t k = 0; k < runs; k++) {
            uint8_t face = plan_u8(&r);
            uint8_t marks = plan_u8(&r);
            // MIN/MAX may evaluate their operands more than once. Read each
            // field exactly once or the following byte count points into text.
            CGFloat size = plan_points(&r);
            size = MIN(MAX(size, 4.0), 100.0);
            uint32_t color = plan_u32(&r);
            uint32_t ground = plan_u32(&r);
            uint32_t byteCount = plan_u32(&r);
            const uint8_t *bytes = plan_take(&r, byteCount);
            if (r.bad || face > 5) return nil;
            NSString *words = plan_text(bytes, byteCount);
            if (!words) return nil;
            if (!words.length || kind == kRule || kind == kPage) continue;
            NSFont *font = plan_font(fonts, face, size, (marks & kItalic) != 0);
            NSMutableDictionary<NSAttributedStringKey, id> *look = [NSMutableDictionary dictionaryWithCapacity:6];
            look[NSFontAttributeName] = font;
            look[NSForegroundColorAttributeName] = plan_color(color);
            look[NSParagraphStyleAttributeName] = style;
            if (marks & kUnder) look[NSUnderlineStyleAttributeName] = @(NSUnderlineStyleSingle);
            if (marks & kStrike) look[NSStrikethroughStyleAttributeName] = @(NSUnderlineStyleSingle);
            if (marks & kRaised) look[NSBaselineOffsetAttributeName] = @(size * 0.35);
            else if (marks & kLowered) look[NSBaselineOffsetAttributeName] = @(-size * 0.15);
            if (ground >> 24) look[NSBackgroundColorAttributeName] = plan_color(ground);
            [text appendAttributedString:[[NSAttributedString alloc] initWithString:words attributes:look]];
            last = font;
        }
        if (text.length > kPlanBytes) return nil;
        // The paragraph's end, in the type of its last words.
        NSFont *closing = last ?: plan_font(fonts, 0, kind == kRule || kind == kPage ? 1.0 : 10.5, NO);
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                                                                     attributes:@{NSFontAttributeName: closing, NSParagraphStyleAttributeName: style}]];
        out[i] = (PrintParagraph){ .kind = kind, .flags = flags, .quote = quote, .fill = fill, .indent = indent, .tail = tail,
                                   .skip = skip, .after = after, .pad = pad, .sheet = sheet, .start = start, .length = text.length - start };
    }
    // A plan ends with its last run: anything after it is not one.
    if (r.at != r.length) return nil;

    _paragraphs = paragraphs;
    _count = count;
    _storage = [[NSTextStorage alloc] initWithAttributedString:text];
    _layout = [NSLayoutManager new];
    _layout.allowsNonContiguousLayout = NO;
    _layout.backgroundLayoutEnabled = NO;
    _container = [[NSTextContainer alloc] initWithSize:NSMakeSize(468.0, 1.0e7)];
    _container.lineFragmentPadding = 0;
    _container.widthTracksTextView = NO;
    _container.heightTracksTextView = NO;
    [_layout addTextContainer:_container];
    [_storage addLayoutManager:_layout];
    return self;
}

- (NSUInteger)pageCount {
    return _pages.length / sizeof(PrintPage);
}

- (PrintPage)page:(NSUInteger)index {
    if (index >= self.pageCount) return (PrintPage){ .top = 0, .height = 0, .paragraph = 0, .line = 0 };
    return ((const PrintPage *)_pages.bytes)[index];
}

// How much smaller than its own pixels a message's page is set to fill the column.
- (CGFloat)scaleOf:(NSUInteger)sheet {
    return _width / crypt_page_size(_sheets[sheet - 1]).width;
}

// Sets the text `width` points wide and cuts it into pages at most `height` high.
// A page ends between lines, never through one. It does not end right under a
// paragraph that keeps what follows (a header's rows, a heading, a rule), and a
// paragraph of four lines or more leaves neither its first line nor its last
// alone. A message's page is cut where its own lines, pictures and boxes let it.
// Only a single line, row or picture taller than a page is cut through.
- (void)layoutWidth:(CGFloat)width pageHeight:(CGFloat)height {
    width = floor(MAX(width, 72.0));
    height = floor(MAX(height, 72.0));
    if (_pages && width == _width && height == _pageHeight) return;
    _width = width;
    _pageHeight = height;
    _container.size = NSMakeSize(width, 1.0e7);
    const PrintParagraph *paragraphs = _paragraphs.bytes;
    NSUInteger count = _count;
    for (NSUInteger p = 0; p < count; p++) {
        if (!paragraphs[p].sheet) continue;
        // The line that closes it, after the gap a table over it may have left.
        NSRange line = NSMakeRange(paragraphs[p].start + paragraphs[p].length - 1, 1);
        NSMutableParagraphStyle *style = [[_storage attribute:NSParagraphStyleAttributeName atIndex:line.location effectiveRange:NULL] mutableCopy];
        CGFloat tall = MAX(crypt_page_size(_sheets[paragraphs[p].sheet - 1]).height * [self scaleOf:paragraphs[p].sheet], 1.0);
        style.minimumLineHeight = tall;
        style.maximumLineHeight = tall;
        [_storage addAttribute:NSParagraphStyleAttributeName value:style range:line];
    }
    [_layout ensureLayoutForTextContainer:_container];

    NSLayoutManager *layout = _layout;
    NSMutableData *found = [NSMutableData data];
    __block NSUInteger owner = 0;
    [layout enumerateLineFragmentsForGlyphRange:NSMakeRange(0, layout.numberOfGlyphs)
                                     usingBlock:^(NSRect rect, NSRect usedRect, NSTextContainer *container, NSRange glyphs, BOOL *stop) {
        (void)usedRect;
        (void)container;
        (void)stop;
        NSUInteger character = [layout characterIndexForGlyphAtIndex:glyphs.location];
        while (owner + 1 < count && character >= paragraphs[owner].start + paragraphs[owner].length) owner++;
        PrintLine line = { .top = NSMinY(rect), .bottom = NSMaxY(rect), .paragraph = owner };
        [found appendBytes:&line length:sizeof line];
    }];
    const PrintLine *lines = found.bytes;
    NSUInteger lineCount = found.length / sizeof(PrintLine);

    // Each paragraph's lines: its first, and one past its last.
    NSMutableData *spans = [NSMutableData dataWithLength:count * 2 * sizeof(NSUInteger)];
    NSUInteger *span = spans.mutableBytes;
    for (NSUInteger p = 0; p < count; p++) span[2 * p] = NSNotFound;
    for (NSUInteger i = 0; i < lineCount; i++) {
        NSUInteger p = lines[i].paragraph;
        if (span[2 * p] == NSNotFound) span[2 * p] = i;
        span[2 * p + 1] = i + 1;
    }

    // Where each paragraph's own lines end. The space it leaves under itself lies inside its
    // last line's rectangle or between that and the next line: either way its lines end that
    // much over the next line, and never under their own rectangle.
    NSMutableData *feet = [NSMutableData dataWithLength:count * sizeof(CGFloat)];
    CGFloat *foot = feet.mutableBytes;
    for (NSUInteger p = 0; p < count; p++) {
        if (span[2 * p] == NSNotFound) continue;
        NSUInteger closing = span[2 * p + 1] - 1;
        CGFloat bottom = lines[closing].bottom;
        if (paragraphs[p].after > 0) {
            CGFloat next = closing + 1 < lineCount ? lines[closing + 1].top : bottom;
            bottom = MAX(MIN(bottom, next - paragraphs[p].after), lines[closing].top);
        }
        foot[p] = bottom;
    }

    NSMutableData *bandData = [NSMutableData data];
    CGFloat reach = 0;
    CGFloat end = 0;
    for (NSUInteger i = 0; i < lineCount; i++) {
        NSUInteger p = lines[i].paragraph;
        BOOL last = i + 1 == span[2 * p + 1];
        // The space under a paragraph is no part of its last line: it may fall off a page.
        CGFloat ink = last ? foot[p] : lines[i].bottom;
        if (paragraphs[p].sheet && last) {
            // A message's page is as many parts as it has places to cut it at; one that ends in a
            // heading (1) keeps the next.
            CGFloat top = lines[i].top;
            CGFloat scale = [self scaleOf:paragraphs[p].sheet];
            _tops[paragraphs[p].sheet - 1] = @(top);
            NSData *parts = crypt_page_bands(_sheets[paragraphs[p].sheet - 1], height / scale);
            const CGFloat *part = parts.bytes;
            for (NSUInteger k = 0; k + 2 < parts.length / sizeof(CGFloat); k += 3) {
                BOOL held = k > 0 ? part[k - 1] == 1.0 : i > 0 && (paragraphs[lines[i - 1].paragraph].flags & kKeep) != 0;
                PrintBand band = { .top = top + part[k] * scale, .ink = top + part[k + 1] * scale, .line = i, .held = held };
                [bandData appendBytes:&band length:sizeof band];
                end = MAX(end, band.ink);
            }
            // Its own ground runs on under the last of them.
            end = MAX(end, lines[i].bottom);
            reach = MAX(reach, lines[i].bottom);
            continue;
        }
        if (i == 0 || lines[i].top >= reach - 0.01) {
            BOOL held = NO;
            if (i > 0) {
                NSUInteger total = span[2 * p + 1] - span[2 * p];
                held = (paragraphs[lines[i - 1].paragraph].flags & kKeep) != 0
                    || (paragraphs[p].kind == kText && total >= 4 && (i == span[2 * p] + 1 || last));
            }
            PrintBand band = { .top = lines[i].top, .ink = ink, .line = i, .held = held };
            [bandData appendBytes:&band length:sizeof band];
        } else {
            PrintBand *open = (PrintBand *)bandData.mutableBytes + bandData.length / sizeof(PrintBand) - 1;
            if (ink > open->ink) open->ink = ink;
        }
        if (lines[i].bottom > reach) reach = lines[i].bottom;
        if (ink > end) end = ink;
    }
    PrintBand *bands = bandData.mutableBytes;
    NSUInteger bandCount = bandData.length / sizeof(PrintBand);

    NSMutableData *pages = [NSMutableData data];
    NSUInteger i = 0;
    CGFloat top = 0;
    // Where the page after one that ends at `foot` starts, when band `k` is the first on it: there. The
    // space over it may fall off, but no part of a picture that stands in it.
    CGFloat (^after)(CGFloat, NSUInteger) = ^CGFloat(CGFloat foot, NSUInteger k) {
        NSUInteger sheet = paragraphs[lines[bands[k].line].paragraph].sheet;
        CGFloat start = sheet ? self->_tops[sheet - 1].doubleValue : foot;
        if (!sheet || bands[k].top <= foot || start > foot) return bands[k].top;
        CGFloat scale = [self scaleOf:sheet];
        return crypt_page_plain(self->_sheets[sheet - 1], (foot - start) / scale, (bands[k].top - start) / scale) ? bands[k].top : foot;
    };
    while (i < bandCount && pages.length / sizeof(PrintPage) < kPlanPages) {
        CGFloat limit = top + height + 0.01;
        NSUInteger j = i;
        while (j < bandCount && bands[j].ink <= limit) j++;
        PrintPage page = { .top = top, .height = height, .paragraph = lines[bands[i].line].paragraph, .line = bands[i].line };
        if (j == bandCount) {
            page.height = MIN(height, MAX(end - top, 1.0));
            [pages appendBytes:&page length:sizeof page];
            break;
        }
        if (j == i && bands[i].top > top + 0.01) {
            // The rest of a picture, and no room for what stands under it.
            page.height = MIN(height, bands[i].top - top);
            [pages appendBytes:&page length:sizeof page];
            top = after(top + page.height, i);
            continue;
        }
        if (j == i) {
            // Taller than a page by itself: cut where the page ends, and gone on with over the next.
            [pages appendBytes:&page length:sizeof page];
            top += height;
            bands[i].top = top;
            continue;
        }
        NSUInteger k = j;
        while (k > i && bands[k].held) k--;
        // Nothing but held lines on this page: the fullest page there is.
        if (k == i) k = j;
        page.height = MIN(height, bands[k].top - top);
        [pages appendBytes:&page length:sizeof page];
        top = after(top + page.height, k);
        i = k;
    }
    _pages = pages;
    _size = NSMakeSize(width, MAX(reach, 1.0));

    // The marks, placed by the lines they belong to.
    NSMutableData *marks = [NSMutableData data];
    for (NSUInteger p = 0; p < count; p++) {
        const PrintParagraph *it = &paragraphs[p];
        if (it->kind == kCell || span[2 * p] == NSNotFound) continue;
        const PrintParagraph *above = p > 0 ? &paragraphs[p - 1] : NULL;
        const PrintParagraph *below = p + 1 < count ? &paragraphs[p + 1] : NULL;
        CGFloat edge = lines[span[2 * p]].top;
        CGFloat first = edge + it->skip;
        CGFloat ink = foot[p];
        // Down to the paragraph under it, the space between the two included.
        CGFloat full = below && span[2 * (p + 1)] != NSNotFound ? lines[span[2 * (p + 1)]].top : lines[span[2 * p + 1] - 1].bottom;
        if (it->kind == kRule) {
            CGFloat across = width - it->tail - it->indent;
            if (across < 1.0) continue;
            PrintMark rule = { .rect = NSMakeRect(it->indent, first + (1.0 - kHairline) / 2.0, across, kHairline),
                               .rgb = (it->fill >> 24) ? (it->fill & 0xFFFFFF) : _gridColor, .round = 0 };
            [marks appendBytes:&rule length:sizeof rule];
            continue;
        }
        CGFloat from = first;
        CGFloat to = ink;
        if (it->fill >> 24) {
            // A paragraph that joins the band over it is one sheet with it: the space between
            // the two is painted too, and neither rounds its corners there.
            BOOL up = (it->flags & kJoin) && above && above->kind == kText && (above->fill >> 24);
            BOOL down = below && below->kind == kText && (below->flags & kJoin) && (below->fill >> 24);
            from = up ? edge : first - it->pad;
            to = down ? full : ink + it->pad;
            CGFloat left = it->quote * _bar;
            PrintMark band = { .rect = NSMakeRect(left, from, MAX(width - left, 1.0), MAX(to - from, 0.0)),
                               .rgb = it->fill & 0xFFFFFF, .round = (uint8_t)((up ? 0 : 1) | (down ? 0 : 2)) };
            [marks appendBytes:&band length:sizeof band];
        }
        for (uint8_t level = 0; level < it->quote; level++) {
            // A quotation's bar runs unbroken past the space between its paragraphs.
            BOOL up = above && above->kind != kCell && above->quote > level;
            BOOL down = below && below->kind != kCell && below->quote > level;
            CGFloat y0 = up ? edge : from;
            CGFloat y1 = down ? full : to;
            PrintMark bar = { .rect = NSMakeRect(level * _bar, y0, kBarWidth, MAX(y1 - y0, 0.0)), .rgb = _barColor, .round = 0 };
            [marks appendBytes:&bar length:sizeof bar];
        }
    }
    _marks = marks;
}

// Draws what stands in `rect` of the column: the marks, then the words over them.
// The view is flipped, as the layout's own coordinates are.
- (void)drawIn:(NSRect)rect {
    const PrintMark *marks = _marks.bytes;
    NSUInteger count = _marks.length / sizeof(PrintMark);
    for (NSUInteger i = 0; i < count; i++) {
        NSRect at = marks[i].rect;
        if (!NSIntersectsRect(at, rect)) continue;
        [plan_color(marks[i].rgb) setFill];
        if (!marks[i].round) {
            NSRectFill(at);
            continue;
        }
        [[NSBezierPath bezierPathWithRoundedRect:at xRadius:kBandRadius yRadius:kBandRadius] fill];
        // Where the band goes on over or under this paragraph its corners stay square.
        CGFloat corner = MIN(kBandRadius, NSHeight(at));
        if (!(marks[i].round & 1)) NSRectFill(NSMakeRect(NSMinX(at), NSMinY(at), NSWidth(at), corner));
        if (!(marks[i].round & 2)) NSRectFill(NSMakeRect(NSMinX(at), NSMaxY(at) - corner, NSWidth(at), corner));
    }
    CGContextRef to = NSGraphicsContext.currentContext.CGContext;
    for (NSUInteger i = 0; to && i < _sheets.count; i++) {
        CGFloat top = _tops[i].doubleValue;
        CGFloat scale = [self scaleOf:i + 1];
        NSRect own = NSMakeRect(0, top, _width, crypt_page_size(_sheets[i]).height * scale);
        if (!NSIntersectsRect(own, rect)) continue;
        CGContextSaveGState(to);
        CGContextClipToRect(to, NSIntersectionRect(own, rect));
        CGContextTranslateCTM(to, 0, top);
        CGContextScaleCTM(to, scale, scale);
        crypt_page_draw(_sheets[i], to, CGRectMake(0, (NSMinY(rect) - top) / scale, _width / scale, NSHeight(rect) / scale), scale);
        CGContextRestoreGState(to);
    }
    NSRange glyphs = [_layout glyphRangeForBoundingRect:rect inTextContainer:_container];
    if (!glyphs.length) return;
    [_layout drawBackgroundForGlyphRange:glyphs atPoint:NSZeroPoint];
    [_layout drawGlyphsForGlyphRange:glyphs atPoint:NSZeroPoint];
}
@end

// The plan Blood handed over last, until the call that asked for it takes it.
static NSData *taken;

uint64_t blood_crypt_print_take(const uint8_t *plan, uint64_t length) {
    taken = plan && length <= kPlanBytes ? [NSData dataWithBytes:plan length:length] : nil;
    return taken ? 1 : 0;
}

// The pages for a column `width` points wide, asked of Blood; `now` when they are that wide
// already or there are no others.
static CryptPrintPages *crypt_print_ask(CryptPrintPages *now, PrintRelay relay, uint64_t context, CGFloat width) {
    width = floor(MAX(width, 72.0));
    if (!relay || (now && now.width == width)) return now;
    taken = nil;
    uint64_t made = relay(context, (uint64_t)width);
    NSData *plan = taken;
    taken = nil;
    CryptPrintPages *pages = made && plan ? [[CryptPrintPages alloc] initWithPlan:plan.bytes length:plan.length] : nil;
    return pages ?: now;
}

// Always one page a sheet, on one side of it, whatever a preset or the panel says.
static void crypt_print_one_sheet(NSPrintInfo *info) {
    NSMutableDictionary<NSPrintInfoAttributeKey, id> *settings = info.dictionary;
    if (![settings[NSPrintPagesAcross] isEqual:@1]) settings[NSPrintPagesAcross] = @1;
    if (![settings[NSPrintPagesDown] isEqual:@1]) settings[NSPrintPagesDown] = @1;
    PMPrintSettings job = (PMPrintSettings)info.PMPrintSettings;
    PMDuplexMode sides = kPMDuplexNone;
    if (job && PMGetDuplex(job, &sides) == noErr && sides != kPMDuplexNone && PMSetDuplex(job, kPMDuplexNone) == noErr) {
        [info updateFromPMPrintSettings];
    }
}

// The view a print job draws: the pages' column, in the layout's own coordinates.
// It is never in a window. The job asks it for its pages each time the paper, its
// turn or its scale changes, and it lays the text out again for what it is told.
@interface CryptPrintView : NSView
@property(nonatomic) CryptPrintPages *pages;
@property(nonatomic) PrintRelay relay;
@property(nonatomic) uint64_t context;
@property(nonatomic, weak) NSPrintOperation *job;
- (void)fit:(NSPrintInfo *)info;
@end

@implementation CryptPrintView
- (BOOL)isFlipped {
    return YES;
}
- (void)fit:(NSPrintInfo *)info {
    NSSize paper = info.paperSize;
    CGFloat scale = info.scalingFactor;
    if (!(scale >= 0.1)) scale = 1.0;
    if (scale > 10.0) scale = 10.0;
    CGFloat width = (paper.width - info.leftMargin - info.rightMargin) / scale;
    self.pages = crypt_print_ask(self.pages, self.relay, self.context, width);
    [self.pages layoutWidth:width
                 pageHeight:(paper.height - info.topMargin - info.bottomMargin) / scale];
    [self setFrameSize:self.pages.size];
}
- (BOOL)knowsPageRange:(NSRangePointer)range {
    NSPrintInfo *info = NSPrintOperation.currentOperation.printInfo ?: self.job.printInfo;
    if (info) {
        // The job's settings are read here last before its pages are made: the rule holds
        // for the job itself, not only for what the panel was first shown.
        crypt_print_one_sheet(info);
        [self fit:info];
    }
    range->location = 1;
    range->length = self.pages.pageCount;
    return YES;
}
- (NSRect)rectForPage:(NSInteger)page {
    PrintPage at = [self.pages page:(NSUInteger)(page - 1)];
    return NSMakeRect(0, at.top, self.pages.size.width, at.height);
}
- (void)drawRect:(NSRect)dirtyRect {
    // A job asks for whole points: nothing of the page over or under this one shows in the last.
    NSInteger page = NSPrintOperation.currentOperation.currentPage;
    if (page > 0) {
        dirtyRect = NSIntersectionRect(dirtyRect, [self rectForPage:page]);
        NSRectClip(dirtyRect);
    }
    [self.pages drawIn:dirtyRect];
}
@end

// The person's default paper with the page's margins: the least ones, or the
// printer's own where it cannot reach that near the paper's edge.
static NSPrintInfo *crypt_print_info(void) {
    NSPrintInfo *info = [NSPrintInfo.sharedPrintInfo copy];
    NSSize paper = info.paperSize;
    NSRect reach = info.imageablePageBounds;
    CGFloat top = 0, right = 0, bottom = 0, left = 0;
    if (NSWidth(reach) > 1.0 && NSHeight(reach) > 1.0) {
        // The printable rectangle is measured from the paper's lower left.
        top = paper.height - NSMaxY(reach);
        right = paper.width - NSMaxX(reach);
        bottom = NSMinY(reach);
        left = NSMinX(reach);
    }
    info.topMargin = MAX(top, kMarginY);
    info.rightMargin = MAX(right, kMarginX);
    info.bottomMargin = MAX(bottom, kMarginY);
    info.leftMargin = MAX(left, kMarginX);
    // A page stands at the top of its sheet: a short last one is not centred.
    info.horizontallyCentered = NO;
    info.verticallyCentered = NO;
    crypt_print_one_sheet(info);
    return info;
}

// Shows the system's print panel for the plan `relay` answers with, over the window behind
// `host`, and prints what the person asks it to. 1: printed or saved. 2: the person put the
// panel away. 0: not shown (no real window the person is in, another panel up,
// not a plan) or the job failed.
uint64_t blood_crypt_print(uint64_t host, PrintRelay relay, uint64_t context) {
    @autoreleasepool {
        if (!host || !NSThread.isMainThread) return 0;
        NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(host);
        if (!window || !window.isVisible || window.isMiniaturized || window.attachedSheet) return 0;
        if (!NSApp.isActive || NSApp.modalWindow) return 0;
        if (NSApp.keyWindow != window && NSApp.mainWindow != window) return 0;
        if (NSPrintOperation.currentOperation) return 0;
        NSPrintInfo *info = crypt_print_info();
        CryptPrintView *view = [[CryptPrintView alloc] initWithFrame:NSMakeRect(0, 0, 468.0, 648.0)];
        // Paper is light, whatever the window's appearance.
        view.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        view.relay = relay;
        view.context = context;
        [view fit:info];
        if (!view.pages.pageCount) return 0;
        NSPrintOperation *job = [NSPrintOperation printOperationWithView:view printInfo:info];
        view.job = job;
        job.jobTitle = view.pages.title.length ? view.pages.title : @"Crypt";
        job.showsPrintPanel = YES;
        job.showsProgressPanel = YES;
        job.canSpawnSeparateThread = NO;
        job.printPanel.options |= NSPrintPanelShowsPaperSize | NSPrintPanelShowsOrientation | NSPrintPanelShowsScaling;
        if ([job runOperation]) return 1;
        return [job.printInfo.jobDisposition isEqualToString:NSPrintCancelJob] ? 2 : 0;
    }
}

// Lays the plan `relay` answers with out for paper `paper_w` by `paper_h` points (0: US
// Letter) inside the page's least margins, and says how many pages it makes; 0 for no plan.
// For each page that fits, 16 bytes go to `out`: four little-endian u32s, its top
// and its height in the column (quarter points), then the plan's paragraph and the
// line its first line is. No print job, panel, window or file is involved.
uint64_t blood_crypt_print_pages(PrintRelay relay, uint64_t context, uint64_t paper_w, uint64_t paper_h,
                                 uint8_t *out, uint64_t capacity) {
    @autoreleasepool {
        CGFloat width = paper_w ? (CGFloat)paper_w : 612.0;
        CGFloat height = paper_h ? (CGFloat)paper_h : 792.0;
        if (width < 144.0 || width > 14400.0 || height < 144.0 || height > 14400.0) return 0;
        CryptPrintPages *pages = crypt_print_ask(nil, relay, context, width - 2.0 * kMarginX);
        if (!pages) return 0;
        [pages layoutWidth:width - 2.0 * kMarginX pageHeight:height - 2.0 * kMarginY];
        NSUInteger count = pages.pageCount;
        for (NSUInteger i = 0; out && i < count && (i + 1) * 16 <= capacity; i++) {
            PrintPage page = [pages page:i];
            plan_store(out + i * 16, page.top * 4.0);
            plan_store(out + i * 16 + 4, page.height * 4.0);
            plan_store(out + i * 16 + 8, (CGFloat)page.paragraph);
            plan_store(out + i * 16 + 12, (CGFloat)page.line);
        }
        return count;
    }
}
