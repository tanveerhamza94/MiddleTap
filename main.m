// MiddleTap — three-finger click / tap on the trackpad = middle mouse click,
// plus global keyboard shortcuts for sleep, lock, media keys and more.
// A small menu-bar app with a settings window, for macOS on Apple silicon.

#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <IOKit/hidsystem/ev_keymap.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <math.h>

// ---------------------------------------------------------------------------
// Private MultitouchSupport.framework (loaded at runtime with dlopen)
// ---------------------------------------------------------------------------
typedef struct { float x, y; } MTPoint;
typedef struct { MTPoint pos, vel; } MTVector;
typedef struct {
    int      frame;
    double   timestamp;
    int      identifier, state, fingerID, handID;
    MTVector normalized;          // 0..1 position on the pad
    float    size;
    int      zero1;
    float    angle, majorAxis, minorAxis;
    MTVector mm;
    int      zero2[2];
    float    unk2;
} MTTouch;

typedef void *MTDeviceRef;
typedef int (*MTContactCallback)(MTDeviceRef, const MTTouch *, int, double, int);

static CFArrayRef (*pMTDeviceCreateList)(void);
static void (*pMTRegisterContactFrameCallback)(MTDeviceRef, MTContactCallback);
static void (*pMTUnregisterContactFrameCallback)(MTDeviceRef, MTContactCallback);
static void (*pMTDeviceStart)(MTDeviceRef, int);
static void (*pMTDeviceStop)(MTDeviceRef);

static BOOL loadMultitouch(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW);
    if (!h) return NO;
    pMTDeviceCreateList               = dlsym(h, "MTDeviceCreateList");
    pMTRegisterContactFrameCallback   = dlsym(h, "MTRegisterContactFrameCallback");
    pMTUnregisterContactFrameCallback = dlsym(h, "MTUnregisterContactFrameCallback");
    pMTDeviceStart                    = dlsym(h, "MTDeviceStart");
    pMTDeviceStop                     = dlsym(h, "MTDeviceStop");
    return pMTDeviceCreateList && pMTRegisterContactFrameCallback && pMTDeviceStart;
}

// ---------------------------------------------------------------------------
// Settings keys
// ---------------------------------------------------------------------------
static NSString *const kClickEnabled = @"clickEnabled";
static NSString *const kTapEnabled   = @"tapEnabled";
static NSString *const kTapTimeMs    = @"tapTimeMs";      // max tap duration, milliseconds
static NSString *const kTapMovePct   = @"tapMovePercent"; // max movement, % of pad size
static NSString *const kShowMenuIcon = @"showMenuBarIcon";
static NSString *const kLaunchedOnce = @"hasLaunchedBefore";
static NSString *const kShortcuts    = @"shortcuts";          // array of shortcut dictionaries
static NSString *const kShortcutsOn  = @"shortcutsEnabled";   // master switch
static NSString *const kConfirmSleep = @"confirmBeforeSleep"; // 3-second countdown before sleeping
static NSString *const kSettingsTab  = @"settingsTab";

// ---------------------------------------------------------------------------
// Shared state
// ---------------------------------------------------------------------------
static _Atomic int    gFingers = 0;                  // fingers currently on the pad
static _Atomic bool   gClickedDuringGesture = false; // a physical click happened this gesture
static _Atomic bool   gClickOn = true;
static _Atomic bool   gTapOn   = true;
static _Atomic double gMaxTapDuration = 0.30;        // seconds
static _Atomic float  gMaxTapMovement = 0.04f;       // normalized pad units

static CFMachPortRef gEventTap = NULL;
static CFRunLoopSourceRef gEventTapSource = NULL;
static bool gMiddleDown = false;                     // main thread only

// Tap-gesture tracking (multitouch callback thread only)
static bool   tActive = false, tValid = false, tSawThree = false;
static double tStart = 0;
static float  tCx = 0, tCy = 0;

static void postMiddleClick(void) {
    CGEventRef cur = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(cur);
    CFRelease(cur);

    CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventOtherMouseDown, p, kCGMouseButtonCenter);
    CGEventRef up   = CGEventCreateMouseEvent(NULL, kCGEventOtherMouseUp,   p, kCGMouseButtonCenter);
    CGEventSetIntegerValueField(down, kCGMouseEventClickState, 1);
    CGEventSetIntegerValueField(up,   kCGMouseEventClickState, 1);
    CGEventPost(kCGHIDEventTap, down);
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(down);
    CFRelease(up);
}

static int touchCallback(MTDeviceRef dev, const MTTouch *touches, int n, double ts, int frame) {
    (void)dev; (void)ts; (void)frame;
    atomic_store(&gFingers, n);
    double now = CFAbsoluteTimeGetCurrent();

    if (n > 0 && !tActive) {               // gesture begins
        tActive = true; tValid = true; tSawThree = false; tStart = now;
        atomic_store(&gClickedDuringGesture, false);
    }
    if (!tActive) return 0;

    if (n > 3) tValid = false;             // four+ fingers: not our gesture

    if (n == 3 && tValid) {
        float cx = 0, cy = 0;
        for (int i = 0; i < 3; i++) { cx += touches[i].normalized.pos.x; cy += touches[i].normalized.pos.y; }
        cx /= 3; cy /= 3;
        if (!tSawThree) { tSawThree = true; tCx = cx; tCy = cy; }
        else if (hypotf(cx - tCx, cy - tCy) > atomic_load(&gMaxTapMovement)) tValid = false; // a swipe
    }

    if (n == 0) {                          // all fingers lifted
        tActive = false;
        if (tValid && tSawThree
            && (now - tStart) <= atomic_load(&gMaxTapDuration)
            && !atomic_load(&gClickedDuringGesture)
            && atomic_load(&gTapOn)) {
            dispatch_async(dispatch_get_main_queue(), ^{ postMiddleClick(); });
        }
    }
    return 0;
}

// Fully removes the event tap. Used when Accessibility permission is revoked: a tap
// left in place without permission can stall mouse input system-wide.
static void removeEventTap(void) {
    if (!gEventTap) return;
    CGEventTapEnable(gEventTap, false);
    if (gEventTapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), gEventTapSource, kCFRunLoopCommonModes);
        CFRelease(gEventTapSource);
        gEventTapSource = NULL;
    }
    CFMachPortInvalidate(gEventTap);
    CFRelease(gEventTap);
    gEventTap = NULL;
    gMiddleDown = false;
}

static CGEventRef eventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef ev, void *ref) {
    (void)proxy; (void)ref;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        // Only re-enable if we still have permission; otherwise back off completely.
        if (gEventTap) {
            if (AXIsProcessTrusted()) CGEventTapEnable(gEventTap, true);
            else dispatch_async(dispatch_get_main_queue(), ^{ removeEventTap(); });
        }
        return ev;
    }
    switch (type) {
        case kCGEventLeftMouseDown:
            if (atomic_load(&gClickOn) && atomic_load(&gFingers) == 3) {
                atomic_store(&gClickedDuringGesture, true);
                gMiddleDown = true;
                CGEventSetType(ev, kCGEventOtherMouseDown);
                CGEventSetIntegerValueField(ev, kCGMouseEventButtonNumber, kCGMouseButtonCenter);
            }
            break;
        case kCGEventLeftMouseDragged:
            if (gMiddleDown) {
                CGEventSetType(ev, kCGEventOtherMouseDragged);
                CGEventSetIntegerValueField(ev, kCGMouseEventButtonNumber, kCGMouseButtonCenter);
            }
            break;
        case kCGEventLeftMouseUp:
            if (gMiddleDown) {
                gMiddleDown = false;
                CGEventSetType(ev, kCGEventOtherMouseUp);
                CGEventSetIntegerValueField(ev, kCGMouseEventButtonNumber, kCGMouseButtonCenter);
            }
            break;
        default: break;
    }
    return ev;
}

// ---------------------------------------------------------------------------
// Menu-bar icon: a small trackpad outline with three fingertips (template image)
// ---------------------------------------------------------------------------
static NSImage *menuBarIcon(void) {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(20, 16) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [NSColor.blackColor set];
        NSBezierPath *pad = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(1.5, 1.5, 17, 13) xRadius:3 yRadius:3];
        pad.lineWidth = 1.4;
        [pad stroke];
        CGFloat d = 3.6;
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(4.6 - d/2, 7.0 - d/2, d, d)] fill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(10.0 - d/2, 8.6 - d/2, d, d)] fill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(15.4 - d/2, 7.0 - d/2, d, d)] fill];
        return YES;
    }];
    img.template = YES;
    img.accessibilityDescription = @"MiddleTap";
    return img;
}

// ---------------------------------------------------------------------------
// UI building blocks
// ---------------------------------------------------------------------------

// Rounded "grouped" background, like System Settings sections.
@interface GroupView : NSView
@end
@implementation GroupView
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {
    self.layer.cornerRadius = 10;
    self.layer.borderWidth = 0.5;
    self.layer.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:0.045].CGColor;
    self.layer.borderColor = NSColor.separatorColor.CGColor;
}
@end

// Live test area: shows fingers on the trackpad and catches middle clicks.
@interface TestPadView : NSView
@property NSInteger middleClicks;
@property CGFloat flash;
@property (copy) NSString *message;
@property (strong) NSTimer *flashTimer;
@end

@implementation TestPadView
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) { _message = @"Middle-click here to test"; }
    return self;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)isFlipped { return YES; }

- (void)otherMouseDown:(NSEvent *)e {
    if (e.buttonNumber != 2) return;
    self.middleClicks++;
    self.message = [NSString stringWithFormat:@"Middle click ✓   (%ld)", (long)self.middleClicks];
    self.flash = 1.0;
    [self.flashTimer invalidate];
    self.flashTimer = [NSTimer scheduledTimerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *t) {
        self.flash -= 0.035;
        if (self.flash <= 0) { self.flash = 0; [t invalidate]; }
        self.needsDisplay = YES;
    }];
    self.needsDisplay = YES;
}
- (void)mouseDown:(NSEvent *)e      { self.message = @"That was a normal click: try three fingers"; self.needsDisplay = YES; }
- (void)rightMouseDown:(NSEvent *)e { self.message = @"That was a right click: try three fingers";  self.needsDisplay = YES; }

- (void)drawRect:(NSRect)dirty {
    NSRect b = NSInsetRect(self.bounds, 1, 1);
    NSBezierPath *outline = [NSBezierPath bezierPathWithRoundedRect:b xRadius:10 yRadius:10];

    NSColor *accent = NSColor.controlAccentColor;
    [[accent colorWithAlphaComponent:0.06 + 0.25 * self.flash] setFill];
    [outline fill];

    CGFloat dash[] = {5, 4};
    [outline setLineDash:dash count:2 phase:0];
    outline.lineWidth = 1.2;
    [[accent colorWithAlphaComponent:0.45 + 0.5 * self.flash] setStroke];
    [outline stroke];

    // Finger indicator: five dots, filled for each finger currently on the trackpad.
    int fingers = atomic_load(&gFingers);
    CGFloat d = 12, gap = 8, total = 5 * d + 4 * gap;
    CGFloat x0 = NSMidX(b) - total / 2, y = 22;
    for (int i = 0; i < 5; i++) {
        NSRect r = NSMakeRect(x0 + i * (d + gap), y, d, d);
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:r];
        if (i < fingers) {
            [(fingers == 3 ? accent : NSColor.secondaryLabelColor) setFill];
            [dot fill];
        } else {
            [NSColor.tertiaryLabelColor setStroke];
            dot.lineWidth = 1;
            [dot stroke];
        }
    }

    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment = NSTextAlignmentCenter;
    NSDictionary *big = @{ NSFontAttributeName: [NSFont systemFontOfSize:14 weight:NSFontWeightMedium],
                           NSForegroundColorAttributeName: NSColor.labelColor, NSParagraphStyleAttributeName: ps };
    NSDictionary *small = @{ NSFontAttributeName: [NSFont systemFontOfSize:11],
                             NSForegroundColorAttributeName: NSColor.secondaryLabelColor, NSParagraphStyleAttributeName: ps };
    [self.message drawInRect:NSMakeRect(b.origin.x, 48, b.size.width, 20) withAttributes:big];
    NSString *sub = fingers > 0 ? [NSString stringWithFormat:@"%d finger%@ on trackpad", fingers, fingers == 1 ? @"" : @"s"]
                                : @"Put three fingers on the trackpad and click or tap";
    [sub drawInRect:NSMakeRect(b.origin.x, 72, b.size.width, 16) withAttributes:small];
}
@end

static NSTextField *label(NSString *s, CGFloat size, NSFontWeight w, NSColor *c) {
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = [NSFont systemFontOfSize:size weight:w];
    t.textColor = c;
    return t;
}

static NSTextField *wrapLabel(NSString *s, CGFloat width) {
    NSTextField *t = [NSTextField wrappingLabelWithString:s];
    t.font = [NSFont systemFontOfSize:11];
    t.textColor = NSColor.secondaryLabelColor;
    t.preferredMaxLayoutWidth = width;
    return t;
}

