// NT01 iPad-style non-activating floating keyboard for macOS (UniXNU-nt01).
// - NSPanel with NSWindowStyleMaskNonactivatingPanel, never steals focus.
// - AXUIElement + AXObserver auto show/hide on editable focus, with iPad-style
//   "dismiss stays hidden for current field until focus changes or user re-taps".
// - Big iPad keycaps with touch-down preview, drag-to-retarget, slide-off cancel.
// - Backspace long-press repeat with cancel-on-slide-off.
// - Shift one-shot / double-tap caps lock, 123 -> #+= -> ABC symbol pages.
// - Chinese/English switch via TIS (ABC <-> SCIM.ITABC) with CGEvent fallback.
// - CGEvent keycode/unicode injection via private event source.
// - CLI self-test modes for headless SSH verification.

#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

static NSString * const kDefaultsPinnedKey = @"NT01KeyboardPinned";
static NSString * const kSettingsPaneURL = @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
static const uint32_t kHotKeyIDValue = 0x4E54314B; // 'NT1K'

typedef NS_ENUM(NSInteger, KKeyKind) {
    KKeyChar = 0,
    KKeyBackspace,
    KKeyShift,
    KKeyPageSwitch,
    KKeySpace,
    KKeyReturn,
    KKeyTab,
    KKeyDismiss,
    KKeyLang
};

typedef NS_ENUM(NSInteger, KIconKind) {
    KIconNone = 0,
    KIconBackspace,
    KIconShift,
    KIconCaps,
    KIconReturn,
    KIconDismiss
};

typedef NS_ENUM(NSInteger, KShiftMode) {
    KShiftOff = 0,
    KShiftOn,
    KShiftCaps
};

typedef NS_ENUM(NSInteger, KPageMode) {
    KPageLetters = 0,
    KPageSymbols1,
    KPageSymbols2
};

@class AppDelegate;
@class KeyboardView;

static NSString *SafeCopyCFString(AXUIElementRef el, CFStringRef attr) {
    if (!el) return nil;
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return nil;
    NSString *s = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) s = CFBridgingRelease(val);
    else CFRelease(val);
    return s;
}

static BOOL SafeCopyCFBool(AXUIElementRef el, CFStringRef attr, BOOL *found) {
    if (found) *found = NO;
    if (!el) return NO;
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return NO;
    BOOL result = NO;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        result = CFBooleanGetValue((CFBooleanRef)val);
        if (found) *found = YES;
    }
    CFRelease(val);
    return result;
}

static NSString *TISStringProp(TISInputSourceRef src, CFStringRef key) {
    if (!src) return nil;
    CFTypeRef v = TISGetInputSourceProperty(src, key);
    if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return nil;
    return (__bridge NSString *)v;
}

#pragma mark - Key Model

@interface KKey : NSObject
@property (nonatomic, assign) KKeyKind kind;
@property (nonatomic, strong) NSString *text;
@property (nonatomic, strong) NSString *shiftText;
@property (nonatomic, assign) CGFloat weight;
@property (nonatomic, assign) int explicitKeyCode; // -1 = derive from text
@property (nonatomic, assign) NSRect frame;
- (BOOL)isFunctionKey;
@end

@implementation KKey
- (instancetype)init {
    self = [super init];
    if (self) {
        _weight = 1.0;
        _explicitKeyCode = -1;
        _kind = KKeyChar;
        _text = @"";
    }
    return self;
}
- (BOOL)isFunctionKey {
    return self.kind != KKeyChar;
}
@end

@protocol AppDelegateActions <NSObject>
- (void)fireKey:(KKey *)k;
- (void)lockShiftCaps;
- (void)requestAccessibilityAndOpenSettings;
- (void)refreshAutoVisibility;
- (void)ensureAXObserverOnFrontmostApp;
- (void)toggleFromExternalTrigger;
- (void)refreshInputSourceLabels;
@end

#pragma mark - Keycode Mapping

static int KeyCodeForChar(unichar c, BOOL *needShift) {
    *needShift = NO;
    // Letters
    if (c >= 'a' && c <= 'z') {
        static const int map[26] = {0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6};
        return map[c - 'a'];
    }
    if (c >= 'A' && c <= 'Z') {
        int code = KeyCodeForChar((unichar)(c + 32), needShift);
        *needShift = YES;
        return code;
    }
    // Digits
    if (c >= '0' && c <= '9') {
        static const int digits[10] = {29,18,19,20,21,23,22,26,28,25};
        return digits[c - '0'];
    }
    // Base punctuation on ANSI layout
    switch (c) {
        case '-': return 27;
        case '=': return 24;
        case '[': return 33;
        case ']': return 30;
        case '\\': return 42;
        case ';': return 41;
        case '\'': return 39;
        case ',': return 43;
        case '.': return 47;
        case '/': return 44;
        case '`': return 50;
        case ' ': return kVK_Space;
        default: break;
    }
    // Shifted punctuation on ANSI layout
    switch (c) {
        case '!': *needShift = YES; return 18;
        case '@': *needShift = YES; return 19;
        case '#': *needShift = YES; return 20;
        case '$': *needShift = YES; return 21;
        case '%': *needShift = YES; return 23;
        case '^': *needShift = YES; return 22;
        case '&': *needShift = YES; return 26;
        case '*': *needShift = YES; return 28;
        case '(': *needShift = YES; return 25;
        case ')': *needShift = YES; return 29;
        case '_': *needShift = YES; return 27;
        case '+': *needShift = YES; return 24;
        case '{': *needShift = YES; return 33;
        case '}': *needShift = YES; return 30;
        case '|': *needShift = YES; return 42;
        case ':': *needShift = YES; return 41;
        case '"': *needShift = YES; return 39;
        case '<': *needShift = YES; return 43;
        case '>': *needShift = YES; return 47;
        case '?': *needShift = YES; return 44;
        case '~': *needShift = YES; return 50;
        default: return -1;
    }
}

#pragma mark - Key Factory Helpers

static KKey *MakeCharKey(NSString *text, CGFloat w) {
    KKey *k = [KKey new];
    k.kind = KKeyChar;
    k.text = text;
    k.weight = w;
    return k;
}

static KKey *MakeCharKeyShift(NSString *text, NSString *shiftText, CGFloat w) {
    KKey *k = MakeCharKey(text, w);
    k.shiftText = shiftText;
    return k;
}

static KKey *MakeKey(KKeyKind kind, NSString *text, CGFloat w) {
    KKey *k = [KKey new];
    k.kind = kind;
    k.text = text;
    k.weight = w;
    return k;
}

static NSArray<KKey *> *Row(NSArray<KKey *> *keys) {
    return keys;
}

#pragma mark - Keyboard View

@interface KeyboardView : NSView
@property (nonatomic, weak) id<AppDelegateActions> owner;
@property (nonatomic, strong) NSMutableArray<NSArray<KKey *> *> *rows;
@property (nonatomic, assign) KShiftMode shiftMode;
@property (nonatomic, assign) KPageMode pageMode;
@property (nonatomic, strong) KKey *pressedKey;
@property (nonatomic, strong) KKey *hoverKey;
@property (nonatomic, assign) NSPoint pointerPoint;
@property (nonatomic, assign) BOOL backspaceCancelled;
@property (nonatomic, strong) NSString *spaceLabel;
@property (nonatomic, assign) BOOL axTrusted;
@property (nonatomic, assign) BOOL bannerShown;
@property (nonatomic, strong) NSFont *keyFont;
@property (nonatomic, strong) NSFont *smallFont;
@end

@implementation KeyboardView {
    NSTimer *_repeatTimer;
    NSTimer *_backspaceInitialTimer;
    NSTouch *_trackedTouch;
    NSTimeInterval _lastTouchTime;
    NSTimer *_shiftLongPressTimer;
    BOOL _shiftLongPressFired;
}

