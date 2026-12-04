#import "WindowMover.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <math.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <unistd.h>

NSErrorDomain const WindowMoverErrorDomain = @"WindowMoverErrorDomain";

typedef struct {
    CGDirectDisplayID displayID;
    CGRect bounds;
    CGRect visibleBounds;
} WindowMoverDisplay;

static BOOL WindowMoverFail(NSError **error,
                            WindowMoverError code,
                            NSString *description,
                            NSDictionary *userInfo) {
    if (error != NULL) {
        NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:description
                                                                          forKey:NSLocalizedDescriptionKey];
        if (userInfo != nil) {
            [info addEntriesFromDictionary:userInfo];
        }
        *error = [NSError errorWithDomain:WindowMoverErrorDomain code:code userInfo:info];
    }
    return NO;
}

static BOOL WindowMoverFailAX(NSError **error,
                              WindowMoverError code,
                              NSString *operation,
                              AXError axError) {
    return WindowMoverFail(error,
                           code,
                           [NSString stringWithFormat:@"Accessibility operation %@ failed (%d).",
                                                      operation,
                                                      (int)axError],
                           @{ @"WindowMoverAXError": @(axError),
                              @"WindowMoverAXOperation": operation });
}

static BOOL WindowMoverRequireAccessibility(NSError **error) {
    if (AXIsProcessTrusted()) {
        return YES;
    }

    return WindowMoverFail(error,
                           WindowMoverErrorAccessibilityPermissionRequired,
                           @"Accessibility access is required to move windows.",
                           nil);
}

static BOOL WindowMoverCopyGeometry(AXUIElementRef window,
                                    CGRect *windowFrame,
                                    NSError **error) {
    CFTypeRef positionValue = NULL;
    CFTypeRef sizeValue = NULL;
    AXError positionError = AXUIElementCopyAttributeValue(window,
                                                          kAXPositionAttribute,
                                                          &positionValue);
    AXError sizeError = AXUIElementCopyAttributeValue(window,
                                                      kAXSizeAttribute,
                                                      &sizeValue);
    if (positionError != kAXErrorSuccess || positionValue == NULL) {
        if (positionValue != NULL) {
            CFRelease(positionValue);
        }
        if (sizeValue != NULL) {
            CFRelease(sizeValue);
        }
        return WindowMoverFailAX(error,
                                 WindowMoverErrorAccessibilityOperationFailed,
                                 @"reading the focused window position",
                                 positionError);
    }
    if (sizeError != kAXErrorSuccess || sizeValue == NULL) {
        CFRelease(positionValue);
        if (sizeValue != NULL) {
            CFRelease(sizeValue);
        }
        return WindowMoverFailAX(error,
                                 WindowMoverErrorAccessibilityOperationFailed,
                                 @"reading the focused window size",
                                 sizeError);
    }

    CGPoint position = CGPointZero;
    CGSize size = CGSizeZero;
    BOOL validPosition = CFGetTypeID(positionValue) == AXValueGetTypeID() &&
        AXValueGetType((AXValueRef)positionValue) == kAXValueCGPointType &&
        AXValueGetValue((AXValueRef)positionValue, kAXValueCGPointType, &position);
    BOOL validSize = CFGetTypeID(sizeValue) == AXValueGetTypeID() &&
        AXValueGetType((AXValueRef)sizeValue) == kAXValueCGSizeType &&
        AXValueGetValue((AXValueRef)sizeValue, kAXValueCGSizeType, &size);
    CFRelease(positionValue);
    CFRelease(sizeValue);

    if (!validPosition || !validSize || !isfinite(position.x) || !isfinite(position.y) ||
        !isfinite(size.width) || !isfinite(size.height) || size.width <= 0.0 || size.height <= 0.0) {
        return WindowMoverFail(error,
                               WindowMoverErrorAccessibilityOperationFailed,
                               @"The focused window returned invalid position or size data.",
                               nil);
    }

    *windowFrame = CGRectMake(position.x, position.y, size.width, size.height);
    return YES;
}

static CGRect WindowMoverQuartzRectFromAppKitRect(NSRect rect, CGFloat primaryScreenHeight) {
    return CGRectMake(NSMinX(rect),
                      primaryScreenHeight - NSMaxY(rect),
                      NSWidth(rect),
                      NSHeight(rect));
}