static NSView *separator(void) {
    NSBox *b = [NSBox new];
    b.boxType = NSBoxSeparator;
    return b;
}

// A titled group of rows with hairline separators between them.
static NSView *section(NSString *title, NSArray<NSView *> *rows) {
    GroupView *group = [GroupView new];
    NSMutableArray *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < rows.count; i++) {
        if (i > 0) [items addObject:separator()];
        [items addObject:rows[i]];
    }
    NSStackView *inner = [NSStackView stackViewWithViews:items];
    inner.orientation = NSUserInterfaceLayoutOrientationVertical;
    inner.alignment = NSLayoutAttributeLeading;
    inner.spacing = 10;
    inner.edgeInsets = NSEdgeInsetsMake(12, 14, 12, 14);
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [group addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:group.topAnchor],
        [inner.bottomAnchor constraintEqualToAnchor:group.bottomAnchor],
        [inner.leadingAnchor constraintEqualToAnchor:group.leadingAnchor],
        [inner.trailingAnchor constraintEqualToAnchor:group.trailingAnchor],
    ]];
    for (NSView *v in items) [v.widthAnchor constraintEqualToAnchor:inner.widthAnchor constant:-28].active = YES;

    NSStackView *outer = [NSStackView stackViewWithViews:@[
        label(title.uppercaseString, 10.5, NSFontWeightSemibold, NSColor.secondaryLabelColor), group]];
    outer.orientation = NSUserInterfaceLayoutOrientationVertical;
    outer.alignment = NSLayoutAttributeLeading;
    outer.spacing = 6;
    [group.widthAnchor constraintEqualToAnchor:outer.widthAnchor].active = YES;
    return outer;
}

// "Title / detail ............ [control]"
static NSView *rowW(NSString *title, NSString *detail, NSView *control, CGFloat wrap) {
    NSMutableArray *texts = [NSMutableArray arrayWithObject:label(title, 13, NSFontWeightRegular, NSColor.labelColor)];
    if (detail) {
        NSTextField *t = wrapLabel(detail, wrap);
        [t setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [texts addObject:t];
    }
    NSStackView *textStack = [NSStackView stackViewWithViews:texts];
    textStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    textStack.alignment = NSLayoutAttributeLeading;
    textStack.spacing = 2;

    NSStackView *h = [NSStackView stackViewWithViews:@[textStack, control]];
    h.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    h.alignment = NSLayoutAttributeCenterY;
    h.distribution = NSStackViewDistributionFill;
    [textStack setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [control setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    return h;
}

static NSView *row(NSString *title, NSString *detail, NSView *control) { return rowW(title, detail, control, 290); }

// Vertical stack whose children all take the stack's full width.
static NSStackView *vstack(NSArray<NSView *> *views, CGFloat spacing) {
    NSStackView *s = [NSStackView stackViewWithViews:views];
    s.orientation = NSUserInterfaceLayoutOrientationVertical;
    s.alignment = NSLayoutAttributeLeading;
    s.spacing = spacing;
    for (NSView *v in views) [v.widthAnchor constraintEqualToAnchor:s.widthAnchor].active = YES;
    return s;
}

static void pinEdges(NSView *child, NSView *parent) {
    child.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [child.topAnchor constraintEqualToAnchor:parent.topAnchor],
        [child.bottomAnchor constraintEqualToAnchor:parent.bottomAnchor],
        [child.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor],
        [child.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor],
    ]];
}

// ---------------------------------------------------------------------------
// Keyboard shortcuts: model
// ---------------------------------------------------------------------------
@interface Shortcut : NSObject
@property (copy) NSString *uid, *action, *name, *param; // param: app path, URL, or Shortcuts name
@property int keyCode;                                  // virtual key code, -1 = none
@property UInt32 mods;                                  // Carbon modifier mask (cmdKey, optionKey, …)
@property BOOL enabled;
+ (instancetype)fromDict:(id)d;
- (NSDictionary *)dict;
@end

@implementation Shortcut
- (instancetype)init {
    if ((self = [super init])) { _uid = NSUUID.UUID.UUIDString; _action = @"sleep"; _name = @""; _keyCode = -1; _enabled = YES; }
    return self;
}
+ (instancetype)fromDict:(id)d {
    if (![d isKindOfClass:NSDictionary.class] || ![d[@"action"] isKindOfClass:NSString.class]) return nil;
    Shortcut *s = [Shortcut new];
    if ([d[@"id"] isKindOfClass:NSString.class]) s.uid = d[@"id"];
    s.action  = d[@"action"];
    s.name    = [d[@"name"] isKindOfClass:NSString.class] ? d[@"name"] : @"";
    s.param   = [d[@"param"] isKindOfClass:NSString.class] ? d[@"param"] : nil;
    s.keyCode = [d[@"key"] isKindOfClass:NSNumber.class] ? [d[@"key"] intValue] : -1;
    s.mods    = [d[@"mods"] isKindOfClass:NSNumber.class] ? [d[@"mods"] unsignedIntValue] : 0;
    s.enabled = [d[@"on"] isKindOfClass:NSNumber.class] ? [d[@"on"] boolValue] : YES;
    return s;
}
- (NSDictionary *)dict {
    NSMutableDictionary *d = [@{ @"id": self.uid, @"action": self.action, @"name": self.name ?: @"",
                                 @"key": @(self.keyCode), @"mods": @(self.mods), @"on": @(self.enabled) } mutableCopy];
    if (self.param) d[@"param"] = self.param;
    return d;
}
@end

// Every action a shortcut can run, grouped as they appear in the Action menu.
static NSArray<NSDictionary *> *actionCatalog(void) {
    static NSArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSColor *media = NSColor.systemPinkColor, *open = NSColor.systemOrangeColor, *mt = NSColor.systemGrayColor;
        a = @[
          @{ @"id": @"sleep",        @"group": @"System",    @"title": @"Sleep",              @"detail": @"Put the Mac to sleep",          @"symbol": @"moon.zzz",       @"color": NSColor.systemPurpleColor },
          @{ @"id": @"lock",         @"group": @"System",    @"title": @"Lock screen",        @"detail": @"Go to the login window",        @"symbol": @"lock",           @"color": NSColor.systemBlueColor },
          @{ @"id": @"displaySleep", @"group": @"System",    @"title": @"Sleep displays",     @"detail": @"Screens off, Mac stays awake",  @"symbol": @"display",        @"color": NSColor.systemTealColor },
          @{ @"id": @"screenSaver",  @"group": @"System",    @"title": @"Start screen saver", @"detail": @"Show the screen saver",         @"symbol": @"sparkles",       @"color": NSColor.systemIndigoColor },
          @{ @"id": @"playPause",    @"group": @"Media",     @"title": @"Play/pause",         @"detail": @"Play or pause what's playing",  @"symbol": @"playpause",      @"color": media },
          @{ @"id": @"mute",         @"group": @"Media",     @"title": @"Mute",               @"detail": @"Turn system sound on or off",   @"symbol": @"speaker.slash",  @"color": media },
          @{ @"id": @"volumeUp",     @"group": @"Media",     @"title": @"Volume up",          @"detail": @"Raise the system volume",       @"symbol": @"speaker.wave.3", @"color": media },
          @{ @"id": @"volumeDown",   @"group": @"Media",     @"title": @"Volume down",        @"detail": @"Lower the system volume",       @"symbol": @"speaker.wave.1", @"color": media },
          @{ @"id": @"openApp",      @"group": @"Open",      @"title": @"Application…",       @"detail": @"Open or switch to an app",      @"symbol": @"app",            @"color": open },
          @{ @"id": @"openURL",      @"group": @"Open",      @"title": @"URL…",               @"detail": @"Open a web page",               @"symbol": @"link",           @"color": open },
          @{ @"id": @"runShortcut",  @"group": @"Open",      @"title": @"Run a Shortcut…",    @"detail": @"Run from the Shortcuts app",    @"symbol": @"square.stack.3d.up", @"color": open },
          @{ @"id": @"toggleClick",  @"group": @"MiddleTap", @"title": @"Toggle three-finger click", @"detail": @"Turn the click gesture on or off", @"symbol": @"hand.tap", @"color": mt },
          @{ @"id": @"toggleTap",    @"group": @"MiddleTap", @"title": @"Toggle three-finger tap",   @"detail": @"Turn the tap gesture on or off",   @"symbol": @"hand.tap", @"color": mt },
        ];
    });
    return a;
}

static NSDictionary *actionInfo(NSString *aid) {
    for (NSDictionary *d in actionCatalog()) if ([d[@"id"] isEqualToString:aid]) return d;
    return nil;
}

static NSURL *urlFromString(NSString *s) {
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return nil;
    if (![s containsString:@"://"] && ![s hasPrefix:@"mailto:"]) s = [@"https://" stringByAppendingString:s];
    return [NSURL URLWithString:s];
}

static NSString *defaultName(NSString *action, NSString *param) {
    if ([action isEqualToString:@"openApp"])
        return param.length ? [@"Open " stringByAppendingString:
                               [NSFileManager.defaultManager displayNameAtPath:param].stringByDeletingPathExtension] : @"Open app";
    if ([action isEqualToString:@"openURL"]) {
        NSString *host = urlFromString(param).host;
        return host.length ? [@"Open " stringByAppendingString:host] : @"Open URL";
    }
    if ([action isEqualToString:@"runShortcut"]) return param.length ? [@"Run " stringByAppendingString:param] : @"Run Shortcut";
    return actionInfo(action)[@"title"] ?: action;
}

static NSString *displayName(Shortcut *s) { return s.name.length ? s.name : defaultName(s.action, s.param); }

static NSString *detailText(Shortcut *s) {
    if ([s.action isEqualToString:@"openURL"] && s.param.length) return s.param;
    return actionInfo(s.action)[@"detail"] ?: @"";
}

// A tinted rounded square with the action's symbol, or the app's own icon.
static NSImage *actionIcon(NSString *action, NSString *param, CGFloat size) {
    NSImage *app = nil;
    if ([action isEqualToString:@"openApp"] && param.length && [NSFileManager.defaultManager fileExistsAtPath:param])
        app = [NSWorkspace.sharedWorkspace iconForFile:param];
    if ([action isEqualToString:@"runShortcut"]) {
        NSURL *u = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.shortcuts"];
        if (u) app = [NSWorkspace.sharedWorkspace iconForFile:u.path];
    }
    NSDictionary *info = actionInfo(action);
    return [NSImage imageWithSize:NSMakeSize(size, size) flipped:NO drawingHandler:^BOOL(NSRect r) {
        if (app) { [app drawInRect:NSInsetRect(r, -size * 0.08, -size * 0.08)]; return YES; }
        NSColor *c = info[@"color"] ?: NSColor.systemGrayColor;
        [[c colorWithAlphaComponent:0.18] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:r xRadius:size * 0.26 yRadius:size * 0.26] fill];
        NSImageSymbolConfiguration *cfg = [[NSImageSymbolConfiguration configurationWithPointSize:size * 0.48 weight:NSFontWeightMedium]
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:c]];
        NSImage *sym = [[NSImage imageWithSystemSymbolName:info[@"symbol"] ?: @"keyboard" accessibilityDescription:nil]
                        imageWithSymbolConfiguration:cfg];
        NSSize s = sym.size;
        [sym drawInRect:NSMakeRect(NSMidX(r) - s.width / 2, NSMidY(r) - s.height / 2, s.width, s.height)];
        return YES;
    }];
}

// ---------------------------------------------------------------------------
// Keyboard shortcuts: key names and modifiers
// ---------------------------------------------------------------------------
static const struct { int code; int n; } kFKeys[] = {
    {kVK_F1,1},{kVK_F2,2},{kVK_F3,3},{kVK_F4,4},{kVK_F5,5},{kVK_F6,6},{kVK_F7,7},{kVK_F8,8},{kVK_F9,9},{kVK_F10,10},
    {kVK_F11,11},{kVK_F12,12},{kVK_F13,13},{kVK_F14,14},{kVK_F15,15},{kVK_F16,16},{kVK_F17,17},{kVK_F18,18},{kVK_F19,19},{kVK_F20,20},
};

static int functionKeyNumber(int kc) {
    for (size_t i = 0; i < sizeof kFKeys / sizeof kFKeys[0]; i++) if (kFKeys[i].code == kc) return kFKeys[i].n;
    return 0;
}

static UInt32 carbonMods(NSEventModifierFlags f) {
    UInt32 m = 0;
    if (f & NSEventModifierFlagCommand) m |= cmdKey;
    if (f & NSEventModifierFlagShift)   m |= shiftKey;
    if (f & NSEventModifierFlagOption)  m |= optionKey;
    if (f & NSEventModifierFlagControl) m |= controlKey;
    return m;
}

