#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <errno.h>
#import <limits.h>
#import <math.h>
#import <ServiceManagement/ServiceManagement.h>
#import <signal.h>
#import <unistd.h>
#import <WebKit/WebKit.h>
#import "Localization.h"
#import "MouseScroll.h"
#import "WiFiTrigger.h"
#import "WindowMover.h"

static NSString * const kSleepGuardClamshellEnabledKey = @"SleepGuardClamshellEnabled";
static NSString * const kSleepGuardIdleEnabledKey = @"SleepGuardIdleEnabled";
static NSString * const kSleepGuardIdleMinutesKey = @"SleepGuardIdleMinutes";
static NSString * const kReverseMouseScrollKey = @"ReverseExternalMouseScroll";
static NSString * const kLinearMouseBundleID = @"com.lujjjh.LinearMouse";

static NSArray<NSNumber *> *SleepGuardIdleDelays(void) {
    return @[@5, @10, @15, @30];
}

@interface SleepGuardController : NSObject
@property (nonatomic, assign) BOOL clamshellRuleEnabled;
@property (nonatomic, assign) BOOL idleRuleEnabled;
@property (nonatomic, assign) NSInteger idleMinutes;
@property (nonatomic, copy) BOOL (^shouldPause)(void);
@property (nonatomic, copy, readonly) NSString *logPath;
@property (nonatomic, copy, readonly) NSString *lastStatusText;
@property (nonatomic, assign) BOOL lastLidClosed;
@property (nonatomic, assign) BOOL lastOnBattery;
@property (nonatomic, assign) NSTimeInterval lastIdleSeconds;
@property (nonatomic, strong) NSDate *pendingClamshellSince;
@property (nonatomic, assign) NSTimeInterval lastSleepAttempt;
+ (instancetype)sharedController;
+ (void)setSharedController:(SleepGuardController *)controller;
- (void)startPolling;
- (void)openLog;
- (NSString *)localizedStatus;
- (BOOL)isPaused;
@end

@implementation SleepGuardController
static SleepGuardController *_sharedController = nil;

+ (instancetype)sharedController { return _sharedController; }
+ (void)setSharedController:(SleepGuardController *)controller { _sharedController = controller; }

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        _clamshellRuleEnabled = [defaults boolForKey:kSleepGuardClamshellEnabledKey] || [defaults objectForKey:kSleepGuardClamshellEnabledKey] == nil;
        _idleRuleEnabled = [defaults boolForKey:kSleepGuardIdleEnabledKey] || [defaults objectForKey:kSleepGuardIdleEnabledKey] == nil;
        _idleMinutes = [defaults integerForKey:kSleepGuardIdleMinutesKey] ?: 5;
        _logPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacDisplay/sleep-guard.log"];
        _lastStatusText = @"";
    }
    return self;
}

- (void)saveSettings {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:self.clamshellRuleEnabled forKey:kSleepGuardClamshellEnabledKey];
    [defaults setBool:self.idleRuleEnabled forKey:kSleepGuardIdleEnabledKey];
    [defaults setInteger:self.idleMinutes forKey:kSleepGuardIdleMinutesKey];
}

- (void)logMessage:(NSString *)message {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [formatter stringFromDate:[NSDate date]], message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (data == nil) {
        return;
    }

    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:self.logPath];
    if (handle == nil) {
        [data writeToFile:self.logPath atomically:YES];
    } else {
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle closeFile];
    }
}

- (BOOL)lidClosed {
    io_registry_entry_t rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IOPMrootDomain"));
    if (rootDomain == MACH_PORT_NULL) {
        return NO;
    }

    CFTypeRef value = IORegistryEntryCreateCFProperty(rootDomain, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    IOObjectRelease(rootDomain);
    if (value == NULL || CFGetTypeID(value) != CFBooleanGetTypeID()) {
        if (value != NULL) {
            CFRelease(value);
        }
        return NO;
    }

    BOOL closed = CFBooleanGetValue((CFBooleanRef)value);
    CFRelease(value);
    return closed;
}

- (BOOL)onBattery {
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    if (blob == NULL) {
        return NO;
    }

    CFArrayRef sources = IOPSCopyPowerSourcesList(blob);
    BOOL battery = NO;
    if (sources != NULL) {
        for (CFIndex sourceIndex = 0; sourceIndex < CFArrayGetCount(sources); sourceIndex++) {
            CFDictionaryRef source = IOPSGetPowerSourceDescription(blob, CFArrayGetValueAtIndex(sources, sourceIndex));
            NSString *state = (__bridge NSString *)CFDictionaryGetValue(source, CFSTR(kIOPSPowerSourceStateKey));
            if ([state isEqualToString:(__bridge NSString *)CFSTR(kIOPSBatteryPowerValue)]) {
                battery = YES;
                break;
            }
        }
        CFRelease(sources);
    }
    CFRelease(blob);
    return battery;
}

- (BOOL)builtInPanelAsleep {
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(0, NULL, &count) != kCGErrorSuccess || count == 0) {
        return NO;
    }

    CGDirectDisplayID displays[16];
    CGGetOnlineDisplayList(MIN(count, 16), displays, &count);
    for (uint32_t displayIndex = 0; displayIndex < count; displayIndex++) {
        if (CGDisplayIsBuiltin(displays[displayIndex]) != 0) {
            return CGDisplayIsAsleep(displays[displayIndex]) != 0;
        }
    }
    return NO;
}

- (NSTimeInterval)idleSeconds {
    return CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
}

- (void)requestSleepForRule:(NSString *)rule detail:(NSString *)detail {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - self.lastSleepAttempt < 60.0) {
        return;
    }
    self.lastSleepAttempt = now;

    [self logMessage:[NSString stringWithFormat:@"Triggering sleep (%@): %@", rule, detail]];
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/usr/bin/pmset";
    task.arguments = @[@"sleepnow"];
    [task launch];
    [task waitUntilExit];
}

- (void)tick {
    BOOL lid = [self lidClosed];
    BOOL battery = [self onBattery];
    NSTimeInterval idle = [self idleSeconds];
    self.lastLidClosed = lid;
    self.lastOnBattery = battery;
    self.lastIdleSeconds = idle;
    _lastStatusText = [NSString stringWithFormat:@"lid=%@ battery=%@ idle=%.0fs",
        lid ? @"closed" : @"open",
        battery ? @"on" : @"off",
        idle];

    if (!battery || [self isPaused]) {
        self.pendingClamshellSince = nil;
        return;
    }

    if (self.clamshellRuleEnabled && lid) {
        if (self.pendingClamshellSince == nil) {
            self.pendingClamshellSince = [NSDate date];
        } else if (-[self.pendingClamshellSince timeIntervalSinceNow] >= 10.0) {
            [self requestSleepForRule:@"clamshell" detail:self.lastStatusText];
            self.pendingClamshellSince = nil;
            return;
        }
    } else {
        self.pendingClamshellSince = nil;
    }

    if (self.idleRuleEnabled && !lid && idle >= (NSTimeInterval)self.idleMinutes * 60.0 && [self builtInPanelAsleep]) {
        [self requestSleepForRule:@"idle" detail:self.lastStatusText];
    }
}

- (NSString *)localizedStatus {
    if ([self isPaused]) return L(@"Paused while Lock Prevent is active.");
    if (self.lastStatusText.length == 0) return L(@"Monitoring");
    return [NSString stringWithFormat:@"%@ · %@ · %@ · %@ %.0f %@",
        L(@"Lid"), self.lastLidClosed ? L(@"Closed") : L(@"Open"),
        self.lastOnBattery ? L(@"Battery") : L(@"Power adapter"),
        L(@"Idle"), self.lastIdleSeconds, L(@"Seconds")];
}

- (BOOL)isPaused {
    return self.shouldPause != nil && self.shouldPause();
}

- (void)startPolling {
    [NSTimer scheduledTimerWithTimeInterval:10.0
                                     repeats:YES
                                       block:^(__unused NSTimer *timer) {
        [[SleepGuardController sharedController] tick];
    }];
}

- (void)openLog {
    NSString *pathToOpen = self.logPath;
    if (![[NSFileManager defaultManager] fileExistsAtPath:pathToOpen]) {
        pathToOpen = [self.logPath stringByDeletingLastPathComponent];
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:pathToOpen]];
}
@end

@interface AgentController : NSObject
@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, copy, readonly) NSString *plistPath;
@property (nonatomic, copy, readonly) NSString *installedBinary;
@property (nonatomic, copy, readonly) NSString *logPath;
- (BOOL)isInstalled;
- (BOOL)isEnabled;
- (BOOL)enable:(NSError **)error;
- (BOOL)disable:(NSError **)error;
- (BOOL)restoreBrightness:(NSError **)error;
- (void)openLog;
@end

@implementation AgentController
- (instancetype)init {
    self = [super init];
    if (self) {
        _label = @"com.felix021.macdisplay";
        _plistPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/com.felix021.macdisplay.plist"];
        _installedBinary = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacDisplay/MacDisplayAgent"];
        _logPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacDisplay/agent.log"];
    }
    return self;
}

- (NSString *)guiDomainTarget {
    return [NSString stringWithFormat:@"gui/%d/%@", getuid(), self.label];
}

- (NSString *)guiDomain {
    return [NSString stringWithFormat:@"gui/%d", getuid()];
}

- (BOOL)isInstalled {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    return [fileManager fileExistsAtPath:self.plistPath] && [fileManager isExecutableFileAtPath:self.installedBinary];
}

