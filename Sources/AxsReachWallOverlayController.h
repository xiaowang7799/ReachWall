#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface AxsReachWallOverlayController : NSObject
+ (instancetype)axs_reachwall_shared;

// Main entry point. Called when the Reachability background view is live; the
// container is attached to that view's _topWallpaperEffectView (the area iOS
// draws the upper-half wallpaper in) and media playback starts.
- (void)axs_reachwall_activateWithBackgroundView:(UIView *)backgroundView;
- (void)axs_reachwall_deactivate;

// Called from the background view's layout hooks. Keeps the container above
// the system subviews and recomputes the visible top strip after Reachability
// moves its window (UIKit does not report that translation).
- (void)axs_reachwall_refreshLayout;

// Caches the raw system wallpaper data observed from SBWallpaperController.
// Class method on purpose: the wallpaper hook can run before UIKit is safe to
// use, so caching must not create the overlay singleton (which owns UIKit views).
+ (void)axs_reachwall_cacheWallpaperData:(NSData *)data forVariant:(NSInteger)variant;
@end

NS_ASSUME_NONNULL_END
