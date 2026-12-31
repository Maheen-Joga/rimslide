// Saves a picture of the settings window, to check it by eye and for the README:
//   clang -fobjc-arc -framework Cocoa -framework ApplicationServices \
//       tests/snapshot.m -o /tmp/snapshot && /tmp/snapshot settings.png

#define RIMSLIDE_NO_MAIN
#include "../Rimslide.m"

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) return 1;
        [NSApplication sharedApplication];
        [NSUserDefaults.standardUserDefaults registerDefaults:defaultSettings()];
        applySettings();
        settings = [[SettingsWindow alloc] init];
        showTouchInPreview(true, 0.975f, 0.66f);
        [settings.window orderFront:nil];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];

        NSView *frame = settings.window.contentView.superview;
        NSBitmapImageRep *image = [frame bitmapImageRepForCachingDisplayInRect:frame.bounds];
        [frame cacheDisplayInRect:frame.bounds toBitmapImageRep:image];
        NSData *png = [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        return [png writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
    }
}