- (BOOL)runTask:(NSString *)launchPath
      arguments:(NSArray<NSString *> *)arguments
  captureOutput:(NSString * __autoreleasing *)output
          error:(NSError **)error {
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = launchPath;
    task.arguments = arguments;

    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;

    @try {
        [task launch];
        [task waitUntilExit];
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"MacControl" code:1 userInfo:@{
                NSLocalizedDescriptionKey: exception.reason ?: L(@"Could not start the command.")
            }];
        }
        return NO;
    }

    NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
    NSString *combinedOutput = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    if (output != NULL) {
        *output = combinedOutput;
    }

    if (task.terminationStatus != 0) {
        if (error != NULL) {
            NSString *message = combinedOutput.length > 0 ? combinedOutput : [NSString stringWithFormat:@"%@ exited with status %d", launchPath, task.terminationStatus];
            *error = [NSError errorWithDomain:@"MacControl" code:task.terminationStatus userInfo:@{
                NSLocalizedDescriptionKey: message
            }];
        }
        return NO;
    }

    return YES;
}

- (BOOL)isEnabled {
    if (![self isInstalled]) {
        return NO;
    }

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/bin/launchctl";
    task.arguments = @[@"print", [self guiDomainTarget]];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];

    @try {
        [task launch];
        [task waitUntilExit];
    } @catch (__unused NSException *exception) {
        return NO;
    }

    return task.terminationStatus == 0;
}

- (BOOL)enable:(NSError **)error {
    if (![self isInstalled]) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"MacControl" code:2 userInfo:@{
                NSLocalizedDescriptionKey: L(@"Agent not installed")
            }];
        }
        return NO;
    }

    if ([self isEnabled]) {
        return YES;
    }

    if (![self runTask:@"/bin/launchctl" arguments:@[@"bootstrap", [self guiDomain], self.plistPath] captureOutput:nil error:error]) {
        return NO;
    }

    return YES;
}

- (BOOL)disable:(NSError **)error {
    if (![self isInstalled]) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"MacControl" code:2 userInfo:@{
                NSLocalizedDescriptionKey: L(@"Agent not installed")
            }];
        }
        return NO;
    }

    if ([self isEnabled] && ![self runTask:@"/bin/launchctl" arguments:@[@"bootout", [self guiDomain], self.plistPath] captureOutput:nil error:error]) {
        return NO;
    }
    return [self restoreBrightness:error];
}

- (BOOL)restoreBrightness:(NSError **)error {
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:self.installedBinary]) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"MacControl" code:3 userInfo:@{
                NSLocalizedDescriptionKey: L(@"Agent not installed")
            }];
        }
        return NO;
    }

    return [self runTask:self.installedBinary arguments:@[@"--restore", @"--once"] captureOutput:nil error:error];
}

- (void)openLog {
    NSString *pathToOpen = self.logPath;
    if (![[NSFileManager defaultManager] fileExistsAtPath:pathToOpen]) {
        pathToOpen = [self.logPath stringByDeletingLastPathComponent];
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:pathToOpen]];
}
@end

typedef NS_ENUM(NSInteger, MacDisplayLogoState) {
    MacDisplayLogoStateEnabled,
    MacDisplayLogoStateDisabled,
    MacDisplayLogoStateBusy,
    MacDisplayLogoStateMissing,
};

static void DrawRoundedRect(NSRect rect, CGFloat radius) {
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
}

static void StrokeRoundedRect(NSRect rect, CGFloat radius, CGFloat lineWidth) {
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius];
    path.lineWidth = lineWidth;
    [path stroke];
}

static void DrawMacDisplayLogo(NSRect rect, MacDisplayLogoState state, BOOL appIcon) {
    CGFloat scale = MIN(rect.size.width, rect.size.height) / 24.0;
    NSRect box = NSMakeRect(rect.origin.x + (rect.size.width - 24.0 * scale) / 2.0,
                           rect.origin.y + (rect.size.height - 24.0 * scale) / 2.0,
                           24.0 * scale,
                           24.0 * scale);

    NSColor *strokeColor = appIcon ? [NSColor colorWithCalibratedWhite:0.10 alpha:1.0] : [NSColor labelColor];
    NSColor *monitorFill = appIcon ? [NSColor colorWithCalibratedWhite:0.94 alpha:1.0] : [NSColor colorWithCalibratedWhite:0.92 alpha:0.95];
    NSColor *monitorInset = appIcon ? [NSColor colorWithCalibratedWhite:0.18 alpha:1.0] : [NSColor colorWithCalibratedWhite:0.18 alpha:0.9];
    NSColor *macBody = appIcon ? [NSColor colorWithCalibratedWhite:0.78 alpha:1.0] : [NSColor colorWithCalibratedWhite:0.70 alpha:0.95];
    NSColor *macScreen = [NSColor colorWithCalibratedWhite:0.18 alpha:1.0];

    if (state == MacDisplayLogoStateEnabled) {
        macScreen = appIcon ? [NSColor colorWithCalibratedRed:0.46 green:0.83 blue:1.00 alpha:1.0]
                            : [NSColor colorWithCalibratedRed:0.34 green:0.78 blue:1.00 alpha:1.0];
    } else if (state == MacDisplayLogoStateBusy) {
        macScreen = [NSColor colorWithCalibratedRed:1.00 green:0.72 blue:0.28 alpha:1.0];
    } else if (state == MacDisplayLogoStateMissing) {
        macScreen = [NSColor colorWithCalibratedWhite:0.45 alpha:1.0];
    }

    if (appIcon) {
        NSGradient *background = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithCalibratedRed:0.09 green:0.13 blue:0.18 alpha:1.0]
                                                               endingColor:[NSColor colorWithCalibratedRed:0.24 green:0.31 blue:0.38 alpha:1.0]];
        [background drawInBezierPath:[NSBezierPath bezierPathWithRoundedRect:rect xRadius:rect.size.width * 0.22 yRadius:rect.size.height * 0.22] angle:90.0];
        strokeColor = [NSColor colorWithCalibratedWhite:0.06 alpha:1.0];
    }

    CGFloat lineWidth = MAX(1.0, 1.45 * scale);

    NSRect macScreenRect = NSMakeRect(box.origin.x + 2.0 * scale, box.origin.y + 7.2 * scale, 10.8 * scale, 8.8 * scale);
    NSRect macBaseRect = NSMakeRect(box.origin.x + 1.2 * scale, box.origin.y + 5.1 * scale, 12.5 * scale, 2.1 * scale);
    NSRect monitorRect = NSMakeRect(box.origin.x + 6.3 * scale, box.origin.y + 4.1 * scale, 15.4 * scale, 13.8 * scale);
    NSRect monitorScreen = NSInsetRect(monitorRect, 2.1 * scale, 2.1 * scale);
    NSRect standRect = NSMakeRect(box.origin.x + 12.7 * scale, box.origin.y + 2.5 * scale, 2.6 * scale, 2.2 * scale);
    NSRect footRect = NSMakeRect(box.origin.x + 10.0 * scale, box.origin.y + 1.7 * scale, 8.1 * scale, 1.6 * scale);

    [macBody setFill];
    DrawRoundedRect(macBaseRect, 0.8 * scale);
    [strokeColor setStroke];
    StrokeRoundedRect(macBaseRect, 0.8 * scale, lineWidth * 0.65);

    [macScreen setFill];
    DrawRoundedRect(macScreenRect, 1.6 * scale);
    [strokeColor setStroke];
    StrokeRoundedRect(macScreenRect, 1.6 * scale, lineWidth);

    [monitorFill setFill];
    DrawRoundedRect(monitorRect, 2.2 * scale);
    [strokeColor setStroke];
    StrokeRoundedRect(monitorRect, 2.2 * scale, lineWidth);

    [monitorInset setFill];
    DrawRoundedRect(monitorScreen, 1.1 * scale);

    [macBody setFill];
    DrawRoundedRect(standRect, 0.5 * scale);
    DrawRoundedRect(footRect, 0.8 * scale);
    [strokeColor setStroke];
    StrokeRoundedRect(footRect, 0.8 * scale, lineWidth * 0.65);
}

static const unsigned long long kMaximumLockPreventDurationSeconds = (unsigned long long)INT_MAX;

static BOOL ParseNonNegativeInteger(NSString *text, unsigned long long *value) {
    if (value == NULL) {
        return NO;
    }

    NSString *trimmedText = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmedText.length == 0) {
        return NO;
    }

    unsigned long long parsedValue = 0;
    for (NSUInteger index = 0; index < trimmedText.length; index++) {
        unichar character = [trimmedText characterAtIndex:index];
        if (character < '0' || character > '9') {
            return NO;
        }

        unsigned long long digit = (unsigned long long)(character - '0');
        if (parsedValue > (ULLONG_MAX - digit) / 10ULL) {
            return NO;
        }
        parsedValue = parsedValue * 10ULL + digit;
    }

    *value = parsedValue;
    return YES;
}

static NSString *LockPreventCustomTitle(unsigned long long durationSeconds) {
    unsigned long long hours = durationSeconds / 3600ULL;
    unsigned long long minutes = (durationSeconds / 60ULL) % 60ULL;
    unsigned long long seconds = durationSeconds % 60ULL;
    return [NSString stringWithFormat:@"%@ (%llu:%02llu:%02llu)", L(@"Custom"), hours, minutes, seconds];
}

@interface ShortcutRecorder : NSView
@property (nonatomic, strong) NSTextField *label;
@property (nonatomic, copy) NSDictionary *shortcut;
@end

