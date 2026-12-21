#import "AxsReachWallOverlayController.h"

#import <stdarg.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <net/if.h>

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

#pragma mark - Network speed

static uint64_t axs_reachwall_networkBytes(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0 || !list) return 0;
    uint64_t total = 0;
    for (struct ifaddrs *cursor = list; cursor; cursor = cursor->ifa_next) {
        if (cursor->ifa_addr && cursor->ifa_addr->sa_family == AF_LINK && cursor->ifa_data) {
            struct if_data *data = (struct if_data *)cursor->ifa_data;
            total += (uint64_t)data->ifi_ibytes + (uint64_t)data->ifi_obytes;
        }
    }
    freeifaddrs(list);
    return total;
}

static NSString *axs_reachwall_formatSpeed(uint64_t bytes) {
    double value = (double)bytes;
    if (value < 1024.0) return [NSString stringWithFormat:@"%.0f B/s", value];
    value /= 1024.0;
    if (value < 1024.0) return [NSString stringWithFormat:@"%.1f KB/s", value];
    value /= 1024.0;
    return [NSString stringWithFormat:@"%.1f MB/s", value];
}

#pragma mark - MediaRemote (display only)

typedef void (*AXSMRGetNowPlayingInfo)(dispatch_queue_t, void (^)(CFDictionaryRef));
static AXSMRGetNowPlayingInfo axs_reachwall_mrGetInfo(void) {
    static AXSMRGetNowPlayingInfo function = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
                              RTLD_NOW);
        if (handle) {
            function = (AXSMRGetNowPlayingInfo)dlsym(handle, "MRMediaRemoteGetNowPlayingInfo");
        }
    });
    return function;
}

#pragma mark - Wallpaper container

// Pinned to _topWallpaperEffectView. Reachability translates its whole window
// in a way UIKit's coordinate conversions do not see, so the content layers
// are placed using the measured "visible top strip" instead of plain bounds.
@interface AxsReachWallWallpaperContainer : UIView
@property (nonatomic, strong) CAGradientLayer *axs_gradientLayer;
@property (nonatomic, strong) UIImageView *axs_imageView;
@property (nonatomic, strong) UIView *axs_videoView;
// Effects, above the media but below the text overlays.
@property (nonatomic, strong) UIVisualEffectView *axs_blurView;
@property (nonatomic, strong) UIView *axs_dimView;
@property (nonatomic, strong) CAGradientLayer *axs_vignetteLayer;
// Overlays.
@property (nonatomic, strong) UIView *axs_infoBar;
@property (nonatomic, strong) UILabel *axs_infoLabel;
@property (nonatomic, strong) UIView *axs_musicBar;
@property (nonatomic, strong) UIImageView *axs_artworkView;
@property (nonatomic, strong) UILabel *axs_musicTitleLabel;
@property (nonatomic, strong) UILabel *axs_musicArtistLabel;
@property (nonatomic, strong) UIView *axs_quickBar;
@property (nonatomic, strong) NSArray<UIImageView *> *axs_quickIcons;
- (CGRect)axs_reachwall_contentRect;   // media strip, extends past the seam
- (CGRect)axs_reachwall_visibleRect;   // on-screen strip, for the overlays
- (CGFloat)axs_reachwall_realTop;
- (void)axs_reachwall_applyConfiguration;
- (void)axs_reachwall_updateInfoBar;
- (void)axs_reachwall_updateMusic:(nullable NSDictionary *)info;
- (NSInteger)axs_reachwall_quickIndexAtPoint:(CGPoint)point;
- (void)axs_reachwall_setQuickIndexHighlighted:(NSInteger)index;
@end

