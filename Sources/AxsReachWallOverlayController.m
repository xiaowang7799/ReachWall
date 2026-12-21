#import "AxsReachWallOverlayController.h"

#import <stdarg.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>

#import "AxsReachWallConfig.h"
#import "AxsReachWallPreferences.h"
#import "AxsReachWallPrivate.h"
#import "AxsReachWallPaths.h"

static NSInteger const AxsReachWallHomeScreenWallpaperVariant = 1;

// Reachability's app card has rounded top corners, and the final Y offset can
// be a few points larger than the value reported mid-animation (observed 373
// -> 381 on iOS 17.3.1). Extend the wallpaper past the seam so the black
// system background never shows through the gap or the corners. The app card
// sits above the effect view in the hierarchy, so the extra strip is occluded.
static CGFloat const AxsReachWallSeamOverlap = 48.0;

// Wallpaper data is cached without touching the overlay singleton. The
// SBWallpaperController delegate hook can fire during SpringBoard startup,
// before it is safe to create UIKit objects from a tweak constructor.
static NSMutableDictionary<NSNumber *, NSData *> *axsWallpaperDataCache;
static dispatch_queue_t axsWallpaperCacheQueue;
static dispatch_once_t axsWallpaperCacheOnce;

#pragma mark - Diagnostics

// SpringBoard's syslog is awkward to read on-device, so mirror the handful of
// important state changes into a plain text file Filza can open. Any failure
// here is ignored: diagnostics must never be able to crash SpringBoard.
static void AXSLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[ReachWall] %@", message);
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

// Where the app's top edge ends up once Reachability is open (screen points).
static CGFloat axs_reachwall_appTop(void) {
    id manager = [NSClassFromString(@"SBReachabilityManager")
                  performSelector:@selector(sharedInstance)];
    double offset = 0;
    if ([manager respondsToSelector:@selector(effectiveReachabilityYOffset)]) {
        offset = (double)[(SBReachabilityManager *)manager effectiveReachabilityYOffset];
    }
    CGFloat height = UIScreen.mainScreen.bounds.size.height;
    if (!isfinite(offset) || offset < 80 || offset > height - 80) {
        offset = (double)height * 0.4;
    }
    return (CGFloat)offset;
}

#pragma mark - Wallpaper container

// Pinned to _topWallpaperEffectView. Reachability translates its whole window
// in a way UIKit's coordinate conversions do not see, so the content layers
// are placed using the measured "visible top strip" instead of plain bounds.
@interface AxsReachWallWallpaperContainer : UIView
@property (nonatomic, strong) CAGradientLayer *axs_gradientLayer;
@property (nonatomic, strong) UIImageView *axs_imageView;
@property (nonatomic, strong) UIView *axs_videoView;
- (CGRect)axs_reachwall_contentRect;
- (CGFloat)axs_reachwall_realTop;
@end

@implementation AxsReachWallWallpaperContainer

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.accessibilityElementsHidden = YES;
        [self setIsAccessibilityElement:NO];
        // Do NOT clip here. Reachability translates the whole window down by
        // appTop without UIKit reporting it, so the visible top strip lives at
        // NEGATIVE y in this container's coordinates. Clipping to bounds would
        // cut exactly the part we need to show. The content layers below clip
        // themselves to the measured strip instead.
        self.clipsToBounds = NO;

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

