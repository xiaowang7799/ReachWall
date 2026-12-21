#pragma once

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSUInteger, AxsReachWallMediaType) {
    AxsReachWallMediaTypeNone = 0,
    AxsReachWallMediaTypeImage,
    AxsReachWallMediaTypeVideo,
};

// Infer the media kind from a path. An explicit preference value wins, but the
// extension is a reliable fallback for media picked by older versions.
static inline AxsReachWallMediaType axs_reachwall_mediaTypeForPath(NSString *path) {
    if (path.length == 0) return AxsReachWallMediaTypeNone;
    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"mp4"] || [ext isEqualToString:@"mov"] ||
        [ext isEqualToString:@"m4v"] || [ext isEqualToString:@"avi"] ||
        [ext isEqualToString:@"mkv"]) {
        return AxsReachWallMediaTypeVideo;
    }
    if ([ext isEqualToString:@"png"] || [ext isEqualToString:@"jpg"] ||
        [ext isEqualToString:@"jpeg"] || [ext isEqualToString:@"heic"] ||
        [ext isEqualToString:@"gif"] || [ext isEqualToString:@"tiff"] ||
        [ext isEqualToString:@"bmp"] || [ext isEqualToString:@"webp"]) {
        return AxsReachWallMediaTypeImage;
    }
    return AxsReachWallMediaTypeNone;
}

@interface AxsReachWallConfig : NSObject
+ (instancetype)axs_reachwall_shared;
- (BOOL)axs_reachwall_isEnabled;
- (BOOL)axs_reachwall_isVideoMuted;
- (NSString *)axs_reachwall_customWallpaperPathValue;
- (AxsReachWallMediaType)axs_reachwall_customWallpaperMediaType;
// Typed convenience accessors for the extra feature switches. Keeping these
// generic means adding a new setting only requires a plist entry.
- (BOOL)axs_reachwall_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue;
- (double)axs_reachwall_doubleForKey:(NSString *)key defaultValue:(double)defaultValue;
- (NSString *)axs_reachwall_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue;
- (id)axs_reachwall_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)axs_reachwall_reload;
@end