static BOOL WindowMoverCopyDisplays(WindowMoverDisplay **displaysOut, NSUInteger *countOut) {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (screens.count == 0) {
        *displaysOut = NULL;
        *countOut = 0;
        return YES;
    }

    CGFloat primaryScreenHeight = 0.0;
    CGDirectDisplayID mainDisplayID = CGMainDisplayID();
    for (NSScreen *screen in screens) {
        NSNumber *screenNumber = screen.deviceDescription[@"NSScreenNumber"];
        if (screenNumber.unsignedIntValue == mainDisplayID) {
            primaryScreenHeight = NSHeight(screen.frame);
            break;
        }
    }
    if (primaryScreenHeight <= 0.0) {
        primaryScreenHeight = NSHeight(screens.firstObject.frame);
    }

    WindowMoverDisplay *displays = calloc(screens.count, sizeof(WindowMoverDisplay));
    if (displays == NULL) {
        *displaysOut = NULL;
        *countOut = 0;
        return NO;
    }

    NSUInteger displayCount = 0;
    for (NSScreen *screen in screens) {
        NSNumber *screenNumber = screen.deviceDescription[@"NSScreenNumber"];
        NSRect frame = screen.frame;
        NSRect visibleFrame = screen.visibleFrame;
        if (screenNumber == nil || NSWidth(frame) <= 0.0 || NSHeight(frame) <= 0.0 ||
            NSWidth(visibleFrame) <= 0.0 || NSHeight(visibleFrame) <= 0.0) {
            continue;
        }

        WindowMoverDisplay display = {
            .displayID = (CGDirectDisplayID)screenNumber.unsignedIntValue,
            .bounds = WindowMoverQuartzRectFromAppKitRect(frame, primaryScreenHeight),
            .visibleBounds = WindowMoverQuartzRectFromAppKitRect(visibleFrame, primaryScreenHeight),
        };
        displays[displayCount++] = display;
    }

    if (displayCount == 0) {
        free(displays);
        displays = NULL;
    }
    *displaysOut = displays;
    *countOut = displayCount;
    return YES;
}

static int WindowMoverCompareDisplays(const void *left, const void *right) {
    const WindowMoverDisplay *leftDisplay = left;
    const WindowMoverDisplay *rightDisplay = right;
    CGFloat leftX = CGRectGetMinX(leftDisplay->bounds);
    CGFloat rightX = CGRectGetMinX(rightDisplay->bounds);
    if (leftX < rightX) {
        return -1;
    }
    if (leftX > rightX) {
        return 1;
    }

    CGFloat leftY = CGRectGetMinY(leftDisplay->bounds);
    CGFloat rightY = CGRectGetMinY(rightDisplay->bounds);
    if (leftY < rightY) {
        return -1;
    }
    if (leftY > rightY) {
        return 1;
    }
    return leftDisplay->displayID < rightDisplay->displayID ? -1 :
        (leftDisplay->displayID > rightDisplay->displayID ? 1 : 0);
}

static CGFloat WindowMoverDistance(CGFloat value, CGFloat minimum, CGFloat maximum) {
    if (value < minimum) {
        return minimum - value;
    }
    if (value > maximum) {
        return value - maximum;
    }
    return 0.0;
}

static NSInteger WindowMoverSourceDisplayIndex(const WindowMoverDisplay *displays,
                                               NSUInteger count,
                                               CGPoint windowCenter) {
    NSInteger closestIndex = -1;
    CGFloat closestDistance = CGFLOAT_MAX;
    for (NSUInteger index = 0; index < count; index++) {
        CGRect bounds = displays[index].bounds;
        if (CGRectContainsPoint(bounds, windowCenter)) {
            return (NSInteger)index;
        }

        CGFloat dx = WindowMoverDistance(windowCenter.x, CGRectGetMinX(bounds), CGRectGetMaxX(bounds));
        CGFloat dy = WindowMoverDistance(windowCenter.y, CGRectGetMinY(bounds), CGRectGetMaxY(bounds));
        CGFloat distance = dx * dx + dy * dy;
        if (distance < closestDistance) {
            closestDistance = distance;
            closestIndex = (NSInteger)index;
        }
    }
    return closestIndex;
}

static BOOL WindowMoverRectsMatch(CGRect left, CGRect right) {
    const CGFloat tolerance = 1.0;
    return fabs(CGRectGetMinX(left) - CGRectGetMinX(right)) <= tolerance &&
        fabs(CGRectGetMinY(left) - CGRectGetMinY(right)) <= tolerance &&
        fabs(CGRectGetWidth(left) - CGRectGetWidth(right)) <= tolerance &&
        fabs(CGRectGetHeight(left) - CGRectGetHeight(right)) <= tolerance;
}

static BOOL WindowMoverIsMenuWindow(AXUIElementRef window) {
    CFTypeRef roleValue = NULL;
    AXError result = AXUIElementCopyAttributeValue(window, kAXRoleAttribute, &roleValue);
    if (result != kAXErrorSuccess || roleValue == NULL || CFGetTypeID(roleValue) != CFStringGetTypeID()) {
        if (roleValue != NULL) {
            CFRelease(roleValue);
        }
        return NO;
    }

    BOOL isMenu = CFEqual(roleValue, kAXMenuRole) ||
        CFEqual(roleValue, kAXMenuBarRole) ||
        CFEqual(roleValue, kAXMenuItemRole);
    CFRelease(roleValue);
    return isMenu;
}

static dispatch_source_t windowMoveAnimation;
static atomic_bool windowFullScreenMoveInProgress;

