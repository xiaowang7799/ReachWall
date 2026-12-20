#import "AxsReachWallOverlayController.h"

#import <objc/runtime.h>
#import <AVFoundation/AVFoundation.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallPrivate.h"
#import "AxsReachWallPaths.h"

static NSInteger const AxsReachWallHomeScreenWallpaperVariant = 1;

@interface AxsReachWallOverlayController ()
@property (nonatomic, weak) UIWindow *reachabilityWindow;
// A single container hosts a gradient fallback plus either an image or video
// layer. The gradient guarantees the reachability area is never pure black.
@property (nonatomic, strong) UIView *wallpaperContainer;
@property (nonatomic, strong) CAGradientLayer *gradientLayer;
@property (nonatomic, strong) UIImageView *wallpaperImageView;
@property (nonatomic, strong) UIView *videoView;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *playerLooper;
@property (nonatomic, assign, getter=isActive) BOOL active;
@property (nonatomic, assign) NSUInteger requestGeneration;
// Raw wallpaper image data observed from the system wallpaper controller.
// A serial queue guards it because the hook may fire off the main thread.
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *wallpaperDataCache;
@property (nonatomic, strong) dispatch_queue_t cacheQueue;
- (void)axs_reachwall_loadSystemWallpaper;
- (void)axs_reachwall_loadImageFromPath:(NSString *)path;
- (void)axs_reachwall_loadVideoFromPath:(NSString *)path;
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

#pragma mark - Container setup

- (void)axs_reachwall_ensureContainerInWindow:(UIWindow *)window {
    UIView *container = self.wallpaperContainer;
    if (!container) {
        container = [[UIView alloc] initWithFrame:CGRectZero];
        container.userInteractionEnabled = NO;
        container.accessibilityElementsHidden = YES;
        [container setIsAccessibilityElement:NO];
        self.wallpaperContainer = container;

        // Gradient fallback: a soft blue tone reminiscent of a default
        // wallpaper. Always present beneath the image/video layers.
        CAGradientLayer *gradient = [CAGradientLayer layer];
        gradient.colors = @[
            (id)[UIColor colorWithRed:0.36 green:0.64 blue:0.96 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.16 green:0.36 blue:0.72 alpha:1.0].CGColor
        ];
        gradient.startPoint = CGPointMake(0.0, 0.0);
        gradient.endPoint = CGPointMake(1.0, 1.0);
        gradient.frame = container.bounds;
        [container.layer addSublayer:gradient];
        self.gradientLayer = gradient;

        UIImageView *imageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        imageView.contentMode = UIViewContentModeScaleAspectFill;
        imageView.clipsToBounds = YES;
        imageView.userInteractionEnabled = NO;
        imageView.accessibilityElementsHidden = YES;
        [imageView setIsAccessibilityElement:NO];
        imageView.hidden = YES;
        [container addSubview:imageView];
        self.wallpaperImageView = imageView;

        UIView *videoView = [[UIView alloc] initWithFrame:CGRectZero];
        videoView.userInteractionEnabled = NO;
        videoView.accessibilityElementsHidden = YES;
        [videoView setIsAccessibilityElement:NO];
        videoView.hidden = YES;
        videoView.clipsToBounds = YES;
        [container addSubview:videoView];
        self.videoView = videoView;
    }

    if (container.superview != window) {
        [container removeFromSuperview];
        [window addSubview:container];
    }
    [window bringSubviewToFront:container];
}

- (void)axs_reachwall_stopVideo {
    [self.player pause];
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    self.playerLooper = nil;
    self.player = nil;
}

#pragma mark - Lifecycle

