#import <Foundation/Foundation.h>

@interface MouseScroll : NSObject

- (NSString *)start;
- (void)stop;
- (void)reportDiagnosticsEnabled:(BOOL)enabled reason:(NSString *)reason;

@end
