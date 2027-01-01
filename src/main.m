// NT01 iPad-style non-activating floating keyboard for macOS (UniXNU-nt01).
// - NSPanel with NSWindowStyleMaskNonactivatingPanel, never steals focus.
// - AXUIElement + AXObserver auto show/hide on editable focus, with iPad-style
//   "dismiss stays hidden for current field until focus changes or user re-taps".
// - Big iPad keycaps with touch-down preview, drag-to-retarget, slide-off cancel.
// - Backspace long-press repeat with cancel-on-slide-off.
// - Shift one-shot / double-tap caps lock, 123 -> #+= -> ABC symbol pages.
// - Chinese/English switch via TIS (ABC <-> SCIM.ITABC) with CGEvent fallback.
// - CGEvent keycode/unicode injection via private event source.
// - Long-press right-click (0.55s stationary, 12pt threshold) via active CGEventTap.
// - Virtual trackpad mode with relative cursor, tap left/right, drag lock & sensitivity.
// - CLI self-test modes for headless SSH verification.

#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

static NSString * const kDefaultsPinnedKey = @"NT01KeyboardPinned";
static NSString * const kDefaultsTrackpadKey = @"NT01KeyboardTrackpadMode";
static NSString * const kDefaultsLpRightKey = @"NT01LongPressRightClick";
static NSString * const kDefaultsSensLevelKey = @"NT01TrackpadSensLevel";
static const int64_t kNT01SyntheticEventTag = 0x4E54314B; // 'NT1K' marks keyboard-generated mouse events
static const NSTimeInterval kLongPressRightDelay = 0.55;
static const CGFloat kLongPressMoveTolerance = 12.0;

static CGFloat KeyAreaHeightForVisibleFrame(NSRect vf) {
    return round(MIN(395.0, MAX(280.0, vf.size.height * 0.40)));
}

static void TagSyntheticMouseEvent(CGEventRef ev) {
    if (ev) CGEventSetIntegerValueField(ev, kCGEventSourceUserData, kNT01SyntheticEventTag);
}
static CGEventSourceRef NewTaggedPrivateEventSource(void) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (src) CGEventSourceSetUserData(src, kNT01SyntheticEventTag);
    return src;
}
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
    KKeyLang,
    KKeyTpKeyboard,
    KKeyTpLeftClick,
    KKeyTpDragLock,
    KKeyTpRightClick,
    KKeyTpSensitivity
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

// --- NT01 0.2c: secure-input / AX focus diagnostics + secure-field visibility fallback ---
extern Boolean IsSecureEventInputEnabled(void);

static void NT01VisLog(NSString *line) {
    static NSString *sLastLine = nil;
    if (sLastLine && [sLastLine isEqualToString:line]) return;
    sLastLine = line;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = @"/Users/Shared/nt01kbd-vis.log";
    NSDictionary *at = [fm attributesOfItemAtPath:path error:nil];
    if (at && [at fileSize] > 262144) [fm removeItemAtPath:path error:nil];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm:ss.SSS";
    NSString *rec = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], line];
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    [fh seekToEndOfFile];
    [fh writeData:[rec dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

static NSString *NT01FocusDiag(BOOL editable, BOOL targetVisible, BOOL pinned, BOOL axTrusted) {
    NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
    NSString *appName = front.localizedName ?: @"?";
    NSString *bundle = front.bundleIdentifier ?: @"?";
    const pid_t fpid = front ? front.processIdentifier : 0;
    AXUIElementRef sysW = AXUIElementCreateSystemWide();
    AXUIElementRef fe = NULL;
    AXError eSys = kAXErrorFailure;
    if (sysW) {
        eSys = AXUIElementCopyAttributeValue(sysW, kAXFocusedUIElementAttribute, (CFTypeRef *)&fe);
        CFRelease(sysW);
    }
    NSString *role = @"-", *subrole = @"-";
    if (eSys == kAXErrorSuccess && fe && CFGetTypeID(fe) == AXUIElementGetTypeID()) {
        role = SafeCopyCFString(fe, kAXRoleAttribute) ?: @"nil";
        subrole = SafeCopyCFString(fe, kAXSubroleAttribute) ?: @"nil";
    }
    AXError eApp = kAXErrorFailure;
    if (front) {
        AXUIElementRef appEl = AXUIElementCreateApplication(fpid);
        AXUIElementRef afe = NULL;
        if (appEl) {
            eApp = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute, (CFTypeRef *)&afe);
            if (afe) CFRelease(afe);
            CFRelease(appEl);
        }
    }
    NSString *line = [NSString stringWithFormat:
        @"app=%@ bundle=%@ pid=%d sec=%d errSys=%d errApp=%d role=%@ sub=%@ editable=%d visible=%d pinned=%d trusted=%d",
        appName, bundle, (int)fpid, IsSecureEventInputEnabled() ? 1 : 0, (int)eSys, (int)eApp,
        role, subrole, editable ? 1 : 0, targetVisible ? 1 : 0, pinned ? 1 : 0, axTrusted ? 1 : 0];
    if (fe) CFRelease(fe);
    return line;
}

static NSString *NT01WinDiag(NSWindow *panel) {
    if (!panel) return @"panel=nil";
    const BOOL vis = panel.isVisible;
    const BOOL occ = (panel.occlusionState & NSWindowOcclusionStateVisible) != 0;
    NSArray *list = nil;
    CFArrayRef arr = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (arr) list = CFBridgingRelease(arr);
    int ourIdx = -1, coverIdx = -1, coverLayer = -1;
    NSString *coverOwner = @"-";
    NSScreen *scr = panel.screen ?: NSScreen.mainScreen;
    const CGFloat screenH = scr ? scr.frame.size.height : 0;
    const CGRect pr = panel.frame;
    const CGPoint center = CGPointMake(NSMidX(pr), screenH - NSMidY(pr));
    for (NSUInteger i = 0; i < list.count; i++) {
        NSDictionary *w = list[i];
        const int ownerPid = [w[(id)kCGWindowOwnerPID] intValue];
        if (ownerPid == getpid() && ourIdx < 0) ourIdx = (int)i;
        CGRect b;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &b)) continue;
        if (coverIdx < 0 && CGRectContainsPoint(b, center)) {
            coverIdx = (int)i;
            coverLayer = [w[(id)kCGWindowLayer] intValue];
            coverOwner = w[(id)kCGWindowOwnerName] ?: @"?";
        }
    }
    return [NSString stringWithFormat:@"vis=%d occ=%d ourIdx=%d cover=%@:L%d@%d lvl=%ld nwin=%lu",
            vis ? 1 : 0, occ ? 1 : 0, ourIdx, coverOwner, coverLayer, coverIdx,
            (long)panel.level, (unsigned long)list.count];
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
- (void)toggleTrackpadMode;
- (void)setTrackpadMode:(BOOL)on;
- (void)toggleLongPressRightClick;
- (void)setLongPressRightClickEnabled:(BOOL)on;
- (void)trackpadBeginContact;
- (void)trackpadEndContact;
- (void)trackpadMoveByDeltaX:(CGFloat)dx deltaY:(CGFloat)dy;
- (void)trackpadClickLeft;
- (void)trackpadClickRight;
- (void)toggleTrackpadDragLock;
- (void)cycleTrackpadSensitivity;
- (void)releaseDragLockIfNeeded;
- (void)trackpadScrollDeltaX:(CGFloat)dx deltaY:(CGFloat)dy scrollPhase:(NSInteger)phase;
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
@property (nonatomic, assign) BOOL trackpadMode;
@property (nonatomic, assign) BOOL longPressRightClickEnabled;
@property (nonatomic, assign) BOOL dragLocked;
@property (nonatomic, assign) NSInteger sensLevel;
@property (nonatomic, assign) NSRect tpPadFrame;
@property (nonatomic, assign) NSRect pillLongPressFrame;
@property (nonatomic, assign) NSRect pillModeFrame;
@property (nonatomic, assign) BOOL tpTouchActive;
@property (nonatomic, assign) NSPoint tpTouchPoint;
- (CGFloat)sensitivityMultiplier;
- (NSString *)sensitivityTitle;
- (void)drawPillInRect:(NSRect)r title:(NSString *)title active:(BOOL)active accent:(BOOL)accent;
- (void)drawTrackpadSurface;
- (void)drawCursorArrowAt:(NSPoint)origin scale:(CGFloat)scale;
- (NSArray<NSTouch *> *)activeTouchesInTrackpadForEvent:(NSEvent *)event;
- (NSPoint)centroidForTouches:(NSArray<NSTouch *> *)touches;
- (void)applyTwoFingerPanDeltaX:(CGFloat)dx deltaY:(CGFloat)dy;
- (void)endTrackpadScrollIfNeeded;
@end

@implementation KeyboardView {
    NSTimer *_repeatTimer;
    NSTimer *_backspaceInitialTimer;
    NSTouch *_trackedTouch;
    NSTimeInterval _lastTouchTime;
    NSTimer *_shiftLongPressTimer;
    BOOL _shiftLongPressFired;
    BOOL _tpSessionActive;
    BOOL _tpTracking;
    BOOL _tpCancelled;
    BOOL _tpMoved;
    NSPoint _tpLastPoint;
    NSPoint _tpStartPoint;
    NSTimeInterval _tpStartTime;
    CGFloat _tpAccumDist;
    BOOL _tpTwoFinger;
    BOOL _tpTwoFingerMoved;
    NSTimeInterval _tpTwoFingerStartTime;
    CGFloat _tpTwoFingerDist;
    NSPoint _tpTwoFingerLastCentroid;
    BOOL _tpScrollActive;
}

