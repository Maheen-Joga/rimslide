// Tests for the gesture logic. They run on any computer:
//   cc -x c tests/test_gestures.c -lm -o /tmp/test_gestures && /tmp/test_gestures

#define RIMSLIDE_LOGIC_ONLY
#include "../Rimslide.m"
#include <stdio.h>

static int failures;
static Tracker tracker;
static const Config standard = {ActionBrightness, ActionVolume, ActionSkip, 0.05f, 0.05f};

static void check(const char *name, bool passed) {
    printf("%s  %s\n", passed ? "ok  " : "FAIL", name);
    if (!passed) failures++;
}

static void lift(void) { trackerUpdate(&tracker, NULL, 0, &standard); }

typedef struct {
    int steps;
    bool active;
    Action action;
} Result;

// Moves one finger in a straight line over 100 frames.
static Result slide(const Config *c, float x0, float y0, float x1, float y1) {
    Result r = {0, false, ActionNone};
    for (int i = 0; i <= 100; i++) {
        float f = i / 100.0f;
        Touch touch = {1, x0 + (x1 - x0) * f, y0 + (y1 - y0) * f};
        Gesture g = trackerUpdate(&tracker, &touch, 1, c);
        r.steps += g.steps;
        r.active |= g.active;
        if (g.action != ActionNone) r.action = g.action;
    }
    return r;
}

static Result slideAndLift(const Config *c, float x0, float y0, float x1, float y1) {
    Result r = slide(c, x0, y0, x1, y1);
    lift();
    return r;
}

int main(void) {
    Result r = slideAndLift(&standard, .98f, .02f, .98f, .98f);
    check("right edge changes the volume", r.action == ActionVolume);
    check("one full slide covers all 16 macOS levels", r.steps >= 16 && r.steps <= 19);
    check("sliding down mirrors sliding up",
          slideAndLift(&standard, .98f, .98f, .98f, .02f).steps == -r.steps);
    r = slideAndLift(&standard, .02f, .3f, .02f, .6f);
    check("left edge changes the brightness", r.action == ActionBrightness && r.steps > 0);

    check("the middle is ignored", !slideAndLift(&standard, .5f, .1f, .5f, .9f).active);
    check("pointing onto an edge is ignored", !slide(&standard, .5f, .5f, .99f, .5f).active);
    check("  even when it then follows the edge", !slideAndLift(&standard, .99f, .2f, .99f, .9f).active);
    check("moving inward from an edge is ignored",
          !slideAndLift(&standard, .99f, .5f, .4f, .55f).active);
    check("a small wobble is ignored", !slideAndLift(&standard, .98f, .5f, .98f, .53f).active);

    bool scrolled = false;
    for (int i = 0; i < 50; i++) {
        Touch two[2] = {{1, .98f, .2f + i * .01f}, {2, .5f, .2f + i * .01f}};
        scrolled |= trackerUpdate(&tracker, two, 2, &standard).active;
    }
    check("two-finger scrolling is ignored", !scrolled);
    check("  until every finger lifts", !slideAndLift(&standard, .98f, .2f, .98f, .9f).active);
    check("  then edges work again", slideAndLift(&standard, .98f, .2f, .98f, .9f).steps > 0);

    slide(&standard, .98f, .2f, .98f, .4f);
    Touch other = {2, .98f, .8f};
    check("a new finger does not cause a jump",
          trackerUpdate(&tracker, &other, 1, &standard).steps == 0);
    lift();

    check("top swipe right skips one track",
          slideAndLift(&standard, .3f, .97f, .8f, .97f).steps == 1);
    check("top swipe left goes back one track",
          slideAndLift(&standard, .8f, .97f, .3f, .97f).steps == -1);

    Config custom = {ActionNone, ActionSkip, ActionVolume, 0.05f, 0.05f};
    check("an edge set to Nothing is ignored",
          !slideAndLift(&custom, .02f, .2f, .02f, .8f).active);
    check("a side edge can skip tracks", slideAndLift(&custom, .98f, .2f, .98f, .8f).steps == 1);
    r = slideAndLift(&custom, .1f, .97f, .9f, .97f);
    check("the top edge can change the volume", r.action == ActionVolume && r.steps > 10);

    Config fast = standard, wide = standard;
    fast.step = 1 / 40.0f;
    wide.width = 0.12f;
    check("a higher speed gives more steps",
          slideAndLift(&fast, .98f, .2f, .98f, .8f).steps >
          slideAndLift(&standard, .98f, .2f, .98f, .8f).steps);
    check("a touch at 10% is outside a normal edge",
          !slideAndLift(&standard, .1f, .2f, .1f, .8f).active);
    check("  and inside a wide one", slideAndLift(&wide, .1f, .2f, .1f, .8f).active);

    printf(failures ? "\n%d failed\n" : "\nAll passed\n", failures);
    return failures != 0;
}