@implementation ShortcutRecorder
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _label = [NSTextField labelWithString:L(@"Press a shortcut with Control, Option or Command")];
        _label.frame = NSMakeRect(0, 5, frame.size.width, 22);
        [self addSubview:_label];
    }
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)performKeyEquivalent:(NSEvent *)event { [self keyDown:event]; return YES; }
- (void)keyDown:(NSEvent *)event {
    NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    if (!(flags & (NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand))) {
        self.label.stringValue = L(@"Include Control, Option or Command.");
        return;
    }
    UInt32 modifiers = 0;
    NSMutableString *description = [NSMutableString string];
    if (flags & NSEventModifierFlagControl) { modifiers |= controlKey; [description appendString:@"⌃"]; }
    if (flags & NSEventModifierFlagOption) { modifiers |= optionKey; [description appendString:@"⌥"]; }
    if (flags & NSEventModifierFlagShift) { modifiers |= shiftKey; [description appendString:@"⇧"]; }
    if (flags & NSEventModifierFlagCommand) { modifiers |= cmdKey; [description appendString:@"⌘"]; }
    NSDictionary *specialKeys = @{@(kVK_LeftArrow): @"←", @(kVK_RightArrow): @"→", @(kVK_UpArrow): @"↑", @(kVK_DownArrow): @"↓", @(kVK_Space): @"Space", @(kVK_Return): @"Return", @(kVK_Tab): @"Tab", @(kVK_Escape): @"Esc", @(kVK_Delete): @"⌫"};
    NSString *key = specialKeys[@(event.keyCode)] ?: event.charactersIgnoringModifiers.uppercaseString;
    if (key.length == 0) {
        self.label.stringValue = @"This key cannot be used as a shortcut.";
        return;
    }
    [description appendString:key];
    self.shortcut = @{ @"keyCode": @(event.keyCode), @"modifiers": @(modifiers), @"label": description };
    self.label.stringValue = description;
}
@end

typedef NS_ENUM(NSUInteger, ShortcutAction) {
    ShortcutToggleDimming,
    ShortcutMoveLeft,
    ShortcutMoveRight,
    ShortcutFillWindow,
    ShortcutRestoreWindow,
    ShortcutFinderNewFile,
    ShortcutActionCount,
};

static NSArray<NSString *> *ShortcutNames(void) {
    return @[L(@"Toggle Auto Dimming"), L(@"Move Window Left"), L(@"Move Window Right"),
             L(@"Fill Window"), L(@"Restore Window"), L(@"New File in Finder")];
}

static NSRunningApplication *FrontmostFinder(void) {
    NSRunningApplication *application = NSWorkspace.sharedWorkspace.frontmostApplication;
    return [application.bundleIdentifier isEqualToString:@"com.apple.finder"] ? application : nil;
}

static NSAppleEventDescriptor *FinderProperty(OSType property, NSAppleEventDescriptor *container) {
    AEDesc source = *container.aeDesc;
    NSAppleEventDescriptor *key = [NSAppleEventDescriptor descriptorWithTypeCode:property];
    AEDesc propertyKey = *key.aeDesc;
    AEDesc specifier;
    OSStatus status = CreateObjSpecifier(cProperty, &source, formPropertyID, &propertyKey, false, &specifier);
    return status == noErr ? [[NSAppleEventDescriptor alloc] initWithAEDescNoCopy:&specifier] : nil;
}

static NSAppleEventDescriptor *FinderGet(NSAppleEventDescriptor *target, NSAppleEventDescriptor *object, NSError **error) {
    if (object == nil) return nil;
    NSAppleEventDescriptor *event = [[NSAppleEventDescriptor alloc] initWithEventClass:kAECoreSuite
        eventID:kAEGetData targetDescriptor:target returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
    [event setParamDescriptor:object forKeyword:keyDirectObject];
    NSAppleEventDescriptor *reply = [event sendEventWithOptions:NSAppleEventSendDefaultOptions timeout:5 error:error];
    if (reply == nil) return nil;
    int32_t status = [reply paramDescriptorForKeyword:keyErrorNumber].int32Value;
    if (status != noErr) {
        if (error != NULL) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
        return nil;
    }
    return [reply paramDescriptorForKeyword:keyDirectObject];
}

static NSURL *FinderInsertionDirectory(pid_t pid, NSError **error) {
    NSAppleEventDescriptor *target = [NSAppleEventDescriptor descriptorWithProcessIdentifier:pid];
    // Finder rejects a nested request for the URL of its insertion location. Resolve the folder first.
    NSAppleEventDescriptor *folder = FinderGet(target, FinderProperty('pins', NSAppleEventDescriptor.nullDescriptor), error);
    if (folder.descriptorType != typeObjectSpecifier) return nil;
    NSString *location = FinderGet(target, FinderProperty('pURL', folder), error).stringValue;
    NSURL *directory = location.length > 0 ? [NSURL URLWithString:location] : nil;
    NSNumber *isDirectory = nil;
    if (!directory.isFileURL || ![directory getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:error] ||
        !isDirectory.boolValue) {
        return nil;
    }
    return directory;
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply> {
    EventHotKeyRef _hotKeys[ShortcutActionCount];
    BOOL _recordingShortcut;
    BOOL _creatingFinderFile;
}
@property (nonatomic, strong) AgentController *controller;
@property (nonatomic, strong) SleepGuardController *guard;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *autoDimmingParent;
@property (nonatomic, strong) NSMenuItem *autoDimmingItem;
@property (nonatomic, strong) NSMenuItem *restoreItem;
@property (nonatomic, strong) NSMenuItem *guardStatusItem;
@property (nonatomic, strong) NSMenuItem *guardParent;
@property (nonatomic, strong) NSMenuItem *clamshellRuleItem;
@property (nonatomic, strong) NSMenuItem *idleRuleItem;
@property (nonatomic, strong) NSMenuItem *loginItem;
@property (nonatomic, strong) NSMenuItem *mouseScrollItem;
@property (nonatomic, strong) NSMenu *guardDelayMenu;
@property (nonatomic, strong) NSMenu *lockPreventMenu;
@property (nonatomic, strong) NSMenuItem *lockPreventParent;
@property (nonatomic, strong) NSMenuItem *lockPreventStatusItem;
@property (nonatomic, strong) NSMenuItem *lockPreventCancelItem;
@property (nonatomic, copy) NSArray<NSMenuItem *> *lockPreventDurationItems;
@property (nonatomic, strong) NSTask *lockPreventTask;
@property (nonatomic, copy) NSString *lockPreventSelectionKey;
@property (nonatomic, copy) NSString *lockPreventSelectionTitle;
@property (nonatomic, assign) NSTimeInterval lockPreventDeadline;
@property (nonatomic, assign) unsigned long long lockPreventDuration;
@property (nonatomic, strong) NSTimer *lockPreventMenuTimer;
@property (nonatomic, assign) NSUInteger lockPreventGeneration;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, copy) NSString *busyMessage;
@property (nonatomic, assign) EventHandlerRef hotKeyHandler;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *shortcuts;
@property (nonatomic, strong) NSWindow *settingsWindow;
@property (nonatomic, strong) WKWebView *settingsWebView;
@property (nonatomic, strong) NSURL *settingsURL;
@property (nonatomic, copy) NSString *mouseScrollStatus;
@property (nonatomic, strong) MouseScroll *mouseScroll;
@property (nonatomic, strong) NSTimer *mouseScrollTimer;
@property (nonatomic, strong) WiFiTrigger *wifiTrigger;
- (void)toggleAutoDimming:(id)sender;
- (void)handleHotKey:(UInt32)identifier;
@end

static OSStatus HandleAutoDimmingHotKey(EventHandlerCallRef nextHandler, EventRef event, void *context) {
    (void)nextHandler;
    EventHotKeyID hotKeyID;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hotKeyID), NULL, &hotKeyID) != noErr || hotKeyID.signature != 'MDim') return eventNotHandledErr;
    [(__bridge AppDelegate *)context handleHotKey:hotKeyID.id];
    return noErr;
}

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;

    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    LoadAppLanguage();
    self.controller = [[AgentController alloc] init];
    self.mouseScroll = [[MouseScroll alloc] init];
    self.wifiTrigger = [[WiFiTrigger alloc] init];
    __weak AppDelegate *weakSelf = self;
    self.wifiTrigger.onChange = ^{ [weakSelf updateSettingsPage]; };
    [self.wifiTrigger start];
    self.guard = [[SleepGuardController alloc] init];
    self.guard.shouldPause = ^BOOL { return [weakSelf isLockPreventActive]; };
    [SleepGuardController setSharedController:self.guard];

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    [self setStatusIcon];

    [self buildStatusMenu];
    [self updateMouseScrollPreference];
    [self initializeLaunchAtLogin];
    [self refreshMenuState];
    [self.guard startPolling];

    NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
    unsigned long long resumedSeconds = 0;
    if (arguments.count == 3 && [arguments[1] isEqualToString:@"--resume-lock-prevent"] &&
        ParseNonNegativeInteger(arguments[2], &resumedSeconds) && resumedSeconds > 0) {
        [self startLockPreventForDuration:resumedSeconds selectionKey:@"custom"
                          selectionTitle:LockPreventCustomTitle(resumedSeconds)];
    }

    UInt32 modifiers = controlKey | optionKey | cmdKey;
    NSArray *defaults = @[
        @{ @"keyCode": @(kVK_ANSI_D), @"modifiers": @(modifiers), @"label": @"⌃⌥⌘D" },
        @{ @"keyCode": @(kVK_LeftArrow), @"modifiers": @(modifiers), @"label": @"⌃⌥⌘←" },
        @{ @"keyCode": @(kVK_RightArrow), @"modifiers": @(modifiers), @"label": @"⌃⌥⌘→" },
        @{ @"keyCode": @(kVK_UpArrow), @"modifiers": @(modifiers), @"label": @"⌃⌥⌘↑" },
        @{ @"keyCode": @(kVK_DownArrow), @"modifiers": @(modifiers), @"label": @"⌃⌥⌘↓" },
        @{ @"keyCode": @(kVK_ANSI_N), @"modifiers": @(controlKey | cmdKey), @"label": @"⌃⌘N" }
    ];
    self.shortcuts = [NSMutableArray arrayWithArray:defaults];
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:@"GlobalShortcuts"];
    for (NSUInteger index = 0; index < MIN(saved.count, defaults.count); index++) {
        NSDictionary *shortcut = saved[index];
        if ([shortcut isKindOfClass:[NSDictionary class]] && [shortcut[@"keyCode"] isKindOfClass:[NSNumber class]] && [shortcut[@"modifiers"] isKindOfClass:[NSNumber class]] && [shortcut[@"label"] isKindOfClass:[NSString class]]) self.shortcuts[index] = shortcut;
    }

    EventTypeSpec eventType = { kEventClassKeyboard, kEventHotKeyPressed };
    OSStatus result = InstallEventHandler(GetApplicationEventTarget(), HandleAutoDimmingHotKey, 1, &eventType, (__bridge void *)self, &_hotKeyHandler);
    if (result == noErr) {
        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(frontmostApplicationChanged:)
            name:NSWorkspaceDidActivateApplicationNotification object:nil];
        result = [self registerShortcuts];
    }
    if (result != noErr) {
        [self presentError:[NSError errorWithDomain:@"MacControl" code:result userInfo:@{NSLocalizedDescriptionKey: L(@"A shortcut could not be registered. It may already be in use.")}]];
    }
    self.autoDimmingItem.title = [NSString stringWithFormat:@"%@ (%@)", L(@"Enabled"), self.shortcuts[0][@"label"]];
}

