#import "WiFiTrigger.h"
#import "Localization.h"

#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreLocation/CoreLocation.h>
#import <CoreWLAN/CoreWLAN.h>

static NSString * const WiFiRulesKey = @"WiFiTriggerRules";

static AudioDeviceID BuiltInSpeakerDevice(void) {
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    CFStringRef uid = CFSTR("BuiltInSpeakerDevice");
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(uid), &uid, &size, &device) == noErr &&
        device != kAudioObjectUnknown) {
        return device;
    }

    // Older Macs can switch their built-in output between speakers and the headphone jack.
    address.mSelector = kAudioHardwarePropertyDefaultOutputDevice;
    size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device) != noErr) {
        return kAudioObjectUnknown;
    }
    address.mSelector = kAudioDevicePropertyDataSource;
    address.mScope = kAudioDevicePropertyScopeOutput;
    UInt32 source = 0;
    size = sizeof(source);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &source) != noErr || source != 'ispk') {
        return kAudioObjectUnknown;
    }
    address.mSelector = kAudioDevicePropertyTransportType;
    address.mScope = kAudioObjectPropertyScopeGlobal;
    UInt32 transport = 0;
    size = sizeof(transport);
    return AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &transport) == noErr &&
        transport == kAudioDeviceTransportTypeBuiltIn ? device : kAudioObjectUnknown;
}

static NSArray *SilenceBuiltInSpeakers(void) {
    AudioDeviceID device = BuiltInSpeakerDevice();
    if (device == kAudioObjectUnknown) {
        return @[@"Built-in speakers unavailable."];
    }
    AudioObjectPropertyAddress volume = {
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain
    };
    Float32 zero = 0;
    OSStatus result = AudioObjectSetPropertyData(device, &volume, 0, NULL, sizeof(zero), &zero);
    if (result != noErr) {
        volume.mSelector = kAudioDevicePropertyVolumeScalar;
        result = AudioObjectSetPropertyData(device, &volume, 0, NULL, sizeof(zero), &zero);
    }
    return result == noErr ? @[@"Built-in speaker volume set to zero."]
                           : @[@"Could not set speaker volume (%@).", @(result)];
}

@interface WiFiTrigger () <CWEventDelegate, CLLocationManagerDelegate>
@property (nonatomic, strong) CWWiFiClient *client;
@property (nonatomic, strong) CLLocationManager *location;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, copy) NSArray<NSDictionary *> *rules;
@property (nonatomic, copy) NSString *ssid;
@property (nonatomic, copy) NSString *connectionStatus;
@property (nonatomic, assign) BOOL needsLocation;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray *> *results;
@end

@implementation WiFiTrigger

- (void)start {
    self.client = CWWiFiClient.sharedWiFiClient;
    self.location = [[CLLocationManager alloc] init];
    self.rules = [NSUserDefaults.standardUserDefaults arrayForKey:WiFiRulesKey] ?: @[];
    self.results = [NSMutableDictionary dictionary];
    self.client.delegate = self;
    self.location.delegate = self;
    [self.client startMonitoringEventWithType:CWEventTypeSSIDDidChange error:NULL];
    [self.client startMonitoringEventWithType:CWEventTypePowerDidChange error:NULL];
    // Recheck after wake and on systems that do not deliver every CoreWLAN event.
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:10 target:self selector:@selector(refreshTimer:) userInfo:nil repeats:YES];
    [self refresh];
}

- (void)stop {
    [self.pollTimer invalidate];
    self.client.delegate = nil;
    [self.client stopMonitoringAllEventsAndReturnError:NULL];
    self.location.delegate = nil;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(refresh) object:nil];
}

- (void)refreshTimer:(NSTimer *)timer {
    (void)timer;
    [self refresh];
}

- (void)ssidDidChangeForWiFiInterfaceWithName:(NSString *)interfaceName {
    (void)interfaceName;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(refresh) object:nil];
        [self performSelector:@selector(refresh) withObject:nil afterDelay:0.4];
    });
}

- (void)powerStateDidChangeForWiFiInterfaceWithName:(NSString *)interfaceName {
    [self ssidDidChangeForWiFiInterfaceWithName:interfaceName];
}

- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    (void)manager;
    [self refresh];
}

- (void)openLocationAccess {
    if (self.location.authorizationStatus == kCLAuthorizationStatusNotDetermined &&
        CLLocationManager.locationServicesEnabled) {
        [self.location requestWhenInUseAuthorization];
    } else {
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"]];
    }
}

