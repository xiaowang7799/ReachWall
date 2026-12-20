#pragma once

#import <Foundation/Foundation.h>

#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
#import <roothide.h>
#else
#import <rootless.h>
#endif

static inline NSString *axs_reachwall_resourcePath(NSString *rootfsPath) {
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(rootfsPath);
#else
    return ROOT_PATH_NS_VAR(rootfsPath);
#endif
}

static inline NSString *axs_reachwall_preferencesPath(void) {
    NSString *path = @"/var/mobile/Library/Preferences/com.axs.reachwall.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    // Mobile user preferences do not use the rootless installation prefix.
    return path;
#endif
}

// Directory that stores the custom wallpaper media selected in the panel.
// Like preferences, the mobile user volume is not relocated under the rootless
// installation prefix; only Roothide applies its own jbroot container.
static inline NSString *axs_reachwall_customWallpaperDirectory(void) {
    NSString *path = @"/var/mobile/Library/AxsReachWall";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// Legacy fixed path kept only so old installs can be cleaned up / migrated.
static inline NSString *axs_reachwall_legacyWallpaperPath(void) {
    NSString *path = @"/var/mobile/Library/AxsReachWall/wallpaper.png";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// Build the final media path from a file name supplied by the picker. Keeping
// the user's extension matters: video must stay .mp4/.mov so AVFoundation can
// play it. callers pass a concrete file name such as wallpaper.mp4.
static inline NSString *axs_reachwall_customWallpaperPathForName(NSString *fileName) {
    if (fileName.length == 0) fileName = @"wallpaper.png";
    return [axs_reachwall_customWallpaperDirectory() stringByAppendingPathComponent:fileName];
}