- (void)buildStatusMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"MacControl"];
    menu.delegate = self;

    self.autoDimmingParent = [[NSMenuItem alloc] initWithTitle:L(@"Auto Dimming") action:nil keyEquivalent:@""];
    NSMenu *autoDimmingMenu = [[NSMenu alloc] initWithTitle:L(@"Auto Dimming")];
    autoDimmingMenu.delegate = self;
    autoDimmingMenu.autoenablesItems = NO;
    NSMenuItem *dimmingDescription = [[NSMenuItem alloc] initWithTitle:
        L(@"Dims the built-in screen when it mirrors an awake external display.") action:nil keyEquivalent:@""];
    dimmingDescription.enabled = NO;
    [autoDimmingMenu addItem:dimmingDescription];
    [autoDimmingMenu addItem:NSMenuItem.separatorItem];

    self.autoDimmingItem = [[NSMenuItem alloc] initWithTitle:L(@"Enabled") action:@selector(toggleAutoDimming:) keyEquivalent:@""];
    self.autoDimmingItem.target = self;
    [autoDimmingMenu addItem:self.autoDimmingItem];

    self.restoreItem = [[NSMenuItem alloc] initWithTitle:L(@"Restore Built-in Brightness") action:@selector(restoreBrightness:) keyEquivalent:@""];
    self.restoreItem.target = self;
    [autoDimmingMenu addItem:self.restoreItem];
    self.autoDimmingParent.submenu = autoDimmingMenu;
    [menu addItem:self.autoDimmingParent];

    self.lockPreventParent = [[NSMenuItem alloc] initWithTitle:L(@"Lock Prevent") action:nil keyEquivalent:@""];
    self.lockPreventParent.toolTip = L(@"Prevents idle locking for a limited time; manual locking and management policies still apply.");

    self.lockPreventMenu = [[NSMenu alloc] initWithTitle:L(@"Lock Prevent")];
    self.lockPreventMenu.delegate = self;
    self.lockPreventMenu.autoenablesItems = NO;

    self.lockPreventStatusItem = [[NSMenuItem alloc] initWithTitle:L(@"Not active") action:nil keyEquivalent:@""];
    self.lockPreventStatusItem.enabled = NO;
    [self.lockPreventMenu addItem:self.lockPreventStatusItem];
    [self.lockPreventMenu addItem:[NSMenuItem separatorItem]];

    NSArray<NSDictionary *> *presetDefinitions = @[
        @{ @"key": @"15-min", @"title": @"15 min", @"seconds": @(15ULL * 60ULL) },
        @{ @"key": @"60-min", @"title": @"60 min", @"seconds": @(60ULL * 60ULL) },
        @{ @"key": @"2-hours", @"title": @"2 hours", @"seconds": @(2ULL * 60ULL * 60ULL) },
        @{ @"key": @"6-hours", @"title": @"6 hours", @"seconds": @(6ULL * 60ULL * 60ULL) },
        @{ @"key": @"12-hours", @"title": @"12 hours", @"seconds": @(12ULL * 60ULL * 60ULL) },
        @{ @"key": @"24-hours", @"title": @"24 hours", @"seconds": @(24ULL * 60ULL * 60ULL) },
    ];

    NSMutableArray<NSMenuItem *> *durationItems = [NSMutableArray arrayWithCapacity:presetDefinitions.count + 1];
    for (NSDictionary *definition in presetDefinitions) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:L(definition[@"title"]) action:@selector(lockPreventPreset:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = definition;
        [durationItems addObject:item];
        [self.lockPreventMenu addItem:item];
    }

    [self.lockPreventMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *customItem = [[NSMenuItem alloc] initWithTitle:L(@"Custom…") action:@selector(customLockPrevent:) keyEquivalent:@""];
    customItem.target = self;
    customItem.representedObject = @{ @"key": @"custom" };
    [durationItems addObject:customItem];
    [self.lockPreventMenu addItem:customItem];

    [self.lockPreventMenu addItem:[NSMenuItem separatorItem]];

    self.lockPreventCancelItem = [[NSMenuItem alloc] initWithTitle:L(@"Cancel") action:@selector(cancelLockPrevent:) keyEquivalent:@""];
    self.lockPreventCancelItem.target = self;
    self.lockPreventCancelItem.enabled = NO;
    [self.lockPreventMenu addItem:self.lockPreventCancelItem];

    self.lockPreventDurationItems = [durationItems copy];
    self.lockPreventParent.submenu = self.lockPreventMenu;
    [menu addItem:self.lockPreventParent];

    self.guardParent = [[NSMenuItem alloc] initWithTitle:L(@"Sleep Guard") action:nil keyEquivalent:@""];
    NSMenu *guardMenu = [[NSMenu alloc] initWithTitle:L(@"Sleep Guard")];

    self.guardStatusItem = [[NSMenuItem alloc] initWithTitle:L(@"Sleep Guard") action:nil keyEquivalent:@""];
    self.guardStatusItem.enabled = NO;
    [guardMenu addItem:self.guardStatusItem];
    [guardMenu addItem:[NSMenuItem separatorItem]];

    self.clamshellRuleItem = [[NSMenuItem alloc] initWithTitle:L(@"Sleep When Lid Closed (Battery)") action:@selector(toggleClamshellRule:) keyEquivalent:@""];
    self.clamshellRuleItem.target = self;
    [guardMenu addItem:self.clamshellRuleItem];

    self.idleRuleItem = [[NSMenuItem alloc] initWithTitle:L(@"Sleep When Idle (Battery)") action:@selector(toggleIdleRule:) keyEquivalent:@""];
    self.idleRuleItem.target = self;
    [guardMenu addItem:self.idleRuleItem];

    NSMenuItem *delayItem = [[NSMenuItem alloc] initWithTitle:L(@"Idle Delay") action:nil keyEquivalent:@""];
    self.guardDelayMenu = [[NSMenu alloc] initWithTitle:L(@"Idle Delay")];
    for (NSNumber *minutes in SleepGuardIdleDelays()) {
        NSMenuItem *option = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ %@", minutes, L(@"Minutes")] action:@selector(setIdleDelay:) keyEquivalent:@""];
        option.target = self;
        option.tag = minutes.integerValue;
        [self.guardDelayMenu addItem:option];
    }
    delayItem.submenu = self.guardDelayMenu;
    [guardMenu addItem:delayItem];

    [guardMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *guardLogItem = [[NSMenuItem alloc] initWithTitle:L(@"Open Sleep Guard Log") action:@selector(openSleepGuardLog:) keyEquivalent:@""];
    guardLogItem.target = self;
    [guardMenu addItem:guardLogItem];

    self.guardParent.submenu = guardMenu;
    [menu addItem:self.guardParent];

    [menu addItem:[NSMenuItem separatorItem]];

    self.loginItem = [[NSMenuItem alloc] initWithTitle:L(@"Launch at Login") action:@selector(toggleLaunchAtLogin:) keyEquivalent:@""];
    self.loginItem.target = self;
    [menu addItem:self.loginItem];
    self.mouseScrollItem = [[NSMenuItem alloc] initWithTitle:L(@"Reverse External Mouse Scrolling") action:@selector(toggleMouseScroll:) keyEquivalent:@""];
    self.mouseScrollItem.target = self;
    [menu addItem:self.mouseScrollItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:L(@"Settings…") action:@selector(showSettings:) keyEquivalent:@""];
    settingsItem.target = self;
    [menu addItem:settingsItem];

    NSMenuItem *dockFixItem = [[NSMenuItem alloc] initWithTitle:L(@"Dock Fix…") action:@selector(confirmDockFix:) keyEquivalent:@""];
    dockFixItem.target = self;
    [menu addItem:dockFixItem];

    NSMenuItem *openLogItem = [[NSMenuItem alloc] initWithTitle:L(@"Open Agent Log") action:@selector(openLog:) keyEquivalent:@""];
    openLogItem.target = self;
    [menu addItem:openLogItem];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:L(@"Quit Menu App") action:@selector(quitApp:) keyEquivalent:@""];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (menu == self.statusItem.menu) {
        [self refreshMouseScroll];
    }
    [self refreshMenuState];
}

- (void)menuWillOpen:(NSMenu *)menu {
    if (menu != self.statusItem.menu || ![self isLockPreventActive]) {
        return;
    }
    [self refreshLockPreventMenuState];
    __weak AppDelegate *weakSelf = self;
    self.lockPreventMenuTimer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(__unused NSTimer *timer) {
        [weakSelf refreshLockPreventMenuState];
        [weakSelf refreshSleepGuardMenu];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.lockPreventMenuTimer forMode:NSEventTrackingRunLoopMode];
}

- (void)menuDidClose:(NSMenu *)menu {
    if (menu == self.statusItem.menu) {
        [self.lockPreventMenuTimer invalidate];
        self.lockPreventMenuTimer = nil;
    }
}