- (instancetype)initWithFrame:(NSRect)frameRect owner:(AppDelegate *)owner {
    self = [super initWithFrame:frameRect];
    if (self) {
        _owner = (id<AppDelegateActions>)owner;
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

- (void)setTrackpadMode:(BOOL)m {
    if (!m) [self endTrackpadScrollIfNeeded];
    if (_trackpadMode != m) {
        _tpSessionActive = NO;
        _tpTracking = NO;
        _tpTwoFinger = NO;
        self.tpTouchActive = NO;
    }
    _trackpadMode = m;
    if (m) {
        self.pressedKey = nil;
        self.hoverKey = nil;
        [self stopRepeatTimers];
    }
    [self rebuildKeysPreservingFrames];
    [self setNeedsDisplay:YES];
}

- (void)setDragLocked:(BOOL)v {
    _dragLocked = v;
    if (self.trackpadMode) [self rebuildKeysPreservingFrames];
    [self setNeedsDisplay:YES];
}

- (void)setLongPressRightClickEnabled:(BOOL)v {
    _longPressRightClickEnabled = v;
    [self setNeedsDisplay:YES];
}

- (void)setSensLevel:(NSInteger)v {
    _sensLevel = MAX(0, MIN(2, v));
    if (self.trackpadMode) [self rebuildKeysPreservingFrames];
    [self setNeedsDisplay:YES];
}

- (CGFloat)sensitivityMultiplier {
    switch (self.sensLevel) {
        case 0: return 0.8;
        case 2: return 2.0;
        default: return 1.3;
    }
}

- (NSString *)sensitivityTitle {
    switch (self.sensLevel) {
        case 0: return @"精准 0.8x";
        case 2: return @"加速 2.0x";
        default: return @"标准 1.3x";
    }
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

    if (self.trackpadMode) {
        NSString *dragLabel = self.dragLocked ? @"拖移中·放下" : @"拖移锁定";
        [self.rows addObject:Row(@[
            MakeKey(KKeyTpKeyboard, @"键盘", 2.2),
            MakeKey(KKeyTpLeftClick, @"左键", 1.7),
            MakeKey(KKeyTpDragLock, dragLabel, 2.6),
            MakeKey(KKeyTpRightClick, @"右键", 1.7),
            MakeKey(KKeyTpSensitivity, [self sensitivityTitle], 1.8),
            MakeKey(KKeyDismiss, @"收起", 3.0)
        ])];
        return;
    }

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
    return self.axTrusted ? 0.0 : 32.0;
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
    // Card geometry: 14pt side margins, 8pt lift above bottom edge (above system nav bar).
    CGFloat cardX = 14.0;
    CGFloat cardBottom = 8.0;
    CGFloat padInside = 12.0;
    CGFloat padX = cardX + padInside;
    CGFloat gap = 8.0;
    CGFloat topPad = 32.0;
    CGFloat bottomPad = 12.0;
    CGFloat bH = [self bannerHeight];
    CGFloat totalCardH = b.size.height - cardBottom;
    CGFloat rowsTotalH = totalCardH - bH - topPad - bottomPad;
    CGFloat rowH = (rowsTotalH - 3.0 * gap) / 4.0;
    CGFloat contentW = b.size.width - 2.0 * padX;
    CGFloat unitPlusGap = (contentW + gap) / 13.0;

    self.keyFont = [NSFont systemFontOfSize:MAX(14.0, MIN(29.0, rowH * 0.37)) weight:NSFontWeightMedium];
    self.smallFont = [NSFont systemFontOfSize:MAX(12.0, MIN(18.0, rowH * 0.27)) weight:NSFontWeightMedium];

    CGFloat pillY = cardBottom + bH + 5.0;
    self.pillLongPressFrame = NSMakeRect(padX, pillY, 152.0, 22.0);
    self.pillModeFrame = NSMakeRect(NSMaxX(b) - padX - 128.0, pillY, 128.0, 22.0);

    if (self.trackpadMode) {
        CGFloat tpRowH = MAX(44.0, MIN(68.0, rowH));
        CGFloat bottomRowY = b.size.height - bottomPad - tpRowH;
        CGFloat padY = cardBottom + bH + topPad;
        CGFloat padH = MAX(40.0, bottomRowY - gap - padY);
        self.tpPadFrame = NSMakeRect(padX, padY, contentW, padH);
        NSArray<KKey *> *r = self.rows.firstObject ?: @[];
        CGFloat xUnits = 0.0;
        for (KKey *k in r) {
            k.frame = NSMakeRect(padX + xUnits * unitPlusGap, bottomRowY, k.weight * unitPlusGap - gap, tpRowH);
            xUnits += k.weight;
        }
        return;
    }
    self.tpPadFrame = NSZeroRect;

    for (NSUInteger ri = 0; ri < self.rows.count && ri < 4; ri++) {
        NSArray<KKey *> *r = self.rows[ri];
        CGFloat y = cardBottom + bH + topPad + ri * (rowH + gap);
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
    NSString *label = @"收起";
    NSDictionary *labelAttrs = @{ NSFontAttributeName: self.smallFont, NSForegroundColorAttributeName: color };
    NSSize labelSz = [label sizeWithAttributes:labelAttrs];
    CGFloat iconW = 30.0;
    CGFloat iconH = 19.0;
    CGFloat groupW = iconW + 10.0 + labelSz.width;
    CGFloat startX = NSMidX(frame) - groupW / 2.0;

    CGFloat kbX = startX;
    CGFloat kbY = NSMidY(frame) - 6.0 - iconH / 2.0 + 3.0;
    NSRect kbRect = NSMakeRect(kbX, kbY, iconW, iconH);
    NSBezierPath *kb = [NSBezierPath bezierPathWithRoundedRect:kbRect xRadius:4.0 yRadius:4.0];
    kb.lineWidth = 1.8;
    [color setStroke];
    [kb stroke];

    // Three clean key bars inside keyboard outline.
    [[color colorWithAlphaComponent:0.75] setFill];
    for (int c = 0; c < 3; c++) {
        NSRect bar = NSMakeRect(NSMinX(kbRect) + 4.5 + c * 8.0, NSMinY(kbRect) + 5.5, 5.0, 3.0);
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:1.0 yRadius:1.0] fill];
    }

    // Crisp downward chevron below the keyboard icon.
    NSBezierPath *chev = [NSBezierPath bezierPath];
    CGFloat cx = NSMidX(kbRect);
    CGFloat cy = NSMaxY(kbRect) + 5.5;
    [chev moveToPoint:NSMakePoint(cx - 5.0, cy - 2.5)];
    [chev lineToPoint:NSMakePoint(cx, cy + 2.5)];
    [chev lineToPoint:NSMakePoint(cx + 5.0, cy - 2.5)];
    chev.lineWidth = 2.0;
    chev.lineCapStyle = NSLineCapStyleRound;
    chev.lineJoinStyle = NSLineJoinStyleRound;
    [chev stroke];

    [label drawAtPoint:NSMakePoint(NSMaxX(kbRect) + 10.0, NSMidY(frame) - labelSz.height / 2.0) withAttributes:labelAttrs];
}

- (void)drawPillInRect:(NSRect)r title:(NSString *)title active:(BOOL)active accent:(BOOL)accent {
    NSColor *bg = nil;
    NSColor *fg = nil;
    NSColor *border = nil;
    if (active && accent) {
        bg = [NSColor colorWithCalibratedRed:0.06 green:0.50 blue:0.97 alpha:1.0];
        fg = NSColor.whiteColor;
        border = [NSColor colorWithCalibratedRed:0.06 green:0.50 blue:0.97 alpha:1.0];
    } else if (active) {
        bg = NSColor.whiteColor;
        fg = [NSColor colorWithCalibratedRed:0.05 green:0.40 blue:0.88 alpha:1.0];
        border = [NSColor colorWithCalibratedRed:0.30 green:0.60 blue:0.95 alpha:0.7];
    } else {
        bg = [NSColor colorWithCalibratedWhite:0.79 alpha:1.0];
        fg = [NSColor colorWithCalibratedWhite:0.32 alpha:1.0];
        border = [NSColor colorWithCalibratedWhite:0.55 alpha:0.35];
    }
    [bg setFill];
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:11.0 yRadius:11.0];
    [p fill];
    [border setStroke];
    p.lineWidth = 1.0;
    [p stroke];

    NSFont *f = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    NSDictionary *attrs = @{ NSFontAttributeName: f, NSForegroundColorAttributeName: fg };
    NSSize sz = [title sizeWithAttributes:attrs];
    [title drawAtPoint:NSMakePoint(NSMidX(r) - sz.width / 2.0, NSMidY(r) - sz.height / 2.0) withAttributes:attrs];
}

- (void)drawCursorArrowAt:(NSPoint)origin scale:(CGFloat)scale {
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(origin.x, origin.y)];
    [p lineToPoint:NSMakePoint(origin.x, origin.y + 22.0 * scale)];
    [p lineToPoint:NSMakePoint(origin.x + 5.5 * scale, origin.y + 17.0 * scale)];
    [p lineToPoint:NSMakePoint(origin.x + 9.5 * scale, origin.y + 25.0 * scale)];
    [p lineToPoint:NSMakePoint(origin.x + 12.8 * scale, origin.y + 23.5 * scale)];
    [p lineToPoint:NSMakePoint(origin.x + 8.8 * scale, origin.y + 15.8 * scale)];
    [p lineToPoint:NSMakePoint(origin.x + 15.8 * scale, origin.y + 15.8 * scale)];
    [p closePath];
    [NSColor.whiteColor setFill];
    [p fill];
    [[NSColor colorWithCalibratedWhite:0.12 alpha:1.0] setStroke];
    p.lineWidth = 1.6;
    p.lineJoinStyle = NSLineJoinStyleRound;
    [p stroke];
}

