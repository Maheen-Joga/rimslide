// Rimslide: use the edges of a Mac trackpad as sliders.
//
// Slide one finger along an edge to change the volume or brightness, or swipe
// it to skip a track. What each edge does is set in the Settings window.
// Build and install with install.sh.

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

// ---------------------------------------------------------------- Tuning ---
// Trackpad positions run from 0 to 1. (0, 0) is the bottom-left corner.

static const float kStartTravel = 0.04f;  // movement before a slide counts
static const float kSkipTravel = 0.15f;   // movement for a track skip
static const float kMaxDrift = 0.10f;     // sideways movement that cancels
static const float kTopRatio = 1.2f;      // a trackpad is wider than it is tall

// --------------------------------------------------------- Gesture logic ---
// Plain C with no macOS calls, so it can be tested on any computer.

typedef enum { ActionNone, ActionVolume, ActionBrightness, ActionSkip } Action;
typedef enum { EdgeNone, EdgeLeft, EdgeRight, EdgeTop } Edge;
typedef enum { PhaseIdle, PhaseCandidate, PhaseActive, PhaseBlocked } Phase;

typedef struct {
    Action left, right, top;
    float width;  // how far each edge reaches in
    float step;   // movement per volume or brightness step
} Config;

typedef struct {
    int finger;
    float x, y;
} Touch;

typedef struct {
    Phase phase;
    Edge edge;
    Action action;
    int finger;
    float startAlong, startAcross, anchor;
} Tracker;

typedef struct {
    Action action;
    bool began;   // a finger just landed on an edge
    bool active;  // a slide is in progress
    int steps;    // positive = up / next, negative = down / previous
} Gesture;

// An edge that is switched off is treated like the rest of the trackpad.
static Edge edgeAt(float x, float y, const Config *c) {
    if (c->left != ActionNone && x <= c->width) return EdgeLeft;
    if (c->right != ActionNone && x >= 1 - c->width) return EdgeRight;
    if (c->top != ActionNone && y >= 1 - c->width * kTopRatio) return EdgeTop;
    return EdgeNone;
}

// Call once per trackpad frame with the fingers that are touching.
// A touch only counts if it starts on an edge and stays a single finger, so
// pointing, scrolling and pinching are left alone until every finger lifts.
static Gesture trackerUpdate(Tracker *t, const Touch *touches, int count, const Config *c) {
    Gesture none = {ActionNone, false, false, 0};

    if (count == 0) {
        t->phase = PhaseIdle;
        return none;
    }
    if (count > 1 || t->phase == PhaseBlocked) {
        t->phase = PhaseBlocked;
        return none;
    }

    Touch touch = touches[0];

    if (t->phase == PhaseIdle) {
        Edge edge = edgeAt(touch.x, touch.y, c);
        if (edge == EdgeNone) {
            t->phase = PhaseBlocked;
            return none;
        }
        t->phase = PhaseCandidate;
        t->edge = edge;
        t->action = edge == EdgeLeft ? c->left : edge == EdgeRight ? c->right : c->top;
        t->finger = touch.finger;
        t->startAlong = edge == EdgeTop ? touch.x : touch.y;
        t->startAcross = edge == EdgeTop ? touch.y : touch.x;
        return (Gesture){t->action, true, false, 0};
    }

    float along = t->edge == EdgeTop ? touch.x : touch.y;
    float across = t->edge == EdgeTop ? touch.y : touch.x;
    float travel = along - t->startAlong;
    float drift = fabsf(across - t->startAcross);

    if (touch.finger != t->finger || drift > kMaxDrift) {
        t->phase = PhaseBlocked;
        return none;
    }

    if (t->phase == PhaseCandidate) {
        if (fabsf(travel) < kStartTravel) {
            // Moving inward more than along the edge is normal pointing.
            if (drift >= kStartTravel) t->phase = PhaseBlocked;
            return none;
        }
        if (drift > fabsf(travel)) {
            t->phase = PhaseBlocked;
            return none;
        }
        t->phase = PhaseActive;
        t->anchor = t->startAlong + (travel > 0 ? kStartTravel : -kStartTravel);
    }

    if (t->action == ActionSkip) {
        if (fabsf(travel) < kSkipTravel) return (Gesture){ActionSkip, false, true, 0};
        t->phase = PhaseBlocked;  // one skip per swipe
        return (Gesture){ActionSkip, false, true, travel > 0 ? 1 : -1};
    }

    int steps = (int)((along - t->anchor) / c->step);
    t->anchor += steps * c->step;
    return (Gesture){t->action, false, true, steps};
}

