#import "AxsReachWallOverlayController.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallPrivate.h"
#import "AxsReachWallPaths.h"

static NSInteger const AxsReachWallHomeScreenWallpaperVariant = 1;

// Container that keeps its image/video/gradient layers pinned to its bounds.
// The container itself is sized by Auto Layout; its sublayers use frames, so
// they must be refreshed whenever the container's bounds change.
@interface AxsReachWallWallpaperContainer : UIView
@property (nonatomic, strong) CAGradientLayer *axs_gradientLayer;
@property (nonatomic, strong) UIImageView *axs_imageView;
@property (nonatomic, strong) UIView *axs_videoView;
@end

@implementation AxsReachWallWallpaperContainer

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.accessibilityElementsHidden = YES;
        [self setIsAccessibilityElement:NO];

        // Gradient fallback: a soft blue tone reminiscent of a default
        // wallpaper. Always beneath the image/video layers.
        CAGradientLayer *gradient = [CAGradientLayer layer];
        gradient.colors = @[
            (id)[UIColor colorWithRed:0.36 green:0.64 blue:0.96 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.16 green:0.36 blue:0.72 alpha:1.0].CGColor
        ];
        gradient.startPoint = CGPointMake(0.0, 0.0);
        gradient.endPoint = CGPointMake(1.0, 1.0);
        [self.layer addSublayer:gradient];
        self.axs_gradientLayer = gradient;

        UIImageView *imageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        imageView.contentMode = UIViewContentModeScaleAspectFill;
        imageView.clipsToBounds = YES;
        imageView.userInteractionEnabled = NO;
        imageView.accessibilityElementsHidden = YES;
        [imageView setIsAccessibilityElement:NO];
        imageView.hidden = YES;
        [self addSubview:imageView];
        self.axs_imageView = imageView;

        UIView *videoView = [[UIView alloc] initWithFrame:CGRectZero];
        videoView.userInteractionEnabled = NO;
        videoView.accessibilityElementsHidden = YES;
        [videoView setIsAccessibilityElement:NO];
        videoView.hidden = YES;
        videoView.clipsToBounds = YES;
        [self addSubview:videoView];
        self.axs_videoView = videoView;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    self.axs_gradientLayer.frame = bounds;
    self.axs_imageView.frame = bounds;
    self.axs_videoView.frame = bounds;
    // AVPlayerLayer is a sublayer of videoView, not a subview.
    for (CALayer *layer in self.axs_videoView.layer.sublayers) {
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            layer.frame = self.axs_videoView.bounds;
        }
    }
}

@end

@interface AxsReachWallOverlayController ()
@property (nonatomic, weak) UIView *topWallpaperEffectView;
@property (nonatomic, strong) AxsReachWallWallpaperContainer *wallpaperContainer;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *playerLooper;
@property (nonatomic, assign, getter=isActive) BOOL active;
@property (nonatomic, assign) NSUInteger requestGeneration;
// Raw wallpaper image data observed from the system wallpaper controller.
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
        // Create the container up front so content can be loaded regardless of
        // whether attach (viewWillAppear) or setActive (reachability toggle) fires first.
        _wallpaperContainer = [[AxsReachWallWallpaperContainer alloc] initWithFrame:CGRectZero];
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

#pragma mark - Attachment to the upper-half wallpaper view

