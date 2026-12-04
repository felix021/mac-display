#import <Foundation/Foundation.h>

@interface WiFiTrigger : NSObject
@property (nonatomic, copy) void (^onChange)(void);
- (void)start;
- (void)stop;
- (void)refresh;
- (NSDictionary *)settingsState;
- (BOOL)saveRule:(NSDictionary *)rule;
- (void)removeRule:(NSString *)identifier;
- (void)openLocationAccess;
@end
