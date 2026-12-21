#import <UIKit/UIKit.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallOverlayController.h"
#import "AxsReachWallPrivate.h"

static void axs_reachwall_update(BOOL active, SBReachabilityManager *manager) {
    void (^update)(void) = ^{
        @try {
            BOOL shouldActivate = active && [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_isEnabled];
            [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_setActive:shouldActivate manager:manager];
        } @catch (__unused NSException *exception) {
            // A tweak exception must never reach SpringBoard: that is what
            // drops the device into Safe Mode.
        }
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
// The cache is a class method and does not create the overlay singleton: this
// hook can run before UIKit is ready during SpringBoard startup.
%hook SBWallpaperController

- (void)wallpaperServer:(id)server fetchOriginalImageDataForVariant:(NSInteger)variant
      completionHandler:(void (^)(NSData *data))completion {
    void (^wrapped)(NSData *) = ^(NSData *data) {
        @try {
            if (data.length > 0) {
                [AxsReachWallOverlayController axs_reachwall_cacheWallpaperData:data forVariant:variant];
            }
        } @catch (__unused NSException *exception) {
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
        @try {
            // The Reachability window/background is now present: activate the
            // overlay from here too, independent of the manager callback.
            [[AxsReachWallOverlayController axs_reachwall_shared]
                axs_reachwall_setActive:YES manager:nil];
        } @catch (__unused NSException *exception) {
        }
    };
    if ([NSThread isMainThread]) {
        attach();
    } else {
        dispatch_async(dispatch_get_main_queue(), attach);
    }
}

%end

// Attach directly from the background view as well. On some iOS 17 builds the
// view controller's appearance callback is not the reliable moment to install
// the wallpaper, which is why the video ended up in the lower (app) area.
%hook SBReachabilityBackgroundView

- (void)didMoveToWindow {
    %orig;
    if (!self.window) return;
    void (^attach)(void) = ^{
        @try {
            [[AxsReachWallOverlayController axs_reachwall_shared]
                axs_reachwall_setActive:YES manager:nil];
        } @catch (__unused NSException *exception) {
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
    @try {
        axs_reachwall_update(active, self);
    } @catch (__unused NSException *exception) {
    }
}

%end

// No %ctor is defined on purpose: creating a UIView-backed singleton while the
// dylib loads can crash SpringBoard and drop the device into Safe Mode. The
// overlay is initialised lazily on first hook use instead.