// ------------------------------------------------------------- Mac parts ---
#ifndef RIMSLIDE_LOGIC_ONLY

#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <pthread.h>

// Apple has no public API for raw trackpad touches, so this uses the private
// MultitouchSupport framework. This is the layout open-source tools rely on.
// Every value is range-checked below in case a macOS update changes it.
typedef struct {
    int32_t frame;
    double timestamp;
    int32_t finger, state, fingerID, handID;
    float x, y, velocityX, velocityY;
    float size;
    int32_t unknown1;
    float angle, majorAxis, minorAxis;
    float absoluteX, absoluteY, absoluteVelocityX, absoluteVelocityY;
    int32_t unknown2, unknown3;
    float density;
} RawTouch;

_Static_assert(sizeof(RawTouch) == 96, "unexpected RawTouch size");
_Static_assert(offsetof(RawTouch, x) == 32, "unexpected RawTouch layout");

typedef void *Device;
typedef int (*FrameCallback)(Device, RawTouch *, int, double, int);

static CFArrayRef (*createDeviceList)(void);
static void (*registerCallback)(Device, FrameCallback);
static void (*unregisterCallback)(Device, FrameCallback);
static void (*startDevice)(Device, int);
static void (*stopDevice)(Device);
static int (*getSurfaceSize)(Device, int *, int *);

#define MAX_DEVICES 8
static Device devices[MAX_DEVICES];
static Tracker trackers[MAX_DEVICES];
static int deviceCount;
static Config config;
static bool enabled, haptics, previewing, unreadable;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;  // guards the above

static void showTouchInPreview(bool touching, float x, float y);

// Media key codes from IOKit/hidsystem/ev_keymap.h.
enum { KeyVolumeUp = 0, KeyVolumeDown = 1, KeyBrightnessUp = 2, KeyBrightnessDown = 3,
       KeyNextTrack = 17, KeyPreviousTrack = 18 };

// Presses a media key, so macOS shows its own volume and brightness display.
static void pressMediaKey(int key) {
    for (int isUp = 0; isUp <= 1; isUp++) {
        int state = isUp ? 0xB : 0xA;
        NSEvent *event = [NSEvent otherEventWithType:NSEventTypeSystemDefined
                                            location:NSZeroPoint
                                       modifierFlags:(NSEventModifierFlags)(state << 8)
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                             subtype:8
                                               data1:(key << 16) | (state << 8)
                                               data2:-1];
        CGEventPost(kCGHIDEventTap, event.CGEvent);
    }
}

static void perform(Gesture g, bool withHaptics) {
    static CGPoint pointer;
    if (g.began) {
        CGEventRef event = CGEventCreate(NULL);
        pointer = CGEventGetLocation(event);
        CFRelease(event);
        return;
    }
    if (g.active) {  // hold the pointer still during a slide
        CGWarpMouseCursorPosition(pointer);
        CGAssociateMouseAndMouseCursorPosition(true);
    }
    if (g.steps == 0) return;

    bool up = g.steps > 0;
    int key = g.action == ActionVolume       ? (up ? KeyVolumeUp : KeyVolumeDown)
              : g.action == ActionBrightness ? (up ? KeyBrightnessUp : KeyBrightnessDown)
                                             : (up ? KeyNextTrack : KeyPreviousTrack);
    for (int i = 0; i < abs(g.steps); i++) pressMediaKey(key);
    if (withHaptics) {
        [NSHapticFeedbackManager.defaultPerformer
            performFeedbackPattern:NSHapticFeedbackPatternLevelChange
                   performanceTime:NSHapticFeedbackPerformanceTimeNow];
    }
}

