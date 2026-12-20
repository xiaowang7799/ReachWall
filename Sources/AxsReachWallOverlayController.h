#pragma once

#import <UIKit/UIKit.h>

@class SBReachabilityManager;

NS_ASSUME_NONNULL_BEGIN

@interface AxsReachWallOverlayController : NSObject
+ (instancetype)axs_reachwall_shared;
- (void)axs_reachwall_setActive:(BOOL)active manager:(SBReachabilityManager *)manager;
- (void)axs_reachwall_updateLayoutWithManager:(SBReachabilityManager *)manager;
@end

NS_ASSUME_NONNULL_END