- (void)drawTrackpadSurface {
    NSRect pad = self.tpPadFrame;
    if (NSIsEmptyRect(pad)) return;
    CGFloat radius = 16.0;

    NSColor *bg = [NSColor colorWithCalibratedWhite:0.995 alpha:1.0];
    NSColor *border = [NSColor colorWithCalibratedWhite:0.58 alpha:0.45];
    if (self.dragLocked) {
        bg = [NSColor colorWithCalibratedRed:0.86 green:0.92 blue:1.0 alpha:1.0];
        border = [NSColor colorWithCalibratedRed:0.06 green:0.50 blue:0.97 alpha:0.95];
    } else if (self.tpTouchActive) {
        bg = [NSColor colorWithCalibratedRed:0.94 green:0.97 blue:1.0 alpha:1.0];
    }

    [NSGraphicsContext saveGraphicsState];
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = [NSColor colorWithCalibratedWhite:0 alpha:0.10];
    sh.shadowOffset = NSMakeSize(0, 2);
    sh.shadowBlurRadius = 6;
    [sh set];
    [bg setFill];
    NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:pad xRadius:radius yRadius:radius];
    [bp fill];
    [NSGraphicsContext restoreGraphicsState];

    [border setStroke];
    bp.lineWidth = self.dragLocked ? 2.2 : 1.2;
    [bp stroke];

    NSRect inner = NSInsetRect(pad, 10.0, 10.0);
    [[NSColor colorWithCalibratedWhite:0.50 alpha:0.16] setStroke];
    NSBezierPath *ip = [NSBezierPath bezierPathWithRoundedRect:inner xRadius:10.0 yRadius:10.0];
    ip.lineWidth = 1.0;
    [ip stroke];

    // Touch contact ripple indicator.
    if (self.tpTouchActive && NSPointInRect(self.tpTouchPoint, NSInsetRect(pad, -20, -20))) {
        NSRect c = NSMakeRect(self.tpTouchPoint.x - 24.0, self.tpTouchPoint.y - 24.0, 48.0, 48.0);
        [[NSColor colorWithCalibratedRed:0.10 green:0.50 blue:0.98 alpha:0.12] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:c] fill];
        [[NSColor colorWithCalibratedRed:0.10 green:0.50 blue:0.98 alpha:0.35] setStroke];
        NSBezierPath *cp = [NSBezierPath bezierPathWithOvalInRect:c];
        cp.lineWidth = 1.5;
        [cp stroke];
    }

    // Center arrow icon + title + subtitle.
    CGFloat topOfGroup = NSMinY(pad) + pad.size.height * 0.24;
    [self drawCursorArrowAt:NSMakePoint(NSMidX(pad) - 7.0, topOfGroup) scale:1.05];

    NSString *title = self.dragLocked ? @"拖移锁定中 · 单指滑动拖动对象" : @"虚拟触控板";
    NSColor *titleColor = self.dragLocked ? [NSColor colorWithCalibratedRed:0.05 green:0.38 blue:0.88 alpha:1.0]
                                          : [NSColor colorWithCalibratedWhite:0.14 alpha:1.0];
    NSDictionary *ta = @{ NSFontAttributeName: [NSFont systemFontOfSize:19 weight:NSFontWeightMedium],
                          NSForegroundColorAttributeName: titleColor };
    NSSize tsz = [title sizeWithAttributes:ta];
    [title drawAtPoint:NSMakePoint(NSMidX(pad) - tsz.width / 2.0, topOfGroup + 36.0) withAttributes:ta];

    NSString *sub = self.dragLocked ? @"拖移完成后点「拖移中·放下」或「左键」释放"
                                    : @"单指移动光标 · 轻点左键 · 双指滑动滚动 · 双指轻点右键";
    NSDictionary *sa = @{ NSFontAttributeName: [NSFont systemFontOfSize:13.5 weight:NSFontWeightRegular],
                          NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.44 alpha:1.0] };
    NSSize ssz = [sub sizeWithAttributes:sa];
    [sub drawAtPoint:NSMakePoint(NSMidX(pad) - ssz.width / 2.0, topOfGroup + 68.0) withAttributes:sa];
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = self.bounds;

    // Floating rounded card with soft ambient shadow.
    NSRect card = NSMakeRect(14.0, 8.0, b.size.width - 28.0, b.size.height - 8.0);
    CGFloat cardRadius = 22.0;

    [NSGraphicsContext saveGraphicsState];
    NSShadow *cardShadow = [NSShadow new];
    cardShadow.shadowColor = [NSColor colorWithCalibratedWhite:0 alpha:0.28];
    cardShadow.shadowOffset = NSMakeSize(0, 5);
    cardShadow.shadowBlurRadius = 16;
    [cardShadow set];
    [[NSColor colorWithCalibratedRed:0.88 green:0.89 blue:0.92 alpha:0.99] setFill];
    NSBezierPath *cardPath = [NSBezierPath bezierPathWithRoundedRect:card xRadius:cardRadius yRadius:cardRadius];
    [cardPath fill];
    [NSGraphicsContext restoreGraphicsState];

    // Subtle card border & top inner highlight.
    [[NSColor colorWithCalibratedWhite:0.55 alpha:0.28] setStroke];
    cardPath.lineWidth = 1.0;
    [cardPath stroke];

    CGFloat cardBottom = NSMinY(card);
    CGFloat bH = [self bannerHeight];

    if (bH > 0) {
        // Permission banner pill inside card top.
        NSRect br = NSMakeRect(NSMinX(card) + 12, cardBottom + 5, card.size.width - 24, bH - 9);
        [[NSColor colorWithCalibratedRed:1.0 green:0.84 blue:0.42 alpha:1.0] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:br xRadius:8 yRadius:8] fill];
        NSString *msg = @"点击开启「辅助功能」权限以启用自动弹出与按键输入";
        NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:13.5 weight:NSFontWeightMedium],
                                 NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.16 alpha:1.0] };
        NSSize sz = [msg sizeWithAttributes:attrs];
        [msg drawAtPoint:NSMakePoint(NSMidX(br) - sz.width/2.0, NSMidY(br) - sz.height/2.0) withAttributes:attrs];
    } else {
        // Signature iPad floating-keyboard grabber handle pill in the top margin.
        NSRect grab = NSMakeRect(NSMidX(card) - 20, cardBottom + 8, 40, 4.5);
        [[NSColor colorWithCalibratedWhite:0.42 alpha:0.32] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:grab xRadius:2.25 yRadius:2.25] fill];
    }

    [self drawPillInRect:self.pillLongPressFrame
                   title:(self.longPressRightClickEnabled ? @"长按右键 · 开" : @"长按右键 · 关")
                  active:self.longPressRightClickEnabled
                  accent:NO];
    [self drawPillInRect:self.pillModeFrame
                   title:(self.trackpadMode ? @"返回键盘" : @"触控板")
                  active:self.trackpadMode
                  accent:self.trackpadMode];

    if (self.trackpadMode) {
        [self drawTrackpadSurface];
    }

    CGFloat radius = MIN(12.0, card.size.height * 0.04 + 7.0);
    for (NSArray<KKey *> *r in self.rows) {
        for (KKey *k in r) {
            BOOL isPressed = (k == self.pressedKey && (k == self.hoverKey));
            NSColor *bg = nil;
            NSColor *fg = [NSColor colorWithCalibratedRed:0.12 green:0.13 blue:0.16 alpha:1.0];

            if (isPressed) {
                bg = [NSColor colorWithCalibratedRed:0.15 green:0.49 blue:0.98 alpha:1.0];
                fg = NSColor.whiteColor;
            } else if (k.kind == KKeyReturn) {
                bg = [NSColor colorWithCalibratedRed:0.06 green:0.50 blue:0.97 alpha:1.0];
                fg = NSColor.whiteColor;
            } else if (k.kind == KKeyShift && self.shiftMode == KShiftCaps) {
                bg = [NSColor colorWithCalibratedRed:0.06 green:0.50 blue:0.97 alpha:1.0];
                fg = NSColor.whiteColor;
            } else if (k.kind == KKeyShift && self.shiftMode == KShiftOn) {
                bg = NSColor.whiteColor;
                fg = [NSColor colorWithCalibratedRed:0.04 green:0.43 blue:0.98 alpha:1.0];
            } else if (k.kind == KKeyTpDragLock && self.dragLocked) {
                bg = [NSColor colorWithCalibratedRed:0.06 green:0.50 blue:0.97 alpha:1.0];
                fg = NSColor.whiteColor;
            } else if (k.kind == KKeyTpLeftClick) {
                bg = [NSColor colorWithCalibratedRed:0.86 green:0.92 blue:1.0 alpha:1.0];
                fg = [NSColor colorWithCalibratedRed:0.05 green:0.36 blue:0.85 alpha:1.0];
            } else if (k.kind == KKeyChar || k.kind == KKeySpace || k.kind == KKeyTpRightClick) {
                bg = [NSColor colorWithCalibratedWhite:0.995 alpha:1.0];
            } else {
                bg = [NSColor colorWithCalibratedRed:0.79 green:0.80 blue:0.835 alpha:1.0];
            }

            NSRect drawFrame = isPressed ? NSInsetRect(k.frame, 0.8, 0.8) : k.frame;

            if (!isPressed) {
                // Soft keycap lip shadow for tactile depth.
                NSRect lip = NSMakeRect(NSMinX(drawFrame), NSMinY(drawFrame) + 1.6, drawFrame.size.width, drawFrame.size.height);
                [[NSColor colorWithCalibratedRed:0.20 green:0.25 blue:0.35 alpha:0.15] setFill];
                [[NSBezierPath bezierPathWithRoundedRect:lip xRadius:radius yRadius:radius] fill];
            }
            [bg setFill];
            [[NSBezierPath bezierPathWithRoundedRect:drawFrame xRadius:radius yRadius:radius] fill];

            if (k.kind == KKeyBackspace) {
                [self drawBackspaceIcon:NSInsetRect(drawFrame, drawFrame.size.width*0.3, drawFrame.size.height*0.22) color:fg];
            } else if (k.kind == KKeyShift) {
                [self drawShiftIcon:NSInsetRect(drawFrame, drawFrame.size.width*0.30, drawFrame.size.height*0.24)
                              color:fg
                             filled:(self.shiftMode == KShiftCaps)
                               caps:(self.shiftMode == KShiftCaps)];
            } else if (k.kind == KKeyReturn) {
                [self drawReturnIcon:NSInsetRect(drawFrame, drawFrame.size.width*0.3, drawFrame.size.height*0.2) color:fg];
            } else if (k.kind == KKeyDismiss) {
                [self drawDismissContentInRect:drawFrame textColor:fg];
            } else {
                NSString *label = k.text;
                if (k.kind == KKeyChar && self.shiftMode != KShiftOff && self.pageMode == KPageSymbols1 && k.shiftText) {
                    label = k.shiftText;
                } else if (k.kind == KKeyChar && self.shiftMode != KShiftOff && self.pageMode == KPageLetters) {
                    label = [label uppercaseString];
                }
                if (k.kind == KKeySpace) {
                    NSDictionary *attrs = @{ NSFontAttributeName: self.smallFont,
                                             NSForegroundColorAttributeName: [NSColor colorWithCalibratedRed:0.42 green:0.45 blue:0.52 alpha:1.0] };
                    NSSize sz = [label sizeWithAttributes:attrs];
                    [label drawAtPoint:NSMakePoint(NSMidX(drawFrame) - sz.width/2.0, NSMidY(drawFrame) - sz.height/2.0) withAttributes:attrs];
                } else {
                    NSFont *font = ((k.kind == KKeyChar && label.length == 1) || k.kind == KKeyTpLeftClick || k.kind == KKeyTpRightClick) ? self.keyFont : self.smallFont;
                    if ([label isEqualToString:@"中/英"]) font = [NSFont systemFontOfSize:self.smallFont.pointSize + 1.5 weight:NSFontWeightMedium];
                    NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: fg };
                    NSSize sz = [label sizeWithAttributes:attrs];
                    [label drawAtPoint:NSMakePoint(NSMidX(drawFrame) - sz.width/2.0, NSMidY(drawFrame) - sz.height/2.0) withAttributes:attrs];
                }
            }
        }
    }

    // iPad-style pop-up speech bubble with downward tail pointing at the key.
    KKey *pk = self.pressedKey;
    if (pk && pk.kind == KKeyChar && pk == self.hoverKey) {
        NSString *label = pk.text;
        if (self.shiftMode != KShiftOff && self.pageMode == KPageLetters) label = [label uppercaseString];
        if (self.shiftMode != KShiftOff && self.pageMode == KPageSymbols1 && pk.shiftText) label = pk.shiftText;
        BOOL isArrow = [label isEqualToString:@"←"] || [label isEqualToString:@"↑"] || [label isEqualToString:@"↓"] || [label isEqualToString:@"→"];
        if (!isArrow) {
            CGFloat bw = MAX(pk.frame.size.width * 1.30, 64.0);
            CGFloat bh = pk.frame.size.height * 1.04;
            CGFloat bx = NSMidX(pk.frame) - bw/2.0;
            bx = MAX(NSMinX(card) + 6.0, MIN(NSMaxX(card) - bw - 6.0, bx));
            CGFloat by = NSMinY(pk.frame) - bh - 11.0;
            NSRect br = NSMakeRect(bx, by, bw, bh);

            NSBezierPath *bubble = [NSBezierPath bezierPathWithRoundedRect:br xRadius:13 yRadius:13];
            CGFloat tipX = NSMidX(pk.frame);
            NSBezierPath *tail = [NSBezierPath bezierPath];
            [tail moveToPoint:NSMakePoint(tipX - 9.0, NSMaxY(br) - 2.0)];
            [tail lineToPoint:NSMakePoint(tipX, NSMaxY(br) + 8.5)];
            [tail lineToPoint:NSMakePoint(tipX + 9.0, NSMaxY(br) - 2.0)];
            [tail closePath];
            [bubble appendBezierPath:tail];

            [NSGraphicsContext saveGraphicsState];
            NSShadow *sh = [NSShadow new];
            sh.shadowColor = [NSColor colorWithCalibratedWhite:0 alpha:0.24];
            sh.shadowOffset = NSMakeSize(0, 4);
            sh.shadowBlurRadius = 10;
            [sh set];
            [[NSColor colorWithCalibratedWhite:1.0 alpha:0.99] setFill];
            [bubble fill];
            [NSGraphicsContext restoreGraphicsState];

            NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:bh * 0.50 weight:NSFontWeightRegular],
                                     NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.1 alpha:1.0] };
            NSSize sz = [label sizeWithAttributes:attrs];
            [label drawAtPoint:NSMakePoint(NSMidX(br) - sz.width/2.0, NSMidY(br) - sz.height/2.0 - 1.0) withAttributes:attrs];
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
    NSTimer *initial = [NSTimer timerWithTimeInterval:0.38 repeats:NO block:^(NSTimer *timer) {
        KeyboardView *s = weakSelf;
        if (!s || s.pressedKey != k || s.hoverKey != k || s.backspaceCancelled) return;
        [s.owner fireKey:k];
        NSTimer *rep = [NSTimer timerWithTimeInterval:0.065 repeats:YES block:^(NSTimer *t) {
            KeyboardView *ss = weakSelf;
            if (!ss || ss.pressedKey != k || ss.hoverKey != k || ss.backspaceCancelled) {
                [t invalidate];
                return;
            }
            [ss.owner fireKey:k];
        }];
        s->_repeatTimer = rep;
        [[NSRunLoop mainRunLoop] addTimer:rep forMode:NSRunLoopCommonModes];
    }];
    _backspaceInitialTimer = initial;
    [[NSRunLoop mainRunLoop] addTimer:initial forMode:NSRunLoopCommonModes];
}

#pragma mark - Pointer Tracking (shared by mouse & touch)

- (void)pointerBeganAt:(NSPoint)p {
    self.pointerPoint = p;
    if (p.y >= 0.0 && p.y < [self bannerHeight]) {
        [self.owner requestAccessibilityAndOpenSettings];
        return;
    }
    if (NSPointInRect(p, self.pillLongPressFrame)) {
        [self.owner toggleLongPressRightClick];
        return;
    }
    if (NSPointInRect(p, self.pillModeFrame)) {
        [self.owner toggleTrackpadMode];
        return;
    }
    if (self.trackpadMode) {
        [self stopRepeatTimers];
        self.pressedKey = nil;
        self.hoverKey = nil;
        self.backspaceCancelled = NO;
        _tpSessionActive = NSPointInRect(p, self.tpPadFrame);
        _tpTracking = _tpSessionActive;
        _tpCancelled = NO;
        _tpMoved = NO;
        _tpLastPoint = p;
        _tpStartPoint = p;
        _tpStartTime = [NSDate timeIntervalSinceReferenceDate];
        _tpAccumDist = 0;
        if (_tpSessionActive) {
            self.tpTouchActive = YES;
            self.tpTouchPoint = p;
            [self.owner trackpadBeginContact];
            [self setNeedsDisplay:YES];
            return;
        }
        [self setNeedsDisplay:YES];
        // Fall through so bottom-row trackpad buttons get normal press/retarget handling.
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
        _shiftLongPressTimer = [NSTimer timerWithTimeInterval:0.45 repeats:NO block:^(NSTimer *t) {
            KeyboardView *ss = ws;
            if (!ss || ss.pressedKey == nil || ss.pressedKey.kind != KKeyShift) return;
            ss->_shiftLongPressFired = YES;
            [ss.owner lockShiftCaps];
        }];
        [[NSRunLoop mainRunLoop] addTimer:_shiftLongPressTimer forMode:NSRunLoopCommonModes];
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
    self.pointerPoint = p;
    if (_tpSessionActive) {
        if (!NSPointInRect(p, NSInsetRect(self.tpPadFrame, -16.0, -16.0))) {
            _tpCancelled = YES;
            _tpTracking = NO;
            self.tpTouchActive = NO;
            [self.owner trackpadEndContact];
            [self setNeedsDisplay:YES];
            return;
        }
        _tpTracking = YES;
        if (!_tpCancelled) {
            CGFloat dx = p.x - _tpLastPoint.x;
            CGFloat dy = p.y - _tpLastPoint.y;
            _tpLastPoint = p;
            self.tpTouchPoint = p;
            if (fabs(dx) > 90.0) dx = (dx > 0 ? 90.0 : -90.0);
            if (fabs(dy) > 90.0) dy = (dy > 0 ? 90.0 : -90.0);
            _tpAccumDist += hypot(dx, dy);
            if (_tpAccumDist > 7.0) _tpMoved = YES;
            if (fabs(dx) >= 0.3 || fabs(dy) >= 0.3) {
                CGFloat sens = [self sensitivityMultiplier];
                [self.owner trackpadMoveByDeltaX:dx * sens deltaY:dy * sens];
            }
        }
        self.tpTouchPoint = p;
        [self setNeedsDisplay:YES];
        return;
    }
    if (!self.pressedKey) return;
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
    if (_tpSessionActive) {
        NSTimeInterval dt = [NSDate timeIntervalSinceReferenceDate] - _tpStartTime;
        BOOL tap = (!cancelled && !_tpCancelled && !_tpMoved && dt < 0.35);
        _tpSessionActive = NO;
        _tpTracking = NO;
        _tpCancelled = NO;
        self.tpTouchActive = NO;
        [self.owner trackpadEndContact];
        [self setNeedsDisplay:YES];
        if (tap && !self.dragLocked) {
            [self.owner trackpadClickLeft];
        }
        return;
    }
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
- (void)rightMouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.trackpadMode && NSPointInRect(p, self.tpPadFrame)) {
        [self.owner trackpadClickRight];
        return;
    }
    [super rightMouseDown:event];
}