- (void)axs_reachwall_attachToBackgroundView:(UIView *)backgroundView {
    NSAssert([NSThread isMainThread], @"ReachWall must update UIKit on the main thread");
    if (![backgroundView isKindOfClass:[UIView class]]) return;

    // The upper half of the reachability UI is _topWallpaperEffectView inside
    // SBReachabilityBackgroundView. Attaching to the reachabilityWindow instead
    // lands in the lower half, which is why the video appeared there.
    UIView *topView = nil;
    @try {
        topView = [backgroundView valueForKey:@"_topWallpaperEffectView"];
    } @catch (NSException *exception) {
        topView = nil;
    }
    if (![topView isKindOfClass:[UIView class]]) topView = backgroundView;
    self.topWallpaperEffectView = topView;

    AxsReachWallWallpaperContainer *container = self.wallpaperContainer;
    [NSLayoutConstraint deactivateConstraints:container.constraints];
    if (container.superview != topView) {
        [container removeFromSuperview];
        [topView addSubview:container];
    }
    [topView bringSubviewToFront:container];

    // Pin the container to all four edges so it tracks the effect view's size
    // through rotations and reachability transitions.
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [container.topAnchor constraintEqualToAnchor:topView.topAnchor constant:0.0],
        [container.bottomAnchor constraintEqualToAnchor:topView.bottomAnchor constant:0.0],
        [container.leadingAnchor constraintEqualToAnchor:topView.leadingAnchor constant:0.0],
        [container.trailingAnchor constraintEqualToAnchor:topView.trailingAnchor constant:0.0]
    ]];
    [container layoutIfNeeded];

    // If setActive fired before the view appeared, content was loaded into the
    // (then detached) container and is already retained. Re-trigger the load so
    // asynchronous image decoding re-applies to the now-attached container.
    if (self.isActive) {
        [self axs_reachwall_loadCurrentWallpaper];
    }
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
        self.wallpaperContainer.axs_imageView.image = nil;
        self.wallpaperContainer.axs_imageView.hidden = YES;
        self.wallpaperContainer.axs_videoView.hidden = YES;
        [self.wallpaperContainer removeFromSuperview];
        self.topWallpaperEffectView = nil;
        return;
    }

    [self axs_reachwall_loadCurrentWallpaper];
}

#pragma mark - Wallpaper loading

- (void)axs_reachwall_loadCurrentWallpaper {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    NSString *customPath = [config axs_reachwall_customWallpaperPathValue];
    if (customPath.length > 0) {
        if ([config axs_reachwall_customWallpaperMediaType] == AxsReachWallMediaTypeVideo) {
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
// respring), so this is a second source. All calls are runtime-guarded.
- (nullable UIImage *)axs_reachwall_liveSystemWallpaperImage {
    id controller = [objc_getClass("SBWallpaperController") performSelector:@selector(sharedInstance)];
    if (!controller) return nil;

    SEL sel = NSSelectorFromString(@"_wallpaperViewForVariant:");
    if (![controller respondsToSelector:sel]) return nil;
    @try {
        id (*msgSend)(id, SEL, long long) = (id (*)(id, SEL, long long))objc_msgSend;
        id view = msgSend(controller, sel, (long long)AxsReachWallHomeScreenWallpaperVariant);
        if (!view) return nil;
        for (NSString *key in @[@"wallpaperImage", @"untreatedWallpaperImage"]) {
            id image = [view valueForKey:key];
            if ([image isKindOfClass:[UIImage class]]) return image;
        }
    } @catch (NSException *exception) {
        return nil;
    }
    return nil;
}

- (void)axs_reachwall_loadSystemWallpaper {
    NSData *data = [self axs_reachwall_cachedWallpaperDataForVariant:AxsReachWallHomeScreenWallpaperVariant];
    if (data.length == 0) {
        // Cache miss: try the live wallpaper view on this (main) thread. The
        // image is already decoded, so this is cheap and UIKit-safe.
        [self axs_reachwall_showImage:[self axs_reachwall_liveSystemWallpaperImage]];
        return;
    }

    NSUInteger request = self.requestGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = [UIImage imageWithData:data];
        dispatch_async(dispatch_get_main_queue(), ^{
            AxsReachWallOverlayController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isActive || request != strongSelf.requestGeneration) return;
            [strongSelf axs_reachwall_showImage:image];
        });
    });
}

- (void)axs_reachwall_showImage:(nullable UIImage *)image {
    [self axs_reachwall_stopVideo];
    AxsReachWallWallpaperContainer *container = self.wallpaperContainer;
    container.axs_imageView.image = image;
    container.axs_imageView.hidden = (image == nil);
    container.axs_videoView.hidden = YES;
}

- (void)axs_reachwall_loadImageFromPath:(NSString *)path {
    if (path.length == 0) return;

    NSUInteger request = self.requestGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:NULL];
        UIImage *image = data.length > 0 ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AxsReachWallOverlayController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isActive || request != strongSelf.requestGeneration) return;
            if (image) {
                [strongSelf axs_reachwall_showImage:image];
                return;
            }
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

    AxsReachWallWallpaperContainer *container = self.wallpaperContainer;
    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
    layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    layer.frame = container.axs_videoView.bounds;
    [container.axs_videoView.layer addSublayer:layer];
    self.playerLayer = layer;

    container.axs_imageView.hidden = YES;
    container.axs_imageView.image = nil;
    container.axs_videoView.hidden = NO;
    [player play];
}

@end