static dispatch_queue_t WindowMoverAnimationQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("macdisplay.window-move", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void WindowMoverCancelAnimation(void) {
    if (windowMoveAnimation != nil) {
        dispatch_source_cancel(windowMoveAnimation);
        windowMoveAnimation = nil;
    }
}

static AXError WindowMoverSetPosition(AXUIElementRef window, CGPoint origin) {
    AXValueRef value = AXValueCreate(kAXValueCGPointType, &origin);
    if (value == NULL) {
        return kAXErrorFailure;
    }
    AXError result = AXUIElementSetAttributeValue(window, kAXPositionAttribute, value);
    CFRelease(value);
    return result;
}

static void WindowMoverAnimate(AXUIElementRef window, CGPoint origin, CGPoint target, void (^onMoveFailed)(NSError *)) {
    id windowOwner = (__bridge id)window;
    CGFloat distance = hypot(target.x - origin.x, target.y - origin.y);
    NSTimeInterval duration = fmin(0.36, fmax(0.23, distance / 6200.0));
    dispatch_queue_t queue = WindowMoverAnimationQueue();
    dispatch_async(queue, ^{
        NSTimeInterval start = NSProcessInfo.processInfo.systemUptime;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        windowMoveAnimation = timer;
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC / 60, NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{
            AXUIElementRef element = (__bridge AXUIElementRef)windowOwner;
            CGFloat progress = fmin(1.0, (NSProcessInfo.processInfo.systemUptime - start) / duration);
            if (progress < 1.0) {
                CGFloat fraction = progress * progress * (3.0 - 2.0 * progress);
                CGPoint position = CGPointMake(origin.x + (target.x - origin.x) * fraction,
                                               origin.y + (target.y - origin.y) * fraction);
                if (WindowMoverSetPosition(element, position) == kAXErrorSuccess) {
                    return;
                }
            }
            WindowMoverCancelAnimation();
            AXError result = WindowMoverSetPosition(element, target);
            if (result != kAXErrorSuccess) {
                NSError *error = nil;
                WindowMoverFailAX(&error, WindowMoverErrorWindowMoveFailed, @"moving the focused window", result);
                dispatch_async(dispatch_get_main_queue(), ^{ onMoveFailed(error); });
            }
        });
        dispatch_resume(timer);
    });
}

static pid_t WindowMoverFocusedPID(void) {
    pid_t pid = 0;
    AXUIElementRef system = AXUIElementCreateSystemWide();
    CFTypeRef active = NULL;
    if (AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute, &active) == kAXErrorSuccess &&
        active != NULL && CFGetTypeID(active) == AXUIElementGetTypeID()) {
        AXUIElementGetPid((AXUIElementRef)active, &pid);
    }
    if (active != NULL) {
        CFRelease(active);
    }
    CFRelease(system);
    if (pid == 0 || (pid == getpid() && NSApp.keyWindow == nil && NSApp.modalWindow == nil)) {
        pid_t frontmost = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
        if (frontmost > 0) {
            pid = frontmost;
        }
    }
    return pid;
}

static AXUIElementRef WindowMoverCopyFocusedWindow(NSError **error) {
    pid_t pid = WindowMoverFocusedPID();
    if (pid == 0 || pid == getpid()) {
        return NULL;
    }
    AXUIElementRef application = AXUIElementCreateApplication(pid);
    if (application == NULL) {
        WindowMoverFail(error, WindowMoverErrorAccessibilityOperationFailed, @"Could not access the frontmost application.", nil);
        return NULL;
    }
    AXUIElementSetMessagingTimeout(application, 0.16f);
    CFTypeRef focused = NULL;
    AXError result = AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute, &focused);
    CFRelease(application);
    if (result != kAXErrorSuccess || focused == NULL || CFGetTypeID(focused) != AXUIElementGetTypeID()) {
        if (focused != NULL) {
            CFRelease(focused);
        }
        if (result == kAXErrorSuccess || result == kAXErrorNoValue || result == kAXErrorAttributeUnsupported) {
            WindowMoverFail(error, WindowMoverErrorNoFocusedWindow, @"The frontmost application has no focused window.", nil);
        } else {
            WindowMoverFailAX(error, WindowMoverErrorAccessibilityOperationFailed, @"reading the focused window", result);
        }
        return NULL;
    }

    AXUIElementRef window = (AXUIElementRef)focused;
    AXUIElementSetMessagingTimeout(window, 0.16f);
    if (WindowMoverIsMenuWindow(window)) {
        CFRelease(window);
        WindowMoverFail(error, WindowMoverErrorMenuWindow, @"Menu windows cannot be moved or resized.", nil);
        return NULL;
    }
    return window;
}

static BOOL WindowMoverReadFullScreen(AXUIElementRef window, BOOL *fullScreen) {
    CFTypeRef value = NULL;
    AXError result = AXUIElementCopyAttributeValue(window, CFSTR("AXFullScreen"), &value);
    BOOL valid = result == kAXErrorSuccess && value != NULL && CFGetTypeID(value) == CFBooleanGetTypeID();
    if (valid) {
        *fullScreen = CFBooleanGetValue((CFBooleanRef)value);
    }
    if (value != NULL) {
        CFRelease(value);
    }
    return valid;
}

static BOOL WindowMoverIsFullScreen(AXUIElementRef window) {
    BOOL fullScreen = NO;
    return WindowMoverReadFullScreen(window, &fullScreen) && fullScreen;
}

static AXError WindowMoverSetSize(AXUIElementRef window, CGSize size) {
    AXValueRef value = AXValueCreate(kAXValueCGSizeType, &size);
    if (value == NULL) {
        return kAXErrorFailure;
    }
    AXError result = AXUIElementSetAttributeValue(window, kAXSizeAttribute, value);
    CFRelease(value);
    return result;
}

static AXError WindowMoverSetFrame(AXUIElementRef window, CGRect frame) {
    WindowMoverSetSize(window, frame.size);
    AXError result = WindowMoverSetPosition(window, frame.origin);
    if (result == kAXErrorSuccess) {
        result = WindowMoverSetSize(window, frame.size);
    }
    return result;
}

static CGRect WindowMoverFitFrame(CGRect frame, CGRect bounds) {
    frame.size.width = fmin(frame.size.width, bounds.size.width);
    frame.size.height = fmin(frame.size.height, bounds.size.height);
    frame.origin.x = fmin(fmax(frame.origin.x, CGRectGetMinX(bounds)), CGRectGetMaxX(bounds) - frame.size.width);
    frame.origin.y = fmin(fmax(frame.origin.y, CGRectGetMinY(bounds)), CGRectGetMaxY(bounds) - frame.size.height);
    return frame;
}

static BOOL WindowMoverFrameIsOnDisplay(CGRect frame, CGRect bounds) {
    return CGRectContainsPoint(bounds, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)));
}

static BOOL WindowMoverWaitForFullScreenState(AXUIElementRef window, BOOL fullScreen, CGRect bounds, CGRect *frameOut) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 3.0;
    NSTimeInterval stableSince = 0.0;
    CGRect lastFrame = CGRectNull;
    do {
        BOOL currentState = NO;
        CGRect frame = CGRectZero;
        if (WindowMoverReadFullScreen(window, &currentState) && currentState == fullScreen &&
            WindowMoverCopyGeometry(window, &frame, NULL) &&
            (CGRectIsNull(bounds) || WindowMoverFrameIsOnDisplay(frame, bounds))) {
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (CGRectIsNull(lastFrame) || !WindowMoverRectsMatch(lastFrame, frame)) {
                lastFrame = frame;
                stableSince = now;
            }
            // The AX state can change before AppKit finishes applying the frame.
            if (now - stableSince >= 0.25) {
                if (frameOut != NULL) {
                    *frameOut = frame;
                }
                return YES;
            }
        } else {
            lastFrame = CGRectNull;
        }
        [NSThread sleepForTimeInterval:0.05];
    } while (NSProcessInfo.processInfo.systemUptime < deadline);
    return NO;
}

static BOOL WindowMoverSetFullScreen(AXUIElementRef window, BOOL fullScreen, CGRect bounds, CGRect *frameOut) {
    AXError result = AXUIElementSetAttributeValue(window, CFSTR("AXFullScreen"),
                                                 fullScreen ? kCFBooleanTrue : kCFBooleanFalse);
    // An AX timeout can occur after the application has started the transition.
    return (result == kAXErrorSuccess || result == kAXErrorCannotComplete) &&
        WindowMoverWaitForFullScreenState(window, fullScreen, bounds, frameOut);
}

static BOOL WindowMoverMoveFullScreenWindow(AXUIElementRef window, const WindowMoverDisplay *displays,
                                            NSUInteger displayCount, BOOL moveNext, NSError **error) {
    CGRect fullScreenFrame = CGRectZero;
    if (!WindowMoverCopyGeometry(window, &fullScreenFrame, error)) {
        return NO;
    }
    CGPoint center = CGPointMake(CGRectGetMidX(fullScreenFrame), CGRectGetMidY(fullScreenFrame));
    NSUInteger sourceIndex = (NSUInteger)WindowMoverSourceDisplayIndex(displays, displayCount, center);
    NSUInteger step = moveNext ? 1 : displayCount - 1;
    WindowMoverDisplay source = displays[sourceIndex];
    WindowMoverDisplay target = displays[(sourceIndex + step) % displayCount];
    if (!CGDisplayIsActive(source.displayID) || !CGDisplayIsActive(target.displayID)) {
        return YES;
    }

    CGRect original = CGRectNull;
    if (WindowMoverSetFullScreen(window, NO, CGRectNull, &original) && CGDisplayIsActive(target.displayID)) {
        CGRect destination = CGRectOffset(original,
                                          target.visibleBounds.origin.x - source.visibleBounds.origin.x,
                                          target.visibleBounds.origin.y - source.visibleBounds.origin.y);
        destination = WindowMoverFitFrame(destination, target.visibleBounds);
        if (!CGSizeEqualToSize(destination.size, original.size)) {
            WindowMoverSetSize(window, destination.size);
        }
        AXError moved = WindowMoverSetPosition(window, destination.origin);
        // Constraints can change the applied frame. Check the actual screen before entering full screen.
        if ((moved == kAXErrorSuccess || moved == kAXErrorCannotComplete) &&
            WindowMoverWaitForFullScreenState(window, NO, target.bounds, NULL) &&
            WindowMoverSetFullScreen(window, YES, target.bounds, NULL)) {
            return YES;
        }
    }

    BOOL fullScreen = NO;
    CGRect frame = CGRectZero;
    if (WindowMoverReadFullScreen(window, &fullScreen) && fullScreen &&
        WindowMoverCopyGeometry(window, &frame, NULL) && WindowMoverFrameIsOnDisplay(frame, target.bounds)) {
        return YES;
    }
    // Restore the source placement when a move or full-screen entry fails.
    if (!fullScreen) {
        if (!CGRectIsNull(original) && CGDisplayIsActive(source.displayID)) {
            CGRect sourceFrame = WindowMoverFrameIsOnDisplay(original, source.bounds)
                ? original : WindowMoverFitFrame(original, source.visibleBounds);
            WindowMoverSetFrame(window, sourceFrame);
        }
        WindowMoverSetFullScreen(window, YES, CGRectNull, NULL);
    }
    return WindowMoverFail(error, WindowMoverErrorWindowMoveFailed,
                           @"The full-screen window could not be moved to the target display.", nil);
}

static BOOL WindowMoverFrameReached(CGRect actual, CGRect target, BOOL restoring) {
    if (WindowMoverRectsMatch(actual, target)) {
        return YES;
    }
    CGFloat widthMissing = target.size.width - actual.size.width;
    CGFloat heightMissing = target.size.height - actual.size.height;
    return !restoring && fabs(actual.origin.x - target.origin.x) <= 2 &&
        fabs(actual.origin.y - target.origin.y) <= 2 &&
        widthMissing >= -2 && widthMissing <= 26 && heightMissing >= -2 && heightMissing <= 26;
}

static BOOL WindowMoverResizeImproved(CGRect actual, CGRect original, CGRect target, BOOL restoring) {
    CGFloat originalError = fabs(original.size.width - target.size.width) +
        fabs(original.size.height - target.size.height);
    CGFloat actualError = fabs(actual.size.width - target.size.width) +
        fabs(actual.size.height - target.size.height);
    if (actualError + 2 >= originalError) {
        return NO;
    }
    if (restoring) {
        return YES;
    }
    CGRect overlap = CGRectIntersection(actual, target);
    return !CGRectIsEmpty(overlap) &&
        overlap.size.width * overlap.size.height >= 0.9 * actual.size.width * actual.size.height;
}

static void WindowMoverAlignRestoredWindow(AXUIElementRef window, CGRect applied, CGRect target) {
    if (fabs(applied.origin.x - target.origin.x) > 2 || fabs(applied.origin.y - target.origin.y) > 2) {
        WindowMoverSetPosition(window, target.origin);
    }
}

static BOOL WindowMoverPressTilingMenuItem(AXUIElementRef item, CFStringRef commandKey, NSUInteger depth) {
    if (depth >= 3) {
        CFTypeRef key = NULL;
        AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute, &key);
        BOOL matchesKey = key != NULL && CFGetTypeID(key) == CFStringGetTypeID() &&
            CFStringCompare((CFStringRef)key, commandKey, kCFCompareCaseInsensitive) == kCFCompareEqualTo;
        if (key != NULL) {
            CFRelease(key);
        }
        if (matchesKey) {
            CFTypeRef modifiers = NULL;
            CFTypeRef enabled = NULL;
            AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute, &modifiers);
            AXUIElementCopyAttributeValue(item, kAXEnabledAttribute, &enabled);
            int mask = 0;
            const int functionModifier = 1 << 4;
            BOOL matches = modifiers != NULL && CFGetTypeID(modifiers) == CFNumberGetTypeID() &&
                CFNumberGetValue((CFNumberRef)modifiers, kCFNumberIntType, &mask) &&
                mask == (kAXMenuItemModifierNoCommand | kAXMenuItemModifierControl | functionModifier) &&
                enabled != NULL && CFEqual(enabled, kCFBooleanTrue);
            if (modifiers != NULL) CFRelease(modifiers);
            if (enabled != NULL) CFRelease(enabled);
            if (matches && AXUIElementPerformAction(item, kAXPressAction) == kAXErrorSuccess) {
                return YES;
            }
        }
    }
    if (depth >= 5) {
        return NO;
    }
    CFTypeRef children = NULL;
    AXUIElementCopyAttributeValue(item, kAXChildrenAttribute, &children);
    BOOL pressed = NO;
    if (children != NULL && CFGetTypeID(children) == CFArrayGetTypeID()) {
        CFArrayRef items = (CFArrayRef)children;
        for (CFIndex index = CFArrayGetCount(items); index > 0 && !pressed; index--) {
            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(items, index - 1);
            if (child != NULL && CFGetTypeID(child) == AXUIElementGetTypeID()) {
                AXUIElementSetMessagingTimeout(child, 0.12f);
                pressed = WindowMoverPressTilingMenuItem(child, commandKey, depth + 1);
            }
        }
    }
    if (children != NULL) CFRelease(children);
    return pressed;
}

static BOOL WindowMoverTrySystemTiling(AXUIElementRef window, BOOL restoring) {
    if (@available(macOS 15.0, *)) {
        pid_t pid = 0;
        if (AXUIElementGetPid(window, &pid) != kAXErrorSuccess ||
            ![NSRunningApplication runningApplicationWithProcessIdentifier:pid].active) {
            return NO;
        }
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        if (app == NULL) {
            return NO;
        }
        AXUIElementSetMessagingTimeout(app, 0.12f);
        CFTypeRef focused = NULL;
        CFTypeRef bar = NULL;
        AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &focused);
        if (focused != NULL && CFEqual(focused, window)) {
            AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute, &bar);
        }
        BOOL pressed = NO;
        if (bar != NULL && CFGetTypeID(bar) == AXUIElementGetTypeID()) {
            AXUIElementSetMessagingTimeout((AXUIElementRef)bar, 0.12f);
            pressed = WindowMoverPressTilingMenuItem((AXUIElementRef)bar, restoring ? CFSTR("r") : CFSTR("f"), 0);
        }
        if (focused != NULL) CFRelease(focused);
        if (bar != NULL) CFRelease(bar);
        CFRelease(app);
        return pressed;
    }
    return NO;
}

static BOOL WindowMoverApplyFrame(AXUIElementRef window, CGRect current, CGRect target, BOOL restoring, NSError **error) {
    AXError result = WindowMoverSetFrame(window, target);
    CGRect applied = current;
    for (NSUInteger attempt = 0; attempt < 6; attempt++) {
        if (attempt > 0) {
            [NSThread sleepForTimeInterval:0.08];
        }
        BOOL read = WindowMoverCopyGeometry(window, &applied, NULL);
        if (read && WindowMoverFrameReached(applied, target, restoring)) {
            return YES;
        }
        if (attempt == 2) {
            BOOL moved = read && fabs(applied.origin.x - target.origin.x) <= 2 &&
                fabs(applied.origin.y - target.origin.y) <= 2;
            result = moved ? WindowMoverSetSize(window, target.size) : WindowMoverSetFrame(window, target);
        }
    }

    if (WindowMoverResizeImproved(applied, current, target, restoring)) {
        if (restoring) {
            WindowMoverAlignRestoredWindow(window, applied, target);
        }
        return YES;
    }
    if (!WindowMoverRectsMatch(applied, current)) {
        WindowMoverSetFrame(window, current);
    }
    NSString *description = [NSString stringWithFormat:@"Window resize did not settle (AX %d, requested %@, got %@).",
        (int)result, NSStringFromRect(NSRectFromCGRect(target)), NSStringFromRect(NSRectFromCGRect(applied))];
    return WindowMoverFail(error, WindowMoverErrorWindowMoveFailed, description, nil);
}

static BOOL WindowMoverResize(AXUIElementRef window, const WindowMoverDisplay *displays, NSUInteger displayCount,
                              BOOL restoring, NSError **error) {
    static CFMutableDictionaryRef previousFrames;
    if (previousFrames == NULL) {
        previousFrames = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }
    NSDictionary *saved = (__bridge NSDictionary *)CFDictionaryGetValue(previousFrames, window);
    NSValue *savedFrame = saved[@"frame"];
    if (WindowMoverIsFullScreen(window)) {
        return YES;
    }
    if (restoring && savedFrame == nil) {
        WindowMoverTrySystemTiling(window, YES);
        return YES;
    }
    CGRect currentFrame = CGRectZero;
    if (!WindowMoverCopyGeometry(window, &currentFrame, error)) {
        return NO;
    }
    CGPoint center = CGPointMake(CGRectGetMidX(currentFrame), CGRectGetMidY(currentFrame));
    NSInteger index = WindowMoverSourceDisplayIndex(displays, displayCount, center);
    CGRect target = displays[index].visibleBounds;
    if (restoring) {
        CGRect original = NSRectToCGRect(savedFrame.rectValue);
        CGPoint originalCenter = CGPointMake(CGRectGetMidX(original), CGRectGetMidY(original));
        NSInteger originalIndex = WindowMoverSourceDisplayIndex(displays, displayCount, originalCenter);
        target = CGRectContainsPoint(displays[originalIndex].bounds, originalCenter)
            ? original : WindowMoverFitFrame(original, target);
    }
    if (WindowMoverRectsMatch(currentFrame, target)) {
        if (restoring) {
            CFDictionaryRemoveValue(previousFrames, window);
        }
        return YES;
    }
    if ((!restoring || [saved[@"native"] boolValue]) && WindowMoverTrySystemTiling(window, restoring)) {
        CGRect applied = currentFrame;
        BOOL reached = NO;
        for (NSUInteger attempt = 0; attempt < 5; attempt++) {
            [NSThread sleepForTimeInterval:0.08];
            if (WindowMoverCopyGeometry(window, &applied, NULL) && WindowMoverFrameReached(applied, target, restoring)) {
                reached = YES;
                break;
            }
        }
        if (reached || WindowMoverResizeImproved(applied, currentFrame, target, restoring)) {
            if (restoring) {
                WindowMoverAlignRestoredWindow(window, applied, target);
                CFDictionaryRemoveValue(previousFrames, window);
            } else if (savedFrame == nil) {
                NSDictionary *record = @{@"frame": [NSValue valueWithRect:NSRectFromCGRect(currentFrame)], @"native": @YES};
                CFDictionarySetValue(previousFrames, window, (__bridge CFTypeRef)record);
            }
            return YES;
        }
    }
    Boolean canResize = false;
    Boolean canMove = false;
    if (AXUIElementIsAttributeSettable(window, kAXSizeAttribute, &canResize) != kAXErrorSuccess || !canResize ||
        AXUIElementIsAttributeSettable(window, kAXPositionAttribute, &canMove) != kAXErrorSuccess || !canMove) {
        return WindowMoverFail(error, WindowMoverErrorWindowNotMovable, @"This window does not support resizing.", nil);
    }

    if (!WindowMoverApplyFrame(window, currentFrame, target, restoring, error)) {
        return NO;
    }
    if (restoring) {
        CFDictionaryRemoveValue(previousFrames, window);
    } else if (savedFrame == nil) {
        NSDictionary *record = @{@"frame": [NSValue valueWithRect:NSRectFromCGRect(currentFrame)], @"native": @NO};
        CFDictionarySetValue(previousFrames, window, (__bridge CFTypeRef)record);
    }
    return YES;
}

static BOOL WindowMoverChangeFocusedWindowSize(BOOL restoring, NSError **error) {
    if (error != NULL) {
        *error = nil;
    }
    if (atomic_load(&windowFullScreenMoveInProgress)) {
        return YES;
    }
    if (!WindowMoverRequireAccessibility(error)) {
        return NO;
    }
    AXUIElementRef focused = WindowMoverCopyFocusedWindow(error);
    if (focused == NULL) {
        return NO;
    }
    id windowOwner = CFBridgingRelease(focused);
    BOOL fullScreen = WindowMoverIsFullScreen(focused);
    WindowMoverDisplay *displays = NULL;
    NSUInteger displayCount = 0;
    if (!WindowMoverCopyDisplays(&displays, &displayCount) || displayCount == 0) {
        free(displays);
        return WindowMoverFail(error, WindowMoverErrorNoAdjacentDisplay, @"No usable display was found.", nil);
    }
    if (fullScreen) {
        if (displayCount < 2 || atomic_exchange(&windowFullScreenMoveInProgress, true)) {
            free(displays);
            return YES;
        }
        qsort(displays, displayCount, sizeof(WindowMoverDisplay), WindowMoverCompareDisplays);
    }
    pid_t pid = 0;
    AXUIElementGetPid((__bridge AXUIElementRef)windowOwner, &pid);
    NSString *bundleID = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier;
    dispatch_async(WindowMoverAnimationQueue(), ^{
        WindowMoverCancelAnimation();
        AXUIElementRef window = (__bridge AXUIElementRef)windowOwner;
        NSError *shortcutError = nil;
        if (fullScreen) {
            if (WindowMoverIsFullScreen(window)) {
                WindowMoverMoveFullScreenWindow(window, displays, displayCount, restoring, &shortcutError);
            }
            atomic_store(&windowFullScreenMoveInProgress, false);
        } else {
            WindowMoverResize(window, displays, displayCount, restoring, &shortcutError);
        }
        if (shortcutError != nil) {
            NSLog(@"Window shortcut (%@): %@", bundleID ?: @"unknown app", shortcutError.localizedDescription);
        }
        free(displays);
    });
    return YES;
}

@implementation WindowMover

+ (BOOL)fillFocusedWindow:(NSError **)error {
    return WindowMoverChangeFocusedWindowSize(NO, error);
}

+ (BOOL)restoreFocusedWindow:(NSError **)error {
    return WindowMoverChangeFocusedWindowSize(YES, error);
}