static UIView *axs_reachwall_barBackground(void) {
    UIView *view = [[UIView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.34];
    view.layer.cornerRadius = 10.0;
    view.clipsToBounds = YES;
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
    [view setIsAccessibilityElement:NO];
    return view;
}

@implementation AxsReachWallWallpaperContainer

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.accessibilityElementsHidden = YES;
        [self setIsAccessibilityElement:NO];
        // Do NOT clip here. Reachability translates the whole window down by
        // appTop without UIKit reporting it, so the visible top strip lives at
        // NEGATIVE y in this container's coordinates.
        self.clipsToBounds = NO;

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
        imageView.hidden = YES;
        [self addSubview:imageView];
        self.axs_imageView = imageView;

        UIView *videoView = [[UIView alloc] initWithFrame:CGRectZero];
        videoView.userInteractionEnabled = NO;
        videoView.hidden = YES;
        videoView.clipsToBounds = YES;
        [self addSubview:videoView];
        self.axs_videoView = videoView;

        UIVisualEffectView *blur = [[UIVisualEffectView alloc]
            initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
        blur.userInteractionEnabled = NO;
        blur.alpha = 0.0;
        [self addSubview:blur];
        self.axs_blurView = blur;

        UIView *dim = [[UIView alloc] initWithFrame:CGRectZero];
        dim.backgroundColor = UIColor.blackColor;
        dim.userInteractionEnabled = NO;
        dim.alpha = 0.0;
        [self addSubview:dim];
        self.axs_dimView = dim;

        CAGradientLayer *vignette = [CAGradientLayer layer];
        vignette.colors = @[
            (id)[UIColor colorWithWhite:0.0 alpha:0.42].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.42].CGColor
        ];
        vignette.locations = @[@0.0, @0.22, @0.78, @1.0];
        vignette.startPoint = CGPointMake(0.5, 0.0);
        vignette.endPoint = CGPointMake(0.5, 1.0);
        vignette.opacity = 0.0;
        [self.layer addSublayer:vignette];
        self.axs_vignetteLayer = vignette;

        UIView *infoBar = axs_reachwall_barBackground();
        UILabel *infoLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        infoLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        infoLabel.textColor = UIColor.whiteColor;
        infoLabel.textAlignment = NSTextAlignmentCenter;
        infoLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        infoLabel.userInteractionEnabled = NO;
        [infoBar addSubview:infoLabel];
        [self addSubview:infoBar];
        self.axs_infoBar = infoBar;
        self.axs_infoLabel = infoLabel;

        UIView *musicBar = axs_reachwall_barBackground();
        UIImageView *artwork = [[UIImageView alloc] initWithFrame:CGRectZero];
        artwork.contentMode = UIViewContentModeScaleAspectFill;
        artwork.clipsToBounds = YES;
        artwork.layer.cornerRadius = 5.0;
        artwork.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        artwork.userInteractionEnabled = NO;
        [musicBar addSubview:artwork];
        UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
        title.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        title.textColor = UIColor.whiteColor;
        title.lineBreakMode = NSLineBreakByTruncatingTail;
        title.userInteractionEnabled = NO;
        [musicBar addSubview:title];
        UILabel *artist = [[UILabel alloc] initWithFrame:CGRectZero];
        artist.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
        artist.textColor = [UIColor colorWithWhite:1.0 alpha:0.72];
        artist.lineBreakMode = NSLineBreakByTruncatingTail;
        artist.userInteractionEnabled = NO;
        [musicBar addSubview:artist];
        [self addSubview:musicBar];
        self.axs_musicBar = musicBar;
        self.axs_artworkView = artwork;
        self.axs_musicTitleLabel = title;
        self.axs_musicArtistLabel = artist;

        // Four round quick-action buttons: pause/resume, next wallpaper, mute
        // and blur. They are drawn as plain views (the container ignores
        // touches); SpringBoard's sendEvent: hook hit-tests them manually.
        UIView *quickBar = [[UIView alloc] initWithFrame:CGRectZero];
        quickBar.userInteractionEnabled = NO;
        quickBar.accessibilityElementsHidden = YES;
        [quickBar setIsAccessibilityElement:NO];
        NSMutableArray<UIImageView *> *icons = [NSMutableArray array];
        NSArray<NSString *> *symbols = @[@"pause.fill", @"forward.fill",
                                         @"speaker.slash.fill", @"wand.and.rays"];
        for (NSUInteger i = 0; i < symbols.count; i++) {
            UIView *circle = [[UIView alloc] initWithFrame:CGRectZero];
            circle.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.34];
            circle.layer.cornerRadius = 18.0;
            circle.userInteractionEnabled = NO;
            UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectZero];
            icon.contentMode = UIViewContentModeScaleAspectFit;
            icon.tintColor = UIColor.whiteColor;
            UIImage *image = [UIImage systemImageNamed:symbols[i]];
            icon.image = image ?: [UIImage systemImageNamed:@"circle.fill"];
            icon.userInteractionEnabled = NO;
            [circle addSubview:icon];
            [quickBar addSubview:circle];
            [icons addObject:icon];
        }
        [self addSubview:quickBar];
        self.axs_quickBar = quickBar;
        self.axs_quickIcons = icons;
        quickBar.hidden = YES;
    }
    return self;
}

