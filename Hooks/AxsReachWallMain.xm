#import <UIKit/UIKit.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallOverlayController.h"
#import "AxsReachWallPrivate.h"

static void axs_reachwall_update(BOOL active, SBReachabilityManager *manager) {
    BOOL shouldActivate = active && [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_isEnabled];
    void (^update)(void) = ^{
        [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_setActive:shouldActivate manager:manager];
    };
    if ([NSThread isMainThread]) {
        update();
    } else {
        dispatch_async(dispatch_get_main_queue(), update);
    }
}

// SBWallpaperController's only way to obtain the original wallpaper image on
// iOS 14/17 is the SBWallpaperServerDelegate callback. Observe it and cache the
// raw data so the overlay can show the system wallpaper without a server ref.
%hook SBWallpaperController

- (void)wallpaperServer:(id)server fetchOriginalImageDataForVariant:(NSInteger)variant
      completionHandler:(void (^)(NSData *data))completion {
    void (^wrapped)(NSData *) = ^(NSData *data) {
        if (data.length > 0) {
            [[AxsReachWallOverlayController axs_reachwall_shared]
                axs_reachwall_cacheWallpaperData:data forVariant:variant];
        }
        if (completion) completion(data);
    };
    %orig(server, variant, wrapped);
}

%end

// The upper half of the reachability UI is owned by
// SBReachabilityBackgroundView, specifically its _topWallpaperEffectView.
// Attach our wallpaper container there so it occupies the upper half.
%hook SBReachabilityBackgroundViewController

- (void)viewWillAppear:(BOOL)animated {
    %orig(animated);
    void (^attach)(void) = ^{
        UIView *view = self.view;
        if ([view isKindOfClass:[UIView class]]) {
            [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_attachToBackgroundView:view];
        }
    };
    if ([NSThread isMainThread]) {
        attach();
    } else {
        dispatch_async(dispatch_get_main_queue(), attach);
    }
}

%end

%hook SBReachabilityManager

- (void)_updateReachabilityModeActive:(BOOL)active animated:(BOOL)animated {
    %orig(active, animated);
    axs_reachwall_update(active, self);
}

%end

%ctor {
    @autoreleasepool {
        [AxsReachWallConfig axs_reachwall_shared];
        [AxsReachWallOverlayController axs_reachwall_shared];
    }
}