- (void)setStatusIcon {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"MacControlTray" withExtension:@"png"];
    NSImage *image = url != nil ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
    image.size = NSMakeSize(22.0, 22.0);
    image.accessibilityDescription = @"MacControl";
    image.template = NO;
    NSStatusBarButton *button = self.statusItem.button;
    button.image = image;
    button.title = image == nil ? @"MC" : @"";
}

- (void)refreshMenuState {
    [self refreshLockPreventMenuState];
    [self refreshSleepGuardMenu];
    [self refreshLaunchAtLoginItem];

    if (self.busy) {
        self.autoDimmingItem.enabled = NO;
        self.restoreItem.enabled = NO;
        self.statusItem.button.toolTip = L(self.busyMessage ?: @"MacControl is working");
        return;
    }

    BOOL installed = [self.controller isInstalled];
    BOOL enabled = installed && [self.controller isEnabled];
    self.autoDimmingParent.title = [NSString stringWithFormat:@"%@ (%@)", L(@"Auto Dimming"), enabled ? L(@"On") : L(@"Off")];
    self.autoDimmingParent.toolTip = installed ? nil : L(@"Agent not installed");

    if (!installed) {
        self.autoDimmingItem.enabled = NO;
        self.autoDimmingItem.state = NSControlStateValueOff;
        self.restoreItem.enabled = NO;
        self.statusItem.button.toolTip = L(@"Agent not installed");
        return;
    }

    self.autoDimmingItem.enabled = YES;
    self.autoDimmingItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.restoreItem.enabled = YES;
    self.statusItem.button.toolTip = @"MacControl";
}

- (BOOL)isLockPreventActive {
    return self.lockPreventTask != nil && self.lockPreventTask.isRunning;
}

- (void)refreshLockPreventMenuState {
    if (self.lockPreventStatusItem == nil) {
        return;
    }

    BOOL active = [self isLockPreventActive];
    if (active) {
        NSTimeInterval duration = self.lockPreventDeadline - NSProcessInfo.processInfo.systemUptime;
        unsigned long long seconds = (unsigned long long)ceil(fmax(0, duration));
        self.lockPreventParent.title = [NSString stringWithFormat:@"%@ (%02llu:%02llu:%02llu)", L(@"Lock Prevent"),
            seconds / 3600, (seconds / 60) % 60, seconds % 60];
    } else {
        self.lockPreventParent.title = L(@"Lock Prevent");
        [self.lockPreventMenuTimer invalidate];
        self.lockPreventMenuTimer = nil;
    }
    NSString *selection = [self.lockPreventSelectionKey isEqualToString:@"custom"]
        ? LockPreventCustomTitle(self.lockPreventDuration) : L(self.lockPreventSelectionTitle);
    self.lockPreventStatusItem.title = active ? (selection ?: L(@"Active")) : L(@"Not active");
    self.lockPreventCancelItem.enabled = active;

    for (NSMenuItem *item in self.lockPreventDurationItems) {
        NSString *key = [item.representedObject isKindOfClass:[NSDictionary class]] ? item.representedObject[@"key"] : nil;
        item.state = active && [key isEqualToString:self.lockPreventSelectionKey] ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)refreshSleepGuardMenu {
    if (self.guard == nil) {
        return;
    }

    self.guardStatusItem.title = [self.guard localizedStatus];
    self.guardParent.title = [self.guard isPaused]
        ? [NSString stringWithFormat:@"%@ (%@)", L(@"Sleep Guard"), L(@"Paused")]
        : [NSString stringWithFormat:@"%@ (%@ %@ | %@ %@)", L(@"Sleep Guard"),
        self.guard.clamshellRuleEnabled ? @"✓" : @"–", L(@"Lid Close"), self.guard.idleRuleEnabled ? @"✓" : @"–", L(@"Idle")];
    self.clamshellRuleItem.state = self.guard.clamshellRuleEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.idleRuleItem.state = self.guard.idleRuleEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSMenuItem *option in self.guardDelayMenu.itemArray) {
        option.state = option.tag == self.guard.idleMinutes ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)presentError:(NSError *)error {
    if (error == nil) {
        return;
    }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"MacControl";
    alert.informativeText = error.localizedDescription ?: L(@"Unknown error");
    [alert addButtonWithTitle:L(@"OK")];
    [alert runModal];
}

- (void)runAsyncActionWithBusyMessage:(NSString *)busyMessage block:(BOOL (^)(NSError **error))block {
    if (self.busy) {
        return;
    }

    self.busy = YES;
    self.busyMessage = busyMessage;
    [self refreshMenuState];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL success = block(&error);

        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.busyMessage = nil;
            [self refreshMenuState];
            if (!success) {
                [self presentError:error];
            }
        });
    });
}

- (void)enableAgent:(id)sender {
    (void)sender;
    [self runAsyncActionWithBusyMessage:@"MacControl is working" block:^BOOL(NSError **error) {
        return [self.controller enable:error];
    }];
}

- (void)toggleAutoDimming:(id)sender {
    (void)sender;
    if (self.busy) {
        return;
    }
    if ([self.controller isEnabled]) {
        [self disableAgent:nil];
    } else {
        [self enableAgent:nil];
    }
}

- (void)handleHotKey:(UInt32)identifier {
    NSError *error = nil;
    switch (identifier - 1) {
        case ShortcutToggleDimming:
            [self toggleAutoDimming:nil];
            return;
        case ShortcutMoveLeft:
        case ShortcutMoveRight: {
            if (NSScreen.screens.count < 2) {
                return;
            }
            WindowMoverDirection direction = identifier - 1 == ShortcutMoveLeft ? WindowMoverDirectionLeft : WindowMoverDirectionRight;
            __weak AppDelegate *weakSelf = self;
            [WindowMover moveFocusedWindowToAdjacentDisplay:direction error:&error onMoveFailed:^(NSError *moveError) {
                [weakSelf reportWindowShortcutError:moveError];
            }];
            break;
        }
        case ShortcutFillWindow:
            [WindowMover fillFocusedWindow:&error];
            break;
        case ShortcutRestoreWindow:
            [WindowMover restoreFocusedWindow:&error];
            break;
        case ShortcutFinderNewFile:
            [self createFileInFinder];
            return;
        default:
            return;
    }
    [self reportWindowShortcutError:error];
}

- (void)reportWindowShortcutError:(NSError *)error {
    if (error == nil || error.code == WindowMoverErrorNoAdjacentDisplay || error.code == WindowMoverErrorNoFocusedWindow) {
        return;
    }
    if (error.code == WindowMoverErrorAccessibilityPermissionRequired) {
        [self showAccessibilityHelp];
        return;
    }
    NSLog(@"Window shortcut: %@", error.localizedDescription);
}

- (void)createFileInFinder {
    NSRunningApplication *finder = FrontmostFinder();
    if (finder == nil || _creatingFinderFile || NSApp.modalWindow != nil) return;

    _creatingFinderFile = YES;
    pid_t pid = finder.processIdentifier;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *lookupError = nil;
        NSURL *directory = FinderInsertionDirectory(pid, &lookupError);
        dispatch_async(dispatch_get_main_queue(), ^{
            pid_t activePID = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
            if ((activePID == pid || activePID == getpid()) && !finder.terminated && NSApp.modalWindow == nil) {
                if (directory != nil) {
                    [self promptForNewFileInDirectory:directory];
                } else {
                    NSLog(@"Finder directory lookup failed (%@:%ld)", lookupError.domain, (long)lookupError.code);
                    NSString *message = lookupError.code == errAEEventNotPermitted
                        ? L(@"Allow MacControl to access Finder in System Settings → Privacy & Security → Automation.")
                        : L(@"Open a folder in Finder and try again.");
                    [NSApp activateIgnoringOtherApps:YES];
                    [self presentError:[NSError errorWithDomain:@"MacControl" code:lookupError.code
                        userInfo:@{NSLocalizedDescriptionKey: message}]];
                }
                if (NSApp.isActive) [finder activateWithOptions:0];
            }
            _creatingFinderFile = NO;
        });
    });
}

- (void)promptForNewFileInDirectory:(NSURL *)directory {
    NSSavePanel *panel = NSSavePanel.savePanel;
    panel.title = L(@"New File in Finder");
    panel.prompt = L(@"Create File");
    panel.directoryURL = directory;
    panel.nameFieldStringValue = @"untitled.txt";
    panel.canCreateDirectories = NO;
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] != NSModalResponseOK) return;
    NSURL *file = panel.URL;
    if (!file.isFileURL) return;

    NSError *error = nil;
    if (![[NSData data] writeToURL:file options:NSDataWritingWithoutOverwriting error:&error]) {
        [self presentError:error];
    }
}

- (OSStatus)updateFinderShortcut {
    EventHotKeyRef *hotKey = &_hotKeys[ShortcutFinderNewFile];
    BOOL shouldRegister = !_recordingShortcut && FrontmostFinder() != nil;
    if (!shouldRegister && *hotKey != NULL) {
        UnregisterEventHotKey(*hotKey);
        *hotKey = NULL;
    } else if (shouldRegister && *hotKey == NULL) {
        NSDictionary *shortcut = self.shortcuts[ShortcutFinderNewFile];
        EventHotKeyID identifier = { 'MDim', ShortcutFinderNewFile + 1 };
        return RegisterEventHotKey([shortcut[@"keyCode"] unsignedIntValue], [shortcut[@"modifiers"] unsignedIntValue],
                                   identifier, GetApplicationEventTarget(), 0, hotKey);
    }
    return noErr;
}

- (void)frontmostApplicationChanged:(NSNotification *)notification {
    (void)notification;
    OSStatus status = [self updateFinderShortcut];
    if (status != noErr) NSLog(@"Finder shortcut registration failed: %d", (int)status);
}