- (NSInteger)axs_reachwall_quickIndexAtPoint:(CGPoint)point {
    if (self.axs_quickBar.hidden) return -1;
    for (NSUInteger i = 0; i < self.axs_quickBar.subviews.count; i++) {
        UIView *circle = self.axs_quickBar.subviews[i];
        CGRect frame = [circle convertRect:circle.bounds toView:self];
        if (CGRectContainsPoint(CGRectInset(frame, -6.0, -6.0), point)) return (NSInteger)i;
    }
    return -1;
}

- (void)axs_reachwall_setQuickIndexHighlighted:(NSInteger)index {
    for (NSUInteger i = 0; i < self.axs_quickBar.subviews.count; i++) {
        UIView *circle = self.axs_quickBar.subviews[i];
        circle.backgroundColor = (i == (NSUInteger)index)
            ? [UIColor colorWithWhite:1.0 alpha:0.38]
            : [UIColor colorWithWhite:0.0 alpha:0.34];
    }
}

// Verified against MusicStuff/SpringBoard/MSReach.m (ReachPlayer-style tweak):
// Reachability moves the whole window down by the app's offset in a way UIKit's
// coordinate conversions do NOT see.
- (CGFloat)axs_reachwall_realTop {
    CGFloat appTop = axs_reachwall_appTop();
    CGFloat screenHeight = UIScreen.mainScreen.bounds.size.height;
    UIWindow *window = self.window;
    if (!window) return appTop;

    id<UICoordinateSpace> space = (window.screen ?: UIScreen.mainScreen).coordinateSpace;
    CGRect reported = [self convertRect:self.bounds toCoordinateSpace:space];
    BOOL unmoved = CGRectGetMaxY(reported) < appTop - 100 ||
                   reported.size.height >= screenHeight - 100;
    CGFloat realTop = reported.origin.y + (unmoved ? appTop : 0.0);
    if (!isfinite(realTop) || realTop < 0) realTop = appTop;
    return realTop;
}

- (CGRect)axs_reachwall_visibleRect {
    CGRect bounds = self.bounds;
    CGFloat width = bounds.size.width;
    if (width < 10) return bounds;
    CGFloat appTop = axs_reachwall_appTop();
    CGFloat y = -[self axs_reachwall_realTop];
    if (!isfinite(y) || appTop < 80) return bounds;
    return CGRectMake(0.0, y, width, appTop);
}

- (CGRect)axs_reachwall_contentRect {
    CGRect visible = [self axs_reachwall_visibleRect];
    if (CGRectIsEmpty(visible)) return visible;
    visible.size.height += AxsReachWallSeamOverlap;
    return visible;
}

