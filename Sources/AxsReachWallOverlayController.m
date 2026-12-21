#import "AxsReachWallOverlayController.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallPreferences.h"
#import "AxsReachWallPrivate.h"
#import "AxsReachWallPaths.h"

static NSInteger const AxsReachWallHomeScreenWallpaperVariant = 1;

// Wallpaper data is cached without touching the overlay singleton. The
// SBWallpaperController delegate hook can fire during SpringBoard startup,
// before it is safe to create UIKit objects from a tweak constructor.
static NSMutableDictionary<NSNumber *, NSData *> *axsWallpaperDataCache;
static dispatch_queue_t axsWallpaperCacheQueue;
static dispatch_once_t axsWallpaperCacheOnce;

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
@property (nonatomic, strong) UIWindow *axsWindow;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *playerLooper;
@property (nonatomic, assign, getter=isActive) BOOL active;
@property (nonatomic, assign) NSUInteger requestGeneration;
@property (nonatomic, assign) BOOL suppressReloadOnAttach;
- (void)axs_reachwall_loadSystemWallpaper;
- (void)axs_reachwall_loadImageFromPath:(NSString *)path;
- (void)axs_reachwall_loadVideoFromPath:(NSString *)path;
- (AxsReachWallWallpaperContainer *)axs_reachwall_ensureContainer;
- (UIWindow *)axs_reachwall_ensureWindow;
- (CGFloat)axs_reachwall_reachabilityOffset;
- (void)axs_reachwall_preferencesDidChange:(NSNotification *)notification;
- (UIView *)axs_reachwall_findTopWallpaperViewInView:(UIView *)root;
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
        // Do not create UIKit objects here. The singleton may be reached from
        // SpringBoard hooks that run before UIKit is fully initialised, which
        // can crash SpringBoard and drop the device into Safe Mode.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_reachwall_preferencesDidChange:)
                                                     name:AxsReachWallPreferencesChanged
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

+ (void)axs_reachwall_cacheWallpaperData:(NSData *)data forVariant:(NSInteger)variant {
    if (data.length == 0) return;
    dispatch_once(&axsWallpaperCacheOnce, ^{
        axsWallpaperDataCache = [NSMutableDictionary dictionary];
        axsWallpaperCacheQueue = dispatch_queue_create("com.axs.reachwall.wallpaper-cache",
                                                       DISPATCH_QUEUE_CONCURRENT);
    });
    dispatch_barrier_async(axsWallpaperCacheQueue, ^{
        axsWallpaperDataCache[@(variant)] = data;
    });
}

- (NSData *)axs_reachwall_cachedWallpaperDataForVariant:(NSInteger)variant {
    if (!axsWallpaperCacheQueue) return nil;
    __block NSData *data = nil;
    dispatch_sync(axsWallpaperCacheQueue, ^{
        data = axsWallpaperDataCache[@(variant)];
    });
    return data;
}

- (AxsReachWallWallpaperContainer *)axs_reachwall_ensureContainer {
    if (!_wallpaperContainer) {
        _wallpaperContainer = [[AxsReachWallWallpaperContainer alloc] initWithFrame:CGRectZero];
    }
    return _wallpaperContainer;
}

- (UIWindow *)axs_reachwall_ensureWindow {
    if (_axsWindow) return _axsWindow;

    UIApplication *app = [UIApplication sharedApplication];
    UIWindowScene *scene = nil;
    for (UIScene *candidate in app.connectedScenes) {
        if ([candidate isKindOfClass:[UIWindowScene class]] &&
            candidate.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)candidate;
            break;
        }
    }
    if (!scene) {
        for (UIScene *candidate in app.connectedScenes) {
            if ([candidate isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)candidate;
                break;
            }
        }
    }
    if (!scene) return nil;

    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    // Above the Reachability background window, which is opaque and would
    // otherwise hide this window completely.
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = [UIColor clearColor];
    window.userInteractionEnabled = NO;
    window.hidden = YES;
    _axsWindow = window;
    return window;
}

- (CGFloat)axs_reachwall_reachabilityOffset {
    SBReachabilityManager *manager = (SBReachabilityManager *)
        [NSClassFromString(@"SBReachabilityManager") performSelector:@selector(sharedInstance)];
    CGFloat offset = 0;
    if ([manager respondsToSelector:@selector(effectiveReachabilityYOffset)]) {
        offset = (CGFloat)[manager effectiveReachabilityYOffset];
    }
    CGFloat height = UIScreen.mainScreen.bounds.size.height;
    if (offset < 80 || offset > height - 80) offset = height * 0.4;
    return offset;
}

