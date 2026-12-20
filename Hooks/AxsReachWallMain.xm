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

%hook SBReachabilityManager

- (void)_updateReachabilityModeActive:(BOOL)active animated:(BOOL)animated {
    %orig(active, animated);
    axs_reachwall_update(active, self);
}

- (void)_notifyObserversReachabilityYOffsetDidChange {
    %orig;
    if (!self.reachabilityModeActive) {
        return;
    }
    void (^update)(void) = ^{
        [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_updateLayoutWithManager:self];
    };
    if ([NSThread isMainThread]) {
        update();
    } else {
        dispatch_async(dispatch_get_main_queue(), update);
    }
}

%end

%ctor {
    @autoreleasepool {
        [AxsReachWallConfig axs_reachwall_shared];
        [AxsReachWallOverlayController axs_reachwall_shared];
    }
}