- (void)axs_reachwall_layoutOverlays:(CGRect)visible {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    BOOL atTop = [config axs_reachwall_boolForKey:@"infoAtTop" defaultValue:YES];
    CGFloat width = visible.size.width;
    CGFloat margin = 12.0;
    CGFloat barWidth = MIN(width - margin * 2, 300.0);
    CGFloat barX = visible.origin.x + (width - barWidth) / 2.0;
    CGFloat topY = visible.origin.y + 10.0;
    CGFloat bottomY = CGRectGetMaxY(visible) - 10.0;

    CGRect infoFrame = CGRectZero;
    if (!self.axs_infoBar.hidden) {
        infoFrame = CGRectMake(barX, atTop ? topY : bottomY - 26.0, barWidth, 26.0);
    }
    self.axs_infoBar.frame = infoFrame;
    self.axs_infoLabel.frame = CGRectMake(8.0, 0.0, barWidth - 16.0, 26.0);

    // Quick actions live on the edge opposite the info bar.
    CGFloat quickW = 196.0, quickH = 36.0;
    CGFloat quickX = visible.origin.x + (width - quickW) / 2.0;
    CGRect quickFrame = CGRectZero;
    if (!self.axs_quickBar.hidden) {
        quickFrame = CGRectMake(quickX, atTop ? bottomY - quickH : topY, quickW, quickH);
    }
    self.axs_quickBar.frame = quickFrame;
    if (!CGRectIsEmpty(quickFrame)) {
        CGFloat gap = 8.0;
        CGFloat itemW = (quickW - gap * 3.0) / 4.0;
        for (NSUInteger i = 0; i < self.axs_quickBar.subviews.count; i++) {
            UIView *circle = self.axs_quickBar.subviews[i];
            circle.frame = CGRectMake(i * (itemW + gap), 0.0, itemW, quickH);
            if (i < self.axs_quickIcons.count) {
                self.axs_quickIcons[i].frame =
                    CGRectMake((itemW - 20.0) / 2.0, (quickH - 20.0) / 2.0, 20.0, 20.0);
            }
        }
    }

    CGRect musicFrame = CGRectZero;
    if (!self.axs_musicBar.hidden) {
        CGFloat h = 44.0;
        CGFloat y;
        if (atTop) {
            y = CGRectIsEmpty(quickFrame) ? bottomY - h : quickFrame.origin.y - h - 8.0;
        } else {
            y = CGRectIsEmpty(quickFrame) ? topY : CGRectGetMaxY(quickFrame) + 8.0;
        }
        musicFrame = CGRectMake(barX, y, barWidth, h);
    }
    self.axs_musicBar.frame = musicFrame;
    if (!CGRectIsEmpty(musicFrame)) {
        self.axs_artworkView.frame = CGRectMake(6.0, 6.0, 32.0, 32.0);
        CGFloat textX = 46.0;
        CGFloat textW = barWidth - textX - 8.0;
        self.axs_musicTitleLabel.frame = CGRectMake(textX, 5.0, textW, 18.0);
        self.axs_musicArtistLabel.frame = CGRectMake(textX, 23.0, textW, 15.0);
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect content = [self axs_reachwall_contentRect];
    CGRect visible = [self axs_reachwall_visibleRect];
    self.axs_gradientLayer.frame = content;
    self.axs_imageView.frame = content;
    self.axs_videoView.frame = content;
    self.axs_blurView.frame = content;
    self.axs_dimView.frame = content;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.axs_vignetteLayer.frame = content;
    [CATransaction commit];
    for (CALayer *layer in self.axs_videoView.layer.sublayers) {
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            layer.frame = self.axs_videoView.bounds;
        }
    }
    [self axs_reachwall_layoutOverlays:visible];
}