- (instancetype)initWithFrame:(NSRect)frameRect owner:(AppDelegate *)owner {
    self = [super initWithFrame:frameRect];
    if (self) {
        _owner = owner;
        _rows = [NSMutableArray array];
        _keyFont = [NSFont systemFontOfSize:23 weight:NSFontWeightRegular];
        _smallFont = [NSFont systemFontOfSize:16 weight:NSFontWeightMedium];
        _spaceLabel = @"ABC";
        [self rebuildKeys];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)becomeFirstResponder { return NO; }
- (BOOL)wantsDefaultClipping { return NO; }

- (void)setShiftMode:(KShiftMode)m {
    _shiftMode = m;
    [self rebuildKeysPreservingFrames];
    [self setNeedsDisplay:YES];
}

- (void)setPageMode:(KPageMode)m {
    _pageMode = m;
    [self rebuildKeysPreservingFrames];
    [self setNeedsDisplay:YES];
}

- (void)rebuildKeysPreservingFrames {
    [self rebuildKeys];
    [self layoutKeys];
}

- (void)rebuildKeys {
    [self stopRepeatTimers];
    self.pressedKey = nil;
    self.hoverKey = nil;
    self.rows = [NSMutableArray array];

    if (self.pageMode == KPageLetters) {
        [self.rows addObject:Row(@[
            MakeKey(KKeyTab, @"tab", 1.5),
            MakeCharKey(@"q", 1), MakeCharKey(@"w", 1), MakeCharKey(@"e", 1), MakeCharKey(@"r", 1), MakeCharKey(@"t", 1),
            MakeCharKey(@"y", 1), MakeCharKey(@"u", 1), MakeCharKey(@"i", 1), MakeCharKey(@"o", 1), MakeCharKey(@"p", 1),
            MakeKey(KKeyBackspace, @"", 1.5)
        ])];
        [self.rows addObject:Row(@[
            MakeKey(KKeyShift, @"", 2.0),
            MakeCharKey(@"a", 1), MakeCharKey(@"s", 1), MakeCharKey(@"d", 1), MakeCharKey(@"f", 1), MakeCharKey(@"g", 1),
            MakeCharKey(@"h", 1), MakeCharKey(@"j", 1), MakeCharKey(@"k", 1), MakeCharKey(@"l", 1),
            MakeKey(KKeyReturn, @"", 2.0)
        ])];
        [self.rows addObject:Row(@[
            MakeKey(KKeyLang, @"中/英", 2.0),
            MakeCharKey(@"z", 1), MakeCharKey(@"x", 1), MakeCharKey(@"c", 1), MakeCharKey(@"v", 1), MakeCharKey(@"b", 1), MakeCharKey(@"n", 1), MakeCharKey(@"m", 1),
            MakeCharKey(@"←", 1), MakeCharKey(@"↑", 1), MakeCharKey(@"↓", 1), MakeCharKey(@"→", 1)
        ])];
    } else if (self.pageMode == KPageSymbols1) {
        NSArray<NSString *> *d = @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"0"];
        NSArray<NSString *> *ds = @[@"!",@"@",@"#",@"$",@"%",@"^",@"&",@"*",@"(",@")"];
        NSMutableArray<KKey *> *r1 = [NSMutableArray array];
        for (NSUInteger i = 0; i < d.count; i++) [r1 addObject:MakeCharKeyShift(d[i], ds[i], 1.15)];
        [r1 addObject:MakeKey(KKeyBackspace, @"", 1.5)];
        [self.rows addObject:r1];

        NSArray<NSString *> *p1 = @[@"-",@"/",@":",@";",@"(",@")",@"¥",@"&",@"@"];
        NSMutableArray<KKey *> *r2 = [NSMutableArray arrayWithObject:MakeKey(KKeyShift, @"", 2.0)];
        for (NSString *s in p1) [r2 addObject:MakeCharKey(s, 1)];
        [r2 addObject:MakeKey(KKeyReturn, @"", 2.0)];
        [self.rows addObject:r2];

        NSArray<NSString *> *p2 = @[@"[",@"]",@"{",@"}",@"-",@"=",@"_"];
        NSMutableArray<KKey *> *r3 = [NSMutableArray arrayWithObject:MakeKey(KKeyLang, @"中/英", 2.0)];
        for (NSString *s in p2) [r3 addObject:MakeCharKey(s, 1)];
        for (NSString *a in @[@"←",@"↑",@"↓",@"→"]) [r3 addObject:MakeCharKey(a, 1)];
        [self.rows addObject:r3];
    } else {
        NSArray<NSString *> *p1 = @[@"~",@"`",@"|",@"\\",@"…",@"—",@"·",@"¥",@"€",@"£"];
        NSMutableArray<KKey *> *r1 = [NSMutableArray array];
        for (NSString *s in p1) [r1 addObject:MakeCharKey(s, 1.15)];
        [r1 addObject:MakeKey(KKeyBackspace, @"", 1.5)];
        [self.rows addObject:r1];

        NSArray<NSString *> *p2 = @[@"§",@"±",@"°",@"×",@"÷",@"≠",@"≤",@"≥",@"…"];
        NSMutableArray<KKey *> *r2 = [NSMutableArray arrayWithObject:MakeKey(KKeyShift, @"", 2.0)];
        for (NSString *s in p2) [r2 addObject:MakeCharKey(s, 1)];
        [r2 addObject:MakeKey(KKeyReturn, @"", 2.0)];
        [self.rows addObject:r2];

        NSArray<NSString *> *p3 = @[@"'",@"\"",@"<",@">",@"?",@"!",@"€"];
        NSMutableArray<KKey *> *r3 = [NSMutableArray arrayWithObject:MakeKey(KKeyLang, @"中/英", 2.0)];
        for (NSString *s in p3) [r3 addObject:MakeCharKey(s, 1)];
        for (NSString *a in @[@"←",@"↑",@"↓",@"→"]) [r3 addObject:MakeCharKey(a, 1)];
        [self.rows addObject:r3];
    }

    NSString *switchLabel = self.pageMode == KPageLetters ? @"123" : (self.pageMode == KPageSymbols1 ? @"#+=" : @"ABC");
    [self.rows addObject:Row(@[
        MakeKey(KKeyPageSwitch, switchLabel, 2.0),
        MakeCharKey(@",", 1.0),
        MakeKey(KKeySpace, self.spaceLabel ?: @"", 6.0),
        MakeCharKey(@".", 1.0),
        MakeCharKey(@"?", 1.0),
        MakeKey(KKeyDismiss, @"收起", 2.0)
    ])];

    // Override arrow keys with real virtual keycodes.
    for (NSArray<KKey *> *r in self.rows) {
        for (KKey *k in r) {
            if (k.kind == KKeyChar) {
                if ([k.text isEqualToString:@"←"]) k.explicitKeyCode = kVK_LeftArrow;
                else if ([k.text isEqualToString:@"↑"]) k.explicitKeyCode = kVK_UpArrow;
                else if ([k.text isEqualToString:@"↓"]) k.explicitKeyCode = kVK_DownArrow;
                else if ([k.text isEqualToString:@"→"]) k.explicitKeyCode = kVK_RightArrow;
            }
        }
    }
}

- (CGFloat)bannerHeight {
    return self.axTrusted ? 0.0 : 30.0;
}

- (void)layoutSubtreeIfNeeded {
    [super layoutSubtreeIfNeeded];
    [self layoutKeys];
}

- (void)setFrame:(NSRect)frameRect {
    [super setFrame:frameRect];
    [self layoutKeys];
}

- (void)setSpaceLabel:(NSString *)spaceLabel {
    _spaceLabel = [spaceLabel copy] ?: @"ABC";
    for (NSArray<KKey *> *r in self.rows) {
        for (KKey *k in r) {
            if (k.kind == KKeySpace) k.text = _spaceLabel;
        }
    }
    [self setNeedsDisplay:YES];
}

- (void)layoutKeys {
    NSRect b = self.bounds;
    CGFloat padX = 10.0;
    CGFloat gap = 7.0;
    CGFloat topPad = 8.0;
    CGFloat bottomPad = 10.0;
    CGFloat bH = [self bannerHeight];
    CGFloat rowsTotalH = b.size.height - bH - topPad - bottomPad;
    CGFloat rowH = (rowsTotalH - 3.0 * gap) / 4.0;
    CGFloat contentW = b.size.width - 2.0 * padX;
    CGFloat unitPlusGap = (contentW + gap) / 13.0;

    self.keyFont = [NSFont systemFontOfSize:MAX(14.0, MIN(28.0, rowH * 0.38)) weight:NSFontWeightRegular];
    self.smallFont = [NSFont systemFontOfSize:MAX(12.0, MIN(19.0, rowH * 0.28)) weight:NSFontWeightMedium];

    for (NSUInteger ri = 0; ri < self.rows.count && ri < 4; ri++) {
        NSArray<KKey *> *r = self.rows[ri];
        CGFloat y = bH + topPad + ri * (rowH + gap);
        CGFloat xUnits = 0.0;
        for (KKey *k in r) {
            k.frame = NSMakeRect(padX + xUnits * unitPlusGap, y, k.weight * unitPlusGap - gap, rowH);
            xUnits += k.weight;
        }
    }
}

- (KKey *)keyAtPoint:(NSPoint)p slop:(CGFloat)slop {
    for (NSArray<KKey *> *r in self.rows) {
        for (KKey *k in r) {
            NSRect hit = NSInsetRect(k.frame, -slop, -slop);
            if (NSPointInRect(p, hit)) return k;
        }
    }
    return nil;
}

- (void)drawBackspaceIcon:(NSRect)rect color:(NSColor *)color {
    CGFloat s = MIN(rect.size.width, rect.size.height);
    NSRect r = NSMakeRect(NSMidX(rect) - s*0.62, NSMidY(rect) - s*0.40, s*1.24, s*0.80);
    NSBezierPath *p = [NSBezierPath bezierPath];
    CGFloat tip = r.size.width * 0.24;
    [p moveToPoint:NSMakePoint(NSMinX(r) + tip, NSMinY(r))];
    [p lineToPoint:NSMakePoint(NSMaxX(r) - 2, NSMinY(r))];
    [p lineToPoint:NSMakePoint(NSMaxX(r) - 2, NSMaxY(r))];
    [p lineToPoint:NSMakePoint(NSMinX(r) + tip, NSMaxY(r))];
    [p lineToPoint:NSMakePoint(NSMinX(r), NSMidY(r))];
    [p closePath];
    p.lineWidth = 1.8;
    [color setStroke];
    [p stroke];

    CGFloat cx = NSMinX(r) + tip + (r.size.width - tip) * 0.48;
    CGFloat cy = NSMidY(r);
    CGFloat arm = s * 0.13;
    NSBezierPath *x = [NSBezierPath bezierPath];
    [x moveToPoint:NSMakePoint(cx - arm, cy - arm)];
    [x lineToPoint:NSMakePoint(cx + arm, cy + arm)];
    [x moveToPoint:NSMakePoint(cx + arm, cy - arm)];
    [x lineToPoint:NSMakePoint(cx - arm, cy + arm)];
    x.lineWidth = 1.8;
    [x stroke];
}

- (void)drawShiftIcon:(NSRect)rect color:(NSColor *)color filled:(BOOL)filled caps:(BOOL)caps {
    CGFloat w = MIN(rect.size.width, rect.size.height) * 1.05;
    CGFloat h = w * 0.95;
    CGFloat cx = NSMidX(rect), cy = NSMidY(rect) + (caps ? 1.0 : -1.0);
    NSRect r = NSMakeRect(cx - w/2, cy - h/2, w, h);
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(cx, NSMaxY(r))];
    [p lineToPoint:NSMakePoint(NSMaxX(r), cy - h*0.05)];
    [p lineToPoint:NSMakePoint(NSMaxX(r) - w*0.22, cy - h*0.05)];
    [p lineToPoint:NSMakePoint(NSMaxX(r) - w*0.22, NSMinY(r) + h*0.16)];
    [p lineToPoint:NSMakePoint(NSMinX(r) + w*0.22, NSMinY(r) + h*0.16)];
    [p lineToPoint:NSMakePoint(NSMinX(r) + w*0.22, cy - h*0.05)];
    [p lineToPoint:NSMakePoint(NSMinX(r), cy - h*0.05)];
    [p closePath];
    if (filled) {
        [color setFill];
        [p fill];
    } else {
        p.lineWidth = 2.0;
        [color setStroke];
        [p stroke];
    }
    if (caps) {
        NSBezierPath *bar = [NSBezierPath bezierPathWithRect:NSMakeRect(NSMinX(r) + w*0.2, NSMinY(r) - 4.5, w*0.6, 2.8)];
        [color setFill];
        [bar fill];
    }
}

- (void)drawReturnIcon:(NSRect)rect color:(NSColor *)color {
    CGFloat s = MIN(rect.size.width, rect.size.height) * 1.15;
    CGFloat cx = NSMidX(rect), cy = NSMidY(rect);
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(cx + s*0.42, cy - s*0.38)];
    [p lineToPoint:NSMakePoint(cx + s*0.42, cy + s*0.18)];
    [p lineToPoint:NSMakePoint(cx - s*0.40, cy + s*0.18)];
    [p moveToPoint:NSMakePoint(cx - s*0.18, cy - s*0.05)];
    [p lineToPoint:NSMakePoint(cx - s*0.42, cy + s*0.18)];
    [p lineToPoint:NSMakePoint(cx - s*0.18, cy + s*0.41)];
    p.lineWidth = 2.2;
    p.lineCapStyle = NSLineCapStyleRound;
    p.lineJoinStyle = NSLineJoinStyleRound;
    [color setStroke];
    [p stroke];
}

