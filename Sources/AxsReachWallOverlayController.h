#pragma once

#import <UIKit/UIKit.h>

// Cached flag for SpringBoard's hot sendEvent: / tap-to-close hooks. Updated
// only when preferences change, so no Objective-C work happens per touch when
// every interactive feature is off. Hooks are compiled as Objective-C++, so
// the C function needs explicit C linkage.
#ifdef __cplusplus
extern "C" {
#endif
BOOL axs_reachwall_interactionsActive(void);
#ifdef __cplusplus
}
#endif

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

// Observed from SpringBoard's sendEvent:; performs gesture actions in the
// exposed upper strip without consuming any system events.
- (void)axs_reachwall_handleEvent:(UIEvent *)event;
// Suppresses Reachability's tap-to-close while gesture actions are enabled,
// otherwise a tap in the upper strip would dismiss the UI mid-interaction.
- (BOOL)axs_reachwall_shouldBlockTapToClose;

// Caches the raw system wallpaper data observed from SBWallpaperController.
// Class method on purpose: the wallpaper hook can run before UIKit is safe to
// use, so caching must not create the overlay singleton (which owns UIKit views).
+ (void)axs_reachwall_cacheWallpaperData:(NSData *)data forVariant:(NSInteger)variant;
@end

NS_ASSUME_NONNULL_END