- (void)axs_reachwall_applyConfiguration {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    BOOL fit = [config axs_reachwall_boolForKey:@"wallpaperFit" defaultValue:NO];
    UIViewContentMode mode = fit ? UIViewContentModeScaleAspectFit
                                 : UIViewContentModeScaleAspectFill;
    self.axs_imageView.contentMode = mode;
    for (CALayer *layer in self.axs_videoView.layer.sublayers) {
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            ((AVPlayerLayer *)layer).videoGravity = fit ? AVLayerVideoGravityResizeAspect
                                                        : AVLayerVideoGravityResizeAspectFill;
        }
    }

    CGFloat blur = (CGFloat)[config axs_reachwall_doubleForKey:@"effectBlur" defaultValue:0.0];
    blur = MIN(MAX(blur, 0.0), 1.0);
    self.axs_blurView.alpha = blur;
    self.axs_blurView.hidden = blur < 0.01;

    CGFloat dim = (CGFloat)[config axs_reachwall_doubleForKey:@"effectDim" defaultValue:0.0];
    dim = MIN(MAX(dim, 0.0), 0.8);
    self.axs_dimView.alpha = dim;
    self.axs_dimView.hidden = dim < 0.01;

    BOOL vignetteOn = [config axs_reachwall_boolForKey:@"effectVignette" defaultValue:NO];
    self.axs_vignetteLayer.opacity = vignetteOn ? 1.0 : 0.0;

    BOOL showInfo = [config axs_reachwall_boolForKey:@"showInfoBar" defaultValue:YES];
    self.axs_infoBar.hidden = !showInfo;
    BOOL showMusic = [config axs_reachwall_boolForKey:@"showMusicBar" defaultValue:YES];
    self.axs_musicBar.hidden = !showMusic || self.axs_musicTitleLabel.text.length == 0;
    self.axs_quickBar.hidden = ![config axs_reachwall_boolForKey:@"showQuickLaunch" defaultValue:NO];

    [self axs_reachwall_updateInfoBar];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (void)axs_reachwall_updateInfoBar {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];

    if ([config axs_reachwall_boolForKey:@"infoClock" defaultValue:NO]) {
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"HH:mm";
        [parts addObject:[formatter stringFromDate:[NSDate date]] ?: @""];
    }
    if ([config axs_reachwall_boolForKey:@"infoBattery" defaultValue:YES]) {
        UIDevice *device = [UIDevice currentDevice];
        if (!device.batteryMonitoringEnabled) device.batteryMonitoringEnabled = YES;
        CGFloat level = device.batteryLevel;
        if (level >= 0) {
            NSString *text = [NSString stringWithFormat:@"电量 %.0f%%", level * 100.0];
            UIDeviceBatteryState state = device.batteryState;
            if (state == UIDeviceBatteryStateCharging) text = [text stringByAppendingString:@" 充电中"];
            else if (state == UIDeviceBatteryStateFull) text = [text stringByAppendingString:@" 已充满"];
            [parts addObject:text];
        }
    }
    if ([config axs_reachwall_boolForKey:@"infoNetwork" defaultValue:YES]) {
        NSString *speed = self.axs_infoLabel.accessibilityHint;
        if (speed.length > 0) [parts addObject:speed];
    }
    NSString *custom = [config axs_reachwall_stringForKey:@"infoCustomText" defaultValue:@""];
    if (custom.length > 0) [parts addObject:custom];

    self.axs_infoLabel.text = [parts componentsJoinedByString:@"  ·  "];
    self.axs_infoBar.hidden = !([config axs_reachwall_boolForKey:@"showInfoBar" defaultValue:YES]
                                && parts.count > 0);
}

- (void)axs_reachwall_updateMusic:(nullable NSDictionary *)info {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    NSString *title = info[@"kMRMediaRemoteNowPlayingInfoTitle"];
    NSString *artist = info[@"kMRMediaRemoteNowPlayingInfoArtist"];
    if (![title isKindOfClass:[NSString class]]) title = nil;
    if (![artist isKindOfClass:[NSString class]]) artist = nil;

    id artworkData = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
    UIImage *art = nil;
    if ([artworkData isKindOfClass:[NSData class]]) art = [UIImage imageWithData:artworkData];
    self.axs_artworkView.image = art;
    self.axs_musicTitleLabel.text = title.length > 0 ? title : @"未在播放";
    self.axs_musicArtistLabel.text = artist ?: @"";
    self.axs_musicBar.hidden = ![config axs_reachwall_boolForKey:@"showMusicBar" defaultValue:YES]
                               || title.length == 0;
    [self setNeedsLayout];
    [self layoutIfNeeded];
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
@property (nonatomic, strong) NSTimer *refreshTimer;
@property (nonatomic, assign) NSUInteger refreshTick;
@property (nonatomic, assign) uint64_t lastNetworkBytes;
@property (nonatomic, assign) NSUInteger playlistIndex;
@property (nonatomic, strong) NSDate *lastSlideshowSwitch;
@property (nonatomic, assign) CGPoint gestureStart;
@property (nonatomic, assign) CGFloat brightnessStart;
@property (nonatomic, assign) BOOL gestureOnQuickButton;
@property (nonatomic, assign) BOOL gestureDidSlide;
@property (nonatomic, assign) NSTimeInterval lastTapTime;
@property (nonatomic, assign) CGPoint lastTapPoint;
@property (nonatomic, assign) NSUInteger tapGeneration;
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
- (NSString *)axs_reachwall_currentMediaPath;
- (NSArray<NSString *> *)axs_reachwall_playlist;
- (void)axs_reachwall_startTimers;
- (void)axs_reachwall_stopTimers;
- (void)axs_reachwall_tick;
- (void)axs_reachwall_refreshMusic;
- (BOOL)axs_reachwall_interactionEnabled;
- (CGPoint)axs_reachwall_containerPointForScreenPoint:(CGPoint)screenPoint;
- (void)axs_reachwall_performQuickAction:(NSInteger)index;
- (void)axs_reachwall_handleTapAt:(CGPoint)point;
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
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    if (!container) return;
    [container axs_reachwall_applyConfiguration];
    if (self.isActive) [self axs_reachwall_loadCurrentWallpaper];
    [self axs_reachwall_refreshMusic];
}

