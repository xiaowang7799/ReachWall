#pragma once

#import <UIKit/UIKit.h>

@class SBReachabilityManager;

NS_ASSUME_NONNULL_BEGIN

@interface AxsReachWallOverlayController : NSObject
+ (instancetype)axs_reachwall_shared;
- (void)axs_reachwall_setActive:(BOOL)active manager:(SBReachabilityManager *)manager;
- (void)axs_reachwall_updateLayoutWithManager:(SBReachabilityManager *)manager;
// Caches the raw system wallpaper data observed from SBWallpaperController.
- (void)axs_reachwall_cacheWallpaperData:(NSData *)data forVariant:(NSInteger)variant;
@end

NS_ASSUME_NONNULL_END
