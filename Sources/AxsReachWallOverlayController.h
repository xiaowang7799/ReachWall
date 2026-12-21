#pragma once

#import <UIKit/UIKit.h>

@class SBReachabilityManager;

NS_ASSUME_NONNULL_BEGIN

@interface AxsReachWallOverlayController : NSObject
+ (instancetype)axs_reachwall_shared;
- (void)axs_reachwall_setActive:(BOOL)active manager:(nullable SBReachabilityManager *)manager;
// Attach the wallpaper container to the reachability *background* view, which
// occupies the upper half of the screen. Called from
// SBReachabilityBackgroundViewController viewWillAppear:.
- (void)axs_reachwall_attachToBackgroundView:(UIView *)backgroundView;
// Finds the live reachability background/top effect view from the window
// hierarchy and attaches there. Used when appearance callbacks are unreliable.
- (BOOL)axs_reachwall_attachToReachabilityWindowIfNeeded;
// Caches the raw system wallpaper data observed from SBWallpaperController.
// This is a class method on purpose: the SBWallpaperController hook can run
// very early in SpringBoard startup, before UIKit is safe to use. Caching must
// not create the overlay singleton (which owns UIKit views).
+ (void)axs_reachwall_cacheWallpaperData:(NSData *)data forVariant:(NSInteger)variant;
@end

NS_ASSUME_NONNULL_END
