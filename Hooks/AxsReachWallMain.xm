#import <UIKit/UIKit.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallOverlayController.h"
#import "AxsReachWallPaths.h"
#import "AxsReachWallPrivate.h"

// Append-only diagnostics, mirrored to a file Filza can read. Kept free of
// UIKit so it is safe to call from the tweak constructor.
static void axs_reachwall_appendLog(NSString *message) {
    @try {
        NSString *dir = axs_reachwall_customWallpaperDirectory();
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                               withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:NULL];
        NSString *path = [dir stringByAppendingPathComponent:@"diagnostics.log"];
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        if (handle) {
            [handle seekToEndOfFile];
            [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [handle closeFile];
        } else {
            [line writeToFile:path atomically:YES
                      encoding:NSUTF8StringEncoding error:NULL];
        }
    } @catch (__unused NSException *exception) {
    }
}

static UIView *axs_reachwall_findBackgroundViewInView(UIView *root, Class cls) {
    if (![root isKindOfClass:[UIView class]]) return nil;
    if ([root isKindOfClass:cls]) return root;
    for (UIView *subview in root.subviews) {
        UIView *found = axs_reachwall_findBackgroundViewInView(subview, cls);
        if (found) return found;
    }
    return nil;
}

// Late fallback for firmwares where the appearance/layout hooks do not fire.
static UIView *axs_reachwall_findBackgroundView(void) {
    Class cls = NSClassFromString(@"SBReachabilityBackgroundView");
    if (!cls) return nil;
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            UIView *found = axs_reachwall_findBackgroundViewInView(window, cls);
            if (found) return found;
        }
    }
    return nil;
}

static void axs_reachwall_update(BOOL active) {
    void (^update)(void) = ^{
        @try {
            if (!active) {
                [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_deactivate];
                return;
            }
            // The background view hooks below normally activate first. This is
            // only a delayed safety net if none of them ran on this firmware.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    UIView *background = axs_reachwall_findBackgroundView();
                    if (background) {
                        [[AxsReachWallOverlayController axs_reachwall_shared]
                            axs_reachwall_activateWithBackgroundView:background];
                    }
                } @catch (__unused NSException *exception) {
                }
            });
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
// raw data. The cache is a class method and does not create the overlay
// singleton: this hook can run before UIKit is ready during SpringBoard startup.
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

// The upper half of Reachability is drawn by _topWallpaperEffectView inside
// SBReachabilityBackgroundView. Attach there (verified by ReachPlayer-style
// tweaks) instead of creating our own window or guessing from the window list.
%hook SBReachabilityBackgroundViewController

- (void)viewWillAppear:(BOOL)animated {
    %orig(animated);
    UIView *view = self.view;
    if (![view isKindOfClass:[UIView class]]) return;
    void (^attach)(void) = ^{
        @try {
            [[AxsReachWallOverlayController axs_reachwall_shared]
                axs_reachwall_activateWithBackgroundView:view];
        } @catch (__unused NSException *exception) {
        }
    };
    if ([NSThread isMainThread]) {
        attach();
    } else {
        dispatch_async(dispatch_get_main_queue(), attach);
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig(animated);
    @try {
        [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_deactivate];
    } @catch (__unused NSException *exception) {
    }
}

%end

// Reachability keeps adding/reordering subviews while it animates. Refreshing
// from layoutSubviews keeps our container on top and its content aligned with
// the translated window on every layout pass.
%hook SBReachabilityBackgroundView

- (void)layoutSubviews {
    %orig;
    @try {
        [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_refreshLayout];
    } @catch (__unused NSException *exception) {
    }
}

- (void)didMoveToWindow {
    %orig;
    if (!self.window) return;
    void (^attach)(void) = ^{
        @try {
            [[AxsReachWallOverlayController axs_reachwall_shared]
                axs_reachwall_activateWithBackgroundView:self];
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
        axs_reachwall_update(active);
    } @catch (__unused NSException *exception) {
    }
}

// Tapping the exposed upper area normally dismisses Reachability. While any
// gesture action is enabled we keep it open so taps can reach our controls.
// Swiping up from the bottom edge still closes it.
- (void)_tapToDeactivateReachability:(id)gesture {
    @try {
        // Cheap C flag first: this hook fires on every tap while Reachability
        // is open, so avoid constructing the overlay singleton when no
        // interactive feature is enabled.
        if (axs_reachwall_interactionsActive() &&
            [[AxsReachWallOverlayController axs_reachwall_shared]
                axs_reachwall_shouldBlockTapToClose]) {
            return;
        }
    } @catch (__unused NSException *exception) {
    }
    %orig(gesture);
}

%end

// Observe SpringBoard's event stream without consuming anything. The overlay
// ignores touches; this hook hit-tests the measured upper strip manually and
// applies the hidden Reachability window translation to the coordinates.
%hook UIApplication

- (void)sendEvent:(UIEvent *)event {
    @try {
        // sendEvent: is a hot path. Skip everything (including the singleton
        // lookup) when no gesture/music-control feature is enabled.
        if (axs_reachwall_interactionsActive()) {
            [[AxsReachWallOverlayController axs_reachwall_shared] axs_reachwall_handleEvent:event];
        }
    } @catch (__unused NSException *exception) {
    }
    %orig(event);
}

%end

// Constructor does Foundation-only work: creating UIKit objects here can crash
// SpringBoard and drop the device into Safe Mode. This line proves whether the
// tweak dylib was actually loaded/injected at all.
%ctor {
    NSLog(@"[ReachWall] tweak dylib loaded (ctor)");
    // File I/O on every SpringBoard start is only worth it when diagnostics
    // were explicitly requested; the syslog line above is always available.
    @try {
        if ([[AxsReachWallConfig axs_reachwall_shared]
                axs_reachwall_boolForKey:@"diagnosticsEnabled" defaultValue:NO]) {
            axs_reachwall_appendLog(@"tweak dylib loaded (ctor)");
        }
    } @catch (__unused NSException *exception) {
    }
}