- (void)refresh {
    CWInterface *interface = self.client.interface;
    NSString *ssid = interface.ssid;
    CLAuthorizationStatus authorization = self.location.authorizationStatus;
    BOOL locationAllowed = authorization == kCLAuthorizationStatusAuthorized;
    NSString *status = ssid.length > 0 ? @"Connected" :
        !interface.powerOn ? @"Wi-Fi is off" :
        !locationAllowed ? @"Allow Location Services to read the Wi-Fi name" : @"Wi-Fi name unavailable";
    BOOL joinedNetwork = ssid.length > 0 && ![ssid isEqualToString:self.ssid];
    BOOL changed = joinedNetwork || (ssid.length == 0 && self.ssid.length > 0) ||
        ![status isEqualToString:self.connectionStatus];
    self.ssid = ssid;
    self.connectionStatus = status;
    self.needsLocation = interface.powerOn && ssid.length == 0 && !locationAllowed;

    if (joinedNetwork) {
        for (NSDictionary *rule in self.rules) {
            if ([rule[@"enabled"] boolValue] && [ssid isEqualToString:rule[@"ssid"]]) {
                [self runRule:rule];
            }
        }
    }
    if (changed && self.onChange != nil) self.onChange();
}

- (NSDictionary *)settingsState {
    NSMutableDictionary *results = [NSMutableDictionary dictionary];
    [self.results enumerateKeysAndObjectsUsingBlock:^(NSString *identifier, NSArray *message, BOOL *stop) {
        (void)stop;
        NSString *format = L(message[0]);
        results[identifier] = message.count > 1 ? [NSString stringWithFormat:format, message[1]] : format;
    }];
    return @{@"ssid": self.ssid ?: @"", @"status": L(self.connectionStatus ?: @"Checking Wi-Fi…"),
             @"needsLocation": @(self.needsLocation),
             @"rules": self.rules ?: @[], @"results": results};
}

- (BOOL)saveRule:(NSDictionary *)rule {
    NSString *ssid = rule[@"ssid"];
    NSString *action = rule[@"action"];
    NSString *command = rule[@"command"];
    NSString *identifier = rule[@"id"];
    NSNumber *enabled = rule[@"enabled"];
    if (![ssid isKindOfClass:NSString.class] || ssid.length == 0 ||
        ![action isKindOfClass:NSString.class] || ![command isKindOfClass:NSString.class] ||
        ![identifier isKindOfClass:NSString.class] || ![enabled isKindOfClass:NSNumber.class]) {
        return NO;
    }
    BOOL runsCommand = [action isEqualToString:@"command"];
    if (runsCommand ? [command stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length == 0
                    : ![action isEqualToString:@"mute"]) {
        return NO;
    }

    NSMutableArray *rules = [self.rules mutableCopy];
    NSUInteger index = [[rules valueForKey:@"id"] indexOfObject:identifier];
    if (identifier.length > 0 && index == NSNotFound) return NO;
    NSDictionary *saved = @{@"id": identifier.length > 0 ? identifier : NSUUID.UUID.UUIDString,
        @"ssid": ssid, @"action": action, @"command": runsCommand ? command : @"", @"enabled": @([enabled boolValue])};
    if (index == NSNotFound) {
        [rules addObject:saved];
    } else {
        rules[index] = saved;
        [self.results removeObjectForKey:identifier];
    }
    [self storeRules:rules];
    return YES;
}

- (void)removeRule:(NSString *)identifier {
    NSMutableArray *rules = [self.rules mutableCopy];
    NSUInteger index = [[rules valueForKey:@"id"] indexOfObject:identifier];
    if (index == NSNotFound) return;
    [rules removeObjectAtIndex:index];
    [self.results removeObjectForKey:identifier];
    [self storeRules:rules];
}

- (void)storeRules:(NSArray *)rules {
    self.rules = rules;
    [NSUserDefaults.standardUserDefaults setObject:rules forKey:WiFiRulesKey];
    if (self.onChange != nil) self.onChange();
}

- (void)runRule:(NSDictionary *)rule {
    NSString *identifier = rule[@"id"];
    if ([rule[@"action"] isEqualToString:@"mute"]) {
        self.results[identifier] = SilenceBuiltInSpeakers();
        return;
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/zsh"];
    task.arguments = @[@"-lc", rule[@"command"]];
    task.currentDirectoryURL = [NSURL fileURLWithPath:NSHomeDirectory() isDirectory:YES];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    __weak WiFiTrigger *weakSelf = self;
    task.terminationHandler = ^(NSTask *finished) {
        int status = finished.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            WiFiTrigger *strongSelf = weakSelf;
            if (![strongSelf.rules containsObject:rule]) return;
            strongSelf.results[identifier] = status == 0 ? @[@"Command completed."]
                : @[@"Command ended with status %@.", @(status)];
            if (strongSelf.onChange != nil) strongSelf.onChange();
        });
    };
    NSError *error = nil;
    self.results[identifier] = [task launchAndReturnError:&error] ? @[@"Command running…"] :
        @[error.localizedDescription ?: @"Could not start the command."];
}

@end