- (void)axs_reachwall_preferencesDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf axs_reachwall_preferencesDidChange:notification];
        });
        return;
    }
    self.player.muted = [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_isVideoMuted];
}

#pragma mark - Attachment to the upper-half wallpaper view

- (void)axs_reachwall_attachToBackgroundView:(UIView *)backgroundView {
    if (![NSThread isMainThread]) {
        UIView *view = backgroundView;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf axs_reachwall_attachToBackgroundView:view];
        });
        return;
    }
    if (![backgroundView isKindOfClass:[UIView class]]) return;
    // Once the dedicated top-area window exists, never move the container back
    // into a private Reachability view.
    if (_axsWindow) return;

    @try {
        // The upper half of the reachability UI is _topWallpaperEffectView
        // inside SBReachabilityBackgroundView. object_getIvar does not throw
        // when the ivar is missing, unlike KVC valueForKey:.
        UIView *topView = nil;
        Ivar ivar = class_getInstanceVariable(object_getClass(backgroundView), "_topWallpaperEffectView");
        id candidate = ivar ? object_getIvar(backgroundView, ivar) : nil;
        if ([candidate isKindOfClass:[UIView class]]) topView = candidate;
        if (![topView isKindOfClass:[UIView class]]) topView = backgroundView;
        self.topWallpaperEffectView = topView;

        AxsReachWallWallpaperContainer *container = [self axs_reachwall_ensureContainer];
        [NSLayoutConstraint deactivateConstraints:container.constraints];
        if (container.superview != topView) {
            [container removeFromSuperview];
            [topView addSubview:container];
        }
        [topView bringSubviewToFront:container];

        // Pin the container to all four edges so it tracks the effect view's
        // size through rotations and reachability transitions.
        container.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint activateConstraints:@[
            [container.topAnchor constraintEqualToAnchor:topView.topAnchor constant:0.0],
            [container.bottomAnchor constraintEqualToAnchor:topView.bottomAnchor constant:0.0],
            [container.leadingAnchor constraintEqualToAnchor:topView.leadingAnchor constant:0.0],
            [container.trailingAnchor constraintEqualToAnchor:topView.trailingAnchor constant:0.0]
        ]];
        [container layoutIfNeeded];

        // If setActive fired before the view appeared, content was loaded into
        // the (then detached) container and is already retained. Re-trigger the
        // load so async decoding re-applies to the now-attached container.
        if (self.isActive && !self.suppressReloadOnAttach) {
            [self axs_reachwall_loadCurrentWallpaper];
        }
    } @catch (__unused NSException *exception) {
        // Never let an exception from a private SpringBoard view escape into
        // SpringBoard: that is what triggers Safe Mode.
    }
}

- (UIView *)axs_reachwall_findTopWallpaperViewInView:(UIView *)root {
    if (![root isKindOfClass:[UIView class]]) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(root), "_topWallpaperEffectView");
    if (ivar) {
        id candidate = object_getIvar(root, ivar);
        if ([candidate isKindOfClass:[UIView class]]) return candidate;
    }
    for (UIView *subview in root.subviews) {
        UIView *found = [self axs_reachwall_findTopWallpaperViewInView:subview];
        if (found) return found;
    }
    return nil;
}