- (OSStatus)registerShortcuts {
    OSStatus result = noErr;
    for (NSUInteger index = 0; index < self.shortcuts.count; index++) {
        if (index == ShortcutFinderNewFile) continue;
        NSDictionary *shortcut = self.shortcuts[index];
        EventHotKeyID hotKeyID = { 'MDim', (UInt32)index + 1 };
        OSStatus status = RegisterEventHotKey([shortcut[@"keyCode"] unsignedIntValue], [shortcut[@"modifiers"] unsignedIntValue], hotKeyID, GetApplicationEventTarget(), 0, &_hotKeys[index]);
        if (status != noErr) result = status;
    }
    OSStatus finderResult = [self updateFinderShortcut];
    return result != noErr ? result : finderResult;
}

- (void)unregisterShortcuts {
    for (NSUInteger index = 0; index < ShortcutActionCount; index++) {
        if (_hotKeys[index] != NULL) {
            UnregisterEventHotKey(_hotKeys[index]);
            _hotKeys[index] = NULL;
        }
    }
}

- (void)showSettings:(id)sender {
    (void)sender;
    if (self.settingsWindow == nil) {
        self.settingsURL = [NSBundle.mainBundle URLForResource:@"index" withExtension:@"html" subdirectory:@"settings"];
        if (self.settingsURL == nil) {
            [self presentError:[NSError errorWithDomain:@"MacControl" code:5
                userInfo:@{NSLocalizedDescriptionKey: L(@"The settings page is missing from the app bundle.")}]];
            return;
        }
        WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
        configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
        [configuration.userContentController addScriptMessageHandlerWithReply:self contentWorld:WKContentWorld.pageWorld name:@"settings"];
        self.settingsWebView = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:configuration];
        self.settingsWebView.navigationDelegate = self;
        self.settingsWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 860, 600)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:NO];
        self.settingsWindow.title = @"MacControl";
        self.settingsWindow.contentMinSize = NSMakeSize(680, 470);
        self.settingsWindow.releasedWhenClosed = NO;
        self.settingsWindow.contentView = self.settingsWebView;
        [self.settingsWindow center];
        [self.settingsWebView loadFileURL:self.settingsURL allowingReadAccessToURL:self.settingsURL.URLByDeletingLastPathComponent];
    }
    [NSApp activateIgnoringOtherApps:YES];
    [self.settingsWindow makeKeyAndOrderFront:nil];
    [self updateSettingsPage];
}

- (NSDictionary *)settingsState {
    NSMutableArray *bindings = [NSMutableArray arrayWithCapacity:self.shortcuts.count];
    NSArray<NSString *> *names = ShortcutNames();
    for (NSUInteger index = 0; index < self.shortcuts.count; index++) {
        [bindings addObject:@{@"name": names[index], @"keys": self.shortcuts[index][@"label"]}];
    }
    return @{
        @"login": @(self.loginItem.state == NSControlStateValueOn),
        @"loginAvailable": @(self.loginItem.enabled),
        @"loginNote": self.loginItem.toolTip ?: @"",
        @"mouse": @(self.mouseScrollItem.state == NSControlStateValueOn),
        @"mouseNote": self.mouseScrollStatus ?: @"",
        @"sleepGuard": @{
            @"lid": @(self.guard.clamshellRuleEnabled),
            @"idle": @(self.guard.idleRuleEnabled),
            @"minutes": @(self.guard.idleMinutes),
            @"delays": SleepGuardIdleDelays(),
            @"paused": @([self.guard isPaused]),
        },
        @"accessibility": @(AXIsProcessTrusted()),
        @"language": AppLanguage(),
        @"languagePreference": AppLanguagePreference(),
        @"languages": AppLanguages(),
        @"strings": AppTranslations(),
        @"shortcuts": bindings,
        @"wifi": [self.wifiTrigger settingsState],
        @"version": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"Unknown",
        @"commit": [NSBundle.mainBundle objectForInfoDictionaryKey:@"MacDisplayCommit"] ?: @"Unknown",
    };
}

- (void)updateSettingsPage {
    if (self.settingsWindow.isVisible && !self.settingsWebView.isLoading) {
        [self.settingsWebView callAsyncJavaScript:@"window.applySettings(state)"
            arguments:@{@"state": [self settingsState]} inFrame:nil inContentWorld:WKContentWorld.pageWorld
            completionHandler:nil];
    }
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigation
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    BOOL allowed = webView == self.settingsWebView && navigation.targetFrame.isMainFrame &&
        [navigation.request.URL isEqual:self.settingsURL];
    decisionHandler(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:(void (^)(id, NSString *))reply {
    (void)controller;
    if (message.webView != self.settingsWebView || !message.frameInfo.isMainFrame ||
        ![message.frameInfo.request.URL isEqual:self.settingsURL] ||
        ![message.body isKindOfClass:NSDictionary.class]) {
        reply(nil, L(@"Invalid settings request."));
        return;
    }
    NSDictionary *body = message.body;
    NSString *action = body[@"action"];
    if (![action isKindOfClass:NSString.class]) {
        reply(nil, L(@"Invalid settings request."));
        return;
    }
    if ([action isEqualToString:@"state"]) {
        reply([self settingsState], nil);
        return;
    }
    if ([action isEqualToString:@"toggleLogin"]) {
        [self toggleLaunchAtLogin:nil];
    } else if ([action isEqualToString:@"toggleMouse"]) {
        [self toggleMouseScroll:nil];
    } else if ([action isEqualToString:@"toggleClamshellRule"]) {
        [self toggleClamshellRule:nil];
    } else if ([action isEqualToString:@"toggleIdleRule"]) {
        [self toggleIdleRule:nil];
    } else if ([action isEqualToString:@"setIdleDelay"]) {
        NSNumber *minutes = body[@"minutes"];
        if (![minutes isKindOfClass:NSNumber.class] || ![self setSleepGuardIdleMinutes:minutes.doubleValue]) {
            reply(nil, L(@"Enter a positive whole number of minutes."));
            return;
        }
    } else if ([action isEqualToString:@"recordShortcut"] && [body[@"index"] isKindOfClass:NSNumber.class]) {
        [self recordShortcutAtIndex:[body[@"index"] integerValue]];
    } else if ([action isEqualToString:@"openAccessibility"]) {
        [self openAccessibilitySettings:nil];
    } else if ([action isEqualToString:@"revealApp"]) {
        [self revealAccessibilityApp:nil];
    } else if ([action isEqualToString:@"openProject"]) {
        [self openProjectPage:nil];
    } else if ([action isEqualToString:@"locationAccess"]) {
        [self.wifiTrigger openLocationAccess];
    } else if ([action isEqualToString:@"setLanguage"] && [body[@"language"] isKindOfClass:NSString.class]) {
        if (!SetAppLanguagePreference(body[@"language"])) {
            reply(nil, L(@"Invalid settings request."));
            return;
        }
        [self refreshLocalizedMenus];
    } else if ([action isEqualToString:@"saveWiFiRule"] && [body[@"rule"] isKindOfClass:NSDictionary.class]) {
        if (![self.wifiTrigger saveRule:body[@"rule"]]) {
            reply(nil, L(@"Check the Wi-Fi name and action, then try saving again."));
            return;
        }
    } else if ([action isEqualToString:@"removeWiFiRule"] && [body[@"id"] isKindOfClass:NSString.class]) {
        [self.wifiTrigger removeRule:body[@"id"]];
    } else {
        reply(nil, L(@"Invalid settings request."));
        return;
    }
    reply([self settingsState], nil);
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    NSString *previousLanguage = AppLanguage();
    LoadAppLanguage();
    if (![previousLanguage isEqualToString:AppLanguage()]) [self refreshLocalizedMenus];
    [self refreshLaunchAtLoginItem];
    [self refreshMouseScroll];
    [self.wifiTrigger refresh];
    [self updateSettingsPage];
}

- (void)refreshLocalizedMenus {
    [self.lockPreventMenuTimer invalidate];
    self.lockPreventMenuTimer = nil;
    [self buildStatusMenu];
    [self refreshMouseScroll];
    [self refreshMenuState];
    if (self.shortcuts.count > 0) {
        self.autoDimmingItem.title = [NSString stringWithFormat:@"%@ (%@)", L(@"Enabled"), self.shortcuts[0][@"label"]];
    }
}

- (void)toggleMouseScroll:(id)sender {
    (void)sender;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:![defaults boolForKey:kReverseMouseScrollKey] forKey:kReverseMouseScrollKey];
    [self updateMouseScrollPreference];
}

- (void)updateMouseScrollPreference {
    BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:kReverseMouseScrollKey];
    if (enabled && self.mouseScrollTimer == nil) {
        __weak AppDelegate *weakSelf = self;
        self.mouseScrollTimer = [NSTimer timerWithTimeInterval:2 repeats:YES block:^(__unused NSTimer *timer) {
            [weakSelf refreshMouseScroll];
        }];
        [NSRunLoop.mainRunLoop addTimer:self.mouseScrollTimer forMode:NSRunLoopCommonModes];
    } else if (!enabled) {
        [self.mouseScrollTimer invalidate];
        self.mouseScrollTimer = nil;
    }
    [self refreshMouseScroll];
}

- (void)refreshMouseScroll {
    BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:kReverseMouseScrollKey];
    NSString *reason = nil;
    if (enabled) {
        if ([NSRunningApplication runningApplicationsWithBundleIdentifier:kLinearMouseBundleID].count > 0) {
            reason = @"Paused while LinearMouse is running.";
        } else if (!AXIsProcessTrusted()) {
            reason = @"Allow Accessibility access to reverse mouse scrolling.";
        } else {
            reason = [self.mouseScroll start];
        }
    }
    if (!enabled || reason != nil) {
        [self.mouseScroll stop];
    }
    [self.mouseScroll reportDiagnosticsEnabled:enabled reason:reason];
    self.mouseScrollItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.mouseScrollItem.title = reason ? [NSString stringWithFormat:@"%@ (%@)", L(@"Reverse External Mouse Scrolling"), L(@"Paused")] : L(@"Reverse External Mouse Scrolling");
    self.mouseScrollItem.toolTip = L(reason);
    NSString *status = L(reason ?: (enabled ? @"Active for external mice." : @"Applies to external mice."));
    if (![status isEqualToString:self.mouseScrollStatus]) {
        self.mouseScrollStatus = status;
        [self updateSettingsPage];
    }
}