- (void)drawDismissContentInRect:(NSRect)frame textColor:(NSColor *)color {
    // Small keyboard outline + down chevron on the left, "收起" label beside it.
    CGFloat iconW = MIN(34.0, frame.size.width * 0.24);
    NSString *label = @"收起";
    NSDictionary *labelAttrs = @{ NSFontAttributeName: self.smallFont };
    NSSize labelSz = [label sizeWithAttributes:labelAttrs];
    CGFloat groupW = iconW + 10.0 + labelSz.width;
    CGFloat startX = NSMidX(frame) - groupW / 2.0;
    NSRect ir = NSMakeRect(startX, NSMidY(frame) - iconW*0.52, iconW, iconW*0.64);
    NSBezierPath *kb = [NSBezierPath bezierPathWithRoundedRect:ir xRadius:3 yRadius:3];
    kb.lineWidth = 1.6;
    [color setStroke];
    [kb stroke];
    for (int row = 0; row < 2; row++) {
        for (int col = 0; col < 3; col++) {
            NSRect dot = NSMakeRect(NSMinX(ir) + 5 + col*8, NSMinY(ir) + 4 + row*5, 4, 2.5);
            [[color colorWithAlphaComponent:0.8] setFill];
            [[NSBezierPath bezierPathWithRect:dot] fill];
        }
    }
    NSBezierPath *chev = [NSBezierPath bezierPath];
    CGFloat cx = NSMidX(ir), cy = NSMinY(ir) - 6;
    [chev moveToPoint:NSMakePoint(cx - 5, cy + 4)];
    [chev lineToPoint:NSMakePoint(cx, cy - 1)];
    [chev lineToPoint:NSMakePoint(cx + 5, cy + 4)];
    chev.lineWidth = 1.8;
    [chev stroke];

    NSDictionary *attrs = @{ NSFontAttributeName: self.smallFont, NSForegroundColorAttributeName: color };
    [label drawAtPoint:NSMakePoint(NSMaxX(ir) + 10.0, NSMidY(frame) - labelSz.height/2.0 - 1.0) withAttributes:attrs];
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = self.bounds;
    // Container background with iPad frosted-gray tone.
    [[NSColor colorWithCalibratedRed:0.80 green:0.82 blue:0.85 alpha:0.97] setFill];
    NSRectFill(b);

    CGFloat bH = [self bannerHeight];
    if (bH > 0) {
        NSRect br = NSMakeRect(8, 4, b.size.width - 16, bH - 8);
        [[NSColor colorWithCalibratedRed:1.0 green:0.80 blue:0.30 alpha:1.0] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:br xRadius:7 yRadius:7] fill];
        NSString *msg = [NSString stringWithFormat:@"点击开启「辅助功能」权限以启用自动弹出与按键输入（当前键盘可先用于点设置）"];
        NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:13.5 weight:NSFontWeightMedium],
                                 NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.15 alpha:1.0] };
        NSSize sz = [msg sizeWithAttributes:attrs];
        [msg drawAtPoint:NSMakePoint(NSMidX(br) - sz.width/2.0, NSMidY(br) - sz.height/2.0) withAttributes:attrs];
    }

    CGFloat radius = 9.0;
    for (NSArray<KKey *> *r in self.rows) {
        for (KKey *k in r) {
            BOOL isPressed = (k == self.pressedKey && (k == self.hoverKey));
            BOOL isBlueAccent = (k.kind == KKeyReturn);
            BOOL isShiftActive = (k.kind == KKeyShift && self.shiftMode != KShiftOff);

            NSColor *bg = nil;
            NSColor *fg = [NSColor colorWithCalibratedWhite:0.10 alpha:1.0];

            if (isPressed) {
                bg = [NSColor colorWithCalibratedRed:0.22 green:0.55 blue:0.98 alpha:1.0];
                fg = NSColor.whiteColor;
            } else if (isBlueAccent) {
                bg = [NSColor colorWithCalibratedRed:0.20 green:0.54 blue:0.96 alpha:1.0];
                fg = NSColor.whiteColor;
            } else if (isShiftActive) {
                bg = [NSColor colorWithCalibratedRed:0.18 green:0.50 blue:0.95 alpha:1.0];
                fg = NSColor.whiteColor;
            } else if (k.kind == KKeyChar || k.kind == KKeySpace) {
                bg = NSColor.whiteColor;
            } else {
                // Function keys in iPad light-grey.
                bg = [NSColor colorWithCalibratedRed:0.70 green:0.72 blue:0.76 alpha:1.0];
            }

            // Keycap drop shadow (subtle 1pt bottom lip like iPad).
            if (!isPressed) {
                NSRect lip = k.frame;
                lip.origin.y += 1.5;
                [[NSColor colorWithCalibratedWhite:0.35 alpha:0.30] setFill];
                [[NSBezierPath bezierPathWithRoundedRect:lip xRadius:radius yRadius:radius] fill];
            }
            [bg setFill];
            [[NSBezierPath bezierPathWithRoundedRect:k.frame xRadius:radius yRadius:radius] fill];

            // Content.
            if (k.kind == KKeyBackspace) {
                [self drawBackspaceIcon:NSInsetRect(k.frame, k.frame.size.width*0.3, k.frame.size.height*0.22) color:fg];
            } else if (k.kind == KKeyShift) {
                [self drawShiftIcon:NSInsetRect(k.frame, k.frame.size.width*0.30, k.frame.size.height*0.24)
                              color:fg
                             filled:(self.shiftMode != KShiftOff)
                               caps:(self.shiftMode == KShiftCaps)];
            } else if (k.kind == KKeyReturn) {
                [self drawReturnIcon:NSInsetRect(k.frame, k.frame.size.width*0.3, k.frame.size.height*0.2) color:fg];
            } else if (k.kind == KKeyDismiss) {
                [self drawDismissContentInRect:k.frame textColor:fg];
            } else {
                NSString *label = k.text;
                if (k.kind == KKeyChar && self.shiftMode != KShiftOff && self.pageMode == KPageSymbols1 && k.shiftText) {
                    label = k.shiftText;
                } else if (k.kind == KKeyChar && self.shiftMode != KShiftOff && self.pageMode == KPageLetters) {
                    label = [label uppercaseString];
                }
                if (k.kind == KKeySpace) {
                    NSDictionary *attrs = @{ NSFontAttributeName: self.smallFont,
                                             NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.52 alpha:1.0] };
                    NSSize sz = [label sizeWithAttributes:attrs];
                    [label drawAtPoint:NSMakePoint(NSMidX(k.frame) - sz.width/2.0, NSMidY(k.frame) - sz.height/2.0) withAttributes:attrs];
                } else {
                    NSFont *font = (k.kind == KKeyChar && label.length == 1 && label.length > 0) ? self.keyFont : self.smallFont;
                    if (label.length > 2 && ![label isEqualToString:@"tab"]) font = self.smallFont;
                    NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: fg };
                    NSSize sz = [label sizeWithAttributes:attrs];
                    [label drawAtPoint:NSMakePoint(NSMidX(k.frame) - sz.width/2.0, NSMidY(k.frame) - sz.height/2.0) withAttributes:attrs];
                }
            }
        }
    }

    // iPad-style enlarged pop-up key bubble above the pressed character key.
    KKey *pk = self.pressedKey;
    if (pk && pk.kind == KKeyChar && pk == self.hoverKey) {
        NSString *label = pk.text;
        if (self.shiftMode != KShiftOff && self.pageMode == KPageLetters) label = [label uppercaseString];
        if (self.shiftMode != KShiftOff && self.pageMode == KPageSymbols1 && pk.shiftText) label = pk.shiftText;
        if ([label isEqualToString:@"←"] || [label isEqualToString:@"↑"] || [label isEqualToString:@"↓"] || [label isEqualToString:@"→"]) {
            // No bubble for arrows.
        } else {
            CGFloat bw = MAX(pk.frame.size.width * 1.32, 64.0);
            CGFloat bh = pk.frame.size.height * 1.12;
            CGFloat bx = NSMidX(pk.frame) - bw/2.0;
            bx = MAX(6.0, MIN(b.size.width - bw - 6.0, bx));
            CGFloat by = NSMinY(pk.frame) - bh - 5.0;
            NSRect br = NSMakeRect(bx, by, bw, bh);

            NSShadow *sh = [NSShadow new];
            sh.shadowColor = [NSColor colorWithCalibratedWhite:0 alpha:0.28];
            sh.shadowOffset = NSMakeSize(0, 3);
            sh.shadowBlurRadius = 8;
            [sh set];

            [[NSColor colorWithCalibratedWhite:1.0 alpha:0.99] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:br xRadius:12 yRadius:12] fill];
            [[NSShadow new] set];

            NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:bh * 0.52 weight:NSFontWeightRegular],
                                     NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.1 alpha:1.0] };
            NSSize sz = [label sizeWithAttributes:attrs];
            [label drawAtPoint:NSMakePoint(NSMidX(br) - sz.width/2.0, NSMidY(br) - sz.height/2.0) withAttributes:attrs];
        }
    }
}

#pragma mark - Repeat Timers

- (void)stopRepeatTimers {
    [_backspaceInitialTimer invalidate];
    [_repeatTimer invalidate];
    [_shiftLongPressTimer invalidate];
    _backspaceInitialTimer = nil;
    _repeatTimer = nil;
    _shiftLongPressTimer = nil;
}

- (void)startBackspaceRepeatForKey:(KKey *)k {
    [self stopRepeatTimers];
    __weak KeyboardView *weakSelf = self;
    _backspaceInitialTimer = [NSTimer scheduledTimerWithTimeInterval:0.38 repeats:NO block:^(NSTimer *timer) {
        KeyboardView *s = weakSelf;
        if (!s || s.pressedKey != k || s.hoverKey != k || s.backspaceCancelled) return;
        [s.owner fireKey:k];
        s->_repeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.065 repeats:YES block:^(NSTimer *t) {
            KeyboardView *ss = weakSelf;
            if (!ss || ss.pressedKey != k || ss.hoverKey != k || ss.backspaceCancelled) {
                [t invalidate];
                return;
            }
            [ss.owner fireKey:k];
        }];
    }];
}

#pragma mark - Pointer Tracking (shared by mouse & touch)