// Verified against MusicStuff/SpringBoard/MSReach.m (ReachPlayer-style tweak):
// Reachability moves the whole window down by the app's offset in a way UIKit's
// coordinate conversions do NOT see. The real on-screen top of a view pinned
// into that window is therefore `reported.origin.y + appTop` whenever UIKit
// still reports the untranslated geometry.
- (CGFloat)axs_reachwall_realTop {
    CGFloat appTop = axs_reachwall_appTop();
    CGFloat screenHeight = UIScreen.mainScreen.bounds.size.height;
    UIWindow *window = self.window;
    if (!window) return appTop;  // no window info yet: assume the hidden move

    id<UICoordinateSpace> space = (window.screen ?: UIScreen.mainScreen).coordinateSpace;
    CGRect reported = [self convertRect:self.bounds toCoordinateSpace:space];
    // "unmoved" covers both shapes seen in the wild:
    //  • iOS 16: UIKit reports the effect view as a short top strip (~78 pt).
    //  • iOS 17.3.1: UIKit reports a full-screen view (the window translation
    //    is applied below UIKit, so bounds stay 430x932).
    // In both cases the whole window has really been pushed down by appTop.
    BOOL unmoved = CGRectGetMaxY(reported) < appTop - 100 ||
                   reported.size.height >= screenHeight - 100;
    CGFloat realTop = reported.origin.y + (unmoved ? appTop : 0.0);
    if (!isfinite(realTop) || realTop < 0) realTop = appTop;
    return realTop;
}

- (CGRect)axs_reachwall_contentRect {
    CGRect bounds = self.bounds;
    CGFloat width = bounds.size.width;
    if (width < 10) return bounds;

    CGFloat appTop = axs_reachwall_appTop();
    CGFloat realTop = [self axs_reachwall_realTop];
    // The visible strip on screen is [0, appTop]. In this view's own
    // coordinates that is [-realTop, -realTop + appTop]. The overlap adds a
    // little extra below the seam to hide the system's black background.
    CGFloat y = -realTop;
    CGFloat h = appTop + AxsReachWallSeamOverlap;
    if (!isfinite(y) || !isfinite(h) || h < 80) return bounds;
    return CGRectMake(0.0, y, width, h);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect content = [self axs_reachwall_contentRect];
    self.axs_gradientLayer.frame = content;
    self.axs_imageView.frame = content;
    self.axs_videoView.frame = content;
    // AVPlayerLayer is a sublayer of videoView, not a subview.
    for (CALayer *layer in self.axs_videoView.layer.sublayers) {
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            layer.frame = self.axs_videoView.bounds;
        }
    }
}

@end

#pragma mark - Overlay controller

// Depth-first search for the first view of a given class (or whose class name
// contains `needle`), skipping the root. Used to find SBWallpaperEffectView
// when the private ivar is not reachable on this firmware.
static UIView *axs_reachwall_findSubview(UIView *root, Class cls, NSString *needle,
                                         UIView *exclude) {
    if (![root isKindOfClass:[UIView class]]) return nil;
    if (root != exclude) {
        if (cls && [root isKindOfClass:cls]) return root;
        if (needle && [NSStringFromClass(root.class) containsString:needle]) return root;
    }
    for (UIView *subview in root.subviews) {
        UIView *found = axs_reachwall_findSubview(subview, cls, needle, exclude);
        if (found) return found;
    }
    return nil;
}

@interface AxsReachWallOverlayController ()
@property (nonatomic, strong) AxsReachWallWallpaperContainer *wallpaperContainer;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *pinConstraints;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *playerLooper;
@property (nonatomic, assign, getter=isActive) BOOL active;
@property (nonatomic, assign) NSUInteger requestGeneration;
- (void)axs_reachwall_loadSystemWallpaper;
- (void)axs_reachwall_loadImageFromPath:(NSString *)path;
- (void)axs_reachwall_loadVideoFromPath:(NSString *)path;
- (AxsReachWallWallpaperContainer *)axs_reachwall_ensureContainer;
- (UIView *)axs_reachwall_topEffectViewIn:(UIView *)backgroundView
                                    source:(NSString * _Nullable * _Nullable)source;
- (void)axs_reachwall_preferencesDidChange:(NSNotification *)notification;
- (nullable UIImage *)axs_reachwall_liveSystemWallpaperImage;
- (void)axs_reachwall_showImage:(nullable UIImage *)image;
- (void)axs_reachwall_loadCurrentWallpaper;
- (void)axs_reachwall_stopVideo;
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