#pragma mark - Direct Touch Events (in case multi-touch digitizer events are delivered)

- (NSArray<NSTouch *> *)activeTouchesInTrackpadForEvent:(NSEvent *)event {
    if (!self.trackpadMode || NSIsEmptyRect(self.tpPadFrame)) return @[];
    NSTouchPhase mask = (NSTouchPhaseBegan | NSTouchPhaseMoved | NSTouchPhaseStationary);
    NSSet<NSTouch *> *all = [event touchesMatchingPhase:mask inView:self];
    NSMutableArray<NSTouch *> *out = [NSMutableArray array];
    NSRect padHit = NSInsetRect(self.tpPadFrame, -12.0, -12.0);
    for (NSTouch *t in all) {
        if (NSPointInRect([t locationInView:self], padHit)) [out addObject:t];
    }
    return out;
}

- (NSPoint)centroidForTouches:(NSArray<NSTouch *> *)touches {
    if (!touches.count) return NSZeroPoint;
    CGFloat sx = 0, sy = 0;
    for (NSTouch *t in touches) {
        NSPoint p = [t locationInView:self];
        sx += p.x;
        sy += p.y;
    }
    return NSMakePoint(sx / touches.count, sy / touches.count);
}

- (void)touchesBeganWithEvent:(NSEvent *)event {
    _lastTouchTime = [NSDate timeIntervalSinceReferenceDate];
    if (self.trackpadMode) {
        NSArray<NSTouch *> *padTouches = [self activeTouchesInTrackpadForEvent:event];
        if (padTouches.count >= 2) {
            if (!_tpTwoFinger) {
                _tpTwoFinger = YES;
                _tpTwoFingerMoved = NO;
                _tpTwoFingerDist = 0;
                _tpTwoFingerStartTime = [NSDate timeIntervalSinceReferenceDate];
            }
            _tpTwoFingerLastCentroid = [self centroidForTouches:padTouches];
            // Suppress single-finger tap when a second finger joins.
            _tpSessionActive = NO;
            _tpTracking = NO;
            self.tpTouchActive = NO;
            [self.owner trackpadEndContact];
            [self setNeedsDisplay:YES];
            return;
        }
        if (_tpTwoFinger) return;
    }
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseBegan inView:self]) {
        if (!_trackedTouch) {
            _trackedTouch = t;
            [self pointerBeganAt:[t locationInView:self]];
        }
    }
}
- (void)applyTwoFingerPanDeltaX:(CGFloat)dx deltaY:(CGFloat)dy {
    _tpTwoFingerDist += hypot(dx, dy);
    if (_tpTwoFingerDist > 12.0) _tpTwoFingerMoved = YES;
    if (!_tpScrollActive) {
        _tpScrollActive = YES;
        [self.owner trackpadScrollDeltaX:0 deltaY:0 scrollPhase:kCGScrollPhaseBegan];
    }
    CGFloat scale = 1.5;
    [self.owner trackpadScrollDeltaX:-dx * scale deltaY:dy * scale scrollPhase:kCGScrollPhaseChanged];
}

- (void)endTrackpadScrollIfNeeded {
    if (_tpScrollActive) {
        _tpScrollActive = NO;
        [self.owner trackpadScrollDeltaX:0 deltaY:0 scrollPhase:kCGScrollPhaseEnded];
    }
}

- (void)touchesMovedWithEvent:(NSEvent *)event {
    _lastTouchTime = [NSDate timeIntervalSinceReferenceDate];
    if (self.trackpadMode && _tpTwoFinger) {
        NSArray<NSTouch *> *padTouches = [self activeTouchesInTrackpadForEvent:event];
        if (padTouches.count > 0) {
            NSPoint c = [self centroidForTouches:padTouches];
            CGFloat dx = c.x - _tpTwoFingerLastCentroid.x;
            CGFloat dy = c.y - _tpTwoFingerLastCentroid.y;
            _tpTwoFingerLastCentroid = c;
            if (fabs(dx) >= 0.3 || fabs(dy) >= 0.3) {
                [self applyTwoFingerPanDeltaX:dx deltaY:dy];
            }
        }
        return;
    }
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
    if (self.trackpadMode && _tpTwoFinger) {
        NSArray<NSTouch *> *rem = [self activeTouchesInTrackpadForEvent:event];
        if (rem.count < 2) {
            [self endTrackpadScrollIfNeeded];
            NSTimeInterval dt = [NSDate timeIntervalSinceReferenceDate] - _tpTwoFingerStartTime;
            BOOL tap2 = (rem.count == 0 && !_tpTwoFingerMoved && dt < 0.40);
            if (rem.count == 0) _tpTwoFinger = NO;
            _tpTwoFingerMoved = YES; // once one finger lifts early, never fire on last lift
            if (tap2) {
                _tpTwoFinger = NO;
                [self.owner trackpadClickRight];
            }
            if (!_tpTwoFinger) {
                _trackedTouch = nil;
                [self.owner trackpadEndContact];
            }
            return;
        }
        return;
    }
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
    [self endTrackpadScrollIfNeeded];
    _tpSessionActive = NO;
    _tpTracking = NO;
    _tpTwoFinger = NO;
    self.tpTouchActive = NO;
    [self.owner trackpadEndContact];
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
@property (nonatomic, assign) BOOL trackpadMode;
@property (nonatomic, assign) BOOL longPressRightClickEnabled;
@property (nonatomic, assign) BOOL dragLocked;
@property (nonatomic, assign) BOOL syntheticLeftDown;
@property (nonatomic, assign) NSInteger trackpadSensLevel;
@property (nonatomic, assign) BOOL tpInContact;
@property (nonatomic, assign) CGPoint tpCursorQuartz;
@property (nonatomic, assign) NSUInteger statLeftClicks;
@property (nonatomic, assign) NSUInteger statRightClicks;
@property (nonatomic, assign) NSUInteger statLongPressRightClicks;
@property (nonatomic, assign) NSUInteger statMouseMoves;
@property (nonatomic, assign) NSUInteger statLongPressCancelMoves;
@property (nonatomic, assign) NSUInteger statScrollEvents;
@property (nonatomic, assign) NSInteger statScrollAccumY;
@property (nonatomic, assign) BOOL lpTracking;
@property (nonatomic, assign) BOOL lpRightDownPosted;
@property (nonatomic, assign) CGPoint lpStartQuartz;
@property (nonatomic, assign) NSTimeInterval lpStartTime;
@property (nonatomic, strong) NSTimer *lpTimer;
@property (nonatomic, assign) CFMachPortRef eventTapPort;
@property (nonatomic, assign) CFRunLoopSourceRef eventTapSource;
@property (nonatomic, strong) id passiveMouseMonitor;

- (CGPoint)currentQuartzMouseLocation;
- (CGPoint)quartzPointFromAppKit:(NSPoint)p;
- (NSPoint)appKitPointFromQuartz:(CGPoint)q;
- (void)lpHandleMouseDownAtQuartz:(CGPoint)q;
- (void)lpHandleMouseDraggedToQuartz:(CGPoint)q;
- (void)lpHandleMouseUpAtQuartz:(CGPoint)q;
- (void)noteExternalLeftMouseDown;
- (void)setupLeftMouseTapOrMonitor;
- (void)teardownLeftMouseTap;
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

static CGEventRef LongPressRightClickTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    AppDelegate *s = refcon ? (__bridge AppDelegate *)refcon : gSharedDelegate;
    if (!s) return event;
    uint32_t rawType = (uint32_t)type;
    if (type == kCGEventTapDisabledByTimeout || rawType == 0xFFFFFFFEu) {
        if (s.eventTapPort) CGEventTapEnable(s.eventTapPort, true);
        return event;
    }
    // Ignore our own keyboard-generated mouse events so drag-lock never self-triggers right-click.
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kNT01SyntheticEventTag) return event;

    CGPoint q = CGEventGetLocation(event);
    if (s.panel) {
        NSPoint appKitP = [s appKitPointFromQuartz:q];
        if (NSPointInRect(appKitP, s.panel.frame)) return event;
    }

    if (type == kCGEventLeftMouseDown) {
        [s noteExternalLeftMouseDown];
        [s lpHandleMouseDownAtQuartz:q];
        return event;
    } else if (type == kCGEventLeftMouseDragged) {
        [s lpHandleMouseDraggedToQuartz:q];
        // Once right-button-down was synthesized, swallow finger drag jitter before lift.
        if (s.lpRightDownPosted) return NULL;
        return event;
    } else if (type == kCGEventLeftMouseUp) {
        BOOL swallow = s.lpRightDownPosted;
        [s lpHandleMouseUpAtQuartz:q];
        // Swallow the physical left-up so the freshly opened context menu stays open.
        if (swallow) return NULL;
        return event;
    }
    return event;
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

    _eventSource = NewTaggedPrivateEventSource();

    NSRect vf = [self targetScreen].visibleFrame;
    CGFloat keyAreaH = KeyAreaHeightForVisibleFrame(vf);
    CGFloat bannerH = self.axTrusted ? 0.0 : 32.0;
    CGFloat totalH = keyAreaH + bannerH;

    NSRect panelFrame = NSMakeRect(NSMinX(vf), NSMinY(vf), vf.size.width, totalH);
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

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    self.longPressRightClickEnabled = [ud objectForKey:kDefaultsLpRightKey] ? [ud boolForKey:kDefaultsLpRightKey] : YES;
    self.keyView.longPressRightClickEnabled = self.longPressRightClickEnabled;
    self.trackpadSensLevel = [ud objectForKey:kDefaultsSensLevelKey] ? [ud integerForKey:kDefaultsSensLevelKey] : 1;
    self.trackpadSensLevel = MAX(0, MIN(2, self.trackpadSensLevel));
    self.keyView.sensLevel = self.trackpadSensLevel;
    [self setTrackpadMode:[ud boolForKey:kDefaultsTrackpadKey]];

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
    NSRect vf = s.visibleFrame;
    CGFloat oldBannerH = self.keyView.bannerHeight;
    CGFloat keyAreaH = KeyAreaHeightForVisibleFrame(vf);
    CGFloat newH = keyAreaH + oldBannerH;
    NSRect nf = NSMakeRect(NSMinX(vf), NSMinY(vf), vf.size.width, newH);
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
    NSMenuItem *tpItem = [[NSMenuItem alloc] initWithTitle:@"虚拟触控板模式（键盘/触控板切换）" action:@selector(toggleTrackpadMode) keyEquivalent:@""];
    tpItem.target = self;
    tpItem.state = self.trackpadMode ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:tpItem];

    NSMenuItem *lpItem = [[NSMenuItem alloc] initWithTitle:@"长按屏幕呼出右键（0.55s 不动）" action:@selector(toggleLongPressRightClick) keyEquivalent:@""];
    lpItem.target = self;
    lpItem.state = self.longPressRightClickEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:lpItem];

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
    [self releaseDragLockIfNeeded];
    [self teardownLeftMouseTap];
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

    [self setupLeftMouseTapOrMonitor];
}

- (void)noteExternalLeftMouseDown {
    __weak AppDelegate *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.14 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AppDelegate *s = weakSelf;
        if (!s) return;
        if (s.suppressedEl != NULL) {
            [s clearSuppressedElement];
            [s refreshAutoVisibility];
        }
    });
}

- (void)setupLeftMouseTapOrMonitor {
    if (self.eventTapPort || self.passiveMouseMonitor) return;

    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventLeftMouseUp) | CGEventMaskBit(kCGEventLeftMouseDragged);
    if (self.axTrusted || AXIsProcessTrusted()) {
        CFMachPortRef port = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                               mask, LongPressRightClickTapCallback, (__bridge void *)self);
        if (port) {
            CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0);
            if (src) {
                CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
                CGEventTapEnable(port, true);
                self.eventTapPort = port;
                self.eventTapSource = src;
                NSLog(@"NT01Keyboard: active CGEventTap installed for long-press right click.");
                return;
            }
            CFRelease(port);
        }
        NSLog(@"NT01Keyboard: CGEventTap creation failed; falling back to passive NSEvent monitor.");
    }

    __weak AppDelegate *weakSelf = self;
    NSEventMask em = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged;
    self.passiveMouseMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:em handler:^(NSEvent *event) {
        AppDelegate *s = weakSelf;
        if (!s || !s.panel) return;
        NSPoint loc = [NSEvent mouseLocation];
        if (NSPointInRect(loc, s.panel.frame)) return;
        CGPoint q = event.CGEvent ? CGEventGetLocation(event.CGEvent) : [s quartzPointFromAppKit:loc];
        if (event.type == NSEventTypeLeftMouseDown) {
            [s noteExternalLeftMouseDown];
            [s lpHandleMouseDownAtQuartz:q];
        } else if (event.type == NSEventTypeLeftMouseDragged) {
            [s lpHandleMouseDraggedToQuartz:q];
        } else if (event.type == NSEventTypeLeftMouseUp) {
            [s lpHandleMouseUpAtQuartz:q];
        }
    }];
}