- (void)pointerBeganAt:(NSPoint)p {
    self.pointerPoint = p;
    if (p.y >= 0.0 && p.y < [self bannerHeight]) {
        [self.owner requestAccessibilityAndOpenSettings];
        return;
    }
    KKey *k = [self keyAtPoint:p slop:0.0];
    // Small edge dead-zone so exact gaps don't randomly select a neighbor on press.
    if (k && !NSPointInRect(p, k.frame)) k = nil;

    self.pressedKey = k;
    self.hoverKey = k;
    self.backspaceCancelled = NO;
    [self setNeedsDisplay:YES];

    if (k && k.kind == KKeyShift) {
        [_shiftLongPressTimer invalidate];
        _shiftLongPressFired = NO;
        __weak KeyboardView *ws = self;
        _shiftLongPressTimer = [NSTimer scheduledTimerWithTimeInterval:0.45 repeats:NO block:^(NSTimer *t) {
            KeyboardView *ss = ws;
            if (!ss || ss.pressedKey == nil || ss.pressedKey.kind != KKeyShift) return;
            ss->_shiftLongPressFired = YES;
            [ss.owner lockShiftCaps];
        }];
    }
    if (k) {
        if (k.kind == KKeyBackspace) {
            [self.owner fireKey:k];
            [self startBackspaceRepeatForKey:k];
        } else if (k.kind != KKeyShift) {
            // Character/utility keys commit on release (iPad feel), except Backspace which starts immediately.
        }
    }
}

- (void)pointerMovedTo:(NSPoint)p {
    if (!self.pressedKey) return;
    self.pointerPoint = p;
    KKey *under = [self keyAtPoint:p slop:8.0];
    if (under != self.hoverKey) {
        self.hoverKey = under;
        // Cancel backspace repeat if finger slid off backspace; never restart automatically to prevent accidental mass delete.
        if (self.pressedKey.kind == KKeyBackspace && under != self.pressedKey) {
            self.backspaceCancelled = YES;
            [self stopRepeatTimers];
        }
        [self setNeedsDisplay:YES];
    }
}

- (void)pointerEndedAt:(NSPoint)p cancelled:(BOOL)cancelled {
    BOOL shiftLongFired = _shiftLongPressFired;
    [self stopRepeatTimers];
    KKey *downKey = self.pressedKey;
    KKey *targetKey = self.hoverKey;
    self.pressedKey = nil;
    self.hoverKey = nil;
    self.backspaceCancelled = NO;
    [self setNeedsDisplay:YES];

    if (cancelled || !downKey) return;
    if (downKey.kind == KKeyBackspace) {
        // Already fired on key-down (and repeated); nothing extra on release.
        return;
    }
    if (downKey.kind == KKeyShift && shiftLongFired) {
        _shiftLongPressFired = NO;
        return;
    }
    // Commit only if released on a valid key and not dragged completely outside that key.
    if (!targetKey) return;
    if (targetKey != downKey) {
        // iOS behavior: sliding from key A to key B before lifting activates B.
        [self.owner fireKey:targetKey];
    } else {
        [self.owner fireKey:targetKey];
    }
}

#pragma mark - AppKit Mouse Events

- (BOOL)shouldIgnoreMouseEvent {
    return ([NSDate timeIntervalSinceReferenceDate] - _lastTouchTime) < 0.25;
}

- (void)mouseDown:(NSEvent *)event {
    if ([self shouldIgnoreMouseEvent]) return;
    [self pointerBeganAt:[self convertPoint:event.locationInWindow fromView:nil]];
}
- (void)mouseDragged:(NSEvent *)event {
    if ([self shouldIgnoreMouseEvent]) return;
    [self pointerMovedTo:[self convertPoint:event.locationInWindow fromView:nil]];
}
- (void)mouseUp:(NSEvent *)event {
    if ([self shouldIgnoreMouseEvent]) return;
    [self pointerEndedAt:[self convertPoint:event.locationInWindow fromView:nil] cancelled:NO];
}
- (void)mouseExited:(NSEvent *)event {
    if (self.pressedKey) self.hoverKey = nil;
}

#pragma mark - Direct Touch Events (in case multi-touch digitizer events are delivered)

- (void)touchesBeganWithEvent:(NSEvent *)event {
    _lastTouchTime = [NSDate timeIntervalSinceReferenceDate];
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseBegan inView:self]) {
        if (!_trackedTouch) {
            _trackedTouch = t;
            [self pointerBeganAt:[t locationInView:self]];
        }
    }
}
- (void)touchesMovedWithEvent:(NSEvent *)event {
    _lastTouchTime = [NSDate timeIntervalSinceReferenceDate];
    if (!_trackedTouch) return;
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseMoved inView:self]) {
        if ([t.identity isEqual:_trackedTouch.identity]) {
            [self pointerMovedTo:[t locationInView:self]];
            break;
        }
    }
}
- (void)touchesEndedWithEvent:(NSEvent *)event {
    _lastTouchTime = [NSDate timeIntervalSinceReferenceDate];
    if (!_trackedTouch) return;
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseEnded inView:self]) {
        if ([t.identity isEqual:_trackedTouch.identity]) {
            [self pointerEndedAt:[t locationInView:self] cancelled:NO];
            _trackedTouch = nil;
            break;
        }
    }
}
- (void)touchesCancelledWithEvent:(NSEvent *)event {
    if (!_trackedTouch) return;
    [self pointerEndedAt:NSZeroPoint cancelled:YES];
    _trackedTouch = nil;
}

- (void)dealloc {
    [self stopRepeatTimers];
}

@end

#pragma mark - Non-activating Panel

@interface KeyboardPanel : NSPanel
@end

@implementation KeyboardPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (BOOL)worksWhenModal { return YES; }
@end

#pragma mark - App Delegate

@interface AppDelegate : NSObject <NSApplicationDelegate, AppDelegateActions>
@property (nonatomic, strong) KeyboardPanel *panel;
@property (nonatomic, strong) KeyboardView *keyView;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMutableArray<NSWindow *> *auxWindows;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSTimer *permTimer;
@property (nonatomic, assign) BOOL modePinned;
@property (nonatomic, assign) BOOL userHiddenManual;
@property (nonatomic, assign) BOOL axTrusted;
@property (nonatomic, assign) KShiftMode shiftMode;
@property (nonatomic, assign) KPageMode pageMode;
@property (nonatomic, assign) NSTimeInterval lastShiftTapTime;
@property (nonatomic, assign) pid_t observedPid;
@property (nonatomic, assign) BOOL hasObservedPid;
@property (nonatomic, assign) AXObserverRef appObserver;
@property (nonatomic, assign) AXUIElementRef suppressedEl;
@property (nonatomic, assign) CGEventSourceRef eventSource;
@property (nonatomic, assign) EventHotKeyRef hotKeyRef;
@property (nonatomic, copy) void (^selfTestCompletion)(void);
@end

static AppDelegate *gSharedDelegate = nil;

static void AXFocusObserverCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
    id<AppDelegateActions> delegate = (__bridge AppDelegate *)refcon;
    if (!delegate) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        // Small debounce: apps update text focus slightly after window focus.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [delegate refreshAutoVisibility];
            [delegate ensureAXObserverOnFrontmostApp];
        });
    });
}

static OSStatus HotKeyEventHandler(EventHandlerCallRef nextHandler, EventRef event, void *userData) {
    id<AppDelegateActions> delegate = (__bridge AppDelegate *)userData;
    if (delegate) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate toggleFromExternalTrigger];
        });
    }
    return noErr;
}

static void TISChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    id<AppDelegateActions> delegate = (__bridge AppDelegate *)observer;
    if (!delegate) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate refreshInputSourceLabels];
    });
}

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    if (self.panel) return;
    gSharedDelegate = self;
    self.auxWindows = [NSMutableArray array];
    self.shiftMode = KShiftOff;
    self.pageMode = KPageLetters;
    self.lastShiftTapTime = 0;
    self.axTrusted = AXIsProcessTrusted();
    self.modePinned = [[NSUserDefaults standardUserDefaults] boolForKey:kDefaultsPinnedKey];

    _eventSource = CGEventSourceCreate(kCGEventSourceStatePrivate);

    NSRect screenFrame = [self targetScreen].frame;
    CGFloat keyAreaH = round(MIN(360.0, MAX(245.0, screenFrame.size.height * 0.34)));
    CGFloat bannerH = self.axTrusted ? 0.0 : 30.0;
    CGFloat totalH = keyAreaH + bannerH;

    NSRect panelFrame = NSMakeRect(NSMinX(screenFrame), NSMinY(screenFrame), screenFrame.size.width, totalH);
    self.panel = [[KeyboardPanel alloc] initWithContentRect:panelFrame
                                                  styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
    self.panel.level = NSFloatingWindowLevel + 1;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorIgnoresCycle;
    self.panel.opaque = NO;
    self.panel.backgroundColor = NSColor.clearColor;
    self.panel.hasShadow = NO;
    self.panel.hidesOnDeactivate = NO;
    self.panel.becomesKeyOnlyIfNeeded = YES;
    self.panel.releasedWhenClosed = NO;
    self.panel.ignoresMouseEvents = NO;
    self.panel.acceptsMouseMovedEvents = YES;

    self.keyView = [[KeyboardView alloc] initWithFrame:NSMakeRect(0, 0, panelFrame.size.width, panelFrame.size.height) owner:self];
    self.keyView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.keyView.axTrusted = self.axTrusted;
    self.panel.contentView = self.keyView;

    [self setupStatusItem];
    [self registerHotKey];
    [self registerTISObserver];
    [self observeWorkspaceNotifications];

    [self refreshInputSourceLabels];
    [self refreshAutoVisibility];

    // Request Accessibility permission prompt once at startup (shows standard macOS dialog if unregistered).
    if (!self.axTrusted) {
        [self requestAccessibilityPromptOnly];
    }

    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.30 target:self selector:@selector(onPollTimer) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
}

- (NSScreen *)targetScreen {
    // Prefer screen containing mouse location (usually main landscape panel), fallback to mainScreen.
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *s in NSScreen.screens) {
        if (NSPointInRect(mouse, s.frame)) return s;
    }
    return NSScreen.mainScreen ?: NSScreen.screens.firstObject;
}

- (void)positionPanelOnScreen {
    if (!self.panel || self.panel.isVisible) {
        // Reposition even when hidden so next show is correctly placed.
    }
    NSScreen *s = [self targetScreen];
    if (!s) return;
    NSRect sf = s.frame;
    CGFloat oldBannerH = self.keyView.bannerHeight;
    CGFloat keyAreaH = round(MIN(360.0, MAX(245.0, sf.size.height * 0.34)));
    CGFloat newH = keyAreaH + oldBannerH;
    NSRect nf = NSMakeRect(NSMinX(sf), NSMinY(sf), sf.size.width, newH);
    [self.panel setFrame:nf display:YES];
    [self.keyView setFrame:NSMakeRect(0, 0, nf.size.width, nf.size.height)];
    [self.keyView layoutKeys];
}