// _topWallpaperEffectView is the SBWallpaperEffectView iOS uses for the
// exposed upper area. MusicStuff/MSReach.m uses exactly this ivar and nothing
// else; a fallback is kept only so the tweak stays functional if it moves.
- (UIView *)axs_reachwall_topEffectViewIn:(UIView *)backgroundView
                                    source:(NSString * _Nullable * _Nullable)source {
    if (source) *source = @"fallback:bg";
    if (![backgroundView isKindOfClass:[UIView class]]) return nil;

    Ivar ivar = class_getInstanceVariable(object_getClass(backgroundView),
                                          "_topWallpaperEffectView");
    id candidate = ivar ? object_getIvar(backgroundView, ivar) : nil;
    if ([candidate isKindOfClass:[UIView class]]) {
        if (source) *source = @"ivar:_topWallpaperEffectView";
        return candidate;
    }

    UIView *found = axs_reachwall_findSubview(backgroundView,
                        NSClassFromString(@"SBWallpaperEffectView"),
                        @"WallpaperEffect", backgroundView);
    if (found) {
        if (source) *source = @"class:SBWallpaperEffectView";
        return found;
    }

    Ivar containerIvar = class_getInstanceVariable(object_getClass(backgroundView),
                                                   "_wallpaperContainerView");
    id container = containerIvar ? object_getIvar(backgroundView, containerIvar) : nil;
    if ([container isKindOfClass:[UIView class]]) {
        if (source) *source = @"ivar:_wallpaperContainerView";
        return container;
    }
    return backgroundView;
}

#pragma mark - Lifecycle

- (void)axs_reachwall_activateWithBackgroundView:(UIView *)backgroundView {
    if (![NSThread isMainThread]) {
        UIView *view = backgroundView;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf axs_reachwall_activateWithBackgroundView:view];
        });
        return;
    }
    if (![backgroundView isKindOfClass:[UIView class]]) return;

    @try {
        if (![[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_isEnabled]) {
            [self axs_reachwall_deactivate];
            return;
        }

        NSString *source = nil;
        UIView *topView = [self axs_reachwall_topEffectViewIn:backgroundView source:&source];
        AxsReachWallWallpaperContainer *container = [self axs_reachwall_ensureContainer];
        BOOL alreadyShowing = self.isActive && container.superview;
        self.active = YES;
        if (!alreadyShowing) self.requestGeneration += 1;

        // Pin with Auto Layout to the effect view's edges, exactly as the
        // verified ReachPlayer-style tweak does. Setting a frame by hand loses
        // against Reachability's own layout/transform passes.
        if (container.superview != topView) {
            if (self.pinConstraints.count) {
                [NSLayoutConstraint deactivateConstraints:self.pinConstraints];
            }
            self.pinConstraints = nil;
            [container removeFromSuperview];
            container.translatesAutoresizingMaskIntoConstraints = NO;
            [topView addSubview:container];
            self.pinConstraints = @[
                [container.topAnchor constraintEqualToAnchor:topView.topAnchor],
                [container.bottomAnchor constraintEqualToAnchor:topView.bottomAnchor],
                [container.leadingAnchor constraintEqualToAnchor:topView.leadingAnchor],
                [container.trailingAnchor constraintEqualToAnchor:topView.trailingAnchor]
            ];
            [NSLayoutConstraint activateConstraints:self.pinConstraints];
        }
        [topView bringSubviewToFront:container];
        [container setNeedsLayout];
        [container layoutIfNeeded];

        CGRect reported = CGRectZero;
        UIWindow *window = container.window;
        if (window) {
            reported = [container convertRect:container.bounds
                            toCoordinateSpace:(window.screen ?: UIScreen.mainScreen).coordinateSpace];
        }
        AXSLog(@"activate: bg=%@ top=%@ src=%@ topFrame=%@ win=%@ reported=%@ realTop=%.0f appTop=%.0f container=%@ content=%@ generation=%lu",
               NSStringFromClass(backgroundView.class), NSStringFromClass(topView.class),
               source ?: @"none", NSStringFromCGRect(topView.frame),
               NSStringFromClass(window.class), NSStringFromCGRect(reported),
               [container axs_reachwall_realTop], axs_reachwall_appTop(),
               NSStringFromCGRect(container.frame),
               NSStringFromCGRect([container axs_reachwall_contentRect]),
               (unsigned long)self.requestGeneration);

        if (!alreadyShowing) {
            [self axs_reachwall_loadCurrentWallpaper];
        }
    } @catch (NSException *exception) {
        AXSLog(@"activate exception: %@ %@", exception.name, exception.reason);
    }
}