// _topWallpaperEffectView is the SBWallpaperEffectView iOS uses for the
// exposed upper area. MusicStuff/MSReach.m uses exactly this ivar.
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

        // Pin with Auto Layout to the effect view's edges, as the verified
        // ReachPlayer-style tweak does.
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
        [container axs_reachwall_applyConfiguration];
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
            [self axs_reachwall_startTimers];
            [self axs_reachwall_refreshMusic];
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
        // The container is pinned with Auto Layout; do not assign its frame.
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
        [self axs_reachwall_stopTimers];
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

#pragma mark - Timers, info bar and music

- (void)axs_reachwall_startTimers {
    [self axs_reachwall_stopTimers];
    self.refreshTick = 0;
    self.lastNetworkBytes = axs_reachwall_networkBytes();
    self.lastSlideshowSwitch = [NSDate date];
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES
                                                        block:^(NSTimer *timer) {
        [weakSelf axs_reachwall_tick];
    }];
}

- (void)axs_reachwall_stopTimers {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)axs_reachwall_tick {
    if (!self.isActive) return;
    self.refreshTick += 1;
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;

    uint64_t bytes = axs_reachwall_networkBytes();
    uint64_t previous = self.lastNetworkBytes;
    self.lastNetworkBytes = bytes;
    if ([container respondsToSelector:@selector(axs_reachwall_updateInfoBar)]) {
        // Stash the formatted speed where the container can read it without
        // adding a second data path.
        container.axs_infoLabel.accessibilityHint = bytes > previous
            ? axs_reachwall_formatSpeed(bytes - previous) : @"0 B/s";
        [container axs_reachwall_updateInfoBar];
    }

    if (self.refreshTick % 2 == 0) [self axs_reachwall_refreshMusic];

    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    if (![config axs_reachwall_boolForKey:@"slideshowEnabled" defaultValue:NO]) return;
    double interval = [config axs_reachwall_doubleForKey:@"slideshowInterval" defaultValue:10.0];
    if (interval < 3.0 || interval > 60.0) interval = 10.0;
    NSDate *last = self.lastSlideshowSwitch ?: [NSDate date];
    if ([[NSDate date] timeIntervalSinceDate:last] < interval) return;
    if ([self axs_reachwall_playlist].count < 2) return;
    self.lastSlideshowSwitch = [NSDate date];
    self.playlistIndex += 1;
    [self axs_reachwall_loadCurrentWallpaper];
}