// Runs on a background thread for every trackpad frame.
static int onFrame(Device device, RawTouch *raw, int count, double time, int frame) {
    Touch touches[2] = {{0, 0, 0}, {0, 0, 0}};
    int touching = 0;
    bool valid = true;
    for (int i = 0; i < count && touching < 2; i++) {
        if (raw[i].state < 0 || raw[i].state > 7 ||
            !(raw[i].x > -0.2f && raw[i].x < 1.2f && raw[i].y > -0.2f && raw[i].y < 1.2f)) {
            valid = false;
            break;
        }
        // 4 = landing, 5 = touching. Other states are hovering or lifting.
        if (raw[i].state == 4 || raw[i].state == 5) {
            touches[touching++] = (Touch){raw[i].finger, raw[i].x, raw[i].y};
        }
    }

    Gesture g = {ActionNone, false, false, 0};
    pthread_mutex_lock(&lock);
    bool withHaptics = haptics, preview = previewing;
    if (!valid) unreadable = true;
    for (int i = 0; i < deviceCount; i++) {
        if (devices[i] != device) continue;
        if (enabled && valid) {
            g = trackerUpdate(&trackers[i], touches, touching, &config);
        } else {
            trackers[i].phase = PhaseBlocked;
        }
    }
    pthread_mutex_unlock(&lock);

    if (g.began || g.active) {
        dispatch_async(dispatch_get_main_queue(), ^{ perform(g, withHaptics); });
    }
    if (preview && valid) {
        Touch first = touches[0];
        bool down = touching > 0;
        dispatch_async(dispatch_get_main_queue(), ^{ showTouchInPreview(down, first.x, first.y); });
    }
    return 0;
}

static bool loadMultitouch(void) {
    void *lib = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/"
                       "MultitouchSupport", RTLD_NOW);
    if (!lib) return false;
    createDeviceList = dlsym(lib, "MTDeviceCreateList");
    registerCallback = dlsym(lib, "MTRegisterContactFrameCallback");
    unregisterCallback = dlsym(lib, "MTUnregisterContactFrameCallback");
    startDevice = dlsym(lib, "MTDeviceStart");
    stopDevice = dlsym(lib, "MTDeviceStop");
    getSurfaceSize = dlsym(lib, "MTDeviceGetSensorSurfaceDimensions");
    return createDeviceList && registerCallback && unregisterCallback && startDevice && stopDevice;
}

// A Magic Mouse is taller than it is wide and a Touch Bar is a thin strip.
static bool isTrackpad(Device device) {
    int width = 0, height = 0;
    if (!getSurfaceSize) return true;
    getSurfaceSize(device, &width, &height);
    if (width <= 0 || height <= 0) return true;
    return width > height && width < height * 4;
}

static void connectTrackpads(void) {
    pthread_mutex_lock(&lock);
    int oldCount = deviceCount;
    deviceCount = 0;
    pthread_mutex_unlock(&lock);
    for (int i = 0; i < oldCount; i++) {
        unregisterCallback(devices[i], onFrame);
        stopDevice(devices[i]);
    }

    // The list is deliberately never released: a late frame may still use it.
    CFArrayRef list = createDeviceList();
    int found = 0;
    pthread_mutex_lock(&lock);
    for (CFIndex i = 0; list && i < CFArrayGetCount(list) && found < MAX_DEVICES; i++) {
        Device device = (Device)CFArrayGetValueAtIndex(list, i);
        if (!isTrackpad(device)) continue;
        devices[found] = device;
        trackers[found].phase = PhaseIdle;
        found++;
    }
    deviceCount = found;
    unreadable = false;
    pthread_mutex_unlock(&lock);

    for (int i = 0; i < found; i++) {
        registerCallback(devices[i], onFrame);
        startDevice(devices[i], 0);
    }
}

// -------------------------------------------------------------- Settings ---

static NSDictionary *defaultSettings(void) {
    return @{@"enabled": @YES, @"haptics": @YES,
             @"left": @(ActionBrightness), @"right": @(ActionVolume), @"top": @(ActionSkip),
             @"speed": @20.0,    // steps along a full trackpad edge
             @"width": @0.05};
}

static float clamp(double value, double low, double high) {
    return (float)(value < low ? low : value > high ? high : value);
}

static Action savedAction(NSString *key) {
    NSInteger value = [NSUserDefaults.standardUserDefaults integerForKey:key];
    return value >= ActionNone && value <= ActionSkip ? (Action)value : ActionNone;
}

static void applySettings(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    Config saved = {savedAction(@"left"), savedAction(@"right"), savedAction(@"top"),
                    clamp([defaults doubleForKey:@"width"], 0.03, 0.12),
                    1 / clamp([defaults doubleForKey:@"speed"], 10, 40)};
    pthread_mutex_lock(&lock);
    config = saved;
    enabled = [defaults boolForKey:@"enabled"];
    haptics = [defaults boolForKey:@"haptics"];
    pthread_mutex_unlock(&lock);
}