static NSEventModifierFlags cocoaMods(UInt32 m) {
    NSEventModifierFlags f = 0;
    if (m & cmdKey)     f |= NSEventModifierFlagCommand;
    if (m & shiftKey)   f |= NSEventModifierFlagShift;
    if (m & optionKey)  f |= NSEventModifierFlagOption;
    if (m & controlKey) f |= NSEventModifierFlagControl;
    return f;
}

static NSArray<NSString *> *modGlyphs(UInt32 m) {
    NSMutableArray *a = [NSMutableArray array];
    if (m & controlKey) [a addObject:@"⌃"];
    if (m & optionKey)  [a addObject:@"⌥"];
    if (m & shiftKey)   [a addObject:@"⇧"];
    if (m & cmdKey)     [a addObject:@"⌘"];
    return a;
}

// The character a key produces on the current keyboard layout, e.g. "S" or "/".
static NSString *layoutCharacter(int kc) {
    TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    if (!data) {
        if (src) CFRelease(src);
        src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        data = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    }
    NSString *out = nil;
    if (data) {
        UInt32 dead = 0;
        UniChar chars[4];
        UniCharCount len = 0;
        if (UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(data), (UInt16)kc, kUCKeyActionDisplay, 0,
                           LMGetKbdType(), kUCKeyTranslateNoDeadKeysBit, &dead, 4, &len, chars) == noErr && len > 0)
            out = [NSString stringWithCharacters:chars length:len];
    }
    if (src) CFRelease(src);
    return out;
}

static NSString *keyName(int kc) {
    switch (kc) {
        case kVK_Return:        return @"↩";
        case kVK_ANSI_KeypadEnter: return @"⌤";
        case kVK_Tab:           return @"⇥";
        case kVK_Space:         return @"Space";
        case kVK_Delete:        return @"⌫";
        case kVK_ForwardDelete: return @"⌦";
        case kVK_Escape:        return @"⎋";
        case kVK_Home:          return @"↖";
        case kVK_End:           return @"↘";
        case kVK_PageUp:        return @"⇞";
        case kVK_PageDown:      return @"⇟";
        case kVK_LeftArrow:     return @"←";
        case kVK_RightArrow:    return @"→";
        case kVK_UpArrow:       return @"↑";
        case kVK_DownArrow:     return @"↓";
    }
    int f = functionKeyNumber(kc);
    if (f) return [NSString stringWithFormat:@"F%d", f];
    NSString *c = layoutCharacter(kc);
    return c.length ? c.uppercaseString : [NSString stringWithFormat:@"#%d", kc];
}

static NSArray<NSString *> *comboGlyphs(int kc, UInt32 m) {
    NSMutableArray *a = [modGlyphs(m) mutableCopy];
    if (kc >= 0) [a addObject:keyName(kc)];
    return a;
}

static NSString *comboString(int kc, UInt32 m) { return [comboGlyphs(kc, m) componentsJoinedByString:@""]; }

// The string NSMenuItem needs to show a key equivalent for this key code.
static NSString *menuKeyEquivalent(int kc) {
    unichar c = 0;
    switch (kc) {
        case kVK_Return:        c = '\r'; break;
        case kVK_Tab:           c = '\t'; break;
        case kVK_Space:         c = ' ';  break;
        case kVK_Delete:        c = NSBackspaceCharacter; break;
        case kVK_Escape:        c = 0x1b; break;
        case kVK_ForwardDelete: c = NSDeleteFunctionKey; break;
        case kVK_Home:          c = NSHomeFunctionKey; break;
        case kVK_End:           c = NSEndFunctionKey; break;
        case kVK_PageUp:        c = NSPageUpFunctionKey; break;
        case kVK_PageDown:      c = NSPageDownFunctionKey; break;
        case kVK_LeftArrow:     c = NSLeftArrowFunctionKey; break;
        case kVK_RightArrow:    c = NSRightArrowFunctionKey; break;
        case kVK_UpArrow:       c = NSUpArrowFunctionKey; break;
        case kVK_DownArrow:     c = NSDownArrowFunctionKey; break;
    }
    int f = functionKeyNumber(kc);
    if (f) c = (unichar)(NSF1FunctionKey + f - 1);
    if (c) return [NSString stringWithCharacters:&c length:1];
    NSString *s = layoutCharacter(kc);
    return s.length == 1 ? s.lowercaseString : @"";
}

// Is this combo one of the enabled macOS shortcuts in System Settings → Keyboard Shortcuts?
static BOOL isSystemHotKey(int kc, UInt32 m) {
    CFArrayRef arr = NULL;
    if (CopySymbolicHotKeys(&arr) != noErr || !arr) return NO;
    const UInt32 mask = cmdKey | shiftKey | optionKey | controlKey;
    BOOL hit = NO;
    for (NSDictionary *d in (__bridge NSArray *)arr) {
        if (![d[(__bridge NSString *)kHISymbolicHotKeyEnabled] boolValue]) continue;
        if ([d[(__bridge NSString *)kHISymbolicHotKeyCode] intValue] == kc
            && ([d[(__bridge NSString *)kHISymbolicHotKeyModifiers] unsignedIntValue] & mask) == (m & mask)) { hit = YES; break; }
    }
    CFRelease(arr);
    return hit;
}

// Built-in combos that aren't listed as symbolic hot keys but still belong to macOS.
static NSString *reservedComboName(int kc, UInt32 m) {
    if (kc == kVK_ANSI_Q && m == (controlKey | cmdKey)) return @"Lock Screen";
    if (kc == kVK_ANSI_Q && (m == (shiftKey | cmdKey) || m == (optionKey | shiftKey | cmdKey))) return @"Log Out";
    if (kc == kVK_Escape && m == (optionKey | cmdKey)) return @"Force Quit";
    if (kc == kVK_Tab && (m == cmdKey || m == (shiftKey | cmdKey))) return @"the app switcher";
    if (kc == kVK_Space && m == (controlKey | cmdKey)) return @"Emoji & Symbols";
    return nil;
}

static const OSType kHotKeySignature = 0x4D546170; // 'MTap'

// Tries a temporary exclusive registration to see whether another app owns the combo.
static BOOL canRegisterHotKey(int kc, UInt32 m) {
    EventHotKeyRef ref = NULL;
    EventHotKeyID hid = { kHotKeySignature, 0xFFFF };
    if (RegisterEventHotKey((UInt32)kc, m, hid, GetApplicationEventTarget(), kEventHotKeyExclusive, &ref) != noErr || !ref) return NO;
    UnregisterEventHotKey(ref);
    return YES;
}

// ---------------------------------------------------------------------------
// Keyboard shortcuts: actions
// ---------------------------------------------------------------------------
static void runTool(NSString *path, NSArray<NSString *> *args) {
    NSError *err = nil;
    [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:path] arguments:args error:&err terminationHandler:nil];
    if (err) NSLog(@"MiddleTap: couldn't run %@: %@", path, err);
}

// Waits a moment so releasing the shortcut's keys doesn't immediately wake the Mac or display.
static void sleepNow(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        runTool(@"/usr/bin/pmset", @[@"sleepnow"]);
    });
}

static void sleepDisplays(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        runTool(@"/usr/bin/pmset", @[@"displaysleepnow"]);
    });
}

static void postKeyCombo(CGKeyCode kc, CGEventFlags flags) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, kc, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, kc, false);
    CGEventSetFlags(down, flags);
    CGEventSetFlags(up, flags);
    CGEventPost(kCGHIDEventTap, down);
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(down);
    CFRelease(up);
}

// Same call the Lock Screen menu item uses; falls back to pressing ⌃⌘Q.
static void lockScreen(void) {
    static void (*lockFn)(void);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY);
        if (h) lockFn = dlsym(h, "SACLockScreenImmediate");
    });
    if (lockFn) lockFn();
    else postKeyCombo(kVK_ANSI_Q, kCGEventFlagMaskControl | kCGEventFlagMaskCommand);
}

// Media keys (play/pause, mute, volume) are "system defined" events, not ordinary key presses.
static void postMediaKey(int key) {
    for (int down = 1; down >= 0; down--) {
        NSEvent *e = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint
                                   modifierFlags:(down ? 0xa00 : 0xb00) timestamp:0 windowNumber:0 context:nil
                                         subtype:8 data1:(key << 16) | ((down ? 0xa : 0xb) << 8) data2:-1];
        CGEventPost(kCGHIDEventTap, e.CGEvent);
    }
}

// ---------------------------------------------------------------------------
// Keyboard shortcuts: views
// ---------------------------------------------------------------------------
static const CGFloat kCapHeight = 18, kCapGap = 3;

static NSDictionary *capAttrs(BOOL dim) {
    return @{ NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium],
              NSForegroundColorAttributeName: dim ? NSColor.tertiaryLabelColor : NSColor.labelColor };
}

static CGFloat capWidth(NSString *g) { return MAX(kCapHeight, ceil([g sizeWithAttributes:capAttrs(NO)].width) + 10); }

static CGFloat capsWidth(NSArray<NSString *> *glyphs) {
    CGFloat w = 0;
    for (NSString *g in glyphs) w += capWidth(g) + kCapGap;
    return glyphs.count ? w - kCapGap : 0;
}

// Draws key caps left to right starting at `o` (top-left, flipped coordinates). Returns the width used.
static CGFloat drawCaps(NSArray<NSString *> *glyphs, NSPoint o, BOOL dim) {
    CGFloat x = o.x;
    NSDictionary *attrs = capAttrs(dim);
    for (NSString *g in glyphs) {
        CGFloat w = capWidth(g);
        NSRect r = NSMakeRect(x, o.y, w, kCapHeight);
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5) xRadius:4 yRadius:4];
        [[NSColor.labelColor colorWithAlphaComponent:dim ? 0.03 : 0.07] setFill];
        [p fill];
        [[NSColor.labelColor colorWithAlphaComponent:dim ? 0.10 : 0.20] setStroke];
        p.lineWidth = 0.8;
        [p stroke];
        NSSize ts = [g sizeWithAttributes:attrs];
        [g drawAtPoint:NSMakePoint(x + (w - ts.width) / 2, o.y + (kCapHeight - ts.height) / 2) withAttributes:attrs];
        x += w + kCapGap;
    }
    return glyphs.count ? x - o.x - kCapGap : 0;
}

@interface KeyCapsView : NSView
@property (copy, nonatomic) NSArray<NSString *> *glyphs;
@property (nonatomic) BOOL dimmed;
@end

@implementation KeyCapsView
- (BOOL)isFlipped { return YES; }
- (NSSize)intrinsicContentSize { return NSMakeSize(capsWidth(self.glyphs), kCapHeight); }
- (void)drawRect:(NSRect)r { drawCaps(self.glyphs, NSZeroPoint, self.dimmed); }
@end

@protocol ShortcutRowDelegate <NSObject>
- (void)shortcutRowSelected:(Shortcut *)s;
- (void)shortcutRowEdit:(Shortcut *)s;
- (void)shortcutRowDelete:(Shortcut *)s;
- (void)shortcutRow:(Shortcut *)s toggled:(BOOL)on;
@end

// One row in the shortcuts list: icon, name + detail, key caps, on/off switch.
@interface ShortcutRowView : NSView
@property (strong) Shortcut *shortcut;
@property (weak) id<ShortcutRowDelegate> delegate;
@property (nonatomic) BOOL selected;
@property BOOL topLine;
@property (strong) NSSwitch *toggle;
@end