- (void)axs_reachwall_refreshMusic {
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    if (!container || ![[AxsReachWallConfig axs_reachwall_shared]
                        axs_reachwall_boolForKey:@"showMusicBar" defaultValue:YES]) return;
    AXSMRGetNowPlayingInfo function = axs_reachwall_mrGetInfo();
    if (!function) return;
    __weak typeof(self) weakSelf = self;
    @try {
        function(dispatch_get_main_queue(), ^(CFDictionaryRef raw) {
            AxsReachWallOverlayController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isActive) return;
            NSDictionary *info = raw ? (__bridge NSDictionary *)raw : nil;
            [strongSelf.wallpaperContainer axs_reachwall_updateMusic:info];
        });
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - Gesture interaction

- (BOOL)axs_reachwall_interactionEnabled {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    return [config axs_reachwall_boolForKey:@"tapToPause" defaultValue:NO] ||
           [config axs_reachwall_boolForKey:@"doubleTapToNext" defaultValue:NO] ||
           [config axs_reachwall_boolForKey:@"slideForBrightness" defaultValue:NO] ||
           [config axs_reachwall_boolForKey:@"showQuickLaunch" defaultValue:NO];
}

- (BOOL)axs_reachwall_shouldBlockTapToClose {
    return self.isActive && [self axs_reachwall_interactionEnabled];
}

// Reachability translates its whole window down by appTop without UIKit
// reporting it. Undo that hidden translation when mapping a screen-space
// touch into the container's coordinates (same idea as MSReach.m).
- (CGPoint)axs_reachwall_containerPointForScreenPoint:(CGPoint)screenPoint {
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    UIWindow *window = container.window;
    if (!container || !window) return CGPointMake(CGFLOAT_MAX, CGFLOAT_MAX);
    id<UICoordinateSpace> screen = (window.screen ?: UIScreen.mainScreen).coordinateSpace;
    CGPoint point = [container convertPoint:screenPoint fromCoordinateSpace:screen];
    CGFloat reportedTop = [container convertRect:container.bounds
                               toCoordinateSpace:screen].origin.y;
    point.y -= [container axs_reachwall_realTop] - reportedTop;
    return point;
}

- (void)axs_reachwall_handleEvent:(UIEvent *)event {
    if (![NSThread isMainThread] || !self.isActive) return;
    if (![self axs_reachwall_interactionEnabled]) return;
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    if (!container || !container.superview) return;
    CGRect visible = [container axs_reachwall_visibleRect];
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    BOOL slideEnabled = [config axs_reachwall_boolForKey:@"slideForBrightness" defaultValue:NO];

    @try {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase == UITouchPhaseStationary) continue;
            UIWindow *touchWindow = touch.window;
            if (!touchWindow) continue;
            CGPoint local = [touch locationInView:touchWindow];
            id<UICoordinateSpace> space = (touchWindow.screen ?: UIScreen.mainScreen).coordinateSpace;
            CGPoint screenPoint = [touchWindow convertPoint:local toCoordinateSpace:space];
            CGPoint point = [self axs_reachwall_containerPointForScreenPoint:screenPoint];
            if (!CGRectContainsPoint(visible, point)) continue;

            if (touch.phase == UITouchPhaseBegan) {
                self.gestureStart = point;
                self.brightnessStart = UIScreen.mainScreen.brightness;
                self.gestureDidSlide = NO;
                self.gestureOnQuickButton = NO;
                NSInteger quick = [container axs_reachwall_quickIndexAtPoint:point];
                if (quick >= 0) {
                    self.gestureOnQuickButton = YES;
                    [container axs_reachwall_setQuickIndexHighlighted:quick];
                    [self axs_reachwall_performQuickAction:quick];
                }
            } else if (touch.phase == UITouchPhaseMoved) {
                if (self.gestureOnQuickButton || !slideEnabled) continue;
                CGFloat dy = point.y - self.gestureStart.y;
                if (fabs(dy) > 16.0) {
                    self.gestureDidSlide = YES;
                    CGFloat height = MAX(visible.size.height, 1.0);
                    CGFloat brightness = self.brightnessStart - dy / height;
                    UIScreen.mainScreen.brightness = MIN(MAX(brightness, 0.05), 1.0);
                }
            } else if (touch.phase == UITouchPhaseEnded || touch.phase == UITouchPhaseCancelled) {
                [container axs_reachwall_setQuickIndexHighlighted:-1];
                if (self.gestureOnQuickButton || self.gestureDidSlide) continue;
                [self axs_reachwall_handleTapAt:point];
            }
        }
    } @catch (NSException *exception) {
        AXSLog(@"event exception: %@ %@", exception.name, exception.reason);
    }
}

- (void)axs_reachwall_handleTapAt:(CGPoint)point {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    self.tapGeneration += 1;
    NSUInteger token = self.tapGeneration;
    NSTimeInterval now = [NSDate date].timeIntervalSinceReferenceDate;
    BOOL doubleEnabled = [config axs_reachwall_boolForKey:@"doubleTapToNext" defaultValue:NO];
    BOOL isDouble = doubleEnabled && (now - self.lastTapTime) < 0.35 &&
                    hypot(point.x - self.lastTapPoint.x, point.y - self.lastTapPoint.y) < 40.0;
    self.lastTapTime = now;
    self.lastTapPoint = point;
    if (isDouble) {
        self.lastTapTime = 0;
        [self axs_reachwall_nextWallpaper];
        return;
    }
    if (![config axs_reachwall_boolForKey:@"tapToPause" defaultValue:NO]) return;

    // Delay the single tap so a second tap can cancel it.
    NSUInteger generation = self.requestGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.32 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        AxsReachWallOverlayController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isActive || generation != strongSelf.requestGeneration) return;
        if (strongSelf.tapGeneration != token) return;
        if (strongSelf.player.rate > 0) [strongSelf.player pause];
        else [strongSelf.player play];
        AXSLog(@"quick action: toggle pause");
    });
}