static NSColor *actionColor(Action action) {
    switch (action) {
        case ActionVolume: return [NSColor colorWithSRGBRed:0.18 green:0.80 blue:0.73 alpha:1];
        case ActionBrightness: return [NSColor colorWithSRGBRed:1.00 green:0.69 blue:0.22 alpha:1];
        case ActionSkip: return [NSColor colorWithSRGBRed:0.96 green:0.45 blue:0.42 alpha:1];
        default: return NSColor.clearColor;
    }
}

static NSString *actionSymbol(Action action) {
    switch (action) {
        case ActionVolume: return @"speaker.wave.2.fill";
        case ActionBrightness: return @"sun.max.fill";
        default: return @"forward.fill";
    }
}

// A drawing of the trackpad that shows the edges and your finger, live.
@interface PreviewView : NSView
@property BOOL touching;
@property NSPoint touch;  // 0 to 1, like the trackpad
@end

@implementation PreviewView

- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityLabel { return @"Trackpad preview"; }

- (void)drawEdge:(Edge)edge action:(Action)action rect:(NSRect)rect iconAt:(NSPoint)center
          config:(Config)c {
    if (action == ActionNone) return;
    BOOL lit = self.touching && edgeAt(self.touch.x, self.touch.y, &c) == edge;
    [[actionColor(action) colorWithAlphaComponent:lit ? 1 : 0.6] setFill];
    NSRectFillUsingOperation(rect, NSCompositingOperationSourceOver);

    NSImageSymbolConfiguration *style =
        [[NSImageSymbolConfiguration configurationWithPointSize:17 weight:NSFontWeightSemibold]
            configurationByApplyingConfiguration:
                [NSImageSymbolConfiguration configurationWithPaletteColors:@[actionColor(action)]]];
    NSImage *icon = [[NSImage imageWithSystemSymbolName:actionSymbol(action)
                               accessibilityDescription:nil] imageWithSymbolConfiguration:style];
    [icon drawInRect:NSMakeRect(center.x - icon.size.width / 2, center.y - icon.size.height / 2,
                                icon.size.width, icon.size.height)];
}

- (void)drawRect:(NSRect)dirtyRect {
    pthread_mutex_lock(&lock);
    Config c = config;
    pthread_mutex_unlock(&lock);

    NSRect pad = NSInsetRect(self.bounds, 1, 1);
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:pad xRadius:20 yRadius:20];
    CGFloat side = pad.size.width * c.width;
    CGFloat top = pad.size.height * c.width * kTopRatio;

    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    [[NSColor colorWithSRGBRed:0.11 green:0.14 blue:0.18 alpha:1] setFill];
    NSRectFill(pad);
    // The top is drawn first because the side edges win in the corners.
    [self drawEdge:EdgeTop action:c.top
              rect:NSMakeRect(pad.origin.x, NSMaxY(pad) - top, pad.size.width, top)
            iconAt:NSMakePoint(NSMidX(pad), NSMaxY(pad) - top - 22) config:c];
    [self drawEdge:EdgeLeft action:c.left
              rect:NSMakeRect(pad.origin.x, pad.origin.y, side, pad.size.height)
            iconAt:NSMakePoint(pad.origin.x + side + 24, NSMidY(pad)) config:c];
    [self drawEdge:EdgeRight action:c.right
              rect:NSMakeRect(NSMaxX(pad) - side, pad.origin.y, side, pad.size.height)
            iconAt:NSMakePoint(NSMaxX(pad) - side - 24, NSMidY(pad)) config:c];

    if (self.touching) {
        NSPoint p = NSMakePoint(pad.origin.x + self.touch.x * pad.size.width,
                                pad.origin.y + self.touch.y * pad.size.height);
        [[NSColor colorWithWhite:1 alpha:0.95] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(p.x - 14, p.y - 14, 28, 28)] fill];
    } else {
        NSString *hint = @"Touch your trackpad to try it";
        NSDictionary *style = @{NSFontAttributeName: [NSFont systemFontOfSize:13],
                                NSForegroundColorAttributeName: [NSColor colorWithWhite:1 alpha:0.7]};
        NSSize size = [hint sizeWithAttributes:style];
        [hint drawAtPoint:NSMakePoint(NSMidX(pad) - size.width / 2, NSMidY(pad) - size.height / 2)
            withAttributes:style];
    }
    [NSGraphicsContext restoreGraphicsState];

    [NSColor.separatorColor setStroke];
    [shape stroke];
}

@end

@interface SettingsWindow : NSObject <NSWindowDelegate>
@property(strong) NSWindow *window;
@property(strong) PreviewView *preview;
@property(strong) NSDictionary<NSString *, NSPopUpButton *> *popups;
@property(strong) NSSlider *speed, *width;
@property(strong) NSButton *haptics;
@end

@implementation SettingsWindow

- (NSPopUpButton *)popupNamed:(NSString *)label {
    NSPopUpButton *popup = [[NSPopUpButton alloc] init];
    // Same order as the Action enum.
    [popup addItemsWithTitles:@[@"Nothing", @"Volume", @"Brightness", @"Skip tracks"]];
    popup.target = self;
    popup.action = @selector(changed:);
    popup.accessibilityLabel = label;
    return popup;
}

- (NSSlider *)sliderNamed:(NSString *)label from:(double)low to:(double)high {
    NSSlider *slider = [NSSlider sliderWithValue:low minValue:low maxValue:high
                                          target:self action:@selector(changed:)];
    slider.accessibilityLabel = label;
    return slider;
}

- (instancetype)init {
    self = [super init];
    self.preview = [[PreviewView alloc] init];
    NSPopUpButton *left = [self popupNamed:@"Left edge"];
    NSPopUpButton *right = [self popupNamed:@"Right edge"];
    NSPopUpButton *top = [self popupNamed:@"Top edge"];
    self.popups = @{@"left": left, @"right": right, @"top": top};
    self.speed = [self sliderNamed:@"Speed" from:10 to:40];
    self.width = [self sliderNamed:@"Edge width" from:0.03 to:0.12];
    self.haptics = [NSButton checkboxWithTitle:@"Feel a tick on every step"
                                        target:self action:@selector(changed:)];

    NSTextField *(^label)(NSString *) = ^(NSString *text) {
        return [NSTextField labelWithString:text];
    };
    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[label(@"Left edge"), left],
        @[label(@"Right edge"), right],
        @[label(@"Top edge"), top],
        @[label(@"Speed"), self.speed],
        @[label(@"Edge width"), self.width],
        @[NSGridCell.emptyContentView, self.haptics],
    ]];
    grid.rowSpacing = 12;
    grid.columnSpacing = 16;
    grid.yPlacement = NSGridCellPlacementCenter;
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    [grid columnAtIndex:1].xPlacement = NSGridCellPlacementFill;

    NSButton *reset = [NSButton buttonWithTitle:@"Restore defaults"
                                         target:self action:@selector(reset:)];
    NSStackView *stack = [NSStackView stackViewWithViews:@[self.preview, grid, reset]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.spacing = 24;
    stack.edgeInsets = NSEdgeInsetsMake(24, 24, 24, 24);

    self.window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 440, 560)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    self.window.title = @"Rimslide Settings";
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;
    self.window.contentView = stack;
    [NSLayoutConstraint activateConstraints:@[
        [self.preview.widthAnchor constraintEqualToConstant:392],
        [self.preview.heightAnchor constraintEqualToConstant:245],
        [grid.widthAnchor constraintEqualToConstant:340],
    ]];
    [self load];
    [self.window setContentSize:stack.fittingSize];
    [self.window center];
    return self;
}

- (void)load {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    for (NSString *key in self.popups) [self.popups[key] selectItemAtIndex:savedAction(key)];
    self.speed.doubleValue = [defaults doubleForKey:@"speed"];
    self.width.doubleValue = [defaults doubleForKey:@"width"];
    self.haptics.state = [defaults boolForKey:@"haptics"] ? NSControlStateValueOn
                                                          : NSControlStateValueOff;
    self.preview.needsDisplay = YES;
}

- (void)changed:(id)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    for (NSString *key in self.popups) {
        [defaults setInteger:self.popups[key].indexOfSelectedItem forKey:key];
    }
    [defaults setDouble:self.speed.doubleValue forKey:@"speed"];
    [defaults setDouble:self.width.doubleValue forKey:@"width"];
    [defaults setBool:self.haptics.state == NSControlStateValueOn forKey:@"haptics"];
    applySettings();
    self.preview.needsDisplay = YES;
}

- (void)reset:(id)sender {
    for (NSString *key in @[@"left", @"right", @"top", @"speed", @"width", @"haptics"]) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    }
    applySettings();
    [self load];
}

