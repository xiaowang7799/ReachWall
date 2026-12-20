#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Confirmed in the public iOS 14 and iOS 17 SpringBoard runtime headers.
@interface SBReachabilityManager : NSObject
+ (instancetype)sharedInstance;
@property (nonatomic, readonly) BOOL reachabilityModeActive;
@property (nonatomic, readonly) double effectiveReachabilityYOffset;
@end

// Resolved with objc_getClass to avoid a link-time class symbol.
@protocol AxsReachWallWallpaperController <NSObject>
+ (instancetype)sharedInstance;
- (void)fetchOriginalImageDataForVariant:(NSInteger)variant
                       completionHandler:(void (^)(NSData *_Nullable data))completionHandler;
@end

NS_ASSUME_NONNULL_END
