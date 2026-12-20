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

// Custom wallpaper selected in the PreferenceLoader panel. The Tweak and the
// panel share this path so the picker writes exactly where SpringBoard reads.
// Like preferences, the mobile user volume is not relocated under the rootless
// installation prefix; only Roothide applies its own jbroot container.
static inline NSString *axs_reachwall_customWallpaperPath(void) {
    NSString *path = @"/var/mobile/Library/AxsReachWall/wallpaper.png";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}
