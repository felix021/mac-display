#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSString *L(NSString *key);
FOUNDATION_EXPORT NSString *AppLanguage(void);
FOUNDATION_EXPORT NSString *AppLanguagePreference(void);
FOUNDATION_EXPORT NSDictionary<NSString *, NSString *> *AppTranslations(void);
FOUNDATION_EXPORT NSArray<NSDictionary<NSString *, NSString *> *> *AppLanguages(void);
FOUNDATION_EXPORT BOOL SetAppLanguagePreference(NSString *language);
FOUNDATION_EXPORT void LoadAppLanguage(void);