@implementation ShortcutRowView
- (instancetype)initWithShortcut:(Shortcut *)s dimmed:(BOOL)dim failed:(BOOL)failed {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    _shortcut = s;

    NSImageView *icon = [NSImageView imageViewWithImage:actionIcon(s.action, s.param, 24)];
    [icon.widthAnchor constraintEqualToConstant:24].active = YES;
    [icon.heightAnchor constraintEqualToConstant:24].active = YES;
    if (dim) icon.alphaValue = 0.5;

    NSTextField *title = label(displayName(s), 13, NSFontWeightRegular, dim ? NSColor.secondaryLabelColor : NSColor.labelColor);
    NSString *detail = failed ? @"Not working: another app is using these keys"
                     : s.keyCode < 0 ? @"No keys set: double-click to add them" : detailText(s);
    NSTextField *sub = label(detail, 11, NSFontWeightRegular, failed ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor);
    for (NSTextField *t in @[title, sub]) {
        t.lineBreakMode = NSLineBreakByTruncatingTail;
        [t setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    }
    NSStackView *texts = [NSStackView stackViewWithViews:@[title, sub]];
    texts.orientation = NSUserInterfaceLayoutOrientationVertical;
    texts.alignment = NSLayoutAttributeLeading;
    texts.spacing = 1;
    [texts setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [texts setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    KeyCapsView *caps = [KeyCapsView new];
    caps.glyphs = s.keyCode >= 0 ? comboGlyphs(s.keyCode, s.mods) : @[];
    caps.dimmed = dim;
    [caps setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.toggle = [NSSwitch new];
    self.toggle.controlSize = NSControlSizeMini;
    self.toggle.state = s.enabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.toggle.target = self;
    self.toggle.action = @selector(toggled:);
    [self.toggle setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *h = [NSStackView stackViewWithViews:@[icon, texts, caps, self.toggle]];
    h.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    h.alignment = NSLayoutAttributeCenterY;
    h.spacing = 10;
    [h setCustomSpacing:12 afterView:caps];
    h.edgeInsets = NSEdgeInsetsMake(7, 14, 7, 14);
    [self addSubview:h];
    pinEdges(h, self);

    self.toolTip = s.keyCode >= 0 ? [NSString stringWithFormat:@"%@  %@", displayName(s), comboString(s.keyCode, s.mods)] : nil;
    self.accessibilityLabel = displayName(s);
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)setSelected:(BOOL)v { _selected = v; self.needsDisplay = YES; }

- (void)drawRect:(NSRect)dirty {
    if (self.selected) {
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.16] setFill];
        [NSBezierPath fillRect:self.bounds];
    }
    if (self.topLine) {
        CGFloat px = 1.0 / (self.window.backingScaleFactor ?: 2);
        [NSColor.separatorColor setFill];
        [NSBezierPath fillRect:NSMakeRect(14, 0, self.bounds.size.width - 28, px)];
    }
}

// Clicks anywhere except the switch belong to the row.
- (NSView *)hitTest:(NSPoint)p {
    NSView *v = [super hitTest:p];
    if (!v) return nil;
    return (v == self.toggle || [v isDescendantOf:self.toggle]) ? v : self;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }

- (void)mouseDown:(NSEvent *)e {
    [self.window makeFirstResponder:self];
    [self.delegate shortcutRowSelected:self.shortcut];
    if (e.clickCount == 2) [self.delegate shortcutRowEdit:self.shortcut];
}

- (void)keyDown:(NSEvent *)e {
    if (e.keyCode == kVK_Delete || e.keyCode == kVK_ForwardDelete) [self.delegate shortcutRowDelete:self.shortcut];
    else if (e.keyCode == kVK_Return || e.keyCode == kVK_ANSI_KeypadEnter) [self.delegate shortcutRowEdit:self.shortcut];
    else [super keyDown:e];
}

- (NSMenu *)menuForEvent:(NSEvent *)e {
    [self.delegate shortcutRowSelected:self.shortcut];
    NSMenu *m = [NSMenu new];
    [m addItemWithTitle:@"Edit…" action:@selector(menuEdit:) keyEquivalent:@""].target = self;
    [m addItemWithTitle:@"Delete" action:@selector(menuDelete:) keyEquivalent:@""].target = self;
    return m;
}

- (void)menuEdit:(id)s   { [self.delegate shortcutRowEdit:self.shortcut]; }
- (void)menuDelete:(id)s { [self.delegate shortcutRowDelete:self.shortcut]; }
- (void)toggled:(NSSwitch *)s { [self.delegate shortcutRow:self.shortcut toggled:s.state == NSControlStateValueOn]; }
@end

// Bottom strip of the list: + / − buttons and a hint, with a hairline above.
@interface ListBarView : NSView
@end
@implementation ListBarView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    CGFloat px = 1.0 / (self.window.backingScaleFactor ?: 2);
    [NSColor.separatorColor setFill];
    [NSBezierPath fillRect:NSMakeRect(0, 0, self.bounds.size.width, px)];
}
@end

// ---------------------------------------------------------------------------
// Keyboard shortcuts: key recorder field
// ---------------------------------------------------------------------------
@interface ShortcutRecorder : NSView
@property (nonatomic) int keyCode;      // -1 = empty
@property (nonatomic) UInt32 mods;
@property (readonly) BOOL recording;
@property (copy) void (^onChange)(void);
@property (copy) void (^onRejected)(void);
- (void)stopRecording;
@end

@interface ShortcutRecorder ()
@property (readwrite) BOOL recording;
@property UInt32 liveMods;
@property (strong) id monitor;
@property (strong) NSButton *clearButton;
@end

@implementation ShortcutRecorder
- (instancetype)initWithFrame:(NSRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    _keyCode = -1;
    NSImage *x = [NSImage imageWithSystemSymbolName:@"xmark.circle.fill" accessibilityDescription:@"Clear shortcut"];
    self.clearButton = [NSButton buttonWithImage:x target:self action:@selector(clear:)];
    self.clearButton.bordered = NO;
    self.clearButton.contentTintColor = NSColor.tertiaryLabelColor;
    self.clearButton.toolTip = @"Clear";
    self.clearButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.clearButton];
    [NSLayoutConstraint activateConstraints:@[
        [self.clearButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-6],
        [self.clearButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    self.clearButton.hidden = YES;
    self.accessibilityRole = NSAccessibilityButtonRole;
    self.accessibilityLabel = @"Shortcut keys";
    return self;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(NSViewNoIntrinsicMetric, 26); }
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }

- (NSRect)fieldRect { return NSInsetRect(self.bounds, 1, 1); }
- (void)drawFocusRingMask { [[NSBezierPath bezierPathWithRoundedRect:[self fieldRect] xRadius:6 yRadius:6] fill]; }
- (NSRect)focusRingMaskBounds { return [self fieldRect]; }

- (void)setKeyCode:(int)kc { _keyCode = kc; [self updateClear]; self.needsDisplay = YES; }
- (void)setMods:(UInt32)m  { _mods = m; self.needsDisplay = YES; }
- (void)updateClear { self.clearButton.hidden = self.recording || self.keyCode < 0; }

- (void)drawRect:(NSRect)dirty {
    NSRect r = [self fieldRect];
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:6 yRadius:6];
    [NSColor.textBackgroundColor setFill];
    [p fill];
    [(self.recording ? NSColor.controlAccentColor : [NSColor.labelColor colorWithAlphaComponent:0.22]) setStroke];
    p.lineWidth = self.recording ? 1.5 : 0.8;
    [p stroke];

    CGFloat capY = NSMidY(r) - kCapHeight / 2;
    NSDictionary *small = @{ NSFontAttributeName: [NSFont systemFontOfSize:12],
                             NSForegroundColorAttributeName: NSColor.placeholderTextColor };
    if (self.recording) {
        CGFloat w = drawCaps(modGlyphs(self.liveMods), NSMakePoint(8, capY), NO);
        if (!self.liveMods) {
            NSString *t = @"Type a shortcut";
            NSSize ts = [t sizeWithAttributes:small];
            [t drawAtPoint:NSMakePoint(10 + w, NSMidY(r) - ts.height / 2) withAttributes:small];
        }
        NSDictionary *acc = @{ NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
                               NSForegroundColorAttributeName: NSColor.controlAccentColor };
        NSString *rec = @"Recording…";
        NSSize rs = [rec sizeWithAttributes:acc];
        [rec drawAtPoint:NSMakePoint(NSMaxX(r) - rs.width - 10, NSMidY(r) - rs.height / 2) withAttributes:acc];
    } else if (self.keyCode >= 0) {
        drawCaps(comboGlyphs(self.keyCode, self.mods), NSMakePoint(8, capY), NO);
    } else {
        NSString *t = @"Click to record a shortcut";
        NSSize ts = [t sizeWithAttributes:small];
        [t drawAtPoint:NSMakePoint(10, NSMidY(r) - ts.height / 2) withAttributes:small];
    }
}

- (void)mouseDown:(NSEvent *)e {
    if (self.window.firstResponder != self) [self.window makeFirstResponder:self];
    else if (!self.recording) [self startRecording];
}

- (BOOL)becomeFirstResponder { [self startRecording]; return YES; }
- (BOOL)resignFirstResponder { [self stopRecording]; return YES; }

- (void)startRecording {
    if (self.recording) return;
    self.recording = YES;
    self.liveMods = 0;
    [self updateClear];
    __weak typeof(self) ws = self;
    // A local monitor sees keys before menus do, so ⌘Q or ⌘W get recorded instead of acted on.
    self.monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskFlagsChanged
                                                         handler:^NSEvent *(NSEvent *e) { return [ws handle:e]; }];
    self.needsDisplay = YES;
}

- (void)stopRecording {
    if (self.monitor) { [NSEvent removeMonitor:self.monitor]; self.monitor = nil; }
    if (!self.recording) return;
    self.recording = NO;
    [self updateClear];
    self.needsDisplay = YES;
}

- (void)finish { [self stopRecording]; [self.window makeFirstResponder:nil]; }

- (NSEvent *)handle:(NSEvent *)e {
    if (!self.recording || e.window != self.window || !self.window.isKeyWindow) return e;
    UInt32 m = carbonMods(e.modifierFlags);
    if (e.type == NSEventTypeFlagsChanged) { self.liveMods = m; self.needsDisplay = YES; return nil; }

    int kc = e.keyCode;
    BOOL hasMod = (m & (cmdKey | optionKey | controlKey)) != 0;
    if (!hasMod && !functionKeyNumber(kc)) {
        if (kc == kVK_Escape) { [self finish]; return nil; }
        if (kc == kVK_Delete || kc == kVK_ForwardDelete) { [self clear:nil]; [self finish]; return nil; }
        if (kc == kVK_Tab) { [self stopRecording]; return e; }                                   // move focus
        if (kc == kVK_Return || kc == kVK_ANSI_KeypadEnter) { [self finish]; return e; }         // default button
        NSBeep();
        if (self.onRejected) self.onRejected();
        return nil;
    }
    _keyCode = kc;
    _mods = m;
    [self finish];
    if (self.onChange) self.onChange();
    return nil;
}

- (void)clear:(id)sender {
    self.keyCode = -1;
    self.mods = 0;
    if (self.onChange) self.onChange();
}
@end

// ---------------------------------------------------------------------------
// Keyboard shortcuts: the "New shortcut" / "Edit shortcut" sheet
// ---------------------------------------------------------------------------
@interface ShortcutEditor : NSObject <NSTextFieldDelegate>
@property (strong) NSWindow *sheet;
@property (strong) Shortcut *editing;                 // nil for a new shortcut
@property (copy) NSArray<Shortcut *> *others;         // every other shortcut, for conflict checks
@property (copy) void (^onSave)(Shortcut *s);
- (instancetype)initWithShortcut:(Shortcut *)s others:(NSArray<Shortcut *> *)others;
- (void)teardown;
@end

@interface ShortcutEditor ()
@property (strong) NSPopUpButton *actionPopup, *shortcutPopup;
@property (strong) NSButton *appButton;
@property (strong) NSTextField *urlField, *nameField, *paramLabel, *hint, *warning;
@property (strong) NSImageView *warningIcon;
@property (strong) NSGridRow *paramRow, *warningRow;
@property (strong) ShortcutRecorder *recorder;
@property (strong) NSStackView *root;
@property (copy) NSString *appPath, *wantedShortcut;
@property BOOL blocking;
@end

@implementation ShortcutEditor

static NSTextField *formLabel(NSString *t) {
    NSTextField *l = label(t, 13, NSFontWeightRegular, NSColor.labelColor);
    l.alignment = NSTextAlignmentRight;
    return l;
}

- (instancetype)initWithShortcut:(Shortcut *)s others:(NSArray<Shortcut *> *)others {
    if (!(self = [super init])) return nil;
    _editing = s;
    _others = [others copy];
    if ([s.action isEqualToString:@"openApp"]) _appPath = s.param;
    if ([s.action isEqualToString:@"runShortcut"]) _wantedShortcut = s.param;
    [self build];
    [self load];
    [self loadShortcutsList];
    return self;
}

- (void)build {
    const CGFloat fieldW = 270;

    NSTextField *title = label(self.editing ? @"Edit shortcut" : @"New shortcut", 15, NSFontWeightSemibold, NSColor.labelColor);

    // Action menu, grouped with section headers
    self.actionPopup = [NSPopUpButton new];
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    NSString *group = nil;
    for (NSDictionary *info in actionCatalog()) {
        if (![info[@"group"] isEqualToString:group]) {
            if (group) [menu addItem:NSMenuItem.separatorItem];
            group = info[@"group"];
            NSMenuItem *h;
            if (@available(macOS 14.0, *)) h = [NSMenuItem sectionHeaderWithTitle:group];
            else { h = [[NSMenuItem alloc] initWithTitle:group action:nil keyEquivalent:@""]; h.enabled = NO; }
            [menu addItem:h];
        }
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:info[@"title"] action:nil keyEquivalent:@""];
        it.representedObject = info[@"id"];
        it.image = actionIcon(info[@"id"], nil, 16);
        [menu addItem:it];
    }
    self.actionPopup.menu = menu;
    self.actionPopup.target = self;
    self.actionPopup.action = @selector(actionChanged:);

    // Per-action parameter controls (only one is visible at a time)
    self.appButton = [NSButton buttonWithTitle:@"Choose App…" target:self action:@selector(chooseApp:)];
    self.appButton.imagePosition = NSImageLeading;
    self.urlField = [NSTextField textFieldWithString:@""];
    self.urlField.placeholderString = @"https://example.com";
    self.urlField.delegate = self;
    self.shortcutPopup = [NSPopUpButton new];
    [self.shortcutPopup addItemWithTitle:@"Loading your shortcuts…"];
    self.shortcutPopup.target = self;
    self.shortcutPopup.action = @selector(paramChanged:);
    NSStackView *param = [NSStackView stackViewWithViews:@[self.appButton, self.urlField, self.shortcutPopup]];
    param.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    self.paramLabel = formLabel(@"App");

    // Keys
    self.recorder = [ShortcutRecorder new];
    __weak typeof(self) ws = self;
    self.recorder.onChange = ^{ [ws validate]; };
    self.recorder.onRejected = ^{ [ws showMessage:@"Include ⌘, ⌃, or ⌥ in the shortcut. F1–F20 work on their own." blocking:NO]; };
    self.hint = wrapLabel(@"Click the field, then press the keys. Esc stops recording.", fieldW);

    // Warning box
    self.warningIcon = [NSImageView imageViewWithImage:
        [NSImage imageWithSystemSymbolName:@"exclamationmark.triangle.fill" accessibilityDescription:@"Warning"]];
    self.warningIcon.contentTintColor = NSColor.systemOrangeColor;
    self.warning = [NSTextField wrappingLabelWithString:@""];
    self.warning.font = [NSFont systemFontOfSize:11];
    self.warning.preferredMaxLayoutWidth = fieldW - 40;
    NSStackView *warnStack = [NSStackView stackViewWithViews:@[self.warningIcon, self.warning]];
    warnStack.alignment = NSLayoutAttributeTop;
    warnStack.spacing = 6;
    warnStack.edgeInsets = NSEdgeInsetsMake(6, 8, 6, 8);
    NSBox *warnBox = [NSBox new];
    warnBox.boxType = NSBoxCustom;
    warnBox.borderWidth = 0;
    warnBox.cornerRadius = 6;
    warnBox.fillColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.14];
    warnBox.contentViewMargins = NSZeroSize;
    warnBox.contentView = warnStack;

    // Name
    self.nameField = [NSTextField textFieldWithString:@""];

    for (NSView *v in @[self.actionPopup, self.urlField, self.shortcutPopup, self.recorder, self.nameField, warnBox])
        [v.widthAnchor constraintEqualToConstant:fieldW].active = YES;

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[formLabel(@"Action"), self.actionPopup],
        @[self.paramLabel, param],
        @[formLabel(@"Keys"), self.recorder],
        @[NSGridCell.emptyContentView, self.hint],
        @[NSGridCell.emptyContentView, warnBox],
        @[formLabel(@"Name"), self.nameField],
    ]];
    grid.rowSpacing = 10;
    grid.columnSpacing = 10;
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    for (NSInteger i = 0; i < grid.numberOfRows; i++) [grid rowAtIndex:i].yPlacement = NSGridCellPlacementCenter;
    [grid rowAtIndex:3].topPadding = -5;
    self.paramRow = [grid rowAtIndex:1];
    self.warningRow = [grid rowAtIndex:4];
    self.warningRow.hidden = YES;

    // Buttons
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    cancel.keyEquivalent = @"\e";
    NSButton *save = [NSButton buttonWithTitle:self.editing ? @"Save" : @"Add Shortcut" target:self action:@selector(save:)];
    save.keyEquivalent = @"\r";
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *buttons = [NSStackView stackViewWithViews:@[spacer, cancel, save]];

    self.root = [NSStackView stackViewWithViews:@[title, grid, buttons]];
    self.root.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.root.alignment = NSLayoutAttributeLeading;
    self.root.spacing = 16;
    self.root.edgeInsets = NSEdgeInsetsMake(20, 20, 18, 20);
    [buttons.widthAnchor constraintEqualToAnchor:self.root.widthAnchor constant:-40].active = YES;

    NSView *content = [NSView new];
    [content addSubview:self.root];
    pinEdges(self.root, content);
    self.sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 300)
                                             styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    self.sheet.contentView = content;
    self.sheet.initialFirstResponder = self.editing ? self.actionPopup : (NSView *)self.recorder;
}