#pragma mark - Status Item & Menu

- (NSImage *)makeKeyboardStatusIcon {
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(20, 16)];
    [img lockFocus];
    NSBezierPath *rect = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0.5, 0.5, 19, 15) xRadius:3 yRadius:3];
    [[NSColor labelColor] setStroke];
    rect.lineWidth = 1.5;
    [rect stroke];
    [[NSColor labelColor] setFill];
    for (int r = 0; r < 2; r++) {
        for (int c = 0; c < 5; c++) {
            NSRectFill(NSMakeRect(3 + c*3, 10 - r*4, 2, 2));
        }
    }
    NSRectFill(NSMakeRect(5, 3, 10, 1.8));
    [img unlockFocus];
    img.template = YES;
    return img;
}

- (void)setupStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    self.statusItem.button.image = [self makeKeyboardStatusIcon];
    [self rebuildMenu];
}

- (void)rebuildMenu {
    NSMenu *menu = [NSMenu new];

    NSMenuItem *toggle = [[NSMenuItem alloc] initWithTitle:(self.panel.isVisible ? @"隐藏键盘（⌥⌘K）" : @"显示键盘（⌥⌘K）")
                                                   action:@selector(toggleFromExternalTrigger) keyEquivalent:@"k"];
    toggle.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    toggle.target = self;
    [menu addItem:toggle];

    NSMenuItem *autoItem = [[NSMenuItem alloc] initWithTitle:@"智能跟随输入框（自动呼出/收起）"
                                                    action:@selector(selectAutoMode) keyEquivalent:@""];
    autoItem.target = self;
    autoItem.state = self.modePinned ? NSControlStateValueOff : NSControlStateValueOn;
    [menu addItem:autoItem];

    NSMenuItem *pinItem = [[NSMenuItem alloc] initWithTitle:@"常驻显示（不自动收起）"
                                                   action:@selector(selectPinnedMode) keyEquivalent:@""];
    pinItem.target = self;
    pinItem.state = self.modePinned ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:pinItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSString *axStatus = self.axTrusted ? @"辅助功能权限：已授权 ✓" : @"辅助功能权限：未授权（点击去开启）";
    NSMenuItem *axItem = [[NSMenuItem alloc] initWithTitle:axStatus action:@selector(requestAccessibilityAndOpenSettings) keyEquivalent:@""];
    axItem.target = self;
    [menu addItem:axItem];

    NSMenuItem *testItem = [[NSMenuItem alloc] initWithTitle:@"打开文本测试框（试打键盘）" action:@selector(openTestPad) keyEquivalent:@""];
    testItem.target = self;
    [menu addItem:testItem];

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出键盘" action:@selector(quitApp) keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)selectAutoMode {
    self.modePinned = NO;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kDefaultsPinnedKey];
    self.userHiddenManual = NO;
    [self clearSuppressedElement];
    [self rebuildMenu];
    [self refreshAutoVisibility];
}

- (void)selectPinnedMode {
    self.modePinned = YES;
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kDefaultsPinnedKey];
    self.userHiddenManual = NO;
    [self clearSuppressedElement];
    [self rebuildMenu];
    [self refreshAutoVisibility];
}

- (void)quitApp {
    [NSApp terminate:nil];
}

- (void)openTestPad {
    NSRect screen = [self targetScreen].visibleFrame;
    NSRect r = NSMakeRect(NSMidX(screen) - 240, NSMaxY(screen) - 300, 480, 160);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:r
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered defer:NO];
    w.title = @"键盘测试输入框";
    w.hidesOnDeactivate = NO;
    w.releasedWhenClosed = NO;
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(16, 60, 448, 44)];
    tf.placeholderString = @"点这里输入文字试试...";
    [[w contentView] addSubview:tf];
    [self.auxWindows addObject:w];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(auxWindowWillClose:) name:NSWindowWillCloseNotification object:w];
    [self clearSuppressedElement];
    self.userHiddenManual = NO;
    [[NSApplication sharedApplication] activateIgnoringOtherApps:YES];
    [w makeKeyAndOrderFront:nil];
    [w makeFirstResponder:tf];
    [self refreshAutoVisibility];
}

- (void)auxWindowWillClose:(NSNotification *)n {
    NSWindow *w = n.object;
    [self.auxWindows removeObject:w];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:NSWindowWillCloseNotification object:w];
}

#pragma mark - Hotkey (Carbon, works without Accessibility trust)

- (void)registerHotKey {
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallApplicationEventHandler(&HotKeyEventHandler, 1, &spec, (__bridge void *)self, NULL);
    EventHotKeyID hkID = { kHotKeyIDValue, 1 };
    RegisterEventHotKey(kVK_ANSI_K, (UInt32)(cmdKey | optionKey), hkID, GetApplicationEventTarget(), 0, &_hotKeyRef);
}

- (void)registerTISObserver {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDistributedCenter(), (__bridge const void *)self,
                                    TISChangedCallback, (CFStringRef)kTISNotifySelectedKeyboardInputSourceChanged,
                                    NULL, kNilOptions);
}

- (void)observeWorkspaceNotifications {
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(onWorkspaceActivation:)
                                                               name:NSWorkspaceDidActivateApplicationNotification
                                                             object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onScreenParametersChanged:)
                                                 name:NSApplicationDidChangeScreenParametersNotification
                                               object:nil];

    // Global mouse-down monitor lets users re-tap an already-focused text field to bring the keyboard back
    // (AX does not fire kAXFocusedUIElementChanged when re-tapping an already focused field).
    __weak AppDelegate *weakSelf = self;
    [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^(NSEvent *event) {
        AppDelegate *s = weakSelf;
        if (!s || !s.panel) return;
        NSPoint loc = [NSEvent mouseLocation];
        if (NSPointInRect(loc, s.panel.frame)) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.14 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (s-> _suppressedEl != NULL) {
                [s clearSuppressedElement];
                [s refreshAutoVisibility];
            }
        });
    }];
}

- (void)onWorkspaceActivation:(NSNotification *)n {
    self.userHiddenManual = NO;
    [self clearSuppressedElement];
    [self ensureAXObserverOnFrontmostApp];
    [self refreshAutoVisibility];
}

- (void)onScreenParametersChanged:(NSNotification *)n {
    [self positionPanelOnScreen];
}

#pragma mark - Accessibility Helpers & Auto Visibility

- (void)requestAccessibilityPromptOnly {
    NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
    BOOL trusted = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    self.axTrusted = trusted;
    self.keyView.axTrusted = trusted;
}

- (void)requestAccessibilityAndOpenSettings {
    [self requestAccessibilityPromptOnly];
    NSURL *url = [NSURL URLWithString:kSettingsPaneURL];
    [[NSWorkspace sharedWorkspace] openURL:url];
    [self refreshAutoVisibility];
}

- (void)ensureAXObserverOnFrontmostApp {
    if (!self.axTrusted) return;
    NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
    if (!front) return;
    pid_t pid = front.processIdentifier;
    if (pid == getpid()) {
        // Our test field is active — no observer needed on ourselves.
    }
    if (self.hasObservedPid && self.observedPid == pid && self.appObserver != NULL) return;

    if (self.appObserver) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(self.appObserver), kCFRunLoopCommonModes);
        CFRelease(self.appObserver);
        self.appObserver = NULL;
        self.hasObservedPid = NO;
    }

    AXObserverRef obs = NULL;
    if (AXObserverCreate(pid, AXFocusObserverCallback, &obs) == kAXErrorSuccess && obs) {
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        if (appEl) {
            AXObserverAddNotification(obs, appEl, kAXFocusedUIElementChangedNotification, (__bridge void *)self);
            AXObserverAddNotification(obs, appEl, kAXFocusedWindowChangedNotification, (__bridge void *)self);
            CFRelease(appEl);
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);
        self.appObserver = obs;
        self.observedPid = pid;
        self.hasObservedPid = YES;
    }
}

- (void)clearSuppressedElement {
    if (self.suppressedEl) {
        CFRelease(self.suppressedEl);
        self.suppressedEl = NULL;
    }
}

- (AXUIElementRef)copyFocusedElement {
    if (!self.axTrusted) return NULL;
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    AXUIElementRef focused = NULL;
    if (AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, (CFTypeRef *)&focused) != kAXErrorSuccess) {
        focused = NULL;
    }
    CFRelease(sys);
    if (focused && CFGetTypeID(focused) != AXUIElementGetTypeID()) {
        CFRelease(focused);
        return NULL;
    }
    return focused;
}

- (BOOL)isEditableElement:(AXUIElementRef)el {
    if (!el) return NO;
    pid_t pid = 0;
    if (AXUIElementGetPid(el, &pid) == kAXErrorSuccess && pid == getpid() && !self.selfTestCompletion) {
        // Our own keyboard window never holds focus anyway; allow self-test window below via role.
    }

    NSString *role = SafeCopyCFString(el, kAXRoleAttribute);
    NSString *subrole = SafeCopyCFString(el, kAXSubroleAttribute);
    if (!role) return NO;

    NSSet *blacklist = [NSSet setWithObjects:@"AXButton", @"AXMenuItem", @"AXMenuBarItem", @"AXMenu",
                        @"AXMenuBar", @"AXScrollBar", @"AXSlider", @"AXRadioButton", @"AXCheckBox",
                        @"AXStaticText", @"AXLink", @"AXToolbar", @"AXWindow", @"AXSheet", @"AXPopOver",
                        @"AXDockItem", @"AXImage", @"AXOutlineRow", @"AXRow", nil];
    if ([blacklist containsObject:role]) {
        BOOL found = NO;
        BOOL editable = SafeCopyCFBool(el, CFSTR("AXEditable"), &found);
        return found && editable;
    }

    if ([subrole isEqualToString:@"AXSearchField"]) return YES;

    if ([role isEqualToString:@"AXTextField"] || [role isEqualToString:@"AXTextArea"] || [role isEqualToString:@"AXComboBox"]) {
        return YES;
    }

    BOOL found = NO;
    if (SafeCopyCFBool(el, CFSTR("AXEditable"), &found) && found) return YES;

    // Web contenteditable or rich text editors: check value settable + selected range presence.
    Boolean settable = false;
    if (AXUIElementIsAttributeSettable(el, kAXValueAttribute, &settable) == kAXErrorSuccess && settable) {
        return YES;
    }
    return NO;
}

- (void)onPollTimer {
    BOOL trusted = AXIsProcessTrusted();
    if (trusted != self.axTrusted) {
        self.axTrusted = trusted;
        self.keyView.axTrusted = trusted;
        if (trusted) [self ensureAXObserverOnFrontmostApp];
        [self rebuildMenu];
        [self positionPanelOnScreen];
        [self.keyView setNeedsDisplay:YES];
    }
    [self refreshAutoVisibility];
}