- (void)teardownLeftMouseTap {
    [self.lpTimer invalidate];
    self.lpTimer = nil;
    self.lpTracking = NO;
    if (self.lpRightDownPosted) {
        CGPoint p = [self currentQuartzMouseLocation];
        if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
        CGEventRef up = CGEventCreateMouseEvent(self.eventSource, kCGEventRightMouseUp, p, kCGMouseButtonRight);
        TagSyntheticMouseEvent(up);
        if (up) { CGEventPost(kCGSessionEventTap, up); CFRelease(up); }
        self.lpRightDownPosted = NO;
    }
    if (self.eventTapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), self.eventTapSource, kCFRunLoopCommonModes);
        CFRelease(self.eventTapSource);
        self.eventTapSource = NULL;
    }
    if (self.eventTapPort) {
        CGEventTapEnable(self.eventTapPort, false);
        CFRelease(self.eventTapPort);
        self.eventTapPort = NULL;
    }
    if (self.passiveMouseMonitor) {
        [NSEvent removeMonitor:self.passiveMouseMonitor];
        self.passiveMouseMonitor = nil;
    }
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
        if (trusted) {
            [self ensureAXObserverOnFrontmostApp];
            if (!self.eventTapPort && self.passiveMouseMonitor) {
                [NSEvent removeMonitor:self.passiveMouseMonitor];
                self.passiveMouseMonitor = nil;
            }
            [self setupLeftMouseTapOrMonitor];
        }
        [self rebuildMenu];
        [self positionPanelOnScreen];
        [self.keyView setNeedsDisplay:YES];
    }
    [self refreshAutoVisibility];
}

- (void)refreshAutoVisibility {
    [self ensureAXObserverOnFrontmostApp];

    BOOL targetVisible = YES;
    BOOL diagEditable = NO;
    if (self.modePinned) {
        [self clearSuppressedElement];
        targetVisible = !self.userHiddenManual;
    } else if (!self.axTrusted) {
        // Before permission is granted, stay visible so user can see/use the keyboard and reach Settings.
        targetVisible = YES;
    } else {
        AXUIElementRef el = [self copyFocusedElement];
        BOOL editable = [self isEditableElement:el];
        if (!editable && IsSecureEventInputEnabled()) {
            // Secure text fields (password / Apple ID verification code) can hide their AX
            // attributes while secure event input is on; treat that state as editable so the
            // panel shows (secure input is only enabled while such a field has focus).
            editable = YES;
        }
        diagEditable = editable;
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
        [self positionPanelOnScreen];
        self.panel.alphaValue = 1.0;
        // Secure input contexts (Apple ID verification code / password sheets) may host the
        // system UI at a modal-panel level above NSFloatingWindowLevel; lift the panel while
        // secure input is active so it is not buried behind the sheet.
        self.panel.level = IsSecureEventInputEnabled() ? NSPopUpMenuWindowLevel : (NSFloatingWindowLevel + 1);
        [self.panel orderFrontRegardless];
    } else {
        [self releaseDragLockIfNeeded];
        [self.panel orderOut:nil];
    }
    [self rebuildMenu];
    NT01VisLog([NSString stringWithFormat:@"%@ %@",
        NT01FocusDiag(diagEditable, targetVisible, self.modePinned, self.axTrusted), NT01WinDiag(self.panel)]);
}

- (void)dismissKeyboard {
    [self releaseDragLockIfNeeded];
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
        [self releaseDragLockIfNeeded];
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
    if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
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

    if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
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

#pragma mark - Trackpad & Long-press Right Click (0.2b)

- (void)setTrackpadMode:(BOOL)on {
    if (!on) [self releaseDragLockIfNeeded];
    _trackpadMode = on;
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:kDefaultsTrackpadKey];
    self.keyView.trackpadMode = on;
    [self rebuildMenu];
}

- (void)toggleTrackpadMode {
    [self setTrackpadMode:!self.trackpadMode];
}

- (void)setLongPressRightClickEnabled:(BOOL)on {
    _longPressRightClickEnabled = on;
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:kDefaultsLpRightKey];
    if (!on) {
        [self.lpTimer invalidate];
        self.lpTimer = nil;
        self.lpTracking = NO;
        if (self.lpRightDownPosted) {
            CGPoint p = [self currentQuartzMouseLocation];
            if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
            CGEventRef up = CGEventCreateMouseEvent(self.eventSource, kCGEventRightMouseUp, p, kCGMouseButtonRight);
            TagSyntheticMouseEvent(up);
            if (up) { CGEventPost(kCGSessionEventTap, up); CFRelease(up); }
            self.lpRightDownPosted = NO;
        }
    }
    self.keyView.longPressRightClickEnabled = on;
    [self rebuildMenu];
}

- (void)toggleLongPressRightClick {
    [self setLongPressRightClickEnabled:!self.longPressRightClickEnabled];
}

- (CGFloat)primaryScreenQuartzHeight {
    NSScreen *mainS = NSScreen.screens.firstObject ?: [NSScreen mainScreen];
    return mainS ? NSMaxY(mainS.frame) : 900.0;
}

- (CGPoint)quartzPointFromAppKit:(NSPoint)p {
    return CGPointMake(p.x, [self primaryScreenQuartzHeight] - p.y);
}

- (NSPoint)appKitPointFromQuartz:(CGPoint)q {
    return NSMakePoint(q.x, [self primaryScreenQuartzHeight] - q.y);
}

- (NSRect)quartzUnionScreenBounds {
    CGFloat H = [self primaryScreenQuartzHeight];
    NSRect u = NSZeroRect;
    for (NSScreen *s in NSScreen.screens) {
        NSRect r = s.frame;
        NSRect rq = NSMakeRect(NSMinX(r), H - NSMaxY(r), r.size.width, r.size.height);
        u = NSIsEmptyRect(u) ? rq : NSUnionRect(u, rq);
    }
    return NSIsEmptyRect(u) ? NSMakeRect(0, 0, 1440, 900) : u;
}

- (CGPoint)currentQuartzMouseLocation {
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint p = ev ? CGEventGetLocation(ev) : CGPointMake(0, 0);
    if (ev) CFRelease(ev);
    return p;
}

- (void)trackpadBeginContact {
    self.tpCursorQuartz = [self currentQuartzMouseLocation];
    self.tpInContact = YES;
}

- (void)trackpadEndContact {
    self.tpInContact = NO;
}

- (void)trackpadMoveByDeltaX:(CGFloat)dx deltaY:(CGFloat)dy {
    if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
    CGPoint cur = self.tpInContact ? self.tpCursorQuartz : [self currentQuartzMouseLocation];
    CGPoint next = CGPointMake(cur.x + dx, cur.y + dy);
    NSRect ub = [self quartzUnionScreenBounds];
    next.x = MAX(NSMinX(ub) + 1.0, MIN(NSMaxX(ub) - 2.0, next.x));
    next.y = MAX(NSMinY(ub) + 1.0, MIN(NSMaxY(ub) - 2.0, next.y));
    self.tpCursorQuartz = next;

    CGEventType type = (self.dragLocked || self.syntheticLeftDown) ? kCGEventLeftMouseDragged : kCGEventMouseMoved;
    CGEventRef ev = CGEventCreateMouseEvent(self.eventSource, type, next, kCGMouseButtonLeft);
    TagSyntheticMouseEvent(ev);
    if (ev) { CGEventPost(kCGSessionEventTap, ev); CFRelease(ev); }
    self.statMouseMoves++;
}