- (NSString *)action { return self.actionPopup.selectedItem.representedObject ?: @"sleep"; }

- (NSString *)currentParam {
    NSString *a = [self action];
    if ([a isEqualToString:@"openApp"]) return self.appPath;
    if ([a isEqualToString:@"openURL"])
        return [self.urlField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([a isEqualToString:@"runShortcut"]) return self.shortcutPopup.selectedItem.representedObject;
    return nil;
}

- (void)load {
    Shortcut *s = self.editing;
    NSInteger idx = [self.actionPopup indexOfItemWithRepresentedObject:s ? s.action : @"sleep"];
    if (idx >= 0) [self.actionPopup selectItemAtIndex:idx];
    if (s) {
        self.recorder.keyCode = s.keyCode;
        self.recorder.mods = s.mods;
        self.nameField.stringValue = s.name ?: @"";
        if ([s.action isEqualToString:@"openURL"]) self.urlField.stringValue = s.param ?: @"";
    }
    [self updateParamUI];
    [self validate];
}

// Fills the Shortcuts-app menu from `shortcuts list` (runs in the background).
- (void)loadShortcutsList {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/shortcuts"];
    t.arguments = @[@"list"];
    NSPipe *pipe = [NSPipe pipe];
    t.standardOutput = pipe;
    t.standardError = NSFileHandle.fileHandleWithNullDevice;
    __weak typeof(self) ws = self;
    t.terminationHandler = ^(NSTask *task) {
        NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
        NSString *out = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
        NSMutableArray *names = [NSMutableArray array];
        for (NSString *line in [out componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet])
            if (line.length) [names addObject:line];
        dispatch_async(dispatch_get_main_queue(), ^{ [ws fillShortcuts:names]; });
    };
    NSError *err = nil;
    if (![t launchAndReturnError:&err]) [self fillShortcuts:@[]];
}

- (void)fillShortcuts:(NSArray<NSString *> *)names {
    NSMutableArray *all = [names mutableCopy];
    if (self.wantedShortcut.length && ![all containsObject:self.wantedShortcut]) [all insertObject:self.wantedShortcut atIndex:0];
    [self.shortcutPopup removeAllItems];
    if (!all.count) {
        [self.shortcutPopup addItemWithTitle:@"No shortcuts found in the Shortcuts app"];
    } else {
        for (NSString *n in all) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:n action:nil keyEquivalent:@""];
            it.representedObject = n;
            [self.shortcutPopup.menu addItem:it];
        }
        NSInteger i = self.wantedShortcut ? [self.shortcutPopup indexOfItemWithRepresentedObject:self.wantedShortcut] : 0;
        [self.shortcutPopup selectItemAtIndex:MAX(i, 0)];
    }
    [self updateParamUI];
}

- (void)updateParamUI {
    NSString *a = [self action];
    BOOL app = [a isEqualToString:@"openApp"], url = [a isEqualToString:@"openURL"], sc = [a isEqualToString:@"runShortcut"];
    self.paramRow.hidden = !(app || url || sc);
    self.appButton.hidden = !app;
    self.urlField.hidden = !url;
    self.shortcutPopup.hidden = !sc;
    self.paramLabel.stringValue = app ? @"App" : url ? @"URL" : @"Shortcut";
    if (app) {
        if (self.appPath.length) {
            self.appButton.title = [NSFileManager.defaultManager displayNameAtPath:self.appPath].stringByDeletingPathExtension;
            self.appButton.image = actionIcon(@"openApp", self.appPath, 16);
        } else {
            self.appButton.title = @"Choose App…";
            self.appButton.image = nil;
        }
    }
    self.nameField.placeholderString = defaultName(a, [self currentParam]);
    [self fit];
}

- (void)fit {
    [self.root layoutSubtreeIfNeeded];
    [self.sheet setContentSize:self.root.fittingSize];
}

- (void)actionChanged:(id)s { [self updateParamUI]; if (!self.warningRow.hidden) [self validate]; }
- (void)paramChanged:(id)s  { [self updateParamUI]; }
- (void)controlTextDidChange:(NSNotification *)n { [self updateParamUI]; }

- (void)chooseApp:(id)sender {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.allowedContentTypes = @[UTTypeApplicationBundle];
    p.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    p.prompt = @"Choose";
    p.message = @"Choose the app this shortcut opens.";
    __weak typeof(self) ws = self;
    [p beginSheetModalForWindow:self.sheet completionHandler:^(NSModalResponse r) {
        if (r != NSModalResponseOK) return;
        ws.appPath = p.URL.path;
        [ws updateParamUI];
        if (!ws.warningRow.hidden) [ws validate];
    }];
}

- (void)showMessage:(NSString *)msg blocking:(BOOL)block {
    self.blocking = block;
    self.warning.stringValue = msg ?: @"";
    self.warningRow.hidden = msg == nil;
    self.hint.hidden = msg != nil;
    [self fit];
}

// Checks the recorded keys against other shortcuts, macOS, and other apps.
- (void)validate {
    int kc = self.recorder.keyCode;
    UInt32 m = self.recorder.mods;
    if (kc < 0) { [self showMessage:nil blocking:NO]; return; }
    NSString *combo = comboString(kc, m);
    for (Shortcut *o in self.others) {
        if (o.keyCode == kc && o.mods == m) {
            [self showMessage:[NSString stringWithFormat:@"%@ is already used by “%@”. Pick another combo.", combo, displayName(o)] blocking:YES];
            return;
        }
    }
    NSString *reserved = reservedComboName(kc, m);
    if (reserved) {
        [self showMessage:[NSString stringWithFormat:@"%@ is already %@ in macOS. Pick another combo.", combo, reserved] blocking:YES];
        return;
    }
    if (isSystemHotKey(kc, m)) {
        [self showMessage:[NSString stringWithFormat:@"%@ is already a macOS shortcut. Pick another combo, or turn that one off "
                           "in System Settings → Keyboard → Keyboard Shortcuts.", combo] blocking:YES];
        return;
    }
    if (!canRegisterHotKey(kc, m)) {
        [self showMessage:[NSString stringWithFormat:@"%@ is already used by another app. Pick another combo.", combo] blocking:YES];
        return;
    }
    if ((m & ~(UInt32)shiftKey) == cmdKey && !functionKeyNumber(kc)) {
        [self showMessage:[NSString stringWithFormat:@"Apps often use %@ themselves, and it won't reach them while this "
                           "shortcut is on. Adding ⌃ or ⌥ avoids that.", combo] blocking:NO];
        return;
    }
    [self showMessage:nil blocking:NO];
}

- (void)save:(id)sender {
    [self.recorder stopRecording];
    NSString *a = [self action], *param = [self currentParam];
    NSString *problem = nil;
    if (self.recorder.keyCode < 0) problem = @"Record a key combo first.";
    else if ([a isEqualToString:@"openApp"] && !param.length) problem = @"Choose the app to open.";
    else if ([a isEqualToString:@"openURL"] && !urlFromString(param)) problem = @"Enter the URL to open.";
    else if ([a isEqualToString:@"runShortcut"] && !param.length) problem = @"Pick a shortcut from the Shortcuts app.";
    if (problem) { NSBeep(); [self showMessage:problem blocking:YES]; return; }
    [self validate];
    if (self.blocking) { NSBeep(); return; }

    Shortcut *s = self.editing ?: [Shortcut new];
    s.action = a;
    s.param = param;
    s.keyCode = self.recorder.keyCode;
    s.mods = self.recorder.mods;
    s.name = [self.nameField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!self.editing) s.enabled = YES;
    if (self.onSave) self.onSave(s);
    [self.sheet.sheetParent endSheet:self.sheet returnCode:NSModalResponseOK];
}

- (void)cancel:(id)sender {
    [self.recorder stopRecording];
    [self.sheet.sheetParent endSheet:self.sheet returnCode:NSModalResponseCancel];
}

- (void)teardown { [self.recorder stopRecording]; }
@end

// ---------------------------------------------------------------------------
// App delegate (menu bar + settings window)
// ---------------------------------------------------------------------------
@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, ShortcutRowDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSMenuItem *permissionItem, *clickItem, *tapItem;
@property (strong) NSArray *devices;
@property (strong) NSTimer *retryTimer, *uiTimer;

@property (strong) NSWindow *window;
@property (strong) NSSwitch *clickSwitch, *tapSwitch, *loginSwitch, *menuIconSwitch;
@property (strong) NSSlider *timeSlider, *moveSlider;
@property (strong) NSTextField *timeValue, *moveValue, *statusLabel;
@property (strong) NSView *permissionBanner;
@property (strong) TestPadView *testPad;
@property (strong) NSView *rootView;
@property (strong) NSSegmentedControl *tabs;
@property (strong) NSArray<NSView *> *panes;