- (void)axs_reachwall_nextWallpaper {
    if ([self axs_reachwall_playlist].count < 2) {
        AXSLog(@"quick action: next wallpaper (only one media file)");
        return;
    }
    self.playlistIndex += 1;
    self.lastSlideshowSwitch = [NSDate date];
    [self axs_reachwall_loadCurrentWallpaper];
    AXSLog(@"quick action: next wallpaper");
}

- (void)axs_reachwall_performQuickAction:(NSInteger)index {
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    switch (index) {
        case 0:
            if (self.player.rate > 0) [self.player pause];
            else [self.player play];
            break;
        case 1:
            [self axs_reachwall_nextWallpaper];
            break;
        case 2:
            self.player.muted = !self.player.muted;
            AXSLog(@"quick action: mute %d", self.player.muted);
            break;
        case 3: {
            CGFloat next = container.axs_blurView.alpha > 0.01 ? 0.0 : 0.6;
            container.axs_blurView.alpha = next;
            container.axs_blurView.hidden = next < 0.01;
            AXSLog(@"quick action: blur %.2f", next);
            break;
        }
        default:
            break;
    }
}

#pragma mark - Wallpaper loading

- (NSArray<NSString *> *)axs_reachwall_playlist {
    NSString *directory = axs_reachwall_customWallpaperDirectory();
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *fileName in [[NSFileManager defaultManager]
                                contentsOfDirectoryAtPath:directory error:NULL]) {
        if (axs_reachwall_mediaTypeForPath(fileName) == AxsReachWallMediaTypeNone) continue;
        [paths addObject:[directory stringByAppendingPathComponent:fileName]];
    }
    [paths sortUsingSelector:@selector(compare:)];
    return paths;
}

- (NSString *)axs_reachwall_currentMediaPath {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    NSString *custom = [config axs_reachwall_customWallpaperPathValue];
    if (custom.length == 0) return nil;
    BOOL slideshow = [config axs_reachwall_boolForKey:@"slideshowEnabled" defaultValue:NO];
    // A manual "next wallpaper" gesture also advances playlistIndex, so honour
    // it even when automatic slideshow is off.
    if (!slideshow && self.playlistIndex == 0) return custom;
    NSArray<NSString *> *playlist = [self axs_reachwall_playlist];
    if (playlist.count == 0) return custom;
    return playlist[self.playlistIndex % playlist.count];
}

- (void)axs_reachwall_loadCurrentWallpaper {
    NSString *path = [self axs_reachwall_currentMediaPath];
    if (path.length > 0) {
        AxsReachWallMediaType type = axs_reachwall_mediaTypeForPath(path);
        AXSLog(@"load media type=%lu path=%@", (unsigned long)type, path.lastPathComponent);
        if (type == AxsReachWallMediaTypeVideo) {
            [self axs_reachwall_loadVideoFromPath:path];
        } else {
            [self axs_reachwall_loadImageFromPath:path];
        }
        return;
    }
    AXSLog(@"load media: system wallpaper");
    [self axs_reachwall_loadSystemWallpaper];
}

// Try to read the live wallpaper image directly from the wallpaper view.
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
        AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
        player.muted = [config axs_reachwall_isVideoMuted];

        [self axs_reachwall_stopVideo];
        self.player = player;
        self.playerLooper = looper;

        AxsReachWallWallpaperContainer *container = [self axs_reachwall_ensureContainer];
        AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
        BOOL fit = [config axs_reachwall_boolForKey:@"wallpaperFit" defaultValue:NO];
        layer.videoGravity = fit ? AVLayerVideoGravityResizeAspect
                                 : AVLayerVideoGravityResizeAspectFill;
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