- (void)axs_reachwall_attachToReachabilityWindowIfNeeded {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf axs_reachwall_attachToReachabilityWindowIfNeeded];
        });
        return;
    }

    AxsReachWallWallpaperContainer *container = [self axs_reachwall_ensureContainer];
    if (_axsWindow) return;
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        Class reachClass = NSClassFromString(@"SBReachabilityWindow");
        UIView *topView = nil;
        UIWindow *reachWindow = nil;

        // UIApplication.windows is deprecated since iOS 15; collect windows
        // through the connected window scenes instead.
        NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
        for (UIScene *scene in app.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
            }
        }

        for (UIWindow *window in windows) {
            BOOL isReach = (reachClass && [window isKindOfClass:reachClass]) ||
                           [NSStringFromClass(window.class) containsString:@"Reachability"];
            if (isReach && !reachWindow) reachWindow = window;
            UIView *found = [self axs_reachwall_findTopWallpaperViewInView:window];
            if (found && isReach) {
                topView = found;
                break;
            }
        }

        if (topView) {
            self.suppressReloadOnAttach = YES;
            [self axs_reachwall_attachToBackgroundView:topView];
            self.suppressReloadOnAttach = NO;
            return;
        }

        // Last resort: pin the container to the exposed top area of the
        // reachability window using the reported Y offset. This guarantees the
        // wallpaper never lands in the lower (app) half.
        if (!reachWindow || container.superview) return;
        [container removeFromSuperview];
        [reachWindow addSubview:container];
        [reachWindow bringSubviewToFront:container];

        SBReachabilityManager *manager = (SBReachabilityManager *)
            [NSClassFromString(@"SBReachabilityManager") performSelector:@selector(sharedInstance)];
        CGFloat offset = 0;
        if ([manager respondsToSelector:@selector(effectiveReachabilityYOffset)]) {
            offset = (CGFloat)[manager effectiveReachabilityYOffset];
        }
        CGFloat screenHeight = UIScreen.mainScreen.bounds.size.height;
        if (offset < 80 || offset > screenHeight - 80) offset = screenHeight * 0.4;

        container.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint activateConstraints:@[
            [container.topAnchor constraintEqualToAnchor:reachWindow.topAnchor constant:0.0],
            [container.leadingAnchor constraintEqualToAnchor:reachWindow.leadingAnchor constant:0.0],
            [container.trailingAnchor constraintEqualToAnchor:reachWindow.trailingAnchor constant:0.0],
            [container.heightAnchor constraintEqualToConstant:offset]
        ]];
        [container layoutIfNeeded];
    } @catch (__unused NSException *exception) {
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
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf axs_reachwall_setActive:active manager:manager];
        });
        return;
    }

    @try {
        AxsReachWallWallpaperContainer *container = [self axs_reachwall_ensureContainer];
        self.active = active;
        self.requestGeneration += 1;

        if (!active) {
            [self axs_reachwall_stopVideo];
            container.axs_imageView.image = nil;
            container.axs_imageView.hidden = YES;
            container.axs_videoView.hidden = YES;
            [container removeFromSuperview];
            self.axsWindow.hidden = YES;
            self.topWallpaperEffectView = nil;
            return;
        }

        // Use a dedicated top-area window. Private Reachability views differ
        // across iOS builds and kept placing the media in the lower (app) half;
        // an explicit window with the reported Y offset always lands in the
        // exposed upper area.
        UIWindow *window = [self axs_reachwall_ensureWindow];
        if (window) {
            CGRect bounds = window.windowScene.coordinateSpace.bounds;
            if (CGRectIsEmpty(bounds)) bounds = UIScreen.mainScreen.bounds;
            window.frame = CGRectMake(bounds.origin.x, bounds.origin.y,
                                      bounds.size.width,
                                      [self axs_reachwall_reachabilityOffset]);
            [container removeFromSuperview];
            container.frame = window.bounds;
            container.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                         UIViewAutoresizingFlexibleHeight;
            [window addSubview:container];
            [window bringSubviewToFront:container];
            [container layoutIfNeeded];
            window.hidden = NO;
        } else {
            [self axs_reachwall_attachToReachabilityWindowIfNeeded];
        }
        [self axs_reachwall_loadCurrentWallpaper];
    } @catch (__unused NSException *exception) {
        // Keep SpringBoard alive even if a media operation unexpectedly throws.
    }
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
    } @catch (__unused NSException *exception) {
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
    AxsReachWallWallpaperContainer *container = [self axs_reachwall_ensureContainer];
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

    @try {
        AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
        AVQueuePlayer *player = [[AVQueuePlayer alloc] init];
        AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:player templateItem:item];
        // Wallpaper videos should be silent by default, but the user can turn
        // this off in the PreferenceLoader panel at any time.
        player.muted = [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_isVideoMuted];

        [self axs_reachwall_stopVideo];
        self.player = player;
        self.playerLooper = looper;

        AxsReachWallWallpaperContainer *container = [self axs_reachwall_ensureContainer];
        AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
        layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        layer.frame = container.axs_videoView.bounds;
        [container.axs_videoView.layer addSublayer:layer];
        self.playerLayer = layer;

        container.axs_imageView.hidden = YES;
        container.axs_imageView.image = nil;
        container.axs_videoView.hidden = NO;
        [player play];
    } @catch (__unused NSException *exception) {
        [self axs_reachwall_stopVideo];
        [self axs_reachwall_loadSystemWallpaper];
    }
}

@end