- (void)showAccessibilityHelp {
    if (NSApp.modalWindow != nil) {
        return;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = L(@"Allow MacControl to move windows");
    alert.informativeText = [NSString stringWithFormat:L(@"In Accessibility settings, use + to add and enable MacControl.\n\n%@"), [NSBundle.mainBundle.bundlePath stringByAbbreviatingWithTildeInPath]];
    [alert addButtonWithTitle:L(@"Open Accessibility Settings")];
    [alert addButtonWithTitle:L(@"Show App in Finder")];
    [alert addButtonWithTitle:L(@"Cancel")].keyEquivalent = @"\033";
    [NSApp activateIgnoringOtherApps:YES];
    NSModalResponse response = [alert runModal];
    if (response == NSAlertFirstButtonReturn) {
        [self openAccessibilitySettings:nil];
    } else if (response == NSAlertSecondButtonReturn) {
        [self revealAccessibilityApp:nil];
    }
}

- (void)revealAccessibilityApp:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[NSBundle.mainBundle.bundleURL]];
}

- (void)openAccessibilitySettings:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

- (void)openProjectPage:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/felix021/mac-control"]];
}

- (void)recordShortcutAtIndex:(NSInteger)index {
    NSArray *names = ShortcutNames();
    if (index < 0 || index >= names.count) return;

    NSAlert *recording = [[NSAlert alloc] init];
    recording.messageText = names[index];
    recording.informativeText = L(@"Press the new shortcut, then click Save.");
    [recording addButtonWithTitle:L(@"Save")];
    [recording addButtonWithTitle:L(@"Cancel")].keyEquivalent = @"\033";
    ShortcutRecorder *recorder = [[ShortcutRecorder alloc] initWithFrame:NSMakeRect(0, 0, 380, 32)];
    recording.accessoryView = recorder;
    [recording.window makeFirstResponder:recorder];
    _recordingShortcut = YES;
    [self unregisterShortcuts];
    NSModalResponse recordingResponse = [recording runModal];
    _recordingShortcut = NO;
    OSStatus restoreStatus = [self registerShortcuts];
    if (restoreStatus != noErr) {
        [self presentError:[NSError errorWithDomain:@"MacControl" code:restoreStatus userInfo:@{NSLocalizedDescriptionKey: L(@"A shortcut could not be registered. It may already be in use.")}]];
    }
    if (recordingResponse != NSAlertFirstButtonReturn || recorder.shortcut == nil) return;

    NSDictionary *shortcut = recorder.shortcut;
    for (NSUInteger other = 0; other < self.shortcuts.count; other++) {
        if (other != index && [self.shortcuts[other][@"keyCode"] isEqual:shortcut[@"keyCode"]] && [self.shortcuts[other][@"modifiers"] isEqual:shortcut[@"modifiers"]]) {
            [self presentError:[NSError errorWithDomain:@"MacControl" code:1 userInfo:@{NSLocalizedDescriptionKey: L(@"This shortcut is already assigned to another action.")}]];
            return;
        }
    }
    EventHotKeyRef oldHotKey = _hotKeys[index];
    if (oldHotKey != NULL && [self.shortcuts[index][@"keyCode"] isEqual:shortcut[@"keyCode"]] && [self.shortcuts[index][@"modifiers"] isEqual:shortcut[@"modifiers"]]) return;
    EventHotKeyRef newHotKey = NULL;
    EventHotKeyID hotKeyID = { 'MDim', (UInt32)index + 1 };
    OSStatus status = RegisterEventHotKey([shortcut[@"keyCode"] unsignedIntValue], [shortcut[@"modifiers"] unsignedIntValue], hotKeyID, GetApplicationEventTarget(), 0, &newHotKey);
    if (status != noErr) {
        [self presentError:[NSError errorWithDomain:@"MacControl" code:status userInfo:@{NSLocalizedDescriptionKey: L(@"A shortcut could not be registered. It may already be in use.")}]];
        return;
    }
    if (oldHotKey != NULL) UnregisterEventHotKey(oldHotKey);
    if (index == ShortcutFinderNewFile) {
        UnregisterEventHotKey(newHotKey);
        _hotKeys[index] = NULL;
    } else {
        _hotKeys[index] = newHotKey;
    }
    self.shortcuts[index] = shortcut;
    if (index == ShortcutFinderNewFile) [self frontmostApplicationChanged:nil];
    [[NSUserDefaults standardUserDefaults] setObject:self.shortcuts forKey:@"GlobalShortcuts"];
    self.autoDimmingItem.title = [NSString stringWithFormat:@"%@ (%@)", L(@"Enabled"), self.shortcuts[0][@"label"]];
    [self updateSettingsPage];
}

- (void)disableAgent:(id)sender {
    (void)sender;
    [self runAsyncActionWithBusyMessage:@"MacControl is working" block:^BOOL(NSError **error) {
        return [self.controller disable:error];
    }];
}

- (void)restoreBrightness:(id)sender {
    (void)sender;
    [self runAsyncActionWithBusyMessage:@"MacControl is working" block:^BOOL(NSError **error) {
        return [self.controller restoreBrightness:error];
    }];
}

- (void)toggleClamshellRule:(id)sender {
    (void)sender;
    self.guard.clamshellRuleEnabled = !self.guard.clamshellRuleEnabled;
    [self saveSleepGuardSettings];
}

- (void)toggleIdleRule:(id)sender {
    (void)sender;
    self.guard.idleRuleEnabled = !self.guard.idleRuleEnabled;
    [self saveSleepGuardSettings];
}

- (void)setIdleDelay:(NSMenuItem *)sender {
    [self setSleepGuardIdleMinutes:sender.tag];
}

- (BOOL)setSleepGuardIdleMinutes:(double)minutes {
    if (!(minutes >= 1 && minutes <= INT_MAX && trunc(minutes) == minutes)) return NO;
    self.guard.idleMinutes = (NSInteger)minutes;
    [self saveSleepGuardSettings];
    return YES;
}

- (void)saveSleepGuardSettings {
    [self.guard saveSettings];
    [self refreshSleepGuardMenu];
    [self updateSettingsPage];
}

- (void)openSleepGuardLog:(id)sender {
    (void)sender;
    [self.guard openLog];
}

- (void)refreshLaunchAtLoginItem {
    if (@available(macOS 13.0, *)) {
        SMAppServiceStatus status = SMAppService.mainAppService.status;
        BOOL needsApproval = status == SMAppServiceStatusRequiresApproval;
        self.loginItem.enabled = YES;
        self.loginItem.state = status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        self.loginItem.title = needsApproval ? [NSString stringWithFormat:@"%@ (%@)", L(@"Launch at Login"), L(@"Approval Required")] : L(@"Launch at Login");
        self.loginItem.toolTip = needsApproval ? L(@"Approve this app in System Settings → General → Login Items.") : nil;
    } else {
        self.loginItem.enabled = NO;
        self.loginItem.state = NSControlStateValueOff;
        self.loginItem.toolTip = L(@"Launch at Login requires macOS 13 or later.");
    }
}

- (void)initializeLaunchAtLogin {
    if (@available(macOS 13.0, *)) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        if ([defaults objectForKey:@"LaunchAtLoginInitialized"] != nil) return;
        NSDictionary *existing = [defaults persistentDomainForName:NSBundle.mainBundle.bundleIdentifier];
        BOOL hasExistingSettings = existing[@"SleepGuardClamshellEnabled"] != nil || existing[@"SleepGuardIdleEnabled"] != nil || existing[@"SleepGuardIdleMinutes"] != nil || existing[@"GlobalShortcuts"] != nil;
        [defaults setBool:YES forKey:@"LaunchAtLoginInitialized"];
        if (!hasExistingSettings && SMAppService.mainAppService.status == SMAppServiceStatusNotRegistered) {
            NSError *error = nil;
            if (![SMAppService.mainAppService registerAndReturnError:&error]) [self presentError:error];
        }
    }
}

- (void)toggleLaunchAtLogin:(id)sender {
    (void)sender;
    if (@available(macOS 13.0, *)) {
        NSError *error = nil;
        BOOL success;
        if (SMAppService.mainAppService.status == SMAppServiceStatusEnabled || SMAppService.mainAppService.status == SMAppServiceStatusRequiresApproval) {
            success = [SMAppService.mainAppService unregisterAndReturnError:&error];
        } else {
            success = [SMAppService.mainAppService registerAndReturnError:&error];
        }
        if (!success) {
            [self presentError:error];
        }
        [self refreshLaunchAtLoginItem];
        [self updateSettingsPage];
    }
}