// Keyboard shortcuts
@property (strong) NSMutableArray<Shortcut *> *shortcuts;
@property (strong) NSMutableArray<NSValue *> *hotKeyRefs;
@property (strong) NSMutableDictionary<NSNumber *, NSString *> *hotKeyMap;  // hot key id → shortcut uid
@property (strong) NSMutableSet<NSString *> *failedShortcuts;              // uids macOS refused to register
@property BOOL hotKeysPaused;                                              // while the editor sheet is open
@property (copy) NSString *selectedShortcut;
@property (strong) NSStackView *shortcutList;
@property (strong) NSTextField *shortcutCount, *listHint;
@property (strong) NSButton *removeButton;
@property (strong) NSSwitch *shortcutsSwitch, *confirmSleepSwitch;
@property (strong) ShortcutEditor *editor;
@property (strong) NSPanel *sleepHUD;
@property (strong) NSTextField *sleepLabel;
@property (strong) NSTimer *sleepTimer;
@property int sleepCountdown;
- (void)hotKeyPressed:(UInt32)hotKeyID;
@end

static OSStatus hotKeyHandler(EventHandlerCallRef next, EventRef ev, void *ud) {
    (void)next;
    EventHotKeyID hk;
    if (GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hk, NULL, &hk) != noErr
        || hk.signature != kHotKeySignature) return eventNotHandledErr;
    [(__bridge AppDelegate *)ud hotKeyPressed:hk.id];
    return noErr;
}

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{ kClickEnabled: @YES, kTapEnabled: @YES, kTapTimeMs: @300,
                           kTapMovePct: @4, kShowMenuIcon: @YES, kLaunchedOnce: @NO,
                           kShortcutsOn: @YES, kConfirmSleep: @NO, kSettingsTab: @0 }];
    [self loadSettings];
    [self buildMainMenu];

    // Global shortcuts use Carbon hot keys, which don't need Accessibility permission.
    self.hotKeyRefs = [NSMutableArray array];
    self.hotKeyMap = [NSMutableDictionary dictionary];
    self.failedShortcuts = [NSMutableSet set];
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallApplicationEventHandler(&hotKeyHandler, 1, &spec, (__bridge void *)self, NULL);
    [self loadShortcuts];
    [self registerHotKeys];

    [self buildMenu];

    if (!loadMultitouch()) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"MiddleTap couldn't load the trackpad framework.";
        a.informativeText = @"This version of macOS may have changed MultitouchSupport.";
        [a runModal];
        [NSApp terminate:nil];
        return;
    }
    [self startMultitouch];

    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(didWake:)
                                                           name:NSWorkspaceDidWakeNotification object:nil];

    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    BOOL tapOK = [self installEventTap];

    // Permission watchdog: installs the tap once access is granted, and removes it
    // promptly if access is revoked while running (e.g. by tccutil or System Settings).
    self.retryTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        BOOL had = gEventTap != NULL;
        if (had && !AXIsProcessTrusted()) removeEventTap();
        else if (!had) [self installEventTap];
        if (had != (gEventTap != NULL)) [self refreshUI];
    }];

    // Open the window on first launch, or when permission is still missing.
    if (![d boolForKey:kLaunchedOnce] || !tapOK) {
        [d setBool:YES forKey:kLaunchedOnce];
        [self showSettings:nil];
    }
}

// Double-clicking the app while it's already running opens the settings window.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)flag {
    [self showSettings:nil];
    return NO;
}

- (void)loadSettings {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    atomic_store(&gClickOn, [d boolForKey:kClickEnabled]);
    atomic_store(&gTapOn,   [d boolForKey:kTapEnabled]);
    atomic_store(&gMaxTapDuration, [d doubleForKey:kTapTimeMs] / 1000.0);
    atomic_store(&gMaxTapMovement, (float)([d doubleForKey:kTapMovePct] / 100.0));
}

- (BOOL)installEventTap {
    if (gEventTap) return YES;
    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventLeftMouseUp)
                     | CGEventMaskBit(kCGEventLeftMouseDragged);
    gEventTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                 mask, eventTapCallback, NULL);
    if (!gEventTap) return NO;
    gEventTapSource = CFMachPortCreateRunLoopSource(NULL, gEventTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), gEventTapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(gEventTap, true);
    return YES;
}

- (void)startMultitouch {
    [self stopMultitouch];
    CFArrayRef list = pMTDeviceCreateList();
    if (!list) return;
    self.devices = CFBridgingRelease(list);
    for (id obj in self.devices) {
        MTDeviceRef dev = (__bridge MTDeviceRef)obj;
        pMTRegisterContactFrameCallback(dev, touchCallback);
        pMTDeviceStart(dev, 0);
    }
}

- (void)stopMultitouch {
    for (id obj in self.devices) {
        MTDeviceRef dev = (__bridge MTDeviceRef)obj;
        if (pMTUnregisterContactFrameCallback) pMTUnregisterContactFrameCallback(dev, touchCallback);
        if (pMTDeviceStop) pMTDeviceStop(dev);
    }
    self.devices = nil;
    atomic_store(&gFingers, 0);
}

- (void)didWake:(NSNotification *)n {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self startMultitouch];
    });
}

// ---- Keyboard shortcuts: storage and hot keys ----------------------------

- (void)loadShortcuts {
    self.shortcuts = [NSMutableArray array];
    for (id d in [NSUserDefaults.standardUserDefaults arrayForKey:kShortcuts]) {
        Shortcut *s = [Shortcut fromDict:d];
        if (s && actionInfo(s.action)) [self.shortcuts addObject:s];
    }
}

// Persists, re-registers hot keys, and refreshes everything that shows shortcuts.
- (void)saveShortcuts {
    NSMutableArray *a = [NSMutableArray array];
    for (Shortcut *s in self.shortcuts) [a addObject:[s dict]];
    [NSUserDefaults.standardUserDefaults setObject:a forKey:kShortcuts];
    [self registerHotKeys];
    [self rebuildStatusMenu];
    [self reloadShortcutList];
}

- (Shortcut *)shortcutWithID:(NSString *)uid {
    for (Shortcut *s in self.shortcuts) if ([s.uid isEqualToString:uid]) return s;
    return nil;
}

- (BOOL)shortcutsOn { return [NSUserDefaults.standardUserDefaults boolForKey:kShortcutsOn]; }

- (void)registerHotKeys {
    for (NSValue *v in self.hotKeyRefs) UnregisterEventHotKey((EventHotKeyRef)v.pointerValue);
    [self.hotKeyRefs removeAllObjects];
    [self.hotKeyMap removeAllObjects];
    [self.failedShortcuts removeAllObjects];
    if (self.hotKeysPaused || ![self shortcutsOn]) return;

    UInt32 next = 1;
    for (Shortcut *s in self.shortcuts) {
        if (!s.enabled || s.keyCode < 0) continue;
        EventHotKeyRef ref = NULL;
        EventHotKeyID hid = { kHotKeySignature, next };
        OSStatus err = RegisterEventHotKey((UInt32)s.keyCode, s.mods, hid, GetApplicationEventTarget(),
                                           kEventHotKeyExclusive, &ref);
        if (err == noErr && ref) {
            [self.hotKeyRefs addObject:[NSValue valueWithPointer:ref]];
            self.hotKeyMap[@(next++)] = s.uid;
        } else {
            [self.failedShortcuts addObject:s.uid];
        }
    }
}

- (void)hotKeyPressed:(UInt32)hotKeyID {
    Shortcut *s = [self shortcutWithID:self.hotKeyMap[@(hotKeyID)]];
    if (s) [self performShortcut:s];
}

- (void)menuRunShortcut:(NSMenuItem *)item {
    Shortcut *s = [self shortcutWithID:item.representedObject];
    if (s) [self performShortcut:s];
}

- (void)performShortcut:(Shortcut *)s {
    NSString *a = s.action;
    NSWorkspace *ws = NSWorkspace.sharedWorkspace;
    if ([a isEqualToString:@"sleep"]) {
        if ([NSUserDefaults.standardUserDefaults boolForKey:kConfirmSleep]) [self showSleepCountdown];
        else sleepNow();
    }
    else if ([a isEqualToString:@"lock"])         lockScreen();
    else if ([a isEqualToString:@"displaySleep"]) sleepDisplays();
    else if ([a isEqualToString:@"screenSaver"])
        [ws openApplicationAtURL:[NSURL fileURLWithPath:@"/System/Library/CoreServices/ScreenSaverEngine.app"]
                   configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    else if ([a isEqualToString:@"playPause"])    postMediaKey(NX_KEYTYPE_PLAY);
    else if ([a isEqualToString:@"mute"])         postMediaKey(NX_KEYTYPE_MUTE);
    else if ([a isEqualToString:@"volumeUp"])     postMediaKey(NX_KEYTYPE_SOUND_UP);
    else if ([a isEqualToString:@"volumeDown"])   postMediaKey(NX_KEYTYPE_SOUND_DOWN);
    else if ([a isEqualToString:@"openApp"] && s.param.length)
        [ws openApplicationAtURL:[NSURL fileURLWithPath:s.param]
                   configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    else if ([a isEqualToString:@"openURL"]) {
        NSURL *u = urlFromString(s.param);
        if (u) [ws openURL:u];
    }
    else if ([a isEqualToString:@"runShortcut"] && s.param.length) runTool(@"/usr/bin/shortcuts", @[@"run", s.param]);
    else if ([a isEqualToString:@"toggleClick"]) { [self setClick:!atomic_load(&gClickOn)]; [self refreshUI]; }
    else if ([a isEqualToString:@"toggleTap"])   { [self setTap:!atomic_load(&gTapOn)];     [self refreshUI]; }
}

// ---- Sleep countdown HUD -------------------------------------------------

- (void)showSleepCountdown {
    if (self.sleepHUD.isVisible) return;
    if (!self.sleepHUD) [self buildSleepHUD];
    self.sleepCountdown = 3;
    [self updateSleepLabel];
    NSRect screen = (NSScreen.mainScreen ?: NSScreen.screens.firstObject).frame;
    NSRect f = self.sleepHUD.frame;
    [self.sleepHUD setFrameOrigin:NSMakePoint(NSMidX(screen) - f.size.width / 2, NSMidY(screen) - f.size.height / 2)];
    [self.sleepHUD orderFrontRegardless];
    [self.sleepTimer invalidate];
    self.sleepTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        self.sleepCountdown--;
        if (self.sleepCountdown <= 0) [self sleepHUDNow:nil];
        else [self updateSleepLabel];
    }];
}

- (void)updateSleepLabel {
    self.sleepLabel.stringValue = [NSString stringWithFormat:@"Sleeping in %d…", self.sleepCountdown];
}

- (void)buildSleepHUD {
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 240, 150)
                                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered defer:NO];
    p.opaque = NO;
    p.backgroundColor = NSColor.clearColor;
    p.hasShadow = YES;
    p.level = NSStatusWindowLevel;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    p.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    p.releasedWhenClosed = NO;

    NSVisualEffectView *bg = [NSVisualEffectView new];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 16;
    bg.layer.masksToBounds = YES;

    NSImageView *moon = [NSImageView imageViewWithImage:[[NSImage imageWithSystemSymbolName:@"moon.zzz" accessibilityDescription:nil]
        imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:30 weight:NSFontWeightRegular]]];
    moon.contentTintColor = NSColor.labelColor;
    self.sleepLabel = label(@"", 15, NSFontWeightSemibold, NSColor.labelColor);
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(sleepHUDCancel:)];
    NSButton *now = [NSButton buttonWithTitle:@"Sleep Now" target:self action:@selector(sleepHUDNow:)];
    NSStackView *buttons = [NSStackView stackViewWithViews:@[cancel, now]];
    NSStackView *stack = [NSStackView stackViewWithViews:@[moon, self.sleepLabel, buttons]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.spacing = 10;
    stack.edgeInsets = NSEdgeInsetsMake(20, 20, 18, 20);
    [bg addSubview:stack];
    pinEdges(stack, bg);
    p.contentView = bg;
    [p setContentSize:stack.fittingSize];
    self.sleepHUD = p;
}

- (void)hideSleepHUD {
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    [self.sleepHUD orderOut:nil];
}

- (void)sleepHUDCancel:(id)s { [self hideSleepHUD]; }
- (void)sleepHUDNow:(id)s    { [self hideSleepHUD]; sleepNow(); }

// ---- Main menu (shown while the settings window is open) ----------------