- (void)watchTrackpad:(bool)on {
    pthread_mutex_lock(&lock);
    previewing = on;
    pthread_mutex_unlock(&lock);
}

- (void)show {
    [self watchTrackpad:true];
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)windowWillClose:(NSNotification *)notification {
    [self watchTrackpad:false];
    self.preview.touching = NO;
}

@end

static SettingsWindow *settings;

static void showTouchInPreview(bool touching, float x, float y) {
    settings.preview.touching = touching;
    settings.preview.touch = NSMakePoint(x, y);
    settings.preview.needsDisplay = YES;
}

// ------------------------------------------------------------------- App ---

// The logo as a menu bar icon: a trackpad with a level on each side.
static NSImage *menuBarIcon(void) {
    NSImage *icon = [NSImage imageWithSize:NSMakeSize(18, 16) flipped:NO
                            drawingHandler:^BOOL(NSRect rect) {
        NSBezierPath *pad = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(1, 1.5, 16, 13)
                                                            xRadius:3.5 yRadius:3.5];
        [NSColor.blackColor set];
        [NSGraphicsContext saveGraphicsState];
        [pad addClip];
        NSRectFill(NSMakeRect(1, 1.5, 3.5, 5));
        NSRectFill(NSMakeRect(13.5, 1.5, 3.5, 9));
        [NSGraphicsContext restoreGraphicsState];
        pad.lineWidth = 1.3;
        [pad stroke];
        return YES;
    }];
    icon.template = YES;
    icon.accessibilityDescription = @"Rimslide";
    return icon;
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property(strong) NSStatusItem *statusItem;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults registerDefaults:defaultSettings()];
    applySettings();

    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = menuBarIcon();
    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;
    self.statusItem.menu = menu;

    if (!loadMultitouch()) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Rimslide can't read the trackpad on this version of macOS.";
        [alert runModal];
        [NSApp terminate:nil];
        return;
    }
    connectTrackpads();

    // Trackpads can stop reporting after sleep, so reconnect on wake.
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
                                                       selector:@selector(didWake:)
                                                           name:NSWorkspaceDidWakeNotification
                                                         object:nil];

    if (![defaults boolForKey:@"launchedBefore"]) {
        [defaults setBool:YES forKey:@"launchedBefore"];
        [self openSettings:nil];
    }

    // Pressing media keys needs Accessibility. This shows the macOS prompt.
    AXIsProcessTrustedWithOptions(
        (__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
}

// Opening the app again while it runs shows the settings.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    [self openSettings:nil];
    return NO;
}

- (void)didWake:(NSNotification *)notification {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ connectTrackpads(); });
}

- (NSMenuItem *)addItem:(NSString *)title action:(SEL)action key:(NSString *)key to:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:key];
    item.target = self;
    return item;
}

// Rebuilt each time the menu opens, so the status line is always current.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];

    pthread_mutex_lock(&lock);
    int count = deviceCount;
    bool on = enabled, bad = unreadable;
    pthread_mutex_unlock(&lock);

    if (!AXIsProcessTrusted()) {
        [self addItem:@"Allow Accessibility access…" action:@selector(openAccessibility:)
                  key:@"" to:menu];
    } else {
        NSString *status = bad          ? @"Can't read trackpad data on this macOS"
                           : count == 0 ? @"No trackpad found"
                           : on         ? @"Ready"
                                        : @"Paused";
        [menu addItemWithTitle:status action:NULL keyEquivalent:@""];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [self addItem:@"Enabled" action:@selector(toggleEnabled:) key:@"" to:menu].state =
        on ? NSControlStateValueOn : NSControlStateValueOff;
    [self addItem:@"Settings…" action:@selector(openSettings:) key:@"," to:menu];
    [self addItem:@"Reconnect trackpad" action:@selector(reconnect:) key:@"" to:menu];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Quit Rimslide" action:@selector(terminate:) keyEquivalent:@"q"];
}

- (void)toggleEnabled:(id)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:![defaults boolForKey:@"enabled"] forKey:@"enabled"];
    applySettings();
}

- (void)openSettings:(id)sender {
    if (!settings) settings = [[SettingsWindow alloc] init];
    [settings show];
}

- (void)reconnect:(id)sender {
    connectTrackpads();
}

- (void)openAccessibility:(id)sender {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

@end

#ifndef RIMSLIDE_NO_MAIN
int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app run];
    }
    return 0;
}
#endif

#endif