- (void)confirmDockFix:(id)sender {
    (void)sender;
    if (NSApp.modalWindow != nil) return;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = L(@"Restart the Dock?");
    alert.informativeText = L(@"Restarting the Dock reloads your desktop Spaces and may restore a black display. The Dock will disappear briefly.");
    [alert addButtonWithTitle:L(@"Restart Dock")];
    [alert addButtonWithTitle:L(@"Cancel")].keyEquivalent = @"\033";
    [NSApp activateIgnoringOtherApps:YES];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    for (NSRunningApplication *dock in [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"]) {
        if (dock.terminated || dock.processIdentifier <= 0 ||
            ![dock.bundleURL.path isEqualToString:@"/System/Library/CoreServices/Dock.app"]) {
            continue;
        }
        if (kill(dock.processIdentifier, SIGTERM) != 0) {
            int errorCode = errno;
            [self presentError:[NSError errorWithDomain:NSPOSIXErrorDomain code:errorCode userInfo:nil]];
        }
        return;
    }
    [self presentError:[NSError errorWithDomain:@"MacControl" code:6
        userInfo:@{NSLocalizedDescriptionKey: L(@"The system Dock is currently unavailable.")}]];
}

- (void)presentLockPreventValidationError:(NSString *)message {
    NSError *error = [NSError errorWithDomain:@"MacControl" code:4 userInfo:@{
        NSLocalizedDescriptionKey: L(message ?: @"Enter a valid duration.")
    }];
    [self presentError:error];
}

- (BOOL)promptForCustomLockPreventDuration:(unsigned long long *)durationSeconds
                                    title:(NSString **)selectionTitle {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = L(@"Custom Lock Prevent duration");
    alert.informativeText = L(@"Enter hours, minutes, and seconds.");
    [alert addButtonWithTitle:L(@"Start")];
    [alert addButtonWithTitle:L(@"Cancel")].keyEquivalent = @"\033";

    NSView *accessoryView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 0, 32)];
    NSTextField *hoursLabel = [NSTextField labelWithString:L(@"Hours")];
    NSTextField *minutesLabel = [NSTextField labelWithString:L(@"Minutes")];
    NSTextField *secondsLabel = [NSTextField labelWithString:L(@"Seconds")];
    NSMutableArray<NSTextField *> *durationFields = [NSMutableArray array];
    CGFloat x = 0;
    for (NSTextField *label in @[hoursLabel, minutesLabel, secondsLabel]) {
        NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(x, 3, 54, 24)];
        field.stringValue = @"0";
        field.alignment = NSTextAlignmentRight;
        field.placeholderString = @"0";
        field.accessibilityLabel = label.stringValue;
        if (durationFields.lastObject != nil) durationFields.lastObject.nextKeyView = field;
        [durationFields addObject:field];
        [accessoryView addSubview:field];
        [label sizeToFit];
        [label setFrameOrigin:NSMakePoint(NSMaxX(field.frame) + 5, floor((32 - NSHeight(label.frame)) / 2))];
        [accessoryView addSubview:label];
        x = NSMaxX(label.frame) + 14;
    }
    [accessoryView setFrameSize:NSMakeSize(x - 14, 32)];
    alert.accessoryView = accessoryView;
    NSTextField *hoursField = durationFields[0];
    NSTextField *minutesField = durationFields[1];
    NSTextField *secondsField = durationFields[2];
    alert.window.initialFirstResponder = hoursField;

    while (YES) {
        NSModalResponse response = [alert runModal];
        if (response != NSAlertFirstButtonReturn) {
            return NO;
        }

        unsigned long long hours = 0;
        unsigned long long minutes = 0;
        unsigned long long seconds = 0;
        NSString *validationMessage = nil;

        if (!ParseNonNegativeInteger(hoursField.stringValue, &hours)) {
            validationMessage = @"Enter whole numbers of 0 or greater.";
        } else if (!ParseNonNegativeInteger(minutesField.stringValue, &minutes)) {
            validationMessage = @"Enter whole numbers of 0 or greater.";
        } else if (!ParseNonNegativeInteger(secondsField.stringValue, &seconds)) {
            validationMessage = @"Enter whole numbers of 0 or greater.";
        } else if (minutes > 59ULL) {
            validationMessage = @"Minutes and seconds must be between 0 and 59.";
        } else if (seconds > 59ULL) {
            validationMessage = @"Minutes and seconds must be between 0 and 59.";
        } else if (hours > kMaximumLockPreventDurationSeconds / 3600ULL) {
            validationMessage = @"The duration is too long.";
        } else {
            unsigned long long totalSeconds = hours * 3600ULL;
            if (minutes > (kMaximumLockPreventDurationSeconds - totalSeconds) / 60ULL) {
                validationMessage = @"The duration is too long.";
            } else {
                totalSeconds += minutes * 60ULL;
                if (seconds > kMaximumLockPreventDurationSeconds - totalSeconds) {
                    validationMessage = @"The duration is too long.";
                } else {
                    totalSeconds += seconds;
                    if (totalSeconds == 0) {
                        validationMessage = @"The duration must be greater than zero.";
                    } else {
                        if (durationSeconds != NULL) {
                            *durationSeconds = totalSeconds;
                        }
                        if (selectionTitle != NULL) {
                            *selectionTitle = LockPreventCustomTitle(totalSeconds);
                        }
                        return YES;
                    }
                }
            }
        }

        [self presentLockPreventValidationError:validationMessage];
    }
}

- (void)clearLockPreventState {
    self.lockPreventTask = nil;
    self.lockPreventSelectionKey = nil;
    self.lockPreventSelectionTitle = nil;
    self.lockPreventDeadline = 0;
    self.lockPreventDuration = 0;
}

- (void)refreshLockPreventUI {
    [self refreshMenuState];
    [self updateSettingsPage];
}

- (void)stopLockPrevent {
    NSTask *task = self.lockPreventTask;
    self.lockPreventGeneration += 1;
    [self clearLockPreventState];

    if (task != nil && task.isRunning) {
        [task terminate];
    }

    [self refreshLockPreventUI];
}

- (void)startLockPreventForDuration:(unsigned long long)durationSeconds
                      selectionKey:(NSString *)selectionKey
                   selectionTitle:(NSString *)selectionTitle {
    if (durationSeconds == 0 || durationSeconds > kMaximumLockPreventDurationSeconds) {
        [self presentLockPreventValidationError:@"Enter a valid duration."];
        return;
    }

    NSString *caffeinatePath = @"/usr/bin/caffeinate";
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:caffeinatePath]) {
        [self presentLockPreventValidationError:@"The caffeinate utility is unavailable."];
        return;
    }

    [self stopLockPrevent];

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = caffeinatePath;
    task.arguments = @[
        @"-u",
        @"-i",
        @"-d",
        @"-t",
        [NSString stringWithFormat:@"%llu", durationSeconds]
    ];

    NSUInteger generation = ++self.lockPreventGeneration;
    self.lockPreventTask = task;
    self.lockPreventSelectionKey = selectionKey;
    self.lockPreventSelectionTitle = selectionTitle;
    self.lockPreventDeadline = NSProcessInfo.processInfo.systemUptime + (NSTimeInterval)durationSeconds;
    self.lockPreventDuration = durationSeconds;

    __weak AppDelegate *weakSelf = self;
    task.terminationHandler = ^(NSTask *terminatedTask) {
        int terminationStatus = terminatedTask.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            AppDelegate *strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf.lockPreventGeneration != generation || strongSelf.lockPreventTask != terminatedTask) {
                return;
            }

            [strongSelf clearLockPreventState];
            [strongSelf refreshLockPreventUI];

            if (terminationStatus != 0) {
                NSString *message = [NSString stringWithFormat:@"%@ (%d)", L(@"Lock Prevent stopped unexpectedly."), terminationStatus];
                [strongSelf presentLockPreventValidationError:message];
            }
        });
    };

    @try {
        [task launch];
    } @catch (NSException *exception) {
        if (self.lockPreventGeneration == generation && self.lockPreventTask == task) {
            self.lockPreventGeneration += 1;
            [self clearLockPreventState];
        }
        [self refreshLockPreventUI];
        NSString *message = exception.reason.length > 0 ? exception.reason : @"Failed to start caffeinate.";
        [self presentLockPreventValidationError:[NSString stringWithFormat:@"%@ %@", L(@"Could not start Lock Prevent."), message]];
        return;
    }

    self.guard.pendingClamshellSince = nil;
    [self refreshLockPreventUI];
}

- (void)lockPreventPreset:(NSMenuItem *)sender {
    NSDictionary *definition = [sender.representedObject isKindOfClass:[NSDictionary class]] ? sender.representedObject : nil;
    NSNumber *secondsValue = definition[@"seconds"];
    NSString *selectionKey = definition[@"key"];
    NSString *selectionTitle = definition[@"title"];
    if (![secondsValue isKindOfClass:[NSNumber class]] || ![selectionKey isKindOfClass:[NSString class]] || ![selectionTitle isKindOfClass:[NSString class]]) {
        [self presentLockPreventValidationError:@"Enter a valid duration."];
        return;
    }

    if ([self isLockPreventActive] && [self.lockPreventSelectionKey isEqualToString:selectionKey]) {
        [self stopLockPrevent];
        return;
    }

    [self startLockPreventForDuration:secondsValue.unsignedLongLongValue
                        selectionKey:selectionKey
                     selectionTitle:selectionTitle];
}

- (void)customLockPrevent:(id)sender {
    (void)sender;
    if ([self isLockPreventActive] && [self.lockPreventSelectionKey isEqualToString:@"custom"]) {
        [self stopLockPrevent];
        return;
    }

    unsigned long long durationSeconds = 0;
    NSString *selectionTitle = nil;
    if (![self promptForCustomLockPreventDuration:&durationSeconds title:&selectionTitle]) {
        return;
    }

    [self startLockPreventForDuration:durationSeconds selectionKey:@"custom" selectionTitle:selectionTitle];
}

- (void)cancelLockPrevent:(id)sender {
    (void)sender;
    [self stopLockPrevent];
}

- (void)openLog:(id)sender {
    (void)sender;
    [self.controller openLog];
}

- (void)quitApp:(id)sender {
    (void)sender;
    [self stopLockPrevent];
    [NSApp terminate:nil];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    [self.mouseScrollTimer invalidate];
    [self.mouseScroll stop];
    [self.wifiTrigger stop];
    [self.settingsWebView.configuration.userContentController removeScriptMessageHandlerForName:@"settings"];
    [self unregisterShortcuts];
    if (self.hotKeyHandler != NULL) RemoveEventHandler(self.hotKeyHandler);
    [self stopLockPrevent];
}
@end

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;

    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