- (void)buildMainMenu {
    NSMenu *main = [NSMenu new];

    // App menu
    NSMenuItem *appItem = [main addItemWithTitle:@"" action:nil keyEquivalent:@""];
    NSMenu *appMenu = [NSMenu new];
    [appMenu addItemWithTitle:@"About MiddleTap" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [appMenu addItem:NSMenuItem.separatorItem];
    NSMenuItem *settings = [appMenu addItemWithTitle:@"Settings…" action:@selector(showSettings:) keyEquivalent:@","];
    settings.target = self;
    [appMenu addItem:NSMenuItem.separatorItem];
    [appMenu addItemWithTitle:@"Hide MiddleTap" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:NSMenuItem.separatorItem];
    [appMenu addItemWithTitle:@"Quit MiddleTap" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;

    // Edit menu, so ⌘C / ⌘A behave in any text in the window
    NSMenuItem *editItem = [main addItemWithTitle:@"Edit" action:nil keyEquivalent:@""];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = edit;

    // Window menu (macOS fills in the window list automatically)
    NSMenuItem *winItem = [main addItemWithTitle:@"Window" action:nil keyEquivalent:@""];
    NSMenu *win = [[NSMenu alloc] initWithTitle:@"Window"];
    [win addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [win addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [win addItem:NSMenuItem.separatorItem];
    [win addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    winItem.submenu = win;

    NSApp.mainMenu = main;
    NSApp.windowsMenu = win;
}

// Full app (Dock icon, ⌘Tab, menu bar) while the window is open;
// back to a quiet menu-bar utility when it closes.
- (void)becomeRegularApp {
    if (NSApp.activationPolicy != NSApplicationActivationPolicyRegular)
        NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
}

- (void)becomeMenuBarApp {
    if (NSApp.activationPolicy != NSApplicationActivationPolicyAccessory)
        NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
}

// ---- Menu bar ------------------------------------------------------------

- (void)buildMenu {
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = menuBarIcon();
    self.statusItem.visible = [NSUserDefaults.standardUserDefaults boolForKey:kShowMenuIcon];
    self.statusItem.menu = [NSMenu new];
    [self rebuildStatusMenu];
}

- (void)rebuildStatusMenu {
    NSMenu *m = self.statusItem.menu;
    if (!m) return;
    [m removeAllItems];
    m.autoenablesItems = NO;

    self.permissionItem = [m addItemWithTitle:@"⚠︎ Grant Accessibility Permission…"
                                       action:@selector(openAccessibility:) keyEquivalent:@""];
    self.permissionItem.target = self;

    self.clickItem = [m addItemWithTitle:@"Three-Finger Click" action:@selector(menuToggleClick:) keyEquivalent:@""];
    self.clickItem.target = self;
    self.tapItem = [m addItemWithTitle:@"Three-Finger Tap" action:@selector(menuToggleTap:) keyEquivalent:@""];
    self.tapItem.target = self;

    // Active shortcuts, each shown with its keys. Clicking one runs it.
    [m addItem:NSMenuItem.separatorItem];
    NSMutableArray<Shortcut *> *active = [NSMutableArray array];
    if ([self shortcutsOn])
        for (Shortcut *s in self.shortcuts) if (s.enabled && s.keyCode >= 0) [active addObject:s];
    if (active.count) {
        NSMenuItem *h;
        if (@available(macOS 14.0, *)) h = [NSMenuItem sectionHeaderWithTitle:@"Shortcuts"];
        else { h = [[NSMenuItem alloc] initWithTitle:@"Shortcuts" action:nil keyEquivalent:@""]; h.enabled = NO; }
        [m addItem:h];
        for (Shortcut *s in active) {
            NSMenuItem *it = [m addItemWithTitle:displayName(s) action:@selector(menuRunShortcut:)
                                   keyEquivalent:menuKeyEquivalent(s.keyCode)];
            it.keyEquivalentModifierMask = cocoaMods(s.mods);
            it.representedObject = s.uid;
            it.target = self;
        }
    }
    NSMenuItem *edit = [m addItemWithTitle:active.count ? @"Edit Shortcuts…" : @"Keyboard Shortcuts…"
                                    action:@selector(showShortcutsTab:) keyEquivalent:@""];
    edit.target = self;

    [m addItem:NSMenuItem.separatorItem];
    NSMenuItem *settings = [m addItemWithTitle:@"Settings…" action:@selector(showSettings:) keyEquivalent:@","];
    settings.target = self;
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Quit MiddleTap" action:@selector(terminate:) keyEquivalent:@"q"];

    [self refreshUI];
}

// ---- Settings window -----------------------------------------------------

// System Settings uses mini-size switches; NSSwitch defaults to the large "regular" size.
- (NSSwitch *)makeSwitch {
    NSSwitch *sw = [NSSwitch new];
    sw.controlSize = NSControlSizeMini;
    sw.target = self;
    sw.action = @selector(switchChanged:);
    return sw;
}

- (void)buildWindow {
    const CGFloat W = 460;

    // Header: icon, name, tagline, status
    NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    [icon.widthAnchor constraintEqualToConstant:64].active = YES;
    [icon.heightAnchor constraintEqualToConstant:64].active = YES;

    NSStackView *titles = [NSStackView stackViewWithViews:@[
        label(@"MiddleTap", 20, NSFontWeightBold, NSColor.labelColor),
        label(@"Three fingers, one middle click.", 12, NSFontWeightRegular, NSColor.secondaryLabelColor)]];
    titles.orientation = NSUserInterfaceLayoutOrientationVertical;
    titles.alignment = NSLayoutAttributeLeading;
    titles.spacing = 2;

    self.statusLabel = label(@"", 12, NSFontWeightMedium, NSColor.secondaryLabelColor);

    NSStackView *header = [NSStackView stackViewWithViews:@[icon, titles, self.statusLabel]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.alignment = NSLayoutAttributeCenterY;
    header.spacing = 14;
    [titles setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    // Permission banner
    NSButton *grant = [NSButton buttonWithTitle:@"Open Settings" target:self action:@selector(openAccessibility:)];
    grant.bezelStyle = NSBezelStyleRounded;
    grant.keyEquivalent = @"\r";
    self.permissionBanner = section(@"Permission needed", @[
        row(@"Allow Accessibility access",
            @"Turn on MiddleTap in Privacy & Security → Accessibility. It starts working a couple of seconds after you do.",
            grant)]);

    // Gestures
    self.clickSwitch = [self makeSwitch];
    self.tapSwitch   = [self makeSwitch];
    NSView *gestures = section(@"Gestures", @[
        row(@"Three-finger click", @"Press the trackpad down with three fingers.", self.clickSwitch),
        row(@"Three-finger tap", @"Lightly tap with three fingers. Swipes are ignored.", self.tapSwitch)]);

    // Tap sensitivity
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    self.timeSlider = [NSSlider sliderWithValue:[d doubleForKey:kTapTimeMs] minValue:150 maxValue:500
                                         target:self action:@selector(sliderChanged:)];
    self.moveSlider = [NSSlider sliderWithValue:[d doubleForKey:kTapMovePct] minValue:1 maxValue:10
                                         target:self action:@selector(sliderChanged:)];
    for (NSSlider *s in @[self.timeSlider, self.moveSlider]) {
        s.controlSize = NSControlSizeSmall;   // matches the sliders in System Settings
        [s.widthAnchor constraintEqualToConstant:140].active = YES;
    }
    self.timeValue = label(@"", 12, NSFontWeightRegular, NSColor.secondaryLabelColor);
    self.moveValue = label(@"", 12, NSFontWeightRegular, NSColor.secondaryLabelColor);
    for (NSTextField *t in @[self.timeValue, self.moveValue]) {
        t.alignment = NSTextAlignmentRight;
        t.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
        [t.widthAnchor constraintEqualToConstant:48].active = YES;
    }
    NSStackView *(^sliderGroup)(NSSlider *, NSTextField *) = ^(NSSlider *s, NSTextField *v) {
        NSStackView *g = [NSStackView stackViewWithViews:@[s, v]];
        g.spacing = 6;
        return g;
    };
    NSView *sensitivity = section(@"Tap sensitivity", @[
        rowW(@"Maximum tap time", @"Longer taps are ignored.", sliderGroup(self.timeSlider, self.timeValue), 170),
        rowW(@"Movement allowed", @"How far fingers can drift and still count as a tap.",
             sliderGroup(self.moveSlider, self.moveValue), 170)]);

    // Test pad
    self.testPad = [[TestPadView alloc] initWithFrame:NSZeroRect];
    [self.testPad.heightAnchor constraintEqualToConstant:104].active = YES;
    NSView *test = section(@"Try it", @[self.testPad]);

    // General
    self.loginSwitch    = [self makeSwitch];
    self.menuIconSwitch = [self makeSwitch];
    NSButton *rescan = [NSButton buttonWithTitle:@"Rescan" target:self action:@selector(rescan:)];
    rescan.controlSize = NSControlSizeSmall;
    NSView *general = section(@"General", @[
        row(@"Launch at login", nil, self.loginSwitch),
        row(@"Show icon in menu bar", @"When hidden, open MiddleTap from Applications to see this window.", self.menuIconSwitch),
        row(@"Trackpads", @"Rescan after connecting a Magic Trackpad.", rescan)]);

    // Tabs: one pane per segment
    self.tabs = [NSSegmentedControl segmentedControlWithLabels:@[@"Trackpad", @"Shortcuts", @"General"]
                                                  trackingMode:NSSegmentSwitchTrackingSelectOne
                                                        target:self action:@selector(tabChanged:)];
    self.tabs.segmentDistribution = NSSegmentDistributionFillEqually;
    [self.tabs.widthAnchor constraintEqualToConstant:300].active = YES;
    NSStackView *tabRow = [NSStackView new];
    [tabRow setViews:@[self.tabs] inGravity:NSStackViewGravityCenter];

    self.panes = @[vstack(@[gestures, sensitivity, test], 18), [self buildShortcutsPane], vstack(@[general], 18)];

    // Footer
    NSButton *quit = [NSButton buttonWithTitle:@"Quit MiddleTap" target:NSApp action:@selector(terminate:)];
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *footer = [NSStackView stackViewWithViews:@[spacer, quit]];
    footer.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    // Root
    NSMutableArray *parts = [@[header, self.permissionBanner, tabRow] mutableCopy];
    [parts addObjectsFromArray:self.panes];
    [parts addObject:footer];
    NSStackView *root = [NSStackView stackViewWithViews:parts];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 18;
    root.edgeInsets = NSEdgeInsetsMake(38, 24, 20, 24);   // top inset clears the traffic lights
    root.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSView *v in parts) [v.widthAnchor constraintEqualToAnchor:root.widthAnchor constant:-48].active = YES;
    [root.widthAnchor constraintEqualToConstant:W].active = YES;

    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, 600)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                        | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView
                                                backing:NSBackingStoreBuffered defer:NO];
    w.titlebarAppearsTransparent = YES;
    w.titleVisibility = NSWindowTitleHidden;
    w.title = @"MiddleTap";
    w.releasedWhenClosed = NO;
    w.delegate = self;
    w.movableByWindowBackground = YES;

    NSView *content = [NSView new];
    [content addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.topAnchor constraintEqualToAnchor:content.topAnchor],
        [root.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [root.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [root.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
    ]];
    w.contentView = content;
    self.window = w;
    self.rootView = root;

    NSInteger tab = [NSUserDefaults.standardUserDefaults integerForKey:kSettingsTab];
    [self selectTab:(tab >= 0 && tab < (NSInteger)self.panes.count) ? tab : 0];
    [self reloadShortcutList];
}

// ---- Shortcuts tab -------------------------------------------------------

- (NSView *)buildShortcutsPane {
    // Section caption with a live count on the right
    NSTextField *cap = label(@"KEYBOARD SHORTCUTS", 10.5, NSFontWeightSemibold, NSColor.secondaryLabelColor);
    self.shortcutCount = label(@"", 11, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSView *capSpacer = [NSView new];
    [capSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *capRow = [NSStackView stackViewWithViews:@[cap, capSpacer, self.shortcutCount]];

    // The list
    self.shortcutList = vstack(@[], 0);

    // + / − bar
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightMedium];
    NSButton *(^barButton)(NSString *, NSString *, SEL) = ^(NSString *sym, NSString *tip, SEL sel) {
        NSImage *img = [[NSImage imageWithSystemSymbolName:sym accessibilityDescription:tip] imageWithSymbolConfiguration:cfg];
        NSButton *b = [NSButton buttonWithImage:img target:self action:sel];
        b.bordered = NO;
        b.toolTip = tip;
        [b.widthAnchor constraintEqualToConstant:26].active = YES;
        [b.heightAnchor constraintEqualToConstant:20].active = YES;
        return b;
    };
    NSButton *add = barButton(@"plus", @"Add a shortcut", @selector(addShortcut:));
    self.removeButton = barButton(@"minus", @"Delete the selected shortcut", @selector(removeShortcut:));
    NSBox *divider = [NSBox new];
    divider.boxType = NSBoxSeparator;
    [divider.heightAnchor constraintEqualToConstant:14].active = YES;
    self.listHint = label(@"", 11, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSView *barSpacer = [NSView new];
    [barSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *barStack = [NSStackView stackViewWithViews:@[add, divider, self.removeButton, barSpacer, self.listHint]];
    barStack.spacing = 2;
    barStack.edgeInsets = NSEdgeInsetsMake(4, 6, 4, 12);
    ListBarView *bar = [ListBarView new];
    [bar addSubview:barStack];
    pinEdges(barStack, bar);

    GroupView *group = [GroupView new];
    group.wantsLayer = YES;
    group.layer.masksToBounds = YES;   // clip the selection highlight to the rounded corners
    NSStackView *inner = vstack(@[self.shortcutList, bar], 0);
    [group addSubview:inner];
    pinEdges(inner, group);

    NSStackView *list = vstack(@[capRow, group], 6);

    // Options
    self.shortcutsSwitch    = [self makeSwitch];
    self.confirmSleepSwitch = [self makeSwitch];
    NSView *options = section(@"Options", @[
        row(@"Enable keyboard shortcuts", @"Turns every shortcut above on or off at once.", self.shortcutsSwitch),
        row(@"Count down before sleep", @"Shows a 3-second countdown you can cancel.", self.confirmSleepSwitch)]);

    return vstack(@[list, options], 18);
}

- (void)reloadShortcutList {
    if (!self.shortcutList) return;
    for (NSView *v in [self.shortcutList.arrangedSubviews copy]) { [self.shortcutList removeArrangedSubview:v]; [v removeFromSuperview]; }

    BOOL master = [self shortcutsOn];
    if (![self shortcutWithID:self.selectedShortcut]) self.selectedShortcut = nil;

    if (!self.shortcuts.count) {
        NSImageView *icon = [NSImageView imageViewWithImage:actionIcon(@"none", nil, 24)];
        NSTextField *t = label(@"Add your first shortcut", 13, NSFontWeightRegular, NSColor.labelColor);
        NSTextField *d = wrapLabel(@"Put the Mac to sleep, lock it, control media, or open anything with a key combo.", 330);
        NSStackView *texts = vstack(@[t, d], 1);
        NSStackView *empty = [NSStackView stackViewWithViews:@[icon, texts]];
        empty.spacing = 10;
        empty.edgeInsets = NSEdgeInsetsMake(10, 14, 10, 14);
        [self.shortcutList addArrangedSubview:empty];
        [empty.widthAnchor constraintEqualToAnchor:self.shortcutList.widthAnchor].active = YES;
    }
    NSUInteger on = 0;
    for (NSUInteger i = 0; i < self.shortcuts.count; i++) {
        Shortcut *s = self.shortcuts[i];
        if (s.enabled) on++;
        ShortcutRowView *r = [[ShortcutRowView alloc] initWithShortcut:s dimmed:!master || !s.enabled
                                                                failed:[self.failedShortcuts containsObject:s.uid]];
        r.topLine = i > 0;
        r.selected = [s.uid isEqualToString:self.selectedShortcut];
        r.delegate = self;
        [self.shortcutList addArrangedSubview:r];
        [r.widthAnchor constraintEqualToAnchor:self.shortcutList.widthAnchor].active = YES;
    }

    self.shortcutCount.stringValue = !self.shortcuts.count ? @""
        : !master ? @"All off" : [NSString stringWithFormat:@"%lu of %lu on", (unsigned long)on, (unsigned long)self.shortcuts.count];
    self.listHint.stringValue = self.shortcuts.count ? @"Double-click a shortcut to edit it" : @"Click + to add a shortcut";
    self.removeButton.enabled = self.selectedShortcut != nil;
    [self fitWindow];
}

- (void)updateSelection {
    for (NSView *v in self.shortcutList.arrangedSubviews)
        if ([v isKindOfClass:ShortcutRowView.class]) {
            ShortcutRowView *r = (ShortcutRowView *)v;
            r.selected = [r.shortcut.uid isEqualToString:self.selectedShortcut];
        }
    self.removeButton.enabled = self.selectedShortcut != nil;
}

- (void)shortcutRowSelected:(Shortcut *)s { self.selectedShortcut = s.uid; [self updateSelection]; }
- (void)shortcutRowEdit:(Shortcut *)s     { [self openEditorFor:s]; }

- (void)shortcutRowDelete:(Shortcut *)s {
    // Deferred so the row that sent this isn't torn down mid-event.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.shortcuts removeObject:s];
        if ([self.selectedShortcut isEqualToString:s.uid]) self.selectedShortcut = nil;
        [self saveShortcuts];
    });
}

- (void)shortcutRow:(Shortcut *)s toggled:(BOOL)on {
    dispatch_async(dispatch_get_main_queue(), ^{ s.enabled = on; [self saveShortcuts]; });
}

- (void)addShortcut:(id)sender { [self openEditorFor:nil]; }

- (void)removeShortcut:(id)sender {
    Shortcut *s = [self shortcutWithID:self.selectedShortcut];
    if (s) [self shortcutRowDelete:s];
}

- (void)openEditorFor:(Shortcut *)s {
    if (self.editor) return;
    [self showShortcutsTab:nil];
    NSMutableArray *others = [self.shortcuts mutableCopy];
    if (s) [others removeObject:s];

    // Pause our own hot keys so the recorder can capture any combo, including existing ones.
    self.hotKeysPaused = YES;
    [self registerHotKeys];

    self.editor = [[ShortcutEditor alloc] initWithShortcut:s others:others];
    __weak typeof(self) ws = self;
    self.editor.onSave = ^(Shortcut *edited) {
        if (![ws.shortcuts containsObject:edited]) [ws.shortcuts addObject:edited];
        ws.selectedShortcut = edited.uid;
    };
    [self.window beginSheet:self.editor.sheet completionHandler:^(NSModalResponse r) {
        [ws.editor teardown];
        ws.editor = nil;
        ws.hotKeysPaused = NO;
        [ws saveShortcuts];
    }];
}

// ---- Tabs and window sizing ----------------------------------------------

- (void)tabChanged:(NSSegmentedControl *)c { [self selectTab:c.selectedSegment]; }

- (void)selectTab:(NSInteger)i {
    self.tabs.selectedSegment = i;
    for (NSUInteger k = 0; k < self.panes.count; k++) self.panes[k].hidden = (NSInteger)k != i;
    [NSUserDefaults.standardUserDefaults setInteger:i forKey:kSettingsTab];
    [self fitWindow];
}

- (void)showShortcutsTab:(id)sender {
    [self showSettings:nil];
    [self selectTab:1];
}

// Resizes the window to fit its content, keeping the top edge in place.
- (void)fitWindow {
    if (!self.window) return;
    [self.rootView layoutSubtreeIfNeeded];
    NSSize s = self.rootView.fittingSize;
    if (!self.window.isVisible) { [self.window setContentSize:s]; return; }
    NSRect old = self.window.frame;
    NSRect f = [self.window frameRectForContentRect:NSMakeRect(0, 0, s.width, s.height)];
    f.origin = NSMakePoint(old.origin.x, NSMaxY(old) - f.size.height);
    [self.window setFrame:f display:YES animate:NO];
}

- (void)showSettings:(id)sender {
    if (!self.window) [self buildWindow];
    [self refreshUI];
    [self fitWindow];
    if (!self.window.isVisible) [self.window center];
    [self becomeRegularApp];
    if (self.window.isMiniaturized) [self.window deminiaturize:nil];
    [self.window makeKeyAndOrderFront:nil];
    if (@available(macOS 14.0, *)) [NSApp activate];
    else [NSApp activateIgnoringOtherApps:YES];

    // Live updates (finger dots, permission status) only while the window is open.
    [self.uiTimer invalidate];
    self.uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        self.testPad.needsDisplay = YES;
        [self refreshStatus];
    }];
}

- (void)windowWillClose:(NSNotification *)n {
    [self.uiTimer invalidate];
    self.uiTimer = nil;
    // Defer so the close animation finishes before the Dock icon goes away.
    dispatch_async(dispatch_get_main_queue(), ^{ [self becomeMenuBarApp]; });
}

// ---- State → UI ----------------------------------------------------------

- (void)refreshStatus {
    BOOL ok = gEventTap != NULL;
    BOOL anyOn = atomic_load(&gClickOn) || atomic_load(&gTapOn);
    if (self.statusLabel) {
        if (!ok)        { self.statusLabel.stringValue = @"● Needs permission"; self.statusLabel.textColor = NSColor.systemOrangeColor; }
        else if (anyOn) { self.statusLabel.stringValue = @"● Active";           self.statusLabel.textColor = NSColor.systemGreenColor; }
        else            { self.statusLabel.stringValue = @"● Paused";           self.statusLabel.textColor = NSColor.secondaryLabelColor; }
    }
    if (self.permissionBanner.hidden != ok) {
        self.permissionBanner.hidden = ok;
        [self fitWindow];
    }
    self.permissionItem.hidden = ok;
}

- (void)refreshUI {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL click = atomic_load(&gClickOn), tap = atomic_load(&gTapOn);
    BOOL login = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;

    self.clickItem.state = click ? NSControlStateValueOn : NSControlStateValueOff;
    self.tapItem.state   = tap   ? NSControlStateValueOn : NSControlStateValueOff;

    self.clickSwitch.state    = click ? NSControlStateValueOn : NSControlStateValueOff;
    self.tapSwitch.state      = tap   ? NSControlStateValueOn : NSControlStateValueOff;
    self.loginSwitch.state    = login ? NSControlStateValueOn : NSControlStateValueOff;
    self.menuIconSwitch.state = [d boolForKey:kShowMenuIcon] ? NSControlStateValueOn : NSControlStateValueOff;
    self.shortcutsSwitch.state    = [d boolForKey:kShortcutsOn]  ? NSControlStateValueOn : NSControlStateValueOff;
    self.confirmSleepSwitch.state = [d boolForKey:kConfirmSleep] ? NSControlStateValueOn : NSControlStateValueOff;

    self.timeValue.stringValue = [NSString stringWithFormat:@"%ld ms", lround(self.timeSlider.doubleValue)];
    self.moveValue.stringValue = [NSString stringWithFormat:@"%ld%%",  lround(self.moveSlider.doubleValue)];
    self.timeSlider.enabled = self.moveSlider.enabled = tap;

    [self refreshStatus];
}

// ---- Actions -------------------------------------------------------------

- (void)setClick:(BOOL)v { atomic_store(&gClickOn, v); [NSUserDefaults.standardUserDefaults setBool:v forKey:kClickEnabled]; }
- (void)setTap:(BOOL)v   { atomic_store(&gTapOn, v);   [NSUserDefaults.standardUserDefaults setBool:v forKey:kTapEnabled]; }

- (void)menuToggleClick:(id)s { [self setClick:!atomic_load(&gClickOn)]; [self refreshUI]; }
- (void)menuToggleTap:(id)s   { [self setTap:!atomic_load(&gTapOn)];     [self refreshUI]; }

- (void)switchChanged:(NSSwitch *)s {
    BOOL on = s.state == NSControlStateValueOn;
    if (s == self.clickSwitch) [self setClick:on];
    else if (s == self.tapSwitch) [self setTap:on];
    else if (s == self.menuIconSwitch) {
        [NSUserDefaults.standardUserDefaults setBool:on forKey:kShowMenuIcon];
        self.statusItem.visible = on;
    }
    else if (s == self.shortcutsSwitch) {
        [NSUserDefaults.standardUserDefaults setBool:on forKey:kShortcutsOn];
        [self registerHotKeys];
        [self rebuildStatusMenu];
        [self reloadShortcutList];
    }
    else if (s == self.confirmSleepSwitch) [NSUserDefaults.standardUserDefaults setBool:on forKey:kConfirmSleep];
    else if (s == self.loginSwitch) {
        SMAppService *svc = SMAppService.mainAppService;
        NSError *err = nil;
        if (on) [svc registerAndReturnError:&err]; else [svc unregisterAndReturnError:&err];
        if (err) {
            NSAlert *a = [NSAlert new];
            a.messageText = @"Couldn't change Launch at Login.";
            a.informativeText = [NSString stringWithFormat:@"%@\n\nYou can add MiddleTap manually in System Settings → General → Login Items.",
                                 err.localizedDescription];
            [a beginSheetModalForWindow:self.window completionHandler:nil];
        }
    }
    [self refreshUI];
}

- (void)sliderChanged:(NSSlider *)s {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (s == self.timeSlider) {
        long ms = lround(s.doubleValue);
        [d setInteger:ms forKey:kTapTimeMs];
        atomic_store(&gMaxTapDuration, ms / 1000.0);
    } else {
        long pct = lround(s.doubleValue);
        [d setInteger:pct forKey:kTapMovePct];
        atomic_store(&gMaxTapMovement, (float)(pct / 100.0));
    }
    [self refreshUI];
}

- (void)rescan:(id)s { [self startMultitouch]; }

- (void)openAccessibility:(id)s {
    [NSWorkspace.sharedWorkspace openURL:
        [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        static AppDelegate *delegate;   // NSApp holds its delegate weakly
        delegate = [AppDelegate new];
        app.delegate = delegate;
        app.activationPolicy = NSApplicationActivationPolicyAccessory; // no Dock icon
        [app run];
    }
    return 0;
}