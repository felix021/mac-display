#import "MouseScroll.h"

#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/hid/IOHIDDeviceKeys.h>
#import <IOKit/hid/IOHIDUsageTables.h>
#import <dlfcn.h>
#import <os/log.h>
#import <time.h>

typedef struct {
    CFTypeRef (*copyHIDEvent)(CGEventRef);
    uint64_t (*senderID)(CFTypeRef);
    CFTypeRef (*createClient)(CFAllocatorRef);
    CFTypeRef (*copyService)(CFTypeRef, uint64_t);
    CFTypeRef (*copyProperty)(CFTypeRef, CFStringRef);
    boolean_t (*conformsTo)(CFTypeRef, uint32_t, uint32_t);
    double (*getFloatValue)(CFTypeRef, uint32_t);
    void (*setFloatValue)(CFTypeRef, uint32_t, double);
    uint32_t (*eventType)(CFTypeRef);
} MouseScrollHID;

static const uint32_t kHIDScrollType = 6;
static const uint32_t kHIDScrollHorizontal = 6 << 16;
static const uint32_t kHIDScrollVertical = (6 << 16) | 1;

typedef struct {
    unsigned received, reversed, noHID, noSender, noService;
    unsigned timeouts, userDisables, restarts;
    uint64_t maxCallbackNS, maxLookupNS;
} MouseScrollStats;

static BOOL MouseScrollLoadHID(MouseScrollHID *hid) {
    *hid = (MouseScrollHID){
        .copyHIDEvent = dlsym(RTLD_DEFAULT, "CGEventCopyIOHIDEvent"),
        .senderID = dlsym(RTLD_DEFAULT, "IOHIDEventGetSenderID"),
        .createClient = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate"),
        .copyService = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServiceForRegistryID"),
        .copyProperty = dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyProperty"),
        .conformsTo = dlsym(RTLD_DEFAULT, "IOHIDServiceClientConformsTo"),
        .getFloatValue = dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue"),
        .setFloatValue = dlsym(RTLD_DEFAULT, "IOHIDEventSetFloatValue"),
        .eventType = dlsym(RTLD_DEFAULT, "IOHIDEventGetType"),
    };
    return hid->copyHIDEvent && hid->senderID && hid->createClient && hid->copyService &&
        hid->copyProperty && hid->conformsTo && hid->getFloatValue && hid->setFloatValue && hid->eventType;
}

static NSNumber *MouseScrollNumber(MouseScrollHID *hid, CFTypeRef service, CFStringRef key) {
    id value = CFBridgingRelease(hid->copyProperty(service, key));
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

static BOOL MouseScrollIsExternalMouse(MouseScrollHID *hid, CFTypeRef service) {
    id transport = CFBridgingRelease(hid->copyProperty(service, CFSTR(kIOHIDTransportKey)));
    BOOL external = [transport isEqual:@"USB"] || [transport isEqual:@"Bluetooth"] ||
        [transport isEqual:@"Bluetooth Low Energy"];
    if (!external || MouseScrollNumber(hid, service, CFSTR(kIOHIDBuiltInKey)).boolValue) {
        return NO;
    }

    unsigned int vendor = MouseScrollNumber(hid, service, CFSTR(kIOHIDVendorIDKey)).unsignedIntValue;
    unsigned int product = MouseScrollNumber(hid, service, CFSTR(kIOHIDProductIDKey)).unsignedIntValue;
    if (vendor == 0x004c || vendor == 0x05ac) {
        if (product == 0x030d || product == 0x0269) {
            return YES;
        }
        if (product == 0x0265 || product == 0x030e) {
            return NO;
        }
    }

    return !hid->conformsTo(service, kHIDPage_Digitizer, kHIDUsage_Dig_TouchPad) &&
        hid->conformsTo(service, kHIDPage_GenericDesktop, kHIDUsage_GD_Mouse);
}

static void MouseScrollReverseDeltas(CGEventRef event) {
    const CGEventField fields[] = {
        kCGScrollWheelEventDeltaAxis1, kCGScrollWheelEventDeltaAxis2,
        kCGScrollWheelEventFixedPtDeltaAxis1, kCGScrollWheelEventFixedPtDeltaAxis2,
        kCGScrollWheelEventPointDeltaAxis1, kCGScrollWheelEventPointDeltaAxis2,
    };
    double deltas[sizeof(fields) / sizeof(fields[0])];
    for (NSUInteger index = 0; index < sizeof(fields) / sizeof(fields[0]); index++) {
        deltas[index] = CGEventGetDoubleValueField(event, fields[index]);
    }
    for (NSUInteger index = 0; index < sizeof(fields) / sizeof(fields[0]); index++) {
        if (index < 2) {
            CGEventSetIntegerValueField(event, fields[index], -(int64_t)deltas[index]);
        } else {
            CGEventSetDoubleValueField(event, fields[index], -deltas[index]);
        }
    }
}

@interface MouseScroll () {
    MouseScrollHID _hid;
    CFTypeRef _client;
    CFMachPortRef _tap;
    CFRunLoopSourceRef _source;
    NSMutableDictionary<NSNumber *, NSNumber *> *_mouseBySender;
    MouseScrollStats _stats;
    NSString *_lastStatus;
    NSTimeInterval _lastReport;
    uint32_t _lastSystemScrollCount;
}
- (CGEventRef)handleEvent:(CGEventRef)event type:(CGEventType)type;
@end

static CGEventRef MouseScrollEventCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    (void)proxy;
    @autoreleasepool {
        return [(__bridge MouseScroll *)context handleEvent:event type:type];
    }
}

@implementation MouseScroll

- (NSString *)start {
    if (_tap != NULL && CFMachPortIsValid(_tap) && CGEventTapIsEnabled(_tap)) {
        return nil;
    }
    if (_tap != NULL) {
        _stats.restarts++;
    }
    [self stop];
    if (!MouseScrollLoadHID(&_hid)) {
        return @"Mouse device identification is unavailable on this version of macOS.";
    }
    _client = _hid.createClient(kCFAllocatorDefault);
    if (_client == NULL) {
        return @"Could not connect to the system’s mouse devices.";
    }
    _tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                            CGEventMaskBit(kCGEventScrollWheel), MouseScrollEventCallback, (__bridge void *)self);
    if (_tap != NULL) {
        _source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _tap, 0);
    }
    if (_source == NULL) {
        [self stop];
        return @"Could not listen for scroll events. Check Accessibility and Input Monitoring access.";
    }
    _mouseBySender = [[NSMutableDictionary alloc] init];
    CFRunLoopAddSource(CFRunLoopGetMain(), _source, kCFRunLoopCommonModes);
    return nil;
}

- (void)stop {
    if (_source != NULL) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _source, kCFRunLoopCommonModes);
        CFRelease(_source);
        _source = NULL;
    }
    if (_tap != NULL) {
        CFMachPortInvalidate(_tap);
        CFRelease(_tap);
        _tap = NULL;
    }
    if (_client != NULL) {
        CFRelease(_client);
        _client = NULL;
    }
    _mouseBySender = nil;
}

- (void)dealloc {
    [self stop];
}

- (void)reportDiagnosticsEnabled:(BOOL)enabled reason:(NSString *)reason {
    NSString *status = enabled ? (reason ?: @"active") : @"off";
    BOOL changed = ![status isEqualToString:_lastStatus];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!changed && (!enabled || now - _lastReport < 10)) {
        return;
    }
    uint32_t systemCount = CGEventSourceCounterForEventType(kCGEventSourceStateHIDSystemState, kCGEventScrollWheel);
    uint32_t systemDelta = _lastReport > 0 && ![_lastStatus isEqualToString:@"off"] ?
        systemCount - _lastSystemScrollCount : 0;
    if (changed || systemDelta || _stats.received || _stats.timeouts || _stats.userDisables || _stats.restarts) {
        static os_log_t log;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            log = os_log_create("com.felix021.macdisplay.control", "MouseScroll");
        });
        // Log only counts and timings. Never record scroll deltas or device identifiers.
        os_log(log, "status=%{public}@ tap=%d interval_s=%.1f system=%u received=%u reversed=%u no_hid=%u no_sender=%u no_service=%u timeout=%u user_disable=%u restart=%u max_callback_us=%llu max_lookup_us=%llu",
               status, _tap != NULL && CFMachPortIsValid(_tap) && CGEventTapIsEnabled(_tap),
               _lastReport > 0 ? now - _lastReport : 0, systemDelta,
               _stats.received, _stats.reversed, _stats.noHID, _stats.noSender, _stats.noService,
               _stats.timeouts, _stats.userDisables, _stats.restarts,
               (unsigned long long)(_stats.maxCallbackNS / 1000), (unsigned long long)(_stats.maxLookupNS / 1000));
    }
    _lastStatus = status;
    _lastReport = now;
    _lastSystemScrollCount = systemCount;
    _stats = (MouseScrollStats){0};
}

- (BOOL)isMouseSender:(uint64_t)senderID {
    if (senderID == 0) {
        _stats.noSender++;
        return NO;
    }
    NSNumber *sender = @(senderID);
    NSNumber *cached = _mouseBySender[sender];
    if (cached != nil) {
        if (cached.doubleValue == 0) {
            return YES;
        }
        if (NSProcessInfo.processInfo.systemUptime < cached.doubleValue) {
            return NO;
        }
    }
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CFTypeRef service = _hid.copyService(_client, senderID);
    BOOL isMouse = service != NULL && MouseScrollIsExternalMouse(&_hid, service);
    _stats.maxLookupNS = MAX(_stats.maxLookupNS, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start);
    if (service == NULL) {
        _stats.noService++;
        return NO;
    }
    CFRelease(service);
    if (_mouseBySender.count >= 256) {
        [_mouseBySender removeAllObjects];
    }
    // Retry negative identification: device properties can be incomplete during reconnect.
    _mouseBySender[sender] = isMouse ? @0 : @(NSProcessInfo.processInfo.systemUptime + 5);
    return isMouse;
}

- (CGEventRef)handleEvent:(CGEventRef)event type:(CGEventType)type {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (type == kCGEventTapDisabledByTimeout) {
            _stats.timeouts++;
        } else {
            _stats.userDisables++;
        }
        CGEventTapEnable(_tap, true);
        return event;
    }
    if (type != kCGEventScrollWheel) {
        return event;
    }
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    _stats.received++;
    CFTypeRef hidEvent = _hid.copyHIDEvent(event);
    if (hidEvent == NULL) {
        _stats.noHID++;
    } else if ([self isMouseSender:_hid.senderID(hidEvent)]) {
        _stats.reversed++;
        BOOL hidScroll = _hid.eventType(hidEvent) == kHIDScrollType;
        double horizontal = hidScroll ? _hid.getFloatValue(hidEvent, kHIDScrollHorizontal) : 0;
        double vertical = hidScroll ? _hid.getFloatValue(hidEvent, kHIDScrollVertical) : 0;
        MouseScrollReverseDeltas(event);
        if (hidScroll) {
            _hid.setFloatValue(hidEvent, kHIDScrollHorizontal, -horizontal);
            _hid.setFloatValue(hidEvent, kHIDScrollVertical, -vertical);
        }
    }
    if (hidEvent != NULL) {
        CFRelease(hidEvent);
    }
    _stats.maxCallbackNS = MAX(_stats.maxCallbackNS, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start);
    return event;
}

@end
