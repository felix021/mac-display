#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSErrorDomain const _Nonnull WindowMoverErrorDomain;

typedef NS_ENUM(NSInteger, WindowMoverDirection) {
    WindowMoverDirectionLeft = -1,
    WindowMoverDirectionRight = 1,
};

typedef NS_ERROR_ENUM(WindowMoverErrorDomain, WindowMoverError) {
    WindowMoverErrorInvalidDirection = 1,
    WindowMoverErrorAccessibilityPermissionRequired,
    WindowMoverErrorNoFrontmostApplication,
    WindowMoverErrorOwnApplicationWindow,
    WindowMoverErrorMenuWindow,
    WindowMoverErrorNoFocusedWindow,
    WindowMoverErrorFullScreenWindow,
    WindowMoverErrorWindowNotMovable,
    WindowMoverErrorNoAdjacentDisplay,
    WindowMoverErrorTargetDisplayTooSmall,
    WindowMoverErrorAccessibilityOperationFailed,
    WindowMoverErrorWindowMoveFailed,
};

@interface WindowMover : NSObject

+ (BOOL)moveFocusedWindowToAdjacentDisplay:(WindowMoverDirection)direction
                                     error:(NSError * _Nullable * _Nullable)error
                              onMoveFailed:(void (^ _Nonnull)(NSError * _Nonnull))onMoveFailed;
+ (BOOL)fillFocusedWindow:(NSError * _Nullable * _Nullable)error;
+ (BOOL)restoreFocusedWindow:(NSError * _Nullable * _Nullable)error;

@end