- (void)refreshAutoVisibility {
    [self ensureAXObserverOnFrontmostApp];

    BOOL targetVisible = YES;
    if (self.modePinned) {
        [self clearSuppressedElement];
        targetVisible = !self.userHiddenManual;
    } else if (!self.axTrusted) {
        // Before permission is granted, stay visible so user can see/use the keyboard and reach Settings.
        targetVisible = YES;
    } else {
        AXUIElementRef el = [self copyFocusedElement];
        BOOL editable = [self isEditableElement:el];
        if (editable) {
            if (self.suppressedEl && el && CFEqual(self.suppressedEl, el)) {
                targetVisible = NO; // user dismissed for this exact field; stay hidden
            } else {
                targetVisible = YES;
                if (self.suppressedEl) [self clearSuppressedElement];
            }
        } else {
            targetVisible = NO;
            if (self.suppressedEl) [self clearSuppressedElement];
        }
        if (el) CFRelease(el);
    }

    if (targetVisible) {
        self.panel.alphaValue = 1.0;
        [self.panel orderFrontRegardless];
    } else {
        [self.panel orderOut:nil];
    }
    [self rebuildMenu];
}

- (void)dismissKeyboard {
    if (self.modePinned) {
        self.userHiddenManual = YES;
    } else if (self.axTrusted) {
        AXUIElementRef el = [self copyFocusedElement];
        [self clearSuppressedElement];
        self.suppressedEl = el; // already retained (+1 from copy)
        self.userHiddenManual = NO;
    } else {
        self.modePinned = YES;
        self.userHiddenManual = YES;
    }
    [self refreshAutoVisibility];
}

- (void)toggleFromExternalTrigger {
    if (self.panel.isVisible) {
        // Toggle hides via pinned manual hide so auto-poll doesn't immediately undo it.
        if (!self.modePinned) {
            self.modePinned = YES;
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kDefaultsPinnedKey];
        }
        self.userHiddenManual = YES;
        [self rebuildMenu];
        [self refreshAutoVisibility];
    } else {
        self.userHiddenManual = NO;
        [self clearSuppressedElement];
        if (self.modePinned) {
            // Bring back as pinned temporarily; user can pick 智能 in menu.
        }
        [self rebuildMenu];
        [self refreshAutoVisibility];
    }
}

#pragma mark - Input Source (TIS) & Labels

- (void)refreshInputSourceLabels {
    TISInputSourceRef cur = TISCopyCurrentKeyboardInputSource();
    NSString *name = cur ? TISStringProp(cur, kTISPropertyLocalizedName) : nil;
    if (!name.length) name = @"ABC";
    // Shorten Pinyin labels for the spacebar.
    NSString *shortName = name;
    if ([name rangeOfString:@"拼音"].location != NSNotFound) shortName = @"简体拼音";
    self.keyView.spaceLabel = shortName;
    if (cur) CFRelease(cur);
}

- (BOOL)currentIsChineseInput {
    TISInputSourceRef cur = TISCopyCurrentKeyboardInputSource();
    if (!cur) return NO;
    NSString *srcID = TISStringProp(cur, kTISPropertyInputSourceID) ?: @"";
    NSString *modeID = TISStringProp(cur, kTISPropertyInputModeID) ?: @"";
    NSString *type = TISStringProp(cur, kTISPropertyInputSourceType) ?: @"";
    CFRelease(cur);
    if ([srcID rangeOfString:@"SCIM"].location != NSNotFound || [modeID rangeOfString:@"SCIM"].location != NSNotFound) return YES;
    if ([type isEqualToString:(__bridge NSString *)kTISTypeKeyboardInputMode]) return YES;
    return NO;
}

- (TISInputSourceRef)copyEnglishSource {
    NSArray *list = CFBridgingRelease(TISCreateInputSourceList(NULL, false));
    TISInputSourceRef firstLayout = NULL;
    for (id obj in list) {
        TISInputSourceRef src = (__bridge TISInputSourceRef)obj;
        NSString *srcID = TISStringProp(src, kTISPropertyInputSourceID) ?: @"";
        NSString *type = TISStringProp(src, kTISPropertyInputSourceType) ?: @"";
        if ([srcID isEqualToString:@"com.apple.keylayout.ABC"]) {
            CFRetain(src);
            return src;
        }
        if (!firstLayout && [type isEqualToString:(__bridge NSString *)kTISTypeKeyboardLayout]) {
            CFBooleanRef ascii = (CFBooleanRef)TISGetInputSourceProperty(src, kTISPropertyInputSourceIsASCIICapable);
            if (!ascii || CFBooleanGetValue(ascii)) firstLayout = src;
        }
    }
    if (firstLayout) CFRetain(firstLayout);
    return firstLayout;
}

- (TISInputSourceRef)copyChineseSource {
    NSArray *list = CFBridgingRelease(TISCreateInputSourceList(NULL, false));
    TISInputSourceRef fallback = NULL;
    for (id obj in list) {
        TISInputSourceRef src = (__bridge TISInputSourceRef)obj;
        NSString *srcID = TISStringProp(src, kTISPropertyInputSourceID) ?: @"";
        NSString *modeID = TISStringProp(src, kTISPropertyInputModeID) ?: @"";
        if ([modeID isEqualToString:@"com.apple.inputmethod.SCIM.ITABC"]) {
            CFRetain(src);
            return src;
        }
        if (!fallback && [srcID rangeOfString:@"inputmethod.SCIM"].location != NSNotFound && modeID.length > 0) {
            fallback = src;
        }
    }
    if (fallback) CFRetain(fallback);
    return fallback;
}

- (void)switchInputLanguage {
    BOOL isZH = [self currentIsChineseInput];
    if (isZH) {
        TISInputSourceRef en = [self copyEnglishSource];
        if (en) {
            TISSelectInputSource(en);
            CFRelease(en);
        }
    } else {
        TISInputSourceRef zh = [self copyChineseSource];
        if (zh) {
            TISSelectInputSource(zh);
            CFRelease(zh);
        } else {
            // Fallback: Caps Lock toggles Latin/Pinyin on macOS when a CJK input method is active.
            [self postKeyCode:kVK_CapsLock flags:0];
        }
    }
    __weak AppDelegate *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshInputSourceLabels];
        [weakSelf.keyView setNeedsDisplay:YES];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshInputSourceLabels];
        [weakSelf.keyView setNeedsDisplay:YES];
    });
}

#pragma mark - CGEvent Injection

- (void)postKeyCode:(CGKeyCode)code flags:(CGEventFlags)flags {
    if (!self.eventSource) self.eventSource = CGEventSourceCreate(kCGEventSourceStatePrivate);
    CGEventRef down = CGEventCreateKeyboardEvent(self.eventSource, code, true);
    CGEventRef up = CGEventCreateKeyboardEvent(self.eventSource, code, false);
    if (down) {
        CGEventSetFlags(down, flags);
        CGEventSetIntegerValueField(down, kCGKeyboardEventAutorepeat, 0);
        CGEventPost(kCGSessionEventTap, down);
        CFRelease(down);
    }
    usleep(2000);
    if (up) {
        CGEventSetFlags(up, flags);
        CGEventSetIntegerValueField(up, kCGKeyboardEventAutorepeat, 0);
        CGEventPost(kCGSessionEventTap, up);
        CFRelease(up);
    }
}

- (void)postUnicodeString:(NSString *)text {
    if (!text.length) return;
    NSUInteger len = text.length;
    UniChar *buf = (UniChar *)calloc(len, sizeof(UniChar));
    [text getCharacters:buf range:NSMakeRange(0, len)];

    if (!self.eventSource) self.eventSource = CGEventSourceCreate(kCGEventSourceStatePrivate);
    CGEventRef down = CGEventCreateKeyboardEvent(self.eventSource, 0, true);
    CGEventRef up = CGEventCreateKeyboardEvent(self.eventSource, 0, false);
    if (down) {
        CGEventKeyboardSetUnicodeString(down, (UniCharCount)len, buf);
        CGEventSetFlags(down, 0);
        CGEventPost(kCGSessionEventTap, down);
        CFRelease(down);
    }
    usleep(2000);
    if (up) {
        CGEventKeyboardSetUnicodeString(up, (UniCharCount)len, buf);
        CGEventSetFlags(up, 0);
        CGEventPost(kCGSessionEventTap, up);
        CFRelease(up);
    }
    free(buf);
}

- (void)sendCharText:(NSString *)text keyCode:(int)explicitKeyCode shiftActive:(BOOL)shiftActive {
    if (explicitKeyCode >= 0) {
        CGEventFlags flags = shiftActive ? kCGEventFlagMaskShift : 0;
        [self postKeyCode:(CGKeyCode)explicitKeyCode flags:flags];
        return;
    }
    if (text.length == 1) {
        unichar c = [text characterAtIndex:0];
        BOOL needShift = NO;
        int code = KeyCodeForChar(c, &needShift);
        if (code >= 0) {
            CGEventFlags flags = needShift ? kCGEventFlagMaskShift : 0;
            [self postKeyCode:(CGKeyCode)code flags:flags];
            return;
        }
    }
    [self postUnicodeString:text];
}

#pragma mark - Key Action Execution

- (void)lockShiftCaps {
    self.shiftMode = KShiftCaps;
    self.keyView.shiftMode = self.shiftMode;
}

- (void)fireKey:(KKey *)k {
    if (!k) return;

    // Shift one-shot / double-tap caps lock.
    if (k.kind == KKeyShift) {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (self.shiftMode == KShiftCaps) {
            self.shiftMode = KShiftOff;
        } else if ((now - self.lastShiftTapTime) < 0.35 && self.shiftMode == KShiftOn) {
            self.shiftMode = KShiftCaps;
            self.lastShiftTapTime = 0;
        } else {
            self.shiftMode = (self.shiftMode == KShiftOff) ? KShiftOn : KShiftOff;
            self.lastShiftTapTime = now;
        }
        self.keyView.shiftMode = self.shiftMode;
        return;
    }

    BOOL shiftActive = (self.shiftMode != KShiftOff);
    switch (k.kind) {
        case KKeyChar: {
            if (k.explicitKeyCode >= 0) {
                [self sendCharText:k.text keyCode:k.explicitKeyCode shiftActive:NO];
            } else {
                NSString *resolved = k.text;
                if (shiftActive && self.pageMode == KPageLetters) {
                    resolved = [k.text uppercaseString];
                } else if (shiftActive && self.pageMode == KPageSymbols1 && k.shiftText) {
                    resolved = k.shiftText;
                }
                [self sendCharText:resolved keyCode:-1 shiftActive:shiftActive];
            }
            break;
        }
        case KKeyBackspace:
            [self postKeyCode:kVK_Delete flags:0];
            break;
        case KKeySpace:
            [self postKeyCode:kVK_Space flags:0];
            break;
        case KKeyReturn:
            [self postKeyCode:kVK_Return flags:0];
            break;
        case KKeyTab:
            [self postKeyCode:kVK_Tab flags:0];
            break;
        case KKeyPageSwitch: {
            KPageMode next = KPageLetters;
            if (self.pageMode == KPageLetters) next = KPageSymbols1;
            else if (self.pageMode == KPageSymbols1) next = KPageSymbols2;
            else next = KPageLetters;
            self.pageMode = next;
            self.keyView.pageMode = next;
            break;
        }
        case KKeyLang:
            [self switchInputLanguage];
            break;
        case KKeyDismiss:
            [self dismissKeyboard];
            break;
        default:
            break;
    }

    // Auto-release one-shot Shift after typing a key that consumes it.
    if (shiftActive && self.shiftMode == KShiftOn &&
        (k.kind == KKeyChar || k.kind == KKeySpace || k.kind == KKeyReturn || k.kind == KKeyBackspace)) {
        self.shiftMode = KShiftOff;
        self.keyView.shiftMode = self.shiftMode;
    }
}

