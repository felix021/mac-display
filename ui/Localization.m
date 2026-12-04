#import "Localization.h"

static NSString * const LanguageKey = @"MacControlLanguage";
static NSString *activeLanguage = @"en";
static NSDictionary<NSString *, NSString *> *translations;

NSArray<NSDictionary<NSString *, NSString *> *> *AppLanguages(void) {
    return @[
        @{@"code": @"en", @"name": @"English"}, @{@"code": @"zh", @"name": @"简体中文"},
        @{@"code": @"fr", @"name": @"Français"}, @{@"code": @"de", @"name": @"Deutsch"},
        @{@"code": @"ru", @"name": @"Русский"}, @{@"code": @"es", @"name": @"Español"},
        @{@"code": @"pt", @"name": @"Português"}, @{@"code": @"ja", @"name": @"日本語"},
        @{@"code": @"th", @"name": @"ไทย"}, @{@"code": @"ms", @"name": @"Bahasa Melayu"},
        @{@"code": @"ko", @"name": @"한국어"}, @{@"code": @"vi", @"name": @"Tiếng Việt"},
    ];
}

NSString *AppLanguagePreference(void) {
    NSString *preferred = [NSUserDefaults.standardUserDefaults stringForKey:LanguageKey];
    return [[AppLanguages() valueForKey:@"code"] containsObject:preferred ?: @""] ? preferred : @"system";
}

void LoadAppLanguage(void) {
    NSString *language = AppLanguagePreference();
    if ([language isEqualToString:@"system"]) {
        language = @"en";
        NSArray<NSString *> *supported = [AppLanguages() valueForKey:@"code"];
        for (NSString *preferred in NSLocale.preferredLanguages) {
            NSString *base = [NSLocale componentsFromLocaleIdentifier:preferred][NSLocaleLanguageCode];
            if (base != nil && [supported containsObject:base]) {
                language = base;
                break;
            }
        }
    }
    if ([activeLanguage isEqualToString:language] && translations != nil) return;
    activeLanguage = language;
    NSURL *url = [NSBundle.mainBundle URLForResource:language withExtension:@"json" subdirectory:@"localization"];
    NSData *data = url != nil ? [NSData dataWithContentsOfURL:url] : nil;
    id catalog = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    @synchronized (LanguageKey) {
        translations = [catalog isKindOfClass:NSDictionary.class] ? catalog : @{};
    }
}

BOOL SetAppLanguagePreference(NSString *language) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([language isEqualToString:@"system"]) {
        [defaults removeObjectForKey:LanguageKey];
    } else if ([[AppLanguages() valueForKey:@"code"] containsObject:language]) {
        [defaults setObject:language forKey:LanguageKey];
    } else {
        return NO;
    }
    LoadAppLanguage();
    return YES;
}

NSString *AppLanguage(void) { return activeLanguage; }
NSDictionary<NSString *, NSString *> *AppTranslations(void) {
    @synchronized (LanguageKey) {
        return translations ?: @{};
    }
}

NSString *L(NSString *key) {
    return key != nil ? (AppTranslations()[key] ?: key) : nil;
}
