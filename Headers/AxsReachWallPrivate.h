#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Confirmed in the public iOS 14 and iOS 17 SpringBoard runtime headers.
@interface SBReachabilityManager : NSObject
+ (instancetype)sharedInstance;
@property (nonatomic, readonly) BOOL reachabilityModeActive;
@property (nonatomic, readonly) double effectiveReachabilityYOffset;
@end

// Owns the reachability background view; its `view` is an
// SBReachabilityBackgroundView containing _topWallpaperEffectView (upper half).
@interface SBReachabilityBackgroundViewController : UIViewController
@end

// The real wallpaper fetch API on iOS 14/17 is the SBWallpaperServerDelegate
// callback below (not a two-argument fetch method on SBWallpaperController).
// Declared here so the hook's block signature type-checks at compile time.
@protocol AxsReachWallWallpaperServerDelegate <NSObject>
- (void)wallpaperServer:(id)server
fetchOriginalImageDataForVariant:(NSInteger)variant
       completionHandler:(void (^)(NSData *_Nullable data))completionHandler;
@end

NS_ASSUME_NONNULL_END
