// Rimslide: use the edges of a Mac trackpad as sliders.
//
//   Left edge   slide up / down     brightness
//   Right edge  slide up / down     volume
//   Top edge    swipe left / right  previous / next track
//
// Build and install with install.sh.

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

// ---------------------------------------------------------------- Tuning ---
// Trackpad positions run from 0 to 1. (0, 0) is the bottom-left corner.

static const float kSideZone = 0.05f;     // width of the left and right edges
static const float kTopZone = 0.06f;      // height of the top edge
static const float kStartTravel = 0.04f;  // movement before a slide counts
static const float kStep = 0.05f;         // movement per volume/brightness step
static const float kSkipTravel = 0.15f;   // movement for a track skip
static const float kMaxDrift = 0.10f;     // sideways movement that cancels

// --------------------------------------------------------- Gesture logic ---
// Plain C with no macOS calls, so it can be tested on any computer.

typedef enum { EdgeNone, EdgeLeft, EdgeRight, EdgeTop } Edge;
typedef enum { PhaseIdle, PhaseCandidate, PhaseActive, PhaseBlocked } Phase;

typedef struct {
    int finger;
    float x, y;
} Touch;

typedef struct {
    Phase phase;
    Edge edge;
    int finger;
    float startAlong, startAcross, anchor;
} Tracker;

typedef struct {
    Edge edge;
    bool began;   // a finger just landed on an edge
    bool active;  // a slide is in progress
    int steps;    // positive = up / next, negative = down / previous
} Gesture;

static Edge edgeAt(float x, float y, bool topEnabled) {
    if (x <= kSideZone) return EdgeLeft;
    if (x >= 1 - kSideZone) return EdgeRight;
    if (topEnabled && y >= 1 - kTopZone) return EdgeTop;
    return EdgeNone;
}

// Call once per trackpad frame with the fingers that are touching.
// A touch only counts if it starts on an edge and stays a single finger, so
// pointing, scrolling and pinching are left alone until every finger lifts.
static Gesture trackerUpdate(Tracker *t, const Touch *touches, int count, bool topEnabled) {
    Gesture none = {EdgeNone, false, false, 0};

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
        Edge edge = edgeAt(touch.x, touch.y, topEnabled);
        if (edge == EdgeNone) {
            t->phase = PhaseBlocked;
            return none;
        }
        t->phase = PhaseCandidate;
        t->edge = edge;
        t->finger = touch.finger;
        t->startAlong = edge == EdgeTop ? touch.x : touch.y;
        t->startAcross = edge == EdgeTop ? touch.y : touch.x;
        return (Gesture){edge, true, false, 0};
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

    if (t->edge == EdgeTop) {
        if (fabsf(travel) < kSkipTravel) return (Gesture){EdgeTop, false, true, 0};
        t->phase = PhaseBlocked;  // one skip per swipe
        return (Gesture){EdgeTop, false, true, travel > 0 ? 1 : -1};
    }

    int steps = (int)((along - t->anchor) / kStep);
    t->anchor += steps * kStep;
    return (Gesture){t->edge, false, true, steps};
}

// ------------------------------------------------------------- Mac parts ---
#ifndef EDGESLIDE_LOGIC_ONLY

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
static bool enabled = true, topEnabled = true, swapped, unreadable;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;  // guards the above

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

static void perform(Gesture g, bool swapSides) {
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
    int key;
    if (g.edge == EdgeTop) {
        key = up ? KeyNextTrack : KeyPreviousTrack;
    } else if ((g.edge == EdgeRight) != swapSides) {
        key = up ? KeyVolumeUp : KeyVolumeDown;
    } else {
        key = up ? KeyBrightnessUp : KeyBrightnessDown;
    }
    for (int i = 0; i < abs(g.steps); i++) pressMediaKey(key);
    [NSHapticFeedbackManager.defaultPerformer
        performFeedbackPattern:NSHapticFeedbackPatternLevelChange
               performanceTime:NSHapticFeedbackPerformanceTimeNow];
}