#pragma mark - Long-press Shift (via tracking in view not needed; double-tap handled)

#pragma mark - CLI Self-Test & Offscreen Rendering

- (void)applicationWillTerminate:(NSNotification *)notification {
    if (self.appObserver) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(self.appObserver), kCFRunLoopCommonModes);
        CFRelease(self.appObserver);
        self.appObserver = NULL;
    }
    if (self.suppressedEl) CFRelease(self.suppressedEl);
    if (self.eventSource) CFRelease(self.eventSource);
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDistributedCenter(), (__bridge const void *)self, NULL, NULL);
}

@end

#pragma mark - Main & Self-test Runner

static void WriteLog(NSString *path, NSMutableString *log, NSString *line) {
    NSLog(@"%@", line);
    [log appendFormat:@"%@\n", line];
    [log writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSData *RenderViewPNG(NSView *view, NSRect bounds) {
    NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:bounds];
    [view cacheDisplayInRect:bounds toBitmapImageRep:rep];
    return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *renderPrefix = nil;
        NSString *selfTestLogPath = nil;
        for (int i = 1; i < argc; i++) {
            NSString *a = [NSString stringWithUTF8String:argv[i]];
            if ([a isEqualToString:@"--render-test"] && i + 1 < argc) {
                renderPrefix = [NSString stringWithUTF8String:argv[++i]];
            } else if ([a isEqualToString:@"--self-test-cgevent"] && i + 1 < argc) {
                selfTestLogPath = [NSString stringWithUTF8String:argv[++i]];
            }
        }

        if (renderPrefix) {
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

            NSScreen *screen = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
            NSRect sf = screen ? screen.frame : NSMakeRect(0, 0, 1440, 900);

            // Build a temporary AppDelegate just for keyboard view state, without starting timers/poll.
            AppDelegate *d = [AppDelegate new];
            NSRect panelRect = NSMakeRect(NSMinX(sf), NSMinY(sf), sf.size.width, round(MIN(360.0, MAX(245.0, sf.size.height * 0.34))));
            KeyboardView *kv = [[KeyboardView alloc] initWithFrame:NSMakeRect(0, 0, panelRect.size.width, panelRect.size.height) owner:d];
            kv.axTrusted = YES; // Render clean keyboard layout without banner (and also render banner version if desired).
            [kv layoutKeys];
            kv.shiftMode = KShiftOff;
            kv.pageMode = KPageLetters;
            kv.spaceLabel = @"ABC";

            // Simulate pressing 'g' for pop-up bubble preview on a separate render.
            NSData *png1 = RenderViewPNG(kv, kv.bounds);
            [png1 writeToFile:[renderPrefix stringByAppendingString:@"_letters.png"] atomically:YES];

            // Pressed 'g' preview render.
            KKey *gKey = nil;
            for (KKey *k in kv.rows[0]) if ([k.text isEqualToString:@"g"]) gKey = k;
            kv.pressedKey = gKey;
            kv.hoverKey = gKey;
            NSData *pngBubble = RenderViewPNG(kv, kv.bounds);
            [pngBubble writeToFile:[renderPrefix stringByAppendingString:@"_bubble.png"] atomically:YES];
            kv.pressedKey = nil;
            kv.hoverKey = nil;

            // Symbols page 1 with Shift active.
            kv.pageMode = KPageSymbols1;
            kv.shiftMode = KShiftOn;
            [kv rebuildKeysPreservingFrames];
            NSData *png2 = RenderViewPNG(kv, kv.bounds);
            [png2 writeToFile:[renderPrefix stringByAppendingString:@"_symbols.png"] atomically:YES];

            // Also a full-screen mock composite showing docked keyboard placement on actual screen resolution.
            CGFloat mockScale = MIN(1.0, 1600.0 / sf.size.width);
            NSRect mockScreenRect = NSMakeRect(0, 0, floor(sf.size.width * mockScale), floor(sf.size.height * mockScale));
            NSBitmapImageRep *comp = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                                pixelsWide:(NSInteger)mockScreenRect.size.width
                                                                                pixelsHigh:(NSInteger)mockScreenRect.size.height
                                                                             bitsPerSample:8
                                                                           samplesPerPixel:4
                                                                                  hasAlpha:YES
                                                                                  isPlanar:NO
                                                                            colorSpaceName:NSCalibratedRGBColorSpace
                                                                               bytesPerRow:0
                                                                              bitsPerPixel:0];
            [NSGraphicsContext saveGraphicsState];
            NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:comp];
            [NSGraphicsContext setCurrentContext:ctx];
            ctx.imageInterpolation = NSImageInterpolationHigh;
            // Desktop gradient-ish background + sample text editor window.
            [[NSColor colorWithCalibratedRed:0.16 green:0.24 blue:0.36 alpha:1.0] setFill];
            NSRectFill(mockScreenRect);
            NSRect winR = NSMakeRect(40*mockScale, mockScreenRect.size.height - 70*mockScale - (mockScreenRect.size.height - panelRect.size.height*mockScale - 90*mockScale) - 40*mockScale,
                                     mockScreenRect.size.width - 80*mockScale, mockScreenRect.size.height - panelRect.size.height*mockScale - 130*mockScale);
            [[NSColor colorWithCalibratedWhite:0.96 alpha:1.0] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:winR xRadius:10 yRadius:10] fill];
            NSString *sample = @"TextEdit — iPad Keyboard Preview";
            [sample drawAtPoint:NSMakePoint(NSMinX(winR) + 18, NSMaxY(winR) - 30) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:15], NSForegroundColorAttributeName: NSColor.darkGrayColor }];

            // Draw the clean letters keyboard view scaled to bottom of mock screen.
            kv.shiftMode = KShiftOff;
            kv.pageMode = KPageLetters;
            [kv rebuildKeysPreservingFrames];
            NSData *cleanPNG = RenderViewPNG(kv, kv.bounds);
            NSImage *cleanImg = [[NSImage alloc] initWithData:cleanPNG];
            NSRect destR = NSMakeRect(0, 0, mockScreenRect.size.width, panelRect.size.height * mockScale);
            [cleanImg drawInRect:destR fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];

            [NSGraphicsContext restoreGraphicsState];
            NSData *compPNG = [comp representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            [compPNG writeToFile:[renderPrefix stringByAppendingString:@"_composite.png"] atomically:YES];

            NSLog(@"Rendered keyboard previews to prefix %@", renderPrefix);
            return 0;
        }

        if (selfTestLogPath) {
            NSApplication *app = [NSApplication sharedApplication];
            [app setActivationPolicy:NSApplicationActivationPolicyRegular];
            AppDelegate *d = [AppDelegate new];
            app.delegate = d;

            NSMutableString *log = [NSMutableString string];
            __block NSInteger passed = 0, total = 0;
            void (^check)(NSString *, BOOL, NSString *) = ^(NSString *name, BOOL ok, NSString *detail) {
                total++;
                if (ok) passed++;
                WriteLog(selfTestLogPath, log, [NSString stringWithFormat:@"[%@] %@ — %@", ok ? @"PASS" : @"FAIL", name, detail ?: @""]);
            };

            // Layout self-checks don't need display focus.
            NSRect testR = NSMakeRect(0, 0, 1440, 310);
            KeyboardView *testKv = [[KeyboardView alloc] initWithFrame:testR owner:d];
            testKv.axTrusted = YES;
            [testKv layoutKeys];
            BOOL noOverlap = YES, insideBounds = YES, weightsOK = YES;
            for (NSArray<KKey *> *r in testKv.rows) {
                CGFloat sum = 0;
                for (NSUInteger i = 0; i < r.count; i++) {
                    KKey *k = r[i];
                    sum += k.weight;
                    NSRect f = k.frame;
                    if (NSMinX(f) < -0.5 || NSMaxX(f) > NSMaxX(testKv.bounds) + 0.5 || NSMinY(f) < -0.5 || NSMaxY(f) > NSMaxY(testKv.bounds) + 0.5) {
                        insideBounds = NO;
                    }
                    for (NSUInteger j = i + 1; j < r.count; j++) {
                        if (NSIntersectsRect(f, r[j].frame)) noOverlap = NO;
                    }
                }
                if (fabs(sum - 13.0) > 0.02) weightsOK = NO;
            }
            check(@"layout_no_overlap", noOverlap, @"all 4 rows non-overlapping");
            check(@"layout_inside_bounds", insideBounds, @"all keys inside view bounds");
            check(@"layout_row_weights_13u", weightsOK, @"every row sums to 13.0u");

            BOOL bottomRightDismiss = NO;
            NSArray<KKey *> *bottomRow = testKv.rows.lastObject;
            KKey *lastKey = bottomRow.lastObject;
            bottomRightDismiss = (lastKey.kind == KKeyDismiss && NSMaxX(lastKey.frame) >= NSMaxX(testKv.bounds) - 11.0);
            check(@"bottom_right_dismiss_key", bottomRightDismiss, @"bottom-right wide key is KKeyDismiss");

            // Now run AppDelegate normally and test live TIS + CGEvent into our own focused NSTextField.
            [app finishLaunching];
            [d applicationDidFinishLaunching:(NSNotification *)[NSNull null]];

            // Test TIS switch independently of AX focus.
            BOOL startZH = [d currentIsChineseInput];
            TISInputSourceRef before = TISCopyCurrentKeyboardInputSource();
            NSString *beforeID = before ? TISStringProp(before, kTISPropertyInputSourceID) : @"";
            if (before) CFRelease(before);
            [d switchInputLanguage];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                BOOL afterZH = [d currentIsChineseInput];
                TISInputSourceRef mid = TISCopyCurrentKeyboardInputSource();
                NSString *midID = mid ? TISStringProp(mid, kTISPropertyInputSourceID) : @"";
                if (mid) CFRelease(mid);
                check(@"tis_language_toggle_changed_source", afterZH != startZH, [NSString stringWithFormat:@"before=%@(%d) after=%@(%d)", beforeID, startZH, midID, afterZH]);
                // Switch back to original state.
                [d switchInputLanguage];

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    BOOL restoredZH = [d currentIsChineseInput];
                    check(@"tis_language_restored", restoredZH == startZH, [NSString stringWithFormat:@"restored ZH=%d expected %d", restoredZH, startZH]);

                    // Ensure English (ABC) layout active for deterministic keystroke tests.
                    TISInputSourceRef en = [d copyEnglishSource];
                    if (en) { TISSelectInputSource(en); CFRelease(en); }
                    [d refreshInputSourceLabels];

                    // Build own focused test window.
                    NSRect sr = [d targetScreen].visibleFrame;
                    NSRect wr = NSMakeRect(NSMidX(sr) - 200, NSMidY(sr) - 60, 460, 140);
                    NSWindow *tw = [[NSWindow alloc] initWithContentRect:wr
                                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                                backing:NSBackingStoreBuffered defer:NO];
                    tw.title = @"NT01 Keyboard SelfTest";
                    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(16, 45, 428, 44)];
                    tf.stringValue = @"";
                    [[tw contentView] addSubview:tf];
                    [tw makeKeyAndOrderFront:nil];
                    [app activateIgnoringOtherApps:YES];
                    [tw makeFirstResponder:tf];


                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [tw makeFirstResponder:tf];
                        tf.stringValue = @"";

                        // Check non-focus-stealing: orderFront keyboard panel and see if our test window remains key (it should stay key, keyboard must NOT take key).
                        [d selectPinnedMode]; // force panel visible
                        [d.panel orderFrontRegardless];
                        BOOL testWinStillKey = [tw isKeyWindow];
                        check(@"panel_does_not_steal_key_window", testWinStillKey, [NSString stringWithFormat:@"testWin.isKeyWindow=%d", testWinStillKey]);

                        // Find key helpers from a fresh letters view model.
                        d.pageMode = KPageLetters;
                        d.keyView.pageMode = KPageLetters;
                        d.shiftMode = KShiftOff;
                        d.keyView.shiftMode = KShiftOff;

                        KKey *keyH = MakeCharKey(@"h", 1), *keyI = MakeCharKey(@"i", 1), *keyA = MakeCharKey(@"a", 1);
                        [d fireKey:keyH];
                        [d fireKey:keyI];

                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            check(@"cgevent_type_lowercase_hi", [tf.stringValue isEqualToString:@"hi"],
                                  [NSString stringWithFormat:@"field='%@' (AXTrusted=%d, CGPreflight=%d)",
                                   tf.stringValue, AXIsProcessTrusted(), CGPreflightPostEventAccess()]);

                            // Shift + a -> A
                            [d fireKey:MakeKey(KKeyShift, @"", 2.0)];
                            [d fireKey:keyA];
                            check(@"shift_one_shot_state_reset_after_letter", d.shiftMode == KShiftOff, [NSString stringWithFormat:@"shiftMode=%ld", (long)d.shiftMode]);

                            // Backspace once -> removes A
                            [d fireKey:MakeKey(KKeyBackspace, @"", 1.5)];
                            // Page switch cycle check
                            [d fireKey:MakeKey(KKeyPageSwitch, @"123", 2.0)];
                            BOOL pageIsS1 = (d.pageMode == KPageSymbols1);
                            [d fireKey:MakeKey(KKeyPageSwitch, @"#+=", 2.0)];
                            BOOL pageIsS2 = (d.pageMode == KPageSymbols2);
                            [d fireKey:MakeKey(KKeyPageSwitch, @"ABC", 2.0)];
                            BOOL pageIsBack = (d.pageMode == KPageLetters);
                            check(@"symbol_pages_cycle_123_#+=_ABC", pageIsS1 && pageIsS2 && pageIsBack, [NSString stringWithFormat:@"%d %d %d", pageIsS1, pageIsS2, pageIsBack]);

                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                check(@"cgevent_shift_and_backspace", [tf.stringValue isEqualToString:@"hi"],
                                      [NSString stringWithFormat:@"after 'hiA' + backspace expected 'hi', got '%@'", tf.stringValue]);

                                // Long-press repeat timer test: simulate pointer down on backspace in view and verify repeat calls.
                                [d fireKey:MakeCharKey(@"x", 1)];
                                [d fireKey:MakeCharKey(@"y", 1)];

                                // Dismiss logic test (pinned path and auto-suppress path).
                                d.modePinned = YES;
                                d.userHiddenManual = NO;
                                [d refreshAutoVisibility];
                                [d dismissKeyboard];
                                BOOL hiddenAfterDismiss = ![d.panel isVisible];
                                [d selectAutoMode];
                                // With focus in our own NSTextField (editable), keyboard should show unless suppressed.
                                d.axTrusted = AXIsProcessTrusted();
                                [d refreshAutoVisibility];
                                check(@"dismiss_key_hides_panel", hiddenAfterDismiss, [NSString stringWithFormat:@"panel.isVisible after dismiss=%d", [d.panel isVisible]]);

                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    check(@"cgevent_extra_chars_delivered", tf.stringValue.length >= 4,
                                          [NSString stringWithFormat:@"final field='%@' (length %lu)", tf.stringValue, (unsigned long)tf.stringValue.length]);

                                    // Phase G: end-to-end AX auto-show and dismiss suppression across real pollTimer ticks.
                                    d.modePinned = YES;
                                    d.userHiddenManual = NO;
                                    [d refreshAutoVisibility];
                                    [d dismissKeyboard];
                                    [d selectAutoMode];
                                    [tw makeKeyAndOrderFront:nil];
                                    [tw makeFirstResponder:tf];

                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                        [d refreshAutoVisibility];
                                        AXUIElementRef fEl = [d copyFocusedElement];
                                        BOOL ed = [d isEditableElement:fEl];
                                        NSString *fRole = fEl ? SafeCopyCFString(fEl, kAXRoleAttribute) : nil;
                                        if (fEl) CFRelease(fEl);
                                        check(@"auto_show_on_editable_ax_focus", [d.panel isVisible] && ed,
                                              [NSString stringWithFormat:@"visible=%d editable=%d role=%@", [d.panel isVisible], ed, fRole]);

                                        // Tap bottom-right dismiss and let the 0.30s poll timer run at least once.
                                        [d dismissKeyboard];
                                        BOOL hidImmediate = ![d.panel isVisible];
                                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                            BOOL stillHidden = ![d.panel isVisible];
                                            check(@"dismiss_stays_hidden_over_poll_timer", hidImmediate && stillHidden,
                                                  [NSString stringWithFormat:@"immediateHidden=%d afterPollHidden=%d", hidImmediate, stillHidden]);
                                            // Phase H: anti-mistouch slide-off cancel + backspace long-press repeat with real timers.
                                            d.modePinned = YES;
                                            d.pageMode = KPageLetters;
                                            d.keyView.pageMode = KPageLetters;
                                            d.keyView.frame = NSMakeRect(0, 0, 1440, 310);
                                            d.keyView.axTrusted = YES;
                                            [d.keyView layoutKeys];

                                            KeyboardView *kv = d.keyView;
                                            KKey *qKey = nil, *bsKey = nil;
                                            for (KKey *k in kv.rows[0]) {
                                                if ([k.text isEqualToString:@"q"]) qKey = k;
                                                if (k.kind == KKeyBackspace) bsKey = k;
                                            }
                                            NSPoint qCenter = NSMakePoint(NSMidX(qKey.frame), NSMidY(qKey.frame));
                                            NSPoint bsCenter = NSMakePoint(NSMidX(bsKey.frame), NSMidY(bsKey.frame));
                                            NSPoint outsidePoint = NSMakePoint(0.5, 0.5); // top-left outer margin outside key slop

                                            // H1: press q, slide off, release -> nothing typed.
                                            tf.stringValue = @"";
                                            [tw makeFirstResponder:tf];
                                            [kv pointerBeganAt:qCenter];
                                            [kv pointerMovedTo:outsidePoint];
                                            [kv pointerEndedAt:outsidePoint cancelled:NO];

                                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                check(@"antimistouch_slide_off_cancels_char", tf.stringValue.length == 0,
                                                      [NSString stringWithFormat:@"field='%@' after slide-off release", tf.stringValue]);

                                                // H2: press q and release on q -> types q.
                                                [kv pointerBeganAt:qCenter];
                                                [kv pointerEndedAt:qCenter cancelled:NO];

                                                // H3: hold backspace for 0.8s -> long-press repeat deletes multiple chars.
                                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                    check(@"antimistouch_tap_on_key_types_once", [tf.stringValue isEqualToString:@"q"],
                                                          [NSString stringWithFormat:@"field='%@' after clean tap q", tf.stringValue]);

                                                    tf.stringValue = @"0123456789";
                                                    [tw makeFirstResponder:tf];
                                                    [kv pointerBeganAt:bsCenter];

                                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                        [kv pointerEndedAt:bsCenter cancelled:NO];
                                                        NSUInteger lenAfterHold = tf.stringValue.length;
                                                        BOOL repeatOK = (lenAfterHold >= 1 && lenAfterHold <= 5);
                                                        check(@"backspace_long_press_repeat", repeatOK,
                                                              [NSString stringWithFormat:@"after 0.8s hold from 10 chars, length=%lu (field='%@')", (unsigned long)lenAfterHold, tf.stringValue]);

                                                        // H4: hold backspace then slide off -> repeat stops immediately, only 1 char removed.
                                                        tf.stringValue = @"0123456789";
                                                        [tw makeFirstResponder:tf];
                                                        [kv pointerBeganAt:bsCenter];
                                                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                            [kv pointerMovedTo:outsidePoint];
                                                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                                [kv pointerEndedAt:outsidePoint cancelled:NO];
                                                                check(@"backspace_slide_off_stops_repeat", [tf.stringValue isEqualToString:@"012345678"],
                                                                      [NSString stringWithFormat:@"expected '012345678' after slide-off cancel, got '%@'", tf.stringValue]);
                                                                WriteLog(selfTestLogPath, log, [NSString stringWithFormat:@"SUMMARY: %ld/%ld passed", (long)passed, (long)total]);
                                            [NSApp terminate:nil];
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            });

            [app run];
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        AppDelegate *delegate = [AppDelegate new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
