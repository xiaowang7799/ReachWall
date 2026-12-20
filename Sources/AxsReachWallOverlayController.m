#import "AxsReachWallOverlayController.h"

#import <objc/runtime.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallPrivate.h"
#import "AxsReachWallPaths.h"

static NSInteger const AxsReachWallHomeScreenWallpaperVariant = 1;

@interface AxsReachWallOverlayController ()
@property (nonatomic, weak) UIWindow *reachabilityWindow;
@property (nonatomic, strong, nullable) UIImageView *wallpaperImageView;
@property (nonatomic, assign, getter=isActive) BOOL active;
@property (nonatomic, assign) NSUInteger requestGeneration;
// Raw wallpaper image data observed from the system wallpaper controller.
// A serial queue guards it because the hook may fire off the main thread.
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *wallpaperDataCache;
@property (nonatomic, strong) dispatch_queue_t cacheQueue;
- (void)axs_reachwall_loadSystemWallpaper;
- (void)axs_reachwall_loadImageFromPath:(NSString *)path;
@end

@implementation AxsReachWallOverlayController

+ (instancetype)axs_reachwall_shared {
    static AxsReachWallOverlayController *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _wallpaperDataCache = [NSMutableDictionary dictionary];
        _cacheQueue = dispatch_queue_create("com.axs.reachwall.wallpaper-cache",
                                            DISPATCH_QUEUE_CONCURRENT);
    }
    return self;
}

- (void)axs_reachwall_cacheWallpaperData:(NSData *)data forVariant:(NSInteger)variant {
    if (data.length == 0) return;
    dispatch_barrier_async(self.cacheQueue, ^{
        self.wallpaperDataCache[@(variant)] = data;
    });
}

- (NSData *)axs_reachwall_cachedWallpaperDataForVariant:(NSInteger)variant {
    __block NSData *data = nil;
    dispatch_sync(self.cacheQueue, ^{
        data = self.wallpaperDataCache[@(variant)];
    });
    return data;
}

- (void)axs_reachwall_setActive:(BOOL)active manager:(SBReachabilityManager *)manager {
    NSAssert([NSThread isMainThread], @"ReachWall must update UIKit on the main thread");
    self.active = active;
    self.requestGeneration += 1;

    if (!active) {
        [self.wallpaperImageView removeFromSuperview];
        self.wallpaperImageView.image = nil;
        self.reachabilityWindow = nil;
        return;
    }

    [self axs_reachwall_updateLayoutWithManager:manager];
    [self axs_reachwall_loadCurrentWallpaper];
}

- (void)axs_reachwall_updateLayoutWithManager:(SBReachabilityManager *)manager {
    NSAssert([NSThread isMainThread], @"ReachWall must update UIKit on the main thread");
    if (!self.isActive) {
        return;
    }

    // Both iOS 14 and iOS 17 store this as _reachabilityWindow. KVC also
    // avoids introducing a second window into SpringBoard's reachability stack.
    UIWindow *window = [manager valueForKey:@"reachabilityWindow"];
    if (![window isKindOfClass:[UIWindow class]]) {
        return;
    }
    self.reachabilityWindow = window;

    UIImageView *imageView = self.wallpaperImageView;
    if (!imageView) {
        imageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        imageView.contentMode = UIViewContentModeScaleAspectFill;
        imageView.clipsToBounds = YES;
        imageView.userInteractionEnabled = NO;
        imageView.accessibilityElementsHidden = YES;
        [imageView setIsAccessibilityElement:NO];
        self.wallpaperImageView = imageView;
    }
    if (imageView.superview != window) {
        [imageView removeFromSuperview];
        [window addSubview:imageView];
    }
    [window bringSubviewToFront:imageView];

    CGRect bounds = window.bounds;
    CGFloat offset = (CGFloat)manager.effectiveReachabilityYOffset;
    CGFloat visibleHeight = MAX(0.0, MIN(CGRectGetHeight(bounds), offset));
    imageView.frame = CGRectMake(CGRectGetMinX(bounds), CGRectGetMinY(bounds),
                                 CGRectGetWidth(bounds), visibleHeight);
}

- (void)axs_reachwall_loadCurrentWallpaper {
    NSString *customPath = [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_customWallpaperPathValue];
    if (customPath.length > 0) {
        [self axs_reachwall_loadImageFromPath:customPath];
        return;
    }
    [self axs_reachwall_loadSystemWallpaper];
}

- (void)axs_reachwall_loadSystemWallpaper {
    // iOS 14/17 do not expose a two-argument fetch method on
    // SBWallpaperController. The real image data arrives through the
    // SBWallpaperServerDelegate callback, which the tweak observes and caches.
    NSData *data = [self axs_reachwall_cachedWallpaperDataForVariant:AxsReachWallHomeScreenWallpaperVariant];
    if (data.length == 0) return;

    NSUInteger request = self.requestGeneration;
    __weak typeof(self) weakSelf = self;
    // Decode off the main thread to keep SpringBoard's gesture smooth.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = [UIImage imageWithData:data];
        dispatch_async(dispatch_get_main_queue(), ^{
            AxsReachWallOverlayController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isActive || request != strongSelf.requestGeneration) {
                return;
            }
            strongSelf.wallpaperImageView.image = image;
        });
    });
}

- (void)axs_reachwall_loadImageFromPath:(NSString *)path {
    if (path.length == 0) return;

    NSUInteger request = self.requestGeneration;
    __weak typeof(self) weakSelf = self;
    // The selected file lives on the same mobile-user volume as SpringBoard,
    // so reading it off-thread avoids blocking the reachability transition.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:NULL];
        UIImage *image = data.length > 0 ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AxsReachWallOverlayController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isActive || request != strongSelf.requestGeneration) {
                return;
            }
            if (image) {
                strongSelf.wallpaperImageView.image = image;
                return;
            }
            // The custom file may have been deleted or replaced with invalid
            // data. Fall back to the live system wallpaper instead of leaving
            // the reachability area blank.
            [strongSelf axs_reachwall_loadSystemWallpaper];
        });
    });
}

@end