- (void)axs_reachwall_refreshLayout {
    if (![NSThread isMainThread] || !self.isActive) return;
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    UIView *superview = container.superview;
    if (!superview) return;
    @try {
        // The container is pinned with Auto Layout; do not assign its frame
        // here or the constraints are broken. Reachability reorders its own
        // subviews during the animation, so also keep ours on top.
        [superview bringSubviewToFront:container];
        [container setNeedsLayout];
        [container layoutIfNeeded];
    } @catch (NSException *exception) {
        AXSLog(@"layout exception: %@ %@", exception.name, exception.reason);
    }
}

- (void)axs_reachwall_deactivate {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf axs_reachwall_deactivate];
        });
        return;
    }
    @try {
        self.active = NO;
        self.requestGeneration += 1;
        [self axs_reachwall_stopVideo];
        AxsReachWallWallpaperContainer *container = _wallpaperContainer;
        container.axs_imageView.image = nil;
        container.axs_imageView.hidden = YES;
        container.axs_videoView.hidden = YES;
        if (self.pinConstraints.count) {
            [NSLayoutConstraint deactivateConstraints:self.pinConstraints];
        }
        self.pinConstraints = nil;
        [container removeFromSuperview];
        AXSLog(@"deactivate");
    } @catch (NSException *exception) {
        AXSLog(@"deactivate exception: %@ %@", exception.name, exception.reason);
    }
}

- (void)axs_reachwall_stopVideo {
    [self.player pause];
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    self.playerLooper = nil;
    self.player = nil;
}

#pragma mark - Wallpaper loading

- (void)axs_reachwall_loadCurrentWallpaper {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    NSString *customPath = [config axs_reachwall_customWallpaperPathValue];
    if (customPath.length > 0) {
        AxsReachWallMediaType type = [config axs_reachwall_customWallpaperMediaType];
        AXSLog(@"load media type=%lu path=%@", (unsigned long)type, customPath.lastPathComponent);
        if (type == AxsReachWallMediaTypeVideo) {
            [self axs_reachwall_loadVideoFromPath:customPath];
        } else {
            [self axs_reachwall_loadImageFromPath:customPath];
        }
        return;
    }
    AXSLog(@"load media: system wallpaper");
    [self axs_reachwall_loadSystemWallpaper];
}

// Try to read the live wallpaper image directly from the wallpaper view. The
// delegate callback is not guaranteed to have fired (e.g. right after a
// respring), so this is a second source. All calls are runtime-guarded.
- (nullable UIImage *)axs_reachwall_liveSystemWallpaperImage {
    id controller = [objc_getClass("SBWallpaperController")
                     performSelector:@selector(sharedInstance)];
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
    AXSLog(@"showImage: %@ frame=%@", image ? @"ok" : @"nil",
           NSStringFromCGRect(container.axs_imageView.frame));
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
        // Wallpaper videos are silent by default, but the user can turn this
        // off in the PreferenceLoader panel at any time.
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
        AXSLog(@"showVideo: frame=%@ muted=%d",
               NSStringFromCGRect(container.axs_videoView.frame), player.muted);
    } @catch (NSException *exception) {
        AXSLog(@"video exception: %@ %@", exception.name, exception.reason);
        [self axs_reachwall_stopVideo];
        [self axs_reachwall_loadSystemWallpaper];
    }
}

@end
