#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <limits.h>
#import <math.h>
#import <ServiceManagement/ServiceManagement.h>
#import <unistd.h>
#import "MouseScroll.h"
#import "WindowMover.h"

static NSString * const kSleepGuardClamshellEnabledKey = @"SleepGuardClamshellEnabled";
static NSString * const kSleepGuardIdleEnabledKey = @"SleepGuardIdleEnabled";
static NSString * const kSleepGuardIdleMinutesKey = @"SleepGuardIdleMinutes";
static NSString * const kReverseMouseScrollKey = @"ReverseExternalMouseScroll";
static NSString * const kLinearMouseBundleID = @"com.lujjjh.LinearMouse";

@interface SleepGuardController : NSObject
@property (nonatomic, assign) BOOL clamshellRuleEnabled;
@property (nonatomic, assign) BOOL idleRuleEnabled;
@property (nonatomic, assign) NSInteger idleMinutes;
@property (nonatomic, copy, readonly) NSString *logPath;
@property (nonatomic, copy, readonly) NSString *lastStatusText;
@property (nonatomic, strong) NSDate *pendingClamshellSince;
@property (nonatomic, assign) NSTimeInterval lastSleepAttempt;
+ (instancetype)sharedController;
+ (void)setSharedController:(SleepGuardController *)controller;
- (void)startPolling;
- (void)openLog;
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
    _lastStatusText = [NSString stringWithFormat:@"lid=%@ battery=%@ idle=%.0fs",
        lid ? @"closed" : @"open",
        battery ? @"on" : @"off",
        idle];

    if (!battery) {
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
            *error = [NSError errorWithDomain:@"MacDisplayControl" code:1 userInfo:@{
                NSLocalizedDescriptionKey: exception.reason ?: @"Failed to launch helper task"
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
            *error = [NSError errorWithDomain:@"MacDisplayControl" code:task.terminationStatus userInfo:@{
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
            *error = [NSError errorWithDomain:@"MacDisplayControl" code:2 userInfo:@{
                NSLocalizedDescriptionKey: @"mac-display is not installed yet. Run install.sh first."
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
            *error = [NSError errorWithDomain:@"MacDisplayControl" code:2 userInfo:@{
                NSLocalizedDescriptionKey: @"mac-display is not installed yet. Run install.sh first."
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
            *error = [NSError errorWithDomain:@"MacDisplayControl" code:3 userInfo:@{
                NSLocalizedDescriptionKey: @"Installed agent binary is missing."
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
    return [NSString stringWithFormat:@"Custom (%llu:%02llu:%02llu)", hours, minutes, seconds];
}

@interface ShortcutRecorder : NSView
@property (nonatomic, strong) NSTextField *label;
@property (nonatomic, copy) NSDictionary *shortcut;
@end

@implementation ShortcutRecorder
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _label = [NSTextField labelWithString:@"Press a shortcut with Control, Option or Command"];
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
        self.label.stringValue = @"Include Control, Option or Command.";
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
    ShortcutActionCount,
};

static NSArray<NSString *> *ShortcutNames(void) {
    return @[@"Toggle Auto Dimming", @"Move Window Left", @"Move Window Right", @"Fill Window", @"Restore Window"];
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate> {
    EventHotKeyRef _hotKeys[ShortcutActionCount];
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
@property (nonatomic, strong) NSTimer *lockPreventMenuTimer;
@property (nonatomic, assign) NSUInteger lockPreventGeneration;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, copy) NSString *busyMessage;
@property (nonatomic, assign) EventHandlerRef hotKeyHandler;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *shortcuts;
@property (nonatomic, strong) NSWindow *settingsWindow;
@property (nonatomic, strong) NSView *settingsContent;
@property (nonatomic, strong) NSTextField *accessibilityStatus;
@property (nonatomic, strong) NSTextField *mouseScrollStatus;
@property (nonatomic, strong) MouseScroll *mouseScroll;
@property (nonatomic, strong) NSTimer *mouseScrollTimer;
@property (nonatomic, assign) NSInteger settingsPage;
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
    self.controller = [[AgentController alloc] init];
    self.mouseScroll = [[MouseScroll alloc] init];
    [self updateMouseScrollPreference];
    self.guard = [[SleepGuardController alloc] init];
    [SleepGuardController setSharedController:self.guard];

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    [self updateStatusIconForState:@"initial"];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Mac Display"];
    menu.delegate = self;

    self.autoDimmingParent = [[NSMenuItem alloc] initWithTitle:@"Auto Dimming (Off)" action:nil keyEquivalent:@""];
    NSMenu *autoDimmingMenu = [[NSMenu alloc] initWithTitle:@"Auto Dimming"];
    autoDimmingMenu.delegate = self;
    autoDimmingMenu.autoenablesItems = NO;
    self.autoDimmingItem = [[NSMenuItem alloc] initWithTitle:@"Enabled" action:@selector(toggleAutoDimming:) keyEquivalent:@""];
    self.autoDimmingItem.target = self;
    [autoDimmingMenu addItem:self.autoDimmingItem];

    self.restoreItem = [[NSMenuItem alloc] initWithTitle:@"Restore Built-in Brightness" action:@selector(restoreBrightness:) keyEquivalent:@""];
    self.restoreItem.target = self;
    [autoDimmingMenu addItem:self.restoreItem];
    self.autoDimmingParent.submenu = autoDimmingMenu;
    [menu addItem:self.autoDimmingParent];

    self.lockPreventParent = [[NSMenuItem alloc] initWithTitle:@"Lock Prevent" action:nil keyEquivalent:@""];
    self.lockPreventParent.toolTip = @"Prevents idle locking for a limited time; manual locking and management policies still apply.";

    self.lockPreventMenu = [[NSMenu alloc] initWithTitle:@"Lock Prevent"];
    self.lockPreventMenu.delegate = self;
    self.lockPreventMenu.autoenablesItems = NO;

    self.lockPreventStatusItem = [[NSMenuItem alloc] initWithTitle:@"Not active" action:nil keyEquivalent:@""];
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
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:definition[@"title"] action:@selector(lockPreventPreset:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = definition;
        [durationItems addObject:item];
        [self.lockPreventMenu addItem:item];
    }

    [self.lockPreventMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *customItem = [[NSMenuItem alloc] initWithTitle:@"Custom..." action:@selector(customLockPrevent:) keyEquivalent:@""];
    customItem.target = self;
    customItem.representedObject = @{ @"key": @"custom" };
    [durationItems addObject:customItem];
    [self.lockPreventMenu addItem:customItem];

    [self.lockPreventMenu addItem:[NSMenuItem separatorItem]];

    self.lockPreventCancelItem = [[NSMenuItem alloc] initWithTitle:@"Cancel" action:@selector(cancelLockPrevent:) keyEquivalent:@""];
    self.lockPreventCancelItem.target = self;
    self.lockPreventCancelItem.enabled = NO;
    [self.lockPreventMenu addItem:self.lockPreventCancelItem];

    self.lockPreventDurationItems = [durationItems copy];
    self.lockPreventParent.submenu = self.lockPreventMenu;
    [menu addItem:self.lockPreventParent];

    self.guardParent = [[NSMenuItem alloc] initWithTitle:@"Sleep Guard" action:nil keyEquivalent:@""];
    NSMenu *guardMenu = [[NSMenu alloc] initWithTitle:@"Sleep Guard"];

    self.guardStatusItem = [[NSMenuItem alloc] initWithTitle:@"Sleep Guard" action:nil keyEquivalent:@""];
    self.guardStatusItem.enabled = NO;
    [guardMenu addItem:self.guardStatusItem];
    [guardMenu addItem:[NSMenuItem separatorItem]];

    self.clamshellRuleItem = [[NSMenuItem alloc] initWithTitle:@"Sleep When Lid Closed (Battery)" action:@selector(toggleClamshellRule:) keyEquivalent:@""];
    self.clamshellRuleItem.target = self;
    [guardMenu addItem:self.clamshellRuleItem];

    self.idleRuleItem = [[NSMenuItem alloc] initWithTitle:@"Sleep When Idle (Battery)" action:@selector(toggleIdleRule:) keyEquivalent:@""];
    self.idleRuleItem.target = self;
    [guardMenu addItem:self.idleRuleItem];

    NSMenuItem *delayItem = [[NSMenuItem alloc] initWithTitle:@"Idle Delay" action:nil keyEquivalent:@""];
    self.guardDelayMenu = [[NSMenu alloc] initWithTitle:@"Idle Delay"];
    for (NSNumber *minutes in @[@5, @10, @15, @30]) {
        NSMenuItem *option = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ Minutes", minutes] action:@selector(setIdleDelay:) keyEquivalent:@""];
        option.target = self;
        option.tag = minutes.integerValue;
        [self.guardDelayMenu addItem:option];
    }
    delayItem.submenu = self.guardDelayMenu;
    [guardMenu addItem:delayItem];

    [guardMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *guardLogItem = [[NSMenuItem alloc] initWithTitle:@"Open Sleep Guard Log" action:@selector(openSleepGuardLog:) keyEquivalent:@""];
    guardLogItem.target = self;
    [guardMenu addItem:guardLogItem];

    self.guardParent.submenu = guardMenu;
    [menu addItem:self.guardParent];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(showSettings:) keyEquivalent:@""];
    settingsItem.target = self;
    self.loginItem = [[NSMenuItem alloc] initWithTitle:@"Launch at Login" action:@selector(toggleLaunchAtLogin:) keyEquivalent:@""];
    self.loginItem.target = self;
    [menu addItem:settingsItem];

    NSMenuItem *openLogItem = [[NSMenuItem alloc] initWithTitle:@"Open Agent Log" action:@selector(openLog:) keyEquivalent:@""];
    openLogItem.target = self;
    [menu addItem:openLogItem];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Menu App" action:@selector(quitApp:) keyEquivalent:@""];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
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
        @{ @"keyCode": @(kVK_DownArrow), @"modifiers": @(modifiers), @"label": @"⌃⌥⌘↓" }
    ];
    self.shortcuts = [NSMutableArray arrayWithArray:defaults];
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:@"GlobalShortcuts"];
    for (NSUInteger index = 0; index < MIN(saved.count, defaults.count); index++) {
        NSDictionary *shortcut = saved[index];
        if ([shortcut isKindOfClass:[NSDictionary class]] && [shortcut[@"keyCode"] isKindOfClass:[NSNumber class]] && [shortcut[@"modifiers"] isKindOfClass:[NSNumber class]] && [shortcut[@"label"] isKindOfClass:[NSString class]]) self.shortcuts[index] = shortcut;
    }

    EventTypeSpec eventType = { kEventClassKeyboard, kEventHotKeyPressed };
    OSStatus result = InstallEventHandler(GetApplicationEventTarget(), HandleAutoDimmingHotKey, 1, &eventType, (__bridge void *)self, &_hotKeyHandler);
    if (result == noErr) result = [self registerShortcuts];
    if (result != noErr) {
        [self presentError:[NSError errorWithDomain:@"MacDisplayControl" code:result userInfo:@{NSLocalizedDescriptionKey: @"Could not register one or more global shortcuts. They may already be in use. Change them in Shortcut Settings."}]];
    }
    self.autoDimmingItem.title = [NSString stringWithFormat:@"Enabled (%@)", self.shortcuts[0][@"label"]];
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    (void)menu;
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
    }];
    [NSRunLoop.mainRunLoop addTimer:self.lockPreventMenuTimer forMode:NSEventTrackingRunLoopMode];
}

- (void)menuDidClose:(NSMenu *)menu {
    if (menu == self.statusItem.menu) {
        [self.lockPreventMenuTimer invalidate];
        self.lockPreventMenuTimer = nil;
    }
}

- (NSImage *)statusImageForState:(NSString *)state {
    NSString *description = @"Mac Display Control";
    NSString *resourceName = @"MacDisplayTrayDisabled";

    if ([state isEqualToString:@"enabled"]) {
        resourceName = @"MacDisplayTrayEnabled";
        description = @"Mac Display Control enabled";
    } else if ([state isEqualToString:@"disabled"]) {
        resourceName = @"MacDisplayTrayDisabled";
        description = @"Mac Display Control disabled";
    } else if ([state isEqualToString:@"busy"]) {
        resourceName = @"MacDisplayTrayEnabled";
        description = self.busyMessage ?: @"Mac Display Control working";
    } else if ([state isEqualToString:@"missing"]) {
        resourceName = @"MacDisplayTrayDisabled";
        description = @"Mac Display Control not installed";
    }

    NSString *imagePath = [[NSBundle mainBundle] pathForResource:resourceName ofType:@"png"];
    NSImage *image = imagePath != nil ? [[NSImage alloc] initWithContentsOfFile:imagePath] : nil;
    if (image == nil) {
        self.statusItem.button.title = @"MD";
        return nil;
    }

    image.size = NSMakeSize(22.0, 22.0);
    [image setAccessibilityDescription:description];
    image.template = NO;
    self.statusItem.button.title = @"";
    return image;
}

- (void)updateStatusIconForState:(NSString *)state {
    NSStatusBarButton *button = self.statusItem.button;
    if (button == nil) {
        return;
    }

    NSImage *image = [self statusImageForState:state];
    button.image = image;
    if (image == nil && button.title.length == 0) {
        button.title = @"MD";
    }
}

- (void)refreshMenuState {
    [self refreshLockPreventMenuState];
    [self refreshSleepGuardMenu];

    if (self.busy) {
        self.autoDimmingItem.enabled = NO;
        self.restoreItem.enabled = NO;
        self.statusItem.button.toolTip = self.busyMessage ?: @"Mac Display Control is working";
        [self updateStatusIconForState:@"busy"];
        return;
    }

    BOOL installed = [self.controller isInstalled];
    BOOL enabled = installed && [self.controller isEnabled];
    self.autoDimmingParent.title = enabled ? @"Auto Dimming (On)" : @"Auto Dimming (Off)";
    self.autoDimmingParent.toolTip = installed ? nil : @"Agent not installed";

    if (!installed) {
        self.autoDimmingItem.enabled = NO;
        self.autoDimmingItem.state = NSControlStateValueOff;
        self.restoreItem.enabled = NO;
        self.statusItem.button.toolTip = @"Mac Display Control: agent not installed";
        [self updateStatusIconForState:@"missing"];
        return;
    }

    self.autoDimmingItem.enabled = YES;
    self.autoDimmingItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.restoreItem.enabled = YES;
    self.statusItem.button.toolTip = enabled ? @"Mac Display Control: enabled" : @"Mac Display Control: disabled";
    [self updateStatusIconForState:enabled ? @"enabled" : @"disabled"];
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
        self.lockPreventParent.title = [NSString stringWithFormat:@"Lock Prevent (%02llu:%02llu:%02llu)",
            seconds / 3600, (seconds / 60) % 60, seconds % 60];
    } else {
        self.lockPreventParent.title = @"Lock Prevent";
        [self.lockPreventMenuTimer invalidate];
        self.lockPreventMenuTimer = nil;
    }
    self.lockPreventStatusItem.title = active ? (self.lockPreventSelectionTitle ?: @"Active") : @"Not active";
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

    NSString *status = [NSString stringWithFormat:@"Sleep Guard — %@",
        self.guard.lastStatusText.length > 0 ? self.guard.lastStatusText : @"watching"];
    self.guardStatusItem.title = status;
    self.guardParent.title = [NSString stringWithFormat:@"Sleep Guard (%@ Lid Close | %@ Idle)",
        self.guard.clamshellRuleEnabled ? @"✓" : @"–", self.guard.idleRuleEnabled ? @"✓" : @"–"];
    self.clamshellRuleItem.state = self.guard.clamshellRuleEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.idleRuleItem.state = self.guard.idleRuleEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.loginItem.state = [self launchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    if (@available(macOS 13.0, *)) {
        self.loginItem.enabled = YES;
        self.loginItem.toolTip = SMAppService.mainAppService.status == SMAppServiceStatusRequiresApproval ? @"Approve this app in Login Items in System Settings." : nil;
    } else {
        self.loginItem.enabled = NO;
        self.loginItem.toolTip = @"Launch at Login requires macOS 13 or later.";
    }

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
    alert.messageText = @"Mac Display Control";
    alert.informativeText = error.localizedDescription ?: @"Unknown error";
    [alert addButtonWithTitle:@"OK"];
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
    [self runAsyncActionWithBusyMessage:@"Enabling auto dimming..." block:^BOOL(NSError **error) {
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

- (OSStatus)registerShortcuts {
    OSStatus result = noErr;
    for (NSUInteger index = 0; index < self.shortcuts.count; index++) {
        NSDictionary *shortcut = self.shortcuts[index];
        EventHotKeyID hotKeyID = { 'MDim', (UInt32)index + 1 };
        OSStatus status = RegisterEventHotKey([shortcut[@"keyCode"] unsignedIntValue], [shortcut[@"modifiers"] unsignedIntValue], hotKeyID, GetApplicationEventTarget(), 0, &_hotKeys[index]);
        if (status != noErr) result = status;
    }
    return result;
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
        self.settingsWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 760, 480) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
        self.settingsWindow.title = @"Mac Display Settings";
        self.settingsWindow.releasedWhenClosed = NO;
        [self.settingsWindow center];
        NSView *root = self.settingsWindow.contentView;
        NSArray *sections = @[@"General", @"Shortcuts", @"About"];
        for (NSUInteger index = 0; index < sections.count; index++) {
            NSButton *button = [NSButton buttonWithTitle:sections[index] target:self action:@selector(selectSettingsPage:)];
            button.frame = NSMakeRect(18, 410 - index * 44, 150, 32);
            button.tag = index;
            [root addSubview:button];
        }
        NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(185, 0, 1, 480)];
        separator.boxType = NSBoxSeparator;
        [root addSubview:separator];
        self.settingsContent = [[NSView alloc] initWithFrame:NSMakeRect(210, 20, 520, 440)];
        [root addSubview:self.settingsContent];
    }
    [self showSettingsPage:self.settingsPage];
    [NSApp activateIgnoringOtherApps:YES];
    [self.settingsWindow makeKeyAndOrderFront:nil];
}

- (void)selectSettingsPage:(NSButton *)sender {
    [self showSettingsPage:sender.tag];
}

- (void)showSettingsPage:(NSInteger)page {
    self.settingsPage = page;
    self.accessibilityStatus = nil;
    self.mouseScrollStatus = nil;
    for (NSView *view in [self.settingsContent.subviews copy]) [view removeFromSuperview];
    NSArray *titles = @[@"General", @"Shortcuts", @"About"];
    if (page < 0 || page >= titles.count) return;
    NSTextField *heading = [NSTextField labelWithString:titles[page]];
    heading.font = [NSFont boldSystemFontOfSize:24];
    heading.frame = NSMakeRect(0, 390, 500, 34);
    [self.settingsContent addSubview:heading];
    if (page == 0) {
        NSButton *login = [NSButton checkboxWithTitle:@"Launch at Login" target:self action:@selector(toggleLaunchAtLogin:)];
        login.frame = NSMakeRect(0, 335, 400, 30);
        login.state = [self launchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
        if (@available(macOS 13.0, *)) login.enabled = YES; else login.enabled = NO;
        [self.settingsContent addSubview:login];
        NSTextField *hint = [NSTextField wrappingLabelWithString:@"macOS may require approval under System Settings → General → Login Items."];
        hint.frame = NSMakeRect(0, 275, 480, 50);
        [self.settingsContent addSubview:hint];
        NSButton *scroll = [NSButton checkboxWithTitle:@"Reverse External Mouse Scrolling" target:self action:@selector(toggleMouseScroll:)];
        scroll.frame = NSMakeRect(0, 235, 400, 30);
        scroll.state = [NSUserDefaults.standardUserDefaults boolForKey:kReverseMouseScrollKey] ? NSControlStateValueOn : NSControlStateValueOff;
        [self.settingsContent addSubview:scroll];
        self.mouseScrollStatus = [NSTextField wrappingLabelWithString:@""];
        self.mouseScrollStatus.frame = NSMakeRect(0, 164, 480, 62);
        [self.settingsContent addSubview:self.mouseScrollStatus];
        [self refreshMouseScroll];
        NSButton *privacy = [NSButton buttonWithTitle:@"Open Accessibility Settings" target:self action:@selector(openAccessibilitySettings:)];
        privacy.frame = NSMakeRect(0, 128, 220, 30);
        [self.settingsContent addSubview:privacy];
    } else if (page == 1) {
        NSArray *names = ShortcutNames();
        for (NSUInteger index = 0; index < names.count; index++) {
            NSTextField *label = [NSTextField labelWithString:names[index]];
            label.frame = NSMakeRect(0, 337 - index * 38, 260, 24);
            [self.settingsContent addSubview:label];
            NSButton *button = [NSButton buttonWithTitle:self.shortcuts[index][@"label"] target:self action:@selector(shortcutSettings:)];
            button.frame = NSMakeRect(300, 330 - index * 38, 150, 32);
            button.tag = index;
            [self.settingsContent addSubview:button];
        }
        self.accessibilityStatus = [NSTextField labelWithString:@""];
        self.accessibilityStatus.frame = NSMakeRect(0, 145, 475, 22);
        [self.settingsContent addSubview:self.accessibilityStatus];
        [self updateAccessibilityStatus];
        NSTextField *hint = [NSTextField wrappingLabelWithString:@"Moving and resizing windows require Accessibility access. Use + in System Settings to add Mac Display Control from Applications and enable it."];
        hint.frame = NSMakeRect(0, 84, 475, 52);
        [self.settingsContent addSubview:hint];
        NSButton *privacy = [NSButton buttonWithTitle:@"Open Accessibility Settings" target:self action:@selector(openAccessibilitySettings:)];
        privacy.frame = NSMakeRect(0, 45, 220, 30);
        [self.settingsContent addSubview:privacy];
        NSButton *reveal = [NSButton buttonWithTitle:@"Show App in Finder" target:self action:@selector(revealAccessibilityApp:)];
        reveal.frame = NSMakeRect(232, 45, 170, 30);
        [self.settingsContent addSubview:reveal];
    } else {
        NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"Unknown";
        NSString *commit = [NSBundle.mainBundle objectForInfoDictionaryKey:@"MacDisplayCommit"] ?: @"Unknown";
        NSTextField *description = [NSTextField wrappingLabelWithString:[NSString stringWithFormat:@"Mac Display helps manage built-in displays, sleep, and windows.\n\nVersion: %@\nCommit: %@", version, commit]];
        description.frame = NSMakeRect(0, 250, 485, 115);
        [self.settingsContent addSubview:description];
        NSButton *github = [NSButton buttonWithTitle:@"Open GitHub" target:self action:@selector(openProjectPage:)];
        github.frame = NSMakeRect(0, 205, 140, 30);
        [self.settingsContent addSubview:github];
    }
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    [self updateAccessibilityStatus];
    [self refreshMouseScroll];
}

- (void)toggleMouseScroll:(NSButton *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:kReverseMouseScrollKey];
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
    NSString *status = nil;
    if (![NSUserDefaults.standardUserDefaults boolForKey:kReverseMouseScrollKey]) {
        status = @"Applies to external mice. Trackpad scrolling stays the same.";
    } else if ([NSRunningApplication runningApplicationsWithBundleIdentifier:kLinearMouseBundleID].count > 0) {
        status = @"Paused while LinearMouse is running. Quit LinearMouse to use this setting.";
    } else if (!AXIsProcessTrusted()) {
        status = @"Enable Mac Display Control in Accessibility settings to start reversing mouse scrolling.";
    }
    if (status != nil) {
        [self.mouseScroll stop];
    } else {
        status = [self.mouseScroll start] ?: @"Active for external mice. Trackpad scrolling stays the same.";
    }
    self.mouseScrollStatus.stringValue = status;
}

- (void)updateAccessibilityStatus {
    if (self.accessibilityStatus == nil) {
        return;
    }
    self.accessibilityStatus.stringValue = AXIsProcessTrusted()
        ? @"Accessibility access: Granted" : @"Accessibility access: Required";
}

- (void)showAccessibilityHelp {
    if (NSApp.modalWindow != nil) {
        return;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Allow Mac Display Control to move windows";
    alert.informativeText = [NSString stringWithFormat:@"In Accessibility settings, click + to add and enable the installed app. If there is an entry from a previous build under a temporary name, remove it first.\n\n%@", [NSBundle.mainBundle.bundlePath stringByAbbreviatingWithTildeInPath]];
    [alert addButtonWithTitle:@"Open Accessibility Settings"];
    [alert addButtonWithTitle:@"Show App in Finder"];
    [alert addButtonWithTitle:@"Cancel"];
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
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/felix021/mac-display"]];
}

- (void)shortcutSettings:(id)sender {
    NSArray *names = ShortcutNames();
    NSInteger index = [sender tag];
    if (index < 0 || index >= names.count) return;

    NSAlert *recording = [[NSAlert alloc] init];
    recording.messageText = names[index];
    recording.informativeText = @"Press the new shortcut, then click Save.";
    [recording addButtonWithTitle:@"Save"];
    [recording addButtonWithTitle:@"Cancel"];
    ShortcutRecorder *recorder = [[ShortcutRecorder alloc] initWithFrame:NSMakeRect(0, 0, 380, 32)];
    recording.accessoryView = recorder;
    [recording.window makeFirstResponder:recorder];
    [self unregisterShortcuts];
    NSModalResponse recordingResponse = [recording runModal];
    OSStatus restoreStatus = [self registerShortcuts];
    if (restoreStatus != noErr) {
        [self presentError:[NSError errorWithDomain:@"MacDisplayControl" code:restoreStatus userInfo:@{NSLocalizedDescriptionKey: @"One or more previous shortcuts could not be restored; they may now be in use by another app."}]];
    }
    if (recordingResponse != NSAlertFirstButtonReturn || recorder.shortcut == nil) return;

    NSDictionary *shortcut = recorder.shortcut;
    for (NSUInteger other = 0; other < self.shortcuts.count; other++) {
        if (other != index && [self.shortcuts[other][@"keyCode"] isEqual:shortcut[@"keyCode"]] && [self.shortcuts[other][@"modifiers"] isEqual:shortcut[@"modifiers"]]) {
            [self presentError:[NSError errorWithDomain:@"MacDisplayControl" code:1 userInfo:@{NSLocalizedDescriptionKey: @"This shortcut is already assigned to another action."}]];
            return;
        }
    }
    EventHotKeyRef oldHotKey = _hotKeys[index];
    if (oldHotKey != NULL && [self.shortcuts[index][@"keyCode"] isEqual:shortcut[@"keyCode"]] && [self.shortcuts[index][@"modifiers"] isEqual:shortcut[@"modifiers"]]) return;
    EventHotKeyRef newHotKey = NULL;
    EventHotKeyID hotKeyID = { 'MDim', (UInt32)index + 1 };
    OSStatus status = RegisterEventHotKey([shortcut[@"keyCode"] unsignedIntValue], [shortcut[@"modifiers"] unsignedIntValue], hotKeyID, GetApplicationEventTarget(), 0, &newHotKey);
    if (status != noErr) {
        [self presentError:[NSError errorWithDomain:@"MacDisplayControl" code:status userInfo:@{NSLocalizedDescriptionKey: @"This shortcut could not be registered. It may already be in use."}]];
        return;
    }
    if (oldHotKey != NULL) UnregisterEventHotKey(oldHotKey);
    _hotKeys[index] = newHotKey;
    self.shortcuts[index] = shortcut;
    [[NSUserDefaults standardUserDefaults] setObject:self.shortcuts forKey:@"GlobalShortcuts"];
    self.autoDimmingItem.title = [NSString stringWithFormat:@"Enabled (%@)", self.shortcuts[0][@"label"]];
    [self showSettingsPage:1];
}

- (void)disableAgent:(id)sender {
    (void)sender;
    [self runAsyncActionWithBusyMessage:@"Disabling auto dimming..." block:^BOOL(NSError **error) {
        return [self.controller disable:error];
    }];
}

- (void)restoreBrightness:(id)sender {
    (void)sender;
    [self runAsyncActionWithBusyMessage:@"Restoring built-in brightness..." block:^BOOL(NSError **error) {
        return [self.controller restoreBrightness:error];
    }];
}

- (void)toggleClamshellRule:(id)sender {
    (void)sender;
    self.guard.clamshellRuleEnabled = !self.guard.clamshellRuleEnabled;
    [self.guard saveSettings];
}

- (void)toggleIdleRule:(id)sender {
    (void)sender;
    self.guard.idleRuleEnabled = !self.guard.idleRuleEnabled;
    [self.guard saveSettings];
}

- (void)setIdleDelay:(NSMenuItem *)sender {
    if (sender.tag <= 0) {
        return;
    }
    self.guard.idleMinutes = sender.tag;
    [self.guard saveSettings];
}

- (void)openSleepGuardLog:(id)sender {
    (void)sender;
    [self.guard openLog];
}

- (BOOL)launchAtLoginEnabled {
    if (@available(macOS 13.0, *)) {
        return SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
    }
    return NO;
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
        [self refreshMenuState];
        if (self.settingsWindow.isVisible && self.settingsPage == 0) [self showSettingsPage:0];
    }
}

- (void)presentLockPreventValidationError:(NSString *)message {
    NSError *error = [NSError errorWithDomain:@"MacDisplayControl" code:4 userInfo:@{
        NSLocalizedDescriptionKey: message ?: @"Enter a valid duration."
    }];
    [self presentError:error];
}

- (BOOL)promptForCustomLockPreventDuration:(unsigned long long *)durationSeconds
                                    title:(NSString **)selectionTitle {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = @"Custom Lock Prevent duration";
    alert.informativeText = @"Enter hours, minutes, and seconds. This prevents idle locking only; it does not block manual locking or management policies.";
    [alert addButtonWithTitle:@"Start"];
    [alert addButtonWithTitle:@"Cancel"];

    NSView *accessoryView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 340, 32)];
    NSTextField *hoursLabel = [NSTextField labelWithString:@"Hours"];
    hoursLabel.frame = NSMakeRect(0, 7, 45, 18);
    NSTextField *hoursField = [[NSTextField alloc] initWithFrame:NSMakeRect(45, 3, 50, 24)];
    hoursField.stringValue = @"0";
    hoursField.alignment = NSTextAlignmentRight;
    hoursField.placeholderString = @"0";

    NSTextField *minutesLabel = [NSTextField labelWithString:@"Minutes"];
    minutesLabel.frame = NSMakeRect(105, 7, 60, 18);
    NSTextField *minutesField = [[NSTextField alloc] initWithFrame:NSMakeRect(165, 3, 50, 24)];
    minutesField.stringValue = @"0";
    minutesField.alignment = NSTextAlignmentRight;
    minutesField.placeholderString = @"0";

    NSTextField *secondsLabel = [NSTextField labelWithString:@"Seconds"];
    secondsLabel.frame = NSMakeRect(225, 7, 60, 18);
    NSTextField *secondsField = [[NSTextField alloc] initWithFrame:NSMakeRect(285, 3, 50, 24)];
    secondsField.stringValue = @"0";
    secondsField.alignment = NSTextAlignmentRight;
    secondsField.placeholderString = @"0";

    [accessoryView addSubview:hoursLabel];
    [accessoryView addSubview:hoursField];
    [accessoryView addSubview:minutesLabel];
    [accessoryView addSubview:minutesField];
    [accessoryView addSubview:secondsLabel];
    [accessoryView addSubview:secondsField];
    alert.accessoryView = accessoryView;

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
            validationMessage = @"Hours must be a whole number of 0 or greater.";
        } else if (!ParseNonNegativeInteger(minutesField.stringValue, &minutes)) {
            validationMessage = @"Minutes must be a whole number of 0 or greater.";
        } else if (!ParseNonNegativeInteger(secondsField.stringValue, &seconds)) {
            validationMessage = @"Seconds must be a whole number of 0 or greater.";
        } else if (minutes > 59ULL) {
            validationMessage = @"Minutes must be between 0 and 59.";
        } else if (seconds > 59ULL) {
            validationMessage = @"Seconds must be between 0 and 59.";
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
}

- (void)stopLockPrevent {
    NSTask *task = self.lockPreventTask;
    self.lockPreventGeneration += 1;
    [self clearLockPreventState];

    if (task != nil && task.isRunning) {
        [task terminate];
    }

    [self refreshMenuState];
}

- (void)startLockPreventForDuration:(unsigned long long)durationSeconds
                      selectionKey:(NSString *)selectionKey
                   selectionTitle:(NSString *)selectionTitle {
    if (durationSeconds == 0 || durationSeconds > kMaximumLockPreventDurationSeconds) {
        [self presentLockPreventValidationError:@"Choose a duration between 1 second and 2,147,483,647 seconds."];
        return;
    }

    NSString *caffeinatePath = @"/usr/bin/caffeinate";
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:caffeinatePath]) {
        [self presentLockPreventValidationError:@"The caffeinate utility is unavailable or not executable."];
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

    __weak AppDelegate *weakSelf = self;
    task.terminationHandler = ^(NSTask *terminatedTask) {
        int terminationStatus = terminatedTask.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            AppDelegate *strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf.lockPreventGeneration != generation || strongSelf.lockPreventTask != terminatedTask) {
                return;
            }

            [strongSelf clearLockPreventState];
            [strongSelf refreshMenuState];

            if (terminationStatus != 0) {
                NSString *message = [NSString stringWithFormat:@"Lock Prevent stopped unexpectedly (exit status %d).", terminationStatus];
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
        [self refreshMenuState];
        NSString *message = exception.reason.length > 0 ? exception.reason : @"Failed to start caffeinate.";
        [self presentLockPreventValidationError:[NSString stringWithFormat:@"Could not start Lock Prevent: %@", message]];
        return;
    }

    [self refreshMenuState];
}

- (void)lockPreventPreset:(NSMenuItem *)sender {
    NSDictionary *definition = [sender.representedObject isKindOfClass:[NSDictionary class]] ? sender.representedObject : nil;
    NSNumber *secondsValue = definition[@"seconds"];
    NSString *selectionKey = definition[@"key"];
    NSString *selectionTitle = definition[@"title"];
    if (![secondsValue isKindOfClass:[NSNumber class]] || ![selectionKey isKindOfClass:[NSString class]] || ![selectionTitle isKindOfClass:[NSString class]]) {
        [self presentLockPreventValidationError:@"The selected Lock Prevent preset is invalid."];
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
    [self.mouseScrollTimer invalidate];
    [self.mouseScroll stop];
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
