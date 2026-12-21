#pragma once

#import <UIKit/UIKit.h>

@class SBReachabilityManager;

NS_ASSUME_NONNULL_BEGIN

@interface AxsReachWallOverlayController : NSObject
+ (instancetype)axs_reachwall_shared;
- (void)axs_reachwall_setActive:(BOOL)active manager:(SBReachabilityManager *)manager;
// Attach the wallpaper container to the reachability *background* view, which
// occupies the upper half of the screen. Called from
// SBReachabilityBackgroundViewController viewWillAppear:.
- (void)axs_reachwall_attachToBackgroundView:(UIView *)backgroundView;
// Caches the raw system wallpaper data observed from SBWallpaperController.
- (void)axs_reachwall_cacheWallpaperData:(NSData *)data forVariant:(NSInteger)variant;
@end

NS_ASSUME_NONNULL_END