- (void)axs_reachwall_setActive:(BOOL)active manager:(SBReachabilityManager *)manager {
    NSAssert([NSThread isMainThread], @"ReachWall must update UIKit on the main thread");
    self.active = active;
    self.requestGeneration += 1;

    if (!active) {
        [self axs_reachwall_stopVideo];
        self.wallpaperImageView.image = nil;
        self.wallpaperImageView.hidden = YES;
        self.videoView.hidden = YES;
        [self.wallpaperContainer removeFromSuperview];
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

    [self axs_reachwall_ensureContainerInWindow:window];

    UIView *container = self.wallpaperContainer;
    CGRect bounds = window.bounds;
    CGFloat offset = (CGFloat)manager.effectiveReachabilityYOffset;
    CGFloat visibleHeight = MAX(0.0, MIN(CGRectGetHeight(bounds), offset));
    container.frame = CGRectMake(CGRectGetMinX(bounds), CGRectGetMinY(bounds),
                                 CGRectGetWidth(bounds), visibleHeight);
    self.gradientLayer.frame = container.bounds;

    CGRect mediaFrame = container.bounds;
    self.wallpaperImageView.frame = mediaFrame;
    self.videoView.frame = mediaFrame;
    self.playerLayer.frame = mediaFrame;
}

#pragma mark - Wallpaper loading

- (void)axs_reachwall_loadCurrentWallpaper {
    NSString *customPath = [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_customWallpaperPathValue];
    if (customPath.length > 0) {
        AxsReachWallMediaType type = [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_customWallpaperMediaType];
        if (type == AxsReachWallMediaTypeVideo) {
            [self axs_reachwall_loadVideoFromPath:customPath];
        } else {
            [self axs_reachwall_loadImageFromPath:customPath];
        }
        return;
    }
    [self axs_reachwall_loadSystemWallpaper];
}

// Try to read the live wallpaper image directly from the wallpaper view. The
// delegate callback is not guaranteed to have fired (e.g. right after a
// respring), so this is a second source. All calls are runtime-guarded because
// the private API differs between iOS versions.
- (nullable UIImage *)axs_reachwall_liveSystemWallpaperImage {
    id controller = [objc_getClass("SBWallpaperController") performSelector:@selector(sharedInstance)];
    if (!controller) return nil;

    // iOS 17 exposes _wallpaperViewForVariant:; iOS 14 exposes wallpaperView:.
    NSArray *viewSelectors = @[@"_wallpaperViewForVariant:", @"wallpaperViewForVariant:", @"wallpaperView"];
    for (NSString *name in viewSelectors) {
        SEL sel = NSSelectorFromString(name);
        if (![controller respondsToSelector:sel]) continue;
        @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id view = [name containsString:@":"] ? [controller performSelector:sel withObject:@(AxsReachWallHomeScreenWallpaperVariant)]
                                                 : [controller performSelector:sel];
#pragma clang diagnostic pop
            if (!view) continue;
            // PBUIWallpaperView (iOS 17) and SBFWallpaperView (iOS 14) both
            // carry a wallpaperImage; try the common names.
            NSArray *imageKeys = @[@"wallpaperImage", @"untreatedWallpaperImage", @"image"];
            for (NSString *key in imageKeys) {
                id image = [view valueForKey:key];
                if ([image isKindOfClass:[UIImage class]]) return image;
            }
        } @catch (NSException *exception) {
            continue;
        }
    }
    return nil;
}

- (void)axs_reachwall_loadSystemWallpaper {
    // iOS 14/17 do not expose a two-argument fetch method on
    // SBWallpaperController. The real image data arrives through the
    // SBWallpaperServerDelegate callback, which the tweak observes and caches.
    NSData *data = [self axs_reachwall_cachedWallpaperDataForVariant:AxsReachWallHomeScreenWallpaperVariant];
    if (data.length == 0) {
        // Cache miss: try the live wallpaper view on this (main) thread. The
        // image is already decoded, so this is cheap and UIKit-safe.
        [self axs_reachwall_showImage:[self axs_reachwall_liveSystemWallpaperImage]];  // nil keeps the gradient fallback
        return;
    }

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
            [strongSelf axs_reachwall_showImage:image];
        });
    });
}

- (void)axs_reachwall_showImage:(nullable UIImage *)image {
    [self axs_reachwall_stopVideo];
    self.wallpaperImageView.image = image;
    self.wallpaperImageView.hidden = (image == nil);
    self.videoView.hidden = YES;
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
                [strongSelf axs_reachwall_showImage:image];
                return;
            }
            // Custom file missing or undecodable: fall back to the live system
            // wallpaper, then to the gradient (handled in loadSystemWallpaper).
            [strongSelf axs_reachwall_loadSystemWallpaper];
        });
    });
}

- (void)axs_reachwall_loadVideoFromPath:(NSString *)path {
    if (path.length == 0) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [self axs_reachwall_loadSystemWallpaper];
        return;
    }

    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    AVQueuePlayer *player = [[AVQueuePlayer alloc] init];
    AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:player templateItem:item];

    [self axs_reachwall_stopVideo];
    self.player = player;
    self.playerLooper = looper;

    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
    layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    layer.frame = self.videoView.bounds;
    [self.videoView.layer addSublayer:layer];
    self.playerLayer = layer;

    self.wallpaperImageView.hidden = YES;
    self.wallpaperImageView.image = nil;
    self.videoView.hidden = NO;
    [player play];
}

@end