// Runs on a background thread for every trackpad frame.
static int onFrame(Device device, RawTouch *raw, int count, double time, int frame) {
    Touch touches[2];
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

    Gesture g = {EdgeNone, false, false, 0};
    pthread_mutex_lock(&lock);
    bool swapSides = swapped;
    if (!valid) unreadable = true;
    for (int i = 0; i < deviceCount; i++) {
        if (devices[i] != device) continue;
        if (enabled && valid) {
            g = trackerUpdate(&trackers[i], touches, touching, topEnabled);
        } else {
            trackers[i].phase = PhaseBlocked;
        }
    }
    pthread_mutex_unlock(&lock);

    if (g.began || g.active) {
        dispatch_async(dispatch_get_main_queue(), ^{ perform(g, swapSides); });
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
        trackers[found] = (Tracker){PhaseIdle, EdgeNone, 0, 0, 0, 0};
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

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property(strong) NSStatusItem *statusItem;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults registerDefaults:@{@"enabled": @YES, @"top": @YES, @"swapped": @NO}];
    [self readSettings];

    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *icon = [NSImage imageWithSystemSymbolName:@"slider.vertical.3"
                              accessibilityDescription:@"Rimslide"];
    if (icon) self.statusItem.button.image = icon;
    else self.statusItem.button.title = @"Edge";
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

    // Pressing media keys needs Accessibility. This shows the macOS prompt.
    AXIsProcessTrustedWithOptions(
        (__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
}

- (void)didWake:(NSNotification *)notification {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ connectTrackpads(); });
}

- (void)readSettings {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    pthread_mutex_lock(&lock);
    enabled = [defaults boolForKey:@"enabled"];
    topEnabled = [defaults boolForKey:@"top"];
    swapped = [defaults boolForKey:@"swapped"];
    pthread_mutex_unlock(&lock);
}

- (void)addToggle:(NSString *)title key:(NSString *)key to:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:@selector(toggle:) keyEquivalent:@""];
    item.target = self;
    item.representedObject = key;
    item.state = [NSUserDefaults.standardUserDefaults boolForKey:key] ? NSControlStateValueOn
                                                                      : NSControlStateValueOff;
}

// Rebuilt each time the menu opens, so the status line is always current.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];

    pthread_mutex_lock(&lock);
    int count = deviceCount;
    bool bad = unreadable;
    pthread_mutex_unlock(&lock);

    if (!AXIsProcessTrusted()) {
        NSMenuItem *item = [menu addItemWithTitle:@"Allow Accessibility access…"
                                           action:@selector(openAccessibility:)
                                    keyEquivalent:@""];
        item.target = self;
    } else {
        NSString *status = bad ? @"Can't read trackpad data on this macOS"
                         : count == 0 ? @"No trackpad found"
                                      : @"Ready";
        [menu addItemWithTitle:status action:NULL keyEquivalent:@""];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [self addToggle:@"Enabled" key:@"enabled" to:menu];
    [self addToggle:@"Swap volume and brightness sides" key:@"swapped" to:menu];
    [self addToggle:@"Swipe top edge to skip tracks" key:@"top" to:menu];
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *reconnect = [menu addItemWithTitle:@"Reconnect trackpad"
                                            action:@selector(reconnect:)
                                     keyEquivalent:@""];
    reconnect.target = self;
    [menu addItemWithTitle:@"Quit Rimslide" action:@selector(terminate:) keyEquivalent:@"q"];
}

- (void)toggle:(NSMenuItem *)item {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *key = item.representedObject;
    [defaults setBool:![defaults boolForKey:key] forKey:key];
    [self readSettings];
}

- (void)reconnect:(id)sender {
    connectTrackpads();
}

- (void)openAccessibility:(id)sender {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

@end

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