- (void)trackpadClickLeft {
    [self releaseDragLockIfNeeded];
    self.tpInContact = NO;
    if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
    CGPoint p = [self currentQuartzMouseLocation];
    CGEventRef down = CGEventCreateMouseEvent(self.eventSource, kCGEventLeftMouseDown, p, kCGMouseButtonLeft);
    CGEventRef up = CGEventCreateMouseEvent(self.eventSource, kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
    TagSyntheticMouseEvent(down);
    TagSyntheticMouseEvent(up);
    if (down) { CGEventPost(kCGSessionEventTap, down); CFRelease(down); }
    usleep(15000);
    if (up) { CGEventPost(kCGSessionEventTap, up); CFRelease(up); }
    self.statLeftClicks++;
}

- (void)trackpadClickRight {
    [self releaseDragLockIfNeeded];
    self.tpInContact = NO;
    if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
    CGPoint p = [self currentQuartzMouseLocation];
    CGEventRef down = CGEventCreateMouseEvent(self.eventSource, kCGEventRightMouseDown, p, kCGMouseButtonRight);
    CGEventRef up = CGEventCreateMouseEvent(self.eventSource, kCGEventRightMouseUp, p, kCGMouseButtonRight);
    TagSyntheticMouseEvent(down);
    TagSyntheticMouseEvent(up);
    if (down) { CGEventPost(kCGSessionEventTap, down); CFRelease(down); }
    usleep(18000);
    if (up) { CGEventPost(kCGSessionEventTap, up); CFRelease(up); }
    self.statRightClicks++;
}

- (void)toggleTrackpadDragLock {
    if (self.dragLocked || self.syntheticLeftDown) {
        [self releaseDragLockIfNeeded];
        return;
    }
    if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
    CGPoint p = [self currentQuartzMouseLocation];
    CGEventRef down = CGEventCreateMouseEvent(self.eventSource, kCGEventLeftMouseDown, p, kCGMouseButtonLeft);
    TagSyntheticMouseEvent(down);
    if (down) { CGEventPost(kCGSessionEventTap, down); CFRelease(down); }
    self.syntheticLeftDown = YES;
    self.dragLocked = YES;
    self.keyView.dragLocked = YES;
}

- (void)releaseDragLockIfNeeded {
    if (self.syntheticLeftDown) {
        if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
        CGPoint p = [self currentQuartzMouseLocation];
        CGEventRef up = CGEventCreateMouseEvent(self.eventSource, kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
        TagSyntheticMouseEvent(up);
        if (up) { CGEventPost(kCGSessionEventTap, up); CFRelease(up); }
        self.syntheticLeftDown = NO;
    }
    BOOL had = self.dragLocked;
    self.dragLocked = NO;
    if (self.keyView && (self.keyView.dragLocked || had)) self.keyView.dragLocked = NO;
}

- (void)cycleTrackpadSensitivity {
    self.trackpadSensLevel = (self.trackpadSensLevel + 1) % 3;
    [[NSUserDefaults standardUserDefaults] setInteger:self.trackpadSensLevel forKey:kDefaultsSensLevelKey];
    self.keyView.sensLevel = self.trackpadSensLevel;
}

- (void)trackpadScrollDeltaX:(CGFloat)dx deltaY:(CGFloat)dy scrollPhase:(NSInteger)phase {
    if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
    int32_t wy = (int32_t)lrint(dy);
    int32_t wx = (int32_t)lrint(dx);
    CGEventRef ev = CGEventCreateScrollWheelEvent(self.eventSource, kCGScrollEventUnitPixel, 2, wy, wx);
    if (ev) {
        TagSyntheticMouseEvent(ev);
        CGEventSetIntegerValueField(ev, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(ev, kCGScrollWheelEventScrollPhase, phase);
        CGEventPost(kCGSessionEventTap, ev);
        CFRelease(ev);
    }
    self.statScrollEvents++;
    self.statScrollAccumY += wy;
}

- (void)lpHandleMouseDownAtQuartz:(CGPoint)q {
    if (self.panel && NSPointInRect([self appKitPointFromQuartz:q], self.panel.frame)) return;
    if (!self.longPressRightClickEnabled) return;
    [self.lpTimer invalidate];
    self.lpTracking = YES;
    self.lpStartQuartz = q;
    self.lpStartTime = [NSDate timeIntervalSinceReferenceDate];

    __weak AppDelegate *ws = self;
    NSTimer *t = [NSTimer timerWithTimeInterval:kLongPressRightDelay repeats:NO block:^(NSTimer *timer) {
        AppDelegate *s = ws;
        s.lpTimer = nil;
        if (!s || !s.lpTracking || !s.longPressRightClickEnabled) return;
        if ([NSDate timeIntervalSinceReferenceDate] - s.lpStartTime < kLongPressRightDelay - 0.02) return;
        s.lpTracking = NO;
        if (!s.eventSource) s.eventSource = NewTaggedPrivateEventSource();
        CGEventRef down = CGEventCreateMouseEvent(s.eventSource, kCGEventRightMouseDown, s.lpStartQuartz, kCGMouseButtonRight);
        TagSyntheticMouseEvent(down);
        if (down) { CGEventPost(kCGSessionEventTap, down); CFRelease(down); }
        s.lpRightDownPosted = YES;
        s.statLongPressRightClicks++;
    }];
    self.lpTimer = t;
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
}

- (void)lpHandleMouseDraggedToQuartz:(CGPoint)q {
    if (!self.lpTracking) return;
    CGFloat dx = q.x - self.lpStartQuartz.x;
    CGFloat dy = q.y - self.lpStartQuartz.y;
    if (hypot(dx, dy) > kLongPressMoveTolerance) {
        self.lpTracking = NO;
        self.statLongPressCancelMoves++;
        [self.lpTimer invalidate];
        self.lpTimer = nil;
    }
}

- (void)lpHandleMouseUpAtQuartz:(CGPoint)q {
    [self.lpTimer invalidate];
    self.lpTimer = nil;
    self.lpTracking = NO;
    if (self.lpRightDownPosted) {
        if (!self.eventSource) self.eventSource = NewTaggedPrivateEventSource();
        CGEventRef up = CGEventCreateMouseEvent(self.eventSource, kCGEventRightMouseUp, q, kCGMouseButtonRight);
        TagSyntheticMouseEvent(up);
        if (up) { CGEventPost(kCGSessionEventTap, up); CFRelease(up); }
        self.lpRightDownPosted = NO;
    }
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
        case KKeyTpKeyboard:
            [self setTrackpadMode:NO];
            break;
        case KKeyTpLeftClick:
            [self trackpadClickLeft];
            break;
        case KKeyTpDragLock:
            [self toggleTrackpadDragLock];
            break;
        case KKeyTpRightClick:
            [self trackpadClickRight];
            break;
        case KKeyTpSensitivity:
            [self cycleTrackpadSensitivity];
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
    [self releaseDragLockIfNeeded];
    [self teardownLeftMouseTap];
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

static void CollapseSelectionToEnd(NSWindow *win, NSTextField *tf) {
    [win makeFirstResponder:tf];
    NSText *ed = (NSText *)[tf currentEditor];
    if (!ed) ed = (NSText *)[win fieldEditor:YES forObject:tf];
    [ed setSelectedRange:NSMakeRange(tf.stringValue.length, 0)];
}

typedef void (^KTestStep)(void (^next)(void));

@interface KStepRunner : NSObject
@property (nonatomic, strong) NSMutableArray *steps;
@property (nonatomic, assign) NSUInteger index;
@property (nonatomic, strong) void (^onDone)(void);
- (void)start;
@end

@implementation KStepRunner
- (void)start {
    self.index = 0;
    [self runCurrent];
}
- (void)runCurrent {
    if (self.index >= self.steps.count) {
        if (self.onDone) self.onDone();
        return;
    }
    KTestStep step = (KTestStep)self.steps[self.index++];
    __weak KStepRunner *ws = self;
    step(^{
        [ws runCurrent];
    });
}
@end

static NSInteger gCtxMouseDown = 0;
static NSInteger gCtxMouseUp = 0;
static NSInteger gCtxRightDown = 0;
static NSInteger gCtxRightUp = 0;
static NSInteger gCtxDragged = 0;

@interface KContextTestView : NSView
@end
@implementation KContextTestView
- (BOOL)acceptsFirstResponder { return YES; }
- (void)mouseDown:(NSEvent *)event { gCtxMouseDown++; }
- (void)mouseUp:(NSEvent *)event { gCtxMouseUp++; }
- (void)rightMouseDown:(NSEvent *)event { gCtxRightDown++; }
- (void)rightMouseUp:(NSEvent *)event { gCtxRightUp++; }
- (void)mouseDragged:(NSEvent *)event { gCtxDragged++; }
@end

static void PostFakeHardwareLeft(CGEventSourceRef src, CGEventType type, CGPoint pt) {
    CGEventRef ev = CGEventCreateMouseEvent(src, type, pt, kCGMouseButtonLeft);
    if (ev) { CGEventPost(kCGSessionEventTap, ev); CFRelease(ev); }
}

static NSInteger gScrollTapCount = 0;
static NSInteger gScrollAxis1Sum = 0;
static NSInteger gScrollPoint1Sum = 0;
static NSInteger gScrollPhaseMask = 0;

static CGEventRef ScrollTapCounterCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (type == kCGEventScrollWheel) {
        gScrollTapCount++;
        gScrollAxis1Sum += CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1);
        gScrollPoint1Sum += CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1);
        NSInteger ph = CGEventGetIntegerValueField(event, kCGScrollWheelEventScrollPhase);
        if (ph >= 0 && ph < 16) gScrollPhaseMask |= (1 << ph);
    }
    return event;
}

static void WarpCursorToQuartz(CGPoint pt) {
    CGWarpMouseCursorPosition(pt);
    CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    if (mv) { CGEventPost(kCGSessionEventTap, mv); CFRelease(mv); }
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
            NSRect vf = screen ? screen.visibleFrame : NSMakeRect(0, 73, 1440, 782);
            CGFloat bottomBarPt = MAX(0.0, NSMinY(vf) - NSMinY(sf));
            NSRect panelRect = NSMakeRect(NSMinX(vf), NSMinY(vf), vf.size.width, KeyAreaHeightForVisibleFrame(vf));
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
            for (KKey *k in kv.rows[1]) if ([k.text isEqualToString:@"g"]) gKey = k;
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
            CGFloat barPx = bottomBarPt * mockScale;
            if (barPx > 0.5) {
                [[NSColor colorWithCalibratedRed:0.15 green:0.16 blue:0.19 alpha:1.0] setFill];
                NSRectFill(NSMakeRect(0, 0, mockScreenRect.size.width, barPx));
                NSString *barLabel = [NSString stringWithFormat:@"System Navigation Bar (%d pt) — 不再遮挡键盘", (int)bottomBarPt];
                [barLabel drawAtPoint:NSMakePoint(18, barPx * 0.34) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:13], NSForegroundColorAttributeName: NSColor.lightGrayColor }];
            }
            NSRect destR = NSMakeRect(0, barPx, mockScreenRect.size.width, panelRect.size.height * mockScale);
            [cleanImg drawInRect:destR fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];

            [NSGraphicsContext restoreGraphicsState];
            NSData *compPNG = [comp representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            [compPNG writeToFile:[renderPrefix stringByAppendingString:@"_composite.png"] atomically:YES];

            // Virtual trackpad mode preview.
            d.keyView = kv;
            d.longPressRightClickEnabled = YES;
            kv.longPressRightClickEnabled = YES;
            d.trackpadSensLevel = 1;
            kv.sensLevel = 1;
            [d setTrackpadMode:YES];
            [kv setTrackpadMode:YES];
            [kv layoutKeys];
            NSData *pngTp = RenderViewPNG(kv, kv.bounds);
            [pngTp writeToFile:[renderPrefix stringByAppendingString:@"_trackpad.png"] atomically:YES];

            kv.dragLocked = YES;
            NSData *pngTpDrag = RenderViewPNG(kv, kv.bounds);
            [pngTpDrag writeToFile:[renderPrefix stringByAppendingString:@"_trackpad_drag.png"] atomically:YES];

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
            bottomRightDismiss = (lastKey.kind == KKeyDismiss && NSMaxX(lastKey.frame) >= NSMaxX(testKv.bounds) - 30.0);
            check(@"bottom_right_dismiss_key", bottomRightDismiss, @"bottom-right wide key is KKeyDismiss");

            // Flat sequential self-test steps (no deep dispatch_after nesting).
            KStepRunner *runner = [KStepRunner new];
            runner.steps = [NSMutableArray array];
            __block NSWindow *tw = nil;
            __block NSTextField *tf = nil;
            __block KContextTestView *cv = nil;
            __block CGPoint savedCursor = CGPointMake(0, 0);
            __block CGPoint cvQuartz = CGPointMake(0, 0);
            __block CGPoint cvDragQuartz = CGPointMake(0, 0);
            __block NSInteger beforeG1 = 0;
            __block NSInteger beforeG2 = 0;
            __block NSInteger beforeG3 = 0;
            __block NSInteger beforeG4 = 0;
            __block NSString *startTIS = nil;
            __block BOOL startZH = NO;

            [app finishLaunching];
            [d applicationDidFinishLaunching:(NSNotification *)[NSNull null]];
            startZH = [d currentIsChineseInput];
            startTIS = [NSString stringWithString:startZH ? @"ZH" : @"EN"];

            // Step 1: TIS switch to other language
            [runner.steps addObject:^(void (^next)(void)) {
                [d switchInputLanguage];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    check(@"tis_language_toggle_changed_source", [d currentIsChineseInput] != startZH,
                          [NSString stringWithFormat:@"start=%@ afterToggleZH=%d", startTIS, [d currentIsChineseInput]]);
                    next();
                });
            }];

            // Step 2: TIS restore
            [runner.steps addObject:^(void (^next)(void)) {
                [d switchInputLanguage];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    check(@"tis_language_restored", [d currentIsChineseInput] == startZH, [NSString stringWithFormat:@"restored ZH=%d expected %d", [d currentIsChineseInput], startZH]);
                    TISInputSourceRef en = [d copyEnglishSource];
                    if (en) { TISSelectInputSource(en); CFRelease(en); }
                    [d refreshInputSourceLabels];
                    next();
                });
            }];

            // Step 3: open focused test window & panel non-stealing
            [runner.steps addObject:^(void (^next)(void)) {
                NSRect sr = [d targetScreen].visibleFrame;
                NSRect wr = NSMakeRect(NSMidX(sr) - 230, NSMaxY(sr) - 235, 460, 190);
                tw = [[NSWindow alloc] initWithContentRect:wr
                                                 styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                   backing:NSBackingStoreBuffered defer:NO];
                tw.title = @"NT01 Keyboard SelfTest";
                tf = [[NSTextField alloc] initWithFrame:NSMakeRect(16, 128, 428, 40)];
                tf.stringValue = @"";
                [[tw contentView] addSubview:tf];
                cv = [[KContextTestView alloc] initWithFrame:NSMakeRect(16, 20, 428, 96)];
                [[tw contentView] addSubview:cv];
                [tw makeKeyAndOrderFront:nil];
                [app activateIgnoringOtherApps:YES];
                [tw makeFirstResponder:tf];

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [tw makeFirstResponder:tf];
                    tf.stringValue = @"";
                    d.modePinned = YES;
                    d.userHiddenManual = NO;
                    [d refreshAutoVisibility];
                    [d.panel orderFrontRegardless];
                    check(@"panel_does_not_steal_key_window", [tw isKeyWindow], [NSString stringWithFormat:@"testWin.isKeyWindow=%d", [tw isKeyWindow]]);

                    // Panel sits above system bottom nav bar inside visibleFrame.
                    [d positionPanelOnScreen];
                    NSRect pf = d.panel.frame;
                    NSRect vf = [d targetScreen].visibleFrame;
                    BOOL aboveBar = (NSMinY(pf) >= NSMinY(vf) - 0.5) && (NSMaxY(pf) <= NSMaxY(vf) + 0.5);
                    check(@"panel_sits_above_system_nav_bar", aboveBar,
                          [NSString stringWithFormat:@"panel y=%.1f..%.1f, visibleFrame bottom=%.1f top=%.1f", NSMinY(pf), NSMaxY(pf), NSMinY(vf), NSMaxY(vf)]);

                    [d fireKey:MakeCharKey(@"h", 1)];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [d fireKey:MakeCharKey(@"i", 1)];
                    });
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        check(@"cgevent_type_lowercase_hi", [tf.stringValue isEqualToString:@"hi"],
                              [NSString stringWithFormat:@"field='%@' (AXTrusted=%d, CGPreflight=%d)", tf.stringValue, AXIsProcessTrusted(), CGPreflightPostEventAccess()]);

                        [d fireKey:MakeKey(KKeyShift, @"", 2.0)];
                        [d fireKey:MakeCharKey(@"a", 1)];
                        check(@"shift_one_shot_state_reset_after_letter", d.shiftMode == KShiftOff, [NSString stringWithFormat:@"shiftMode=%ld", (long)d.shiftMode]);
                        [d fireKey:MakeKey(KKeyBackspace, @"", 1.5)];

                        [d fireKey:MakeKey(KKeyPageSwitch, @"123", 2.0)];
                        BOOL s1 = (d.pageMode == KPageSymbols1);
                        [d fireKey:MakeKey(KKeyPageSwitch, @"#+=", 2.0)];
                        BOOL s2 = (d.pageMode == KPageSymbols2);
                        [d fireKey:MakeKey(KKeyPageSwitch, @"ABC", 2.0)];
                        BOOL s3 = (d.pageMode == KPageLetters);
                        check(@"symbol_pages_cycle_123_#+=_ABC", s1 && s2 && s3, [NSString stringWithFormat:@"%d %d %d", s1, s2, s3]);

                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            check(@"cgevent_shift_and_backspace", [tf.stringValue isEqualToString:@"hi"], [NSString stringWithFormat:@"expected 'hi', got '%@'", tf.stringValue]);
                            next();
                        });
                    });
                });
            }];

            // Step 4: auto show on editable AX focus
            [runner.steps addObject:^(void (^next)(void)) {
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

                    // Step 5 chained: dismiss and verify stays hidden across pollTimer ticks
                    [d dismissKeyboard];
                    BOOL hidImm = ![d.panel isVisible];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        BOOL stillHid = ![d.panel isVisible];
                        check(@"dismiss_stays_hidden_over_poll_timer", hidImm && stillHid,
                              [NSString stringWithFormat:@"immediateHidden=%d afterPollHidden=%d", hidImm, stillHid]);
                        next();
                    });
                });
            }];

            // Step 5: anti-mistouch and backspace timers
            [runner.steps addObject:^(void (^next)(void)) {
                d.modePinned = YES;
                d.pageMode = KPageLetters;
                d.keyView.pageMode = KPageLetters;
                d.keyView.axTrusted = YES;
                [d.keyView layoutKeys];
                KeyboardView *kv = d.keyView;
                KKey *qKey = nil, *bsKey = nil;
                for (KKey *k in kv.rows[0]) {
                    if ([k.text isEqualToString:@"q"]) qKey = k;
                    if (k.kind == KKeyBackspace) bsKey = k;
                }
                NSPoint qC = NSMakePoint(NSMidX(qKey.frame), NSMidY(qKey.frame));
                NSPoint bsC = NSMakePoint(NSMidX(bsKey.frame), NSMidY(bsKey.frame));
                NSPoint offP = NSMakePoint(0.5, 0.5);

                tf.stringValue = @"";
                [tw makeFirstResponder:tf];
                [kv pointerBeganAt:qC];
                [kv pointerMovedTo:offP];
                [kv pointerEndedAt:offP cancelled:NO];

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    check(@"antimistouch_slide_off_cancels_char", tf.stringValue.length == 0, [NSString stringWithFormat:@"field='%@' after slide-off", tf.stringValue]);
                    [kv pointerBeganAt:qC];
                    [kv pointerEndedAt:qC cancelled:NO];

                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        check(@"antimistouch_tap_on_key_types_once", [tf.stringValue isEqualToString:@"q"], [NSString stringWithFormat:@"field='%@' after clean tap q", tf.stringValue]);

                        tf.stringValue = @"0123456789";
                        CollapseSelectionToEnd(tw, tf);
                        [kv pointerBeganAt:bsC];
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            [kv pointerEndedAt:bsC cancelled:NO];
                            NSUInteger l = tf.stringValue.length;
                            check(@"backspace_long_press_repeat", (l >= 1 && l <= 5),
                                  [NSString stringWithFormat:@"after 0.8s hold from 10 chars, length=%lu (field='%@')", (unsigned long)l, tf.stringValue]);

                            tf.stringValue = @"0123456789";
                            CollapseSelectionToEnd(tw, tf);
                            [kv pointerBeganAt:bsC];
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                [kv pointerMovedTo:offP];
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    [kv pointerEndedAt:offP cancelled:NO];
                                    check(@"backspace_slide_off_stops_repeat", [tf.stringValue isEqualToString:@"012345678"],
                                          [NSString stringWithFormat:@"expected '012345678', got '%@'", tf.stringValue]);
                                    next();
                                });
                            });
                        });
                    });
                });
            }];

            // Step 6: 0.2b trackpad layout & pill geometry
            [runner.steps addObject:^(void (^next)(void)) {
                [d selectPinnedMode];
                [d setTrackpadMode:YES];
                [d positionPanelOnScreen];
                [d.panel orderFrontRegardless];
                KeyboardView *kv = d.keyView;
                [kv layoutKeys];

                BOOL modeOK = (d.trackpadMode && kv.trackpadMode && kv.rows.count == 1);
                check(@"trackpad_mode_switch_rows", modeOK,
                      [NSString stringWithFormat:@"mode=%d viewMode=%d rows=%lu", d.trackpadMode, kv.trackpadMode, (unsigned long)kv.rows.count]);

                BOOL w13 = YES, inside = YES, noOv = YES, clearOfPad = YES;
                CGFloat padBottomInFlipped = NSMaxY(kv.tpPadFrame);
                for (NSArray<KKey *> *r in kv.rows) {
                    CGFloat sum = 0;
                    for (NSUInteger i = 0; i < r.count; i++) {
                        KKey *k = r[i];
                        sum += k.weight;
                        if (NSMinX(k.frame) < -0.5 || NSMaxX(k.frame) > NSWidth(kv.bounds) + 0.5 ||
                            NSMinY(k.frame) < -0.5 || NSMaxY(k.frame) > NSHeight(kv.bounds) + 0.5) inside = NO;
                        if (NSMinY(k.frame) < padBottomInFlipped - 0.5) clearOfPad = NO;
                        for (NSUInteger j = i + 1; j < r.count; j++) {
                            if (NSIntersectsRect(k.frame, r[j].frame)) noOv = NO;
                        }
                    }
                    if (fabs(sum - 13.0) > 0.02) w13 = NO;
                }
                BOOL padSizeOK = (NSWidth(kv.tpPadFrame) > 800 && NSHeight(kv.tpPadFrame) > 80);
                check(@"trackpad_bottom_row_13u_and_pad_clear", w13 && inside && noOv && clearOfPad && padSizeOK,
                      [NSString stringWithFormat:@"w13=%d inside=%d noOv=%d clear=%d pad=%@ bottomRow=%@",
                       w13, inside, noOv, clearOfPad, NSStringFromRect(kv.tpPadFrame),
                       NSStringFromRect(((KKey *)kv.rows.firstObject.firstObject).frame)]);

                BOOL pillsOK = (!NSIsEmptyRect(kv.pillLongPressFrame) && !NSIsEmptyRect(kv.pillModeFrame) &&
                                !NSIntersectsRect(kv.pillLongPressFrame, kv.pillModeFrame) &&
                                NSMinY(kv.pillLongPressFrame) >= [kv bannerHeight] + 8.0 - 0.5 &&
                                NSMaxY(kv.pillLongPressFrame) <= NSMinY(kv.tpPadFrame) + 0.5);
                check(@"trackpad_pills_non_overlap", pillsOK,
                      [NSString stringWithFormat:@"lpPill=%@ modePill=%@", NSStringFromRect(kv.pillLongPressFrame), NSStringFromRect(kv.pillModeFrame)]);

                // Toggle via top-right pill click simulation.
                NSPoint modePillCenter = NSMakePoint(NSMidX(kv.pillModeFrame), NSMidY(kv.pillModeFrame));
                [kv pointerBeganAt:modePillCenter];
                [kv pointerEndedAt:modePillCenter cancelled:NO];
                BOOL backToKeyboard = (!d.trackpadMode && !kv.trackpadMode && kv.rows.count == 4);
                // And toggle back into trackpad via bottom-less pill (need top-right pill in keyboard mode).
                NSPoint modePillCenter2 = NSMakePoint(NSMidX(kv.pillModeFrame), NSMidY(kv.pillModeFrame));
                [kv pointerBeganAt:modePillCenter2];
                [kv pointerEndedAt:modePillCenter2 cancelled:NO];
                BOOL backToTrackpad = (d.trackpadMode && kv.trackpadMode);
                check(@"trackpad_top_pill_roundtrip", backToKeyboard && backToTrackpad,
                      [NSString stringWithFormat:@"backToKeyboard=%d backToTrackpad=%d", backToKeyboard, backToTrackpad]);
                next();
            }];

            // Step 7: trackpad relative cursor move, screen clamp, tap left, slide-off cancel
            [runner.steps addObject:^(void (^next)(void)) {
                d.trackpadSensLevel = 1; // 1.3x standard
                d.keyView.sensLevel = 1;
                [tw makeKeyAndOrderFront:nil];
                [app activateIgnoringOtherApps:YES];
                [d.panel orderFrontRegardless];

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    KeyboardView *kv = d.keyView;
                    [kv layoutKeys];
                    NSRect cvScreenR = [tw convertRectToScreen:[cv convertRect:cv.bounds toView:nil]];
                    NSPoint cvCenterAppKit = NSMakePoint(NSMidX(cvScreenR), NSMidY(cvScreenR));
                    cvQuartz = [d quartzPointFromAppKit:cvCenterAppKit];
                    savedCursor = [d currentQuartzMouseLocation];
                    WarpCursorToQuartz(cvQuartz);

                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        CGPoint beforeMove = [d currentQuartzMouseLocation];
                        NSUInteger m0 = d.statMouseMoves;
                        NSPoint c = NSMakePoint(NSMidX(kv.tpPadFrame), NSMidY(kv.tpPadFrame));
                        [kv pointerBeganAt:c];
                        [kv pointerMovedTo:NSMakePoint(c.x + 40.0, c.y + 25.0)];

                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        CGPoint afterMove = [d currentQuartzMouseLocation];
                        [kv pointerEndedAt:NSMakePoint(c.x + 40.0, c.y + 25.0) cancelled:YES];

                        CGFloat expDx = 40.0 * 1.3, expDy = 25.0 * 1.3;
                        CGFloat realDx = afterMove.x - beforeMove.x, realDy = afterMove.y - beforeMove.y;
                        BOOL moveOK = (d.statMouseMoves > m0 && fabs(realDx - expDx) <= 10.0 && fabs(realDy - expDy) <= 10.0);
                        check(@"trackpad_relative_cursor_move", moveOK,
                              [NSString stringWithFormat:@"expected delta (%.1f, %.1f), got (%.1f, %.1f)", expDx, expDy, realDx, realDy]);

                        // Screen bounds clamp (drive far past top-right corner; must land near right edge inside bounds).
                        [d trackpadMoveByDeltaX:999999.0 deltaY:-999999.0];
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        CGPoint clamped = [d currentQuartzMouseLocation];
                        NSRect ub = [d quartzUnionScreenBounds];
                        BOOL inBounds = (clamped.x > NSMaxX(ub) - 15.0 && clamped.x <= NSMaxX(ub) &&
                                         clamped.y >= NSMinY(ub) && clamped.y <= NSMinY(ub) + 15.0);
                        check(@"trackpad_cursor_clamped_to_screen", inBounds,
                              [NSString stringWithFormat:@"clamped=(%.1f,%.1f) bounds=%@", clamped.x, clamped.y, NSStringFromRect(ub)]);
                        WarpCursorToQuartz(cvQuartz);

                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            // Clean tap on trackpad fires left click once.
                            NSInteger st0 = (NSInteger)d.statLeftClicks;
                            beforeG1 = gCtxMouseDown;
                            beforeG2 = gCtxMouseUp;
                            [kv pointerBeganAt:c];
                            [kv pointerEndedAt:c cancelled:NO];
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                check(@"trackpad_tap_clicks_left_once",
                                      ((NSInteger)d.statLeftClicks == st0 + 1) && gCtxMouseDown == beforeG1 + 1 && gCtxMouseUp == beforeG2 + 1,
                                      [NSString stringWithFormat:@"statDelta=%ld viewDownDelta=%ld viewUpDelta=%ld",
                                       (long)((NSInteger)d.statLeftClicks - st0), (long)(gCtxMouseDown - beforeG1), (long)(gCtxMouseUp - beforeG2)]);

                                // Slide beyond threshold cancels tap click.
                                WarpCursorToQuartz(cvQuartz);
                                NSInteger st1 = (NSInteger)d.statLeftClicks;
                                NSInteger gd0 = gCtxMouseDown;
                                [kv pointerBeganAt:c];
                                [kv pointerMovedTo:NSMakePoint(c.x + 60.0, c.y)];
                                [kv pointerEndedAt:NSMakePoint(c.x + 60.0, c.y) cancelled:NO];
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    check(@"trackpad_slide_off_no_click",
                                          (NSInteger)d.statLeftClicks == st1 && gCtxMouseDown == gd0,
                                          [NSString stringWithFormat:@"statDelta=%ld viewDownDelta=%ld",
                                           (long)((NSInteger)d.statLeftClicks - st1), (long)(gCtxMouseDown - gd0)]);
                                    next();
                                });
                            });
                        });
                        });
                        });
                    });
                });
            }];

            // Step 8: drag lock engages, moves, releases, and auto-releases on dismiss
            [runner.steps addObject:^(void (^next)(void)) {
                KeyboardView *kv = d.keyView;
                KKey *dragKey = nil, *kbKey = nil, *sensKey = nil, *rightKey = nil;
                for (KKey *k in kv.rows.firstObject) {
                    if (k.kind == KKeyTpDragLock) dragKey = k;
                    if (k.kind == KKeyTpKeyboard) kbKey = k;
                    if (k.kind == KKeyTpSensitivity) sensKey = k;
                    if (k.kind == KKeyTpRightClick) rightKey = k;
                }
                WarpCursorToQuartz(cvQuartz);
                beforeG1 = gCtxMouseDown;
                beforeG2 = gCtxMouseUp;
                [d fireKey:dragKey];
                BOOL engaged = (d.dragLocked && d.syntheticLeftDown && kv.dragLocked);

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    // Move cursor on trackpad during drag lock (should emit LeftMouseDragged without moving cursor out of cv).
                    NSPoint c = NSMakePoint(NSMidX(kv.tpPadFrame), NSMidY(kv.tpPadFrame));
                    [kv pointerBeganAt:c];
                    [kv pointerMovedTo:NSMakePoint(c.x + 20.0, c.y)];
                    [kv pointerEndedAt:NSMakePoint(c.x + 20.0, c.y) cancelled:YES];

                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        // Holding synthetic drag >0.55s must NOT trigger long-press right-click on our own synthetic events.
                        BOOL stillClean = (d.dragLocked && !d.lpRightDownPosted && d.statLongPressRightClicks == 0);
                        [d fireKey:dragKey];
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            BOOL released = (!d.dragLocked && !d.syntheticLeftDown && !kv.dragLocked &&
                                             gCtxMouseDown == beforeG1 + 1 && gCtxMouseUp == beforeG2 + 1);
                            check(@"trackpad_drag_lock_engages_and_releases", engaged && stillClean && released,
                                  [NSString stringWithFormat:@"engaged=%d cleanDuringHold=%d released=%d downDelta=%ld upDelta=%ld",
                                   engaged, stillClean, released, (long)(gCtxMouseDown - beforeG1), (long)(gCtxMouseUp - beforeG2)]);

                            // Auto-release when dismissing keyboard or leaving trackpad mode.
                            WarpCursorToQuartz(cvQuartz);
                            NSInteger mu0 = gCtxMouseUp;
                            [d fireKey:dragKey];
                            BOOL onAgain = d.syntheticLeftDown;
                            [d dismissKeyboard];
                            BOOL releasedByDismissSync = (!d.syntheticLeftDown && !d.dragLocked);
                            __block BOOL releasedByDismiss = releasedByDismissSync;

                            // Sensitivity cycle & bottom keys work.
                            NSInteger s0 = d.trackpadSensLevel;
                            [d fireKey:sensKey];
                            BOOL sensCycled = (d.trackpadSensLevel == (s0 + 1) % 3 && kv.sensLevel == d.trackpadSensLevel);

                            // Right-click button emits rightDown/rightUp to target view.
                            [tw makeKeyAndOrderFront:nil];
                            [d setTrackpadMode:YES];
                            [d.panel orderFrontRegardless];
                            WarpCursorToQuartz(cvQuartz);
                            NSInteger rd0 = gCtxRightDown, ru0 = gCtxRightUp;
                            [d fireKey:rightKey];
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                releasedByDismiss = (releasedByDismissSync && gCtxMouseUp == mu0 + 1);
                                check(@"trackpad_dismiss_autoreleases_and_buttons_work",
                                      onAgain && releasedByDismiss && sensCycled && gCtxRightDown == rd0 + 1 && gCtxRightUp == ru0 + 1,
                                      [NSString stringWithFormat:@"onAgain=%d dismissRel=%d sensCycled=%d rightDelta=%ld/%ld",
                                       onAgain, releasedByDismiss, sensCycled, (long)(gCtxRightDown - rd0), (long)(gCtxRightUp - ru0)]);
                                // Return to keyboard via KKeyTpKeyboard button.
                                [d setTrackpadMode:YES];
                                [d fireKey:kbKey];
                                check(@"trackpad_bottom_keyboard_button_returns", (!d.trackpadMode && !kv.trackpadMode && kv.rows.count == 4),
                                      [NSString stringWithFormat:@"trackpadMode=%d rows=%lu", d.trackpadMode, (unsigned long)kv.rows.count]);
                                // Restore keyboard visible for long-press tests (panel stays below tw).
                                [d selectPinnedMode];
                                [d refreshAutoVisibility];
                                next();
                            });
                        });
                    });
                });
            }];

            // Step 9: Long-press right-click real pipeline through CGEventTap (also test two-finger synthetic helper via tapsBegan path)
            [runner.steps addObject:^(void (^next)(void)) {
                [d setLongPressRightClickEnabled:YES];
                [d setTrackpadMode:NO];
                [tw makeKeyAndOrderFront:nil];
                [app activateIgnoringOtherApps:YES];
                [d.panel orderFrontRegardless];
                WarpCursorToQuartz(cvQuartz);

                CGEventSourceRef hwSrc = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
                NSPoint cvAppKitMid = NSMakePoint(NSMidX([tw convertRectToScreen:[cv convertRect:cv.bounds toView:nil]]),
                                                 NSMidY([tw convertRectToScreen:[cv convertRect:cv.bounds toView:nil]]));
                CGPoint cvMidQ = [d quartzPointFromAppKit:cvAppKitMid];
                BOOL outsidePanel = !NSPointInRect([d appKitPointFromQuartz:cvMidQ], d.panel.frame);
                WarpCursorToQuartz(cvMidQ);
                cvQuartz = cvMidQ;

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    // Sub-phase A: hold 0.75s -> rightDown fires, then physical leftUp swallowed by tap.
                    NSInteger r0 = gCtxRightDown, ru0 = gCtxRightUp, mu0 = gCtxMouseUp;
                    NSUInteger lp0 = d.statLongPressRightClicks;
                    PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseDown, cvMidQ);

                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        BOOL rightDownBeforeLift = (gCtxRightDown == r0 + 1 && d.lpRightDownPosted);
                        PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseUp, cvMidQ);
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            BOOL cleanAfterLift = (!d.lpRightDownPosted && gCtxRightUp >= ru0 + 1 && gCtxMouseUp == mu0);
                            check(@"long_press_right_click_opens_and_swallows_lift",
                                  outsidePanel && rightDownBeforeLift && cleanAfterLift && d.statLongPressRightClicks == lp0 + 1,
                                  [NSString stringWithFormat:@"outside=%d downBeforeLift=%d cleanLift=%d rightDelta=%ld rightUpDelta=%ld leftUpDelta=%ld tapInstalled=%d",
                                   outsidePanel, rightDownBeforeLift, cleanAfterLift, (long)(gCtxRightDown - r0),
                                   (long)(gCtxRightUp - ru0), (long)(gCtxMouseUp - mu0), d.eventTapPort != NULL]);

                            // Sub-phase B: quick normal click unaffected.
                            NSInteger md1 = gCtxMouseDown, mu1 = gCtxMouseUp, r1 = gCtxRightDown;
                            PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseDown, cvMidQ);
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseUp, cvMidQ);
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    check(@"quick_click_passes_through_tap",
                                          gCtxMouseDown == md1 + 1 && gCtxMouseUp == mu1 + 1 && gCtxRightDown == r1,
                                          [NSString stringWithFormat:@"down=%ld up=%ld right=%ld",
                                           (long)(gCtxMouseDown - md1), (long)(gCtxMouseUp - mu1), (long)(gCtxRightDown - r1)]);

                                    // Sub-phase C: drag >12pt before 0.55s cancels long-press.
                                    NSInteger r2 = gCtxRightDown;
                                    NSUInteger c0 = d.statLongPressCancelMoves;
                                    CGPoint dragEnd = CGPointMake(cvMidQ.x + 36.0, cvMidQ.y);
                                    PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseDown, cvMidQ);
                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                        PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseDragged, dragEnd);
                                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.58 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                            PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseUp, dragEnd);
                                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                check(@"long_press_moved_cancels",
                                                      gCtxRightDown == r2 && (NSInteger)d.statLongPressCancelMoves >= (NSInteger)(c0 + 1) && !d.lpRightDownPosted,
                                                      [NSString stringWithFormat:@"rightDelta=%ld cancelMovesDelta=%ld",
                                                       (long)(gCtxRightDown - r2), (long)(d.statLongPressCancelMoves - c0)]);

                                                // Sub-phase D: toggling switch OFF disables long-press; toggle back ON after.
                                                WarpCursorToQuartz(cvMidQ);
                                                [d setLongPressRightClickEnabled:NO];
                                                NSInteger r3 = gCtxRightDown;
                                                PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseDown, cvMidQ);
                                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.68 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                    PostFakeHardwareLeft(hwSrc, kCGEventLeftMouseUp, cvMidQ);
                                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                                        BOOL disabledOK = (gCtxRightDown == r3);
                                                        [d setLongPressRightClickEnabled:YES];
                                                        check(@"long_press_toggle_off_disables", disabledOK,
                                                              [NSString stringWithFormat:@"rightDeltaWhileOff=%ld", (long)(gCtxRightDown - r3)]);
                                                        if (hwSrc) CFRelease(hwSrc);
                                                        WarpCursorToQuartz(savedCursor);
                                                        next();
                                                    });
                                                });
                                            });
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            }];

            // Step 10: two-finger scroll simulation emits real pixel scroll wheel events with phases
            [runner.steps addObject:^(void (^next)(void)) {
                [d setTrackpadMode:YES];
                [d.keyView layoutKeys];
                KeyboardView *kv = d.keyView;
                NSPoint c = NSMakePoint(NSMidX(kv.tpPadFrame), NSMidY(kv.tpPadFrame));
                [kv pointerBeganAt:c];
                [kv pointerEndedAt:c cancelled:YES];

                gScrollTapCount = 0;
                gScrollAxis1Sum = 0;
                gScrollPoint1Sum = 0;
                gScrollPhaseMask = 0;
                __block NSUInteger statLeft0 = d.statLeftClicks;
                __block NSUInteger statMove0 = d.statMouseMoves;

                CFMachPortRef stPort = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly,
                                                         CGEventMaskBit(kCGEventScrollWheel), ScrollTapCounterCallback, NULL);
                CFRunLoopSourceRef stSrc = stPort ? CFMachPortCreateRunLoopSource(kCFAllocatorDefault, stPort, 0) : NULL;
                if (stSrc) CFRunLoopAddSource(CFRunLoopGetMain(), stSrc, kCFRunLoopCommonModes);
                if (stPort) CGEventTapEnable(stPort, true);

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    // Two-finger swipe up: dy=-20 then dy=-10 -> wheel1 deltas -30 and -15 (sum -45).
                    [kv applyTwoFingerPanDeltaX:0.0 deltaY:-20.0];
                    [kv applyTwoFingerPanDeltaX:0.0 deltaY:-10.0];
                    [kv endTrackpadScrollIfNeeded];

                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (stSrc) {
                            CFRunLoopRemoveSource(CFRunLoopGetMain(), stSrc, kCFRunLoopCommonModes);
                            CFRelease(stSrc);
                        }
                        if (stPort) {
                            CGEventTapEnable(stPort, false);
                            CFRelease(stPort);
                        }
                        BOOL phaseOK = ((gScrollPhaseMask & (1 << kCGScrollPhaseBegan)) != 0 &&
                                        (gScrollPhaseMask & (1 << kCGScrollPhaseEnded)) != 0);
                        BOOL deltaOK = (gScrollPoint1Sum == -45 || (gScrollPoint1Sum == 0 && gScrollAxis1Sum <= -2));
                        BOOL ok = (gScrollTapCount >= 3 && phaseOK && deltaOK &&
                                   d.statLeftClicks == statLeft0 && d.statMouseMoves == statMove0);
                        check(@"trackpad_two_finger_scroll_simulation", ok,
                              [NSString stringWithFormat:@"scrollEventsSeen=%ld point1Sum=%ld axis1Sum=%ld phaseMask=0x%lx leftDelta=%ld moveDelta=%ld",
                               (long)gScrollTapCount, (long)gScrollPoint1Sum, (long)gScrollAxis1Sum, (long)gScrollPhaseMask,
                               (long)(d.statLeftClicks - statLeft0), (long)(d.statMouseMoves - statMove0)]);

                        // Restore keyboard mode cleanly before runner.onDone.
                        [d setTrackpadMode:NO];
                        next();
                    });
                });
            }];

            runner.onDone = ^{
                // Ensure clean persistent state for the LaunchAgent daemon after self-test.
                [d releaseDragLockIfNeeded];
                [d setLongPressRightClickEnabled:YES];
                [d setTrackpadMode:NO];
                [d selectAutoMode];
                d.modePinned = NO;
                d.userHiddenManual = NO;
                d.trackpadSensLevel = 1;
                d.keyView.sensLevel = 1;
                NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
                [ud setBool:NO forKey:kDefaultsPinnedKey];
                [ud setBool:NO forKey:kDefaultsTrackpadKey];
                [ud setBool:YES forKey:kDefaultsLpRightKey];
                [ud setInteger:1 forKey:kDefaultsSensLevelKey];
                [ud synchronize];
                WriteLog(selfTestLogPath, log, [NSString stringWithFormat:@"SUMMARY: %ld/%ld passed", (long)passed, (long)total]);
                [NSApp terminate:nil];
            };
            [runner start];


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