+ (BOOL)moveFocusedWindowToAdjacentDisplay:(WindowMoverDirection)direction
                                     error:(NSError **)error
                              onMoveFailed:(void (^)(NSError *))onMoveFailed {
    if (error != NULL) {
        *error = nil;
    }
    if (direction != WindowMoverDirectionLeft && direction != WindowMoverDirectionRight) {
        return WindowMoverFail(error,
                               WindowMoverErrorInvalidDirection,
                               @"The display direction must be left or right.",
                               nil);
    }
    if (atomic_load(&windowFullScreenMoveInProgress)) {
        return YES;
    }
    if (!WindowMoverRequireAccessibility(error)) {
        return NO;
    }
    dispatch_sync(WindowMoverAnimationQueue(), ^{
        WindowMoverCancelAnimation();
    });

    AXUIElementRef window = WindowMoverCopyFocusedWindow(error);
    if (window == NULL) {
        return NO;
    }

    CGRect windowFrame = CGRectZero;
    if (!WindowMoverCopyGeometry(window, &windowFrame, error)) {
        CFRelease(window);
        return NO;
    }

    WindowMoverDisplay *displays = NULL;
    NSUInteger displayCount = 0;
    if (!WindowMoverCopyDisplays(&displays, &displayCount)) {
        CFRelease(window);
        return WindowMoverFail(error,
                               WindowMoverErrorAccessibilityOperationFailed,
                               @"Could not enumerate the connected displays.",
                               nil);
    }
    if (displayCount < 2) {
        free(displays);
        CFRelease(window);
        return WindowMoverFail(error,
                               WindowMoverErrorNoAdjacentDisplay,
                               @"There is no adjacent display to move the window to.",
                               nil);
    }

    qsort(displays, displayCount, sizeof(WindowMoverDisplay), WindowMoverCompareDisplays);
    CGPoint windowCenter = CGPointMake(CGRectGetMidX(windowFrame), CGRectGetMidY(windowFrame));
    NSInteger sourceIndex = WindowMoverSourceDisplayIndex(displays, displayCount, windowCenter);
    if (sourceIndex < 0) {
        free(displays);
        CFRelease(window);
        return WindowMoverFail(error,
                               WindowMoverErrorNoAdjacentDisplay,
                               @"The focused window is not on a connected display.",
                               nil);
    }

    WindowMoverDisplay sourceDisplay = displays[sourceIndex];
    if (WindowMoverIsFullScreen(window)) {
        free(displays);
        CFRelease(window);
        return WindowMoverFail(error,
                               WindowMoverErrorFullScreenWindow,
                               @"Full-screen windows cannot be moved between displays.",
                               nil);
    }

    NSUInteger targetIndex = direction == WindowMoverDirectionLeft
        ? (sourceIndex == 0 ? displayCount - 1 : (NSUInteger)sourceIndex - 1)
        : ((NSUInteger)sourceIndex + 1 == displayCount ? 0 : (NSUInteger)sourceIndex + 1);
    WindowMoverDisplay targetDisplay = displays[targetIndex];
    free(displays);

    Boolean settable = false;
    AXError settableError = AXUIElementIsAttributeSettable(window, kAXPositionAttribute, &settable);
    if (settableError != kAXErrorSuccess || !settable) {
        CFRelease(window);
        if (settableError == kAXErrorSuccess ||
            settableError == kAXErrorAttributeUnsupported ||
            settableError == kAXErrorNoValue) {
            return WindowMoverFail(error,
                                   WindowMoverErrorWindowNotMovable,
                                   @"The focused window does not allow its position to be changed.",
                                   nil);
        }
        return WindowMoverFailAX(error,
                                 WindowMoverErrorAccessibilityOperationFailed,
                                 @"checking whether the window position is movable",
                                 settableError);
    }

    CGRect sourceVisibleBounds = sourceDisplay.visibleBounds;
    CGRect targetVisibleBounds = targetDisplay.visibleBounds;
    if (CGRectIsEmpty(sourceVisibleBounds) || CGRectIsEmpty(targetVisibleBounds)) {
        CFRelease(window);
        return WindowMoverFail(error,
                               WindowMoverErrorNoAdjacentDisplay,
                               @"The source or target display has no usable area.",
                               nil);
    }
    if (windowFrame.size.width > targetVisibleBounds.size.width ||
        windowFrame.size.height > targetVisibleBounds.size.height) {
        CFRelease(window);
        return WindowMoverFail(error,
                               WindowMoverErrorTargetDisplayTooSmall,
                               @"The focused window is larger than the target display's usable area.",
                               nil);
    }

    CGFloat relativeX = (windowFrame.origin.x - sourceVisibleBounds.origin.x) /
        sourceVisibleBounds.size.width;
    CGFloat relativeY = (windowFrame.origin.y - sourceVisibleBounds.origin.y) /
        sourceVisibleBounds.size.height;
    CGPoint targetOrigin = CGPointMake(targetVisibleBounds.origin.x +
                                           relativeX * targetVisibleBounds.size.width,
                                       targetVisibleBounds.origin.y +
                                           relativeY * targetVisibleBounds.size.height);
    CGFloat maximumX = CGRectGetMaxX(targetVisibleBounds) - windowFrame.size.width;
    CGFloat maximumY = CGRectGetMaxY(targetVisibleBounds) - windowFrame.size.height;
    targetOrigin.x = fmin(fmax(targetOrigin.x, CGRectGetMinX(targetVisibleBounds)), maximumX);
    targetOrigin.y = fmin(fmax(targetOrigin.y, CGRectGetMinY(targetVisibleBounds)), maximumY);

    if (!NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        AXUIElementSetMessagingTimeout(window, 0.14f);
        WindowMoverAnimate(window, windowFrame.origin, targetOrigin, onMoveFailed);
        CFRelease(window);
        return YES;
    }
    AXError moveError = WindowMoverSetPosition(window, targetOrigin);
    CFRelease(window);
    if (moveError != kAXErrorSuccess) {
        return WindowMoverFailAX(error,
                                 WindowMoverErrorWindowMoveFailed,
                                 @"moving the focused window",
                                 moveError);
    }
    return YES;
}

@end
