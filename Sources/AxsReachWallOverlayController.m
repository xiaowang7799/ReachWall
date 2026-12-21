#import "AxsReachWallOverlayController.h"

#import <stdarg.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <mach/mach.h>
#import <mach/mach_init.h>
#import <mach/host_info.h>
#import <mach/vm_statistics.h>
#import <math.h>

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

#pragma mark - Cheap cached state (CPU / battery)

// springboard's sendEvent: and _tapToDeactivateReachability: hooks are hot
// paths. A plain C flag lets them skip Objective-C work entirely when no
// interactive feature is enabled.
static BOOL axsInteractionsActive = NO;
BOOL axs_reachwall_interactionsActive(void) { return axsInteractionsActive; }

static BOOL axsLowPowerMode = YES;
// Slowing a looping wallpaper video slightly cuts decoder and compositor work
// roughly in proportion to the playback rate, with no extra view layers.
static BOOL axsVideoPowerSave = YES;
static CGFloat const AxsReachWallPowerSavePlaybackRate = 0.75;
static BOOL axsDiagnosticsEnabled = NO;
static NSString *axsLogDirectory;
static NSFileHandle *axsLogHandle;
static NSDateFormatter *axsClockFormatter;
// effectiveReachabilityYOffset is constant while Reachability is open. Reading
// it on every layout pass (performSelector + sharedInstance) was measurable.
static CGFloat axsCachedAppTop = 0;
static NSArray<NSString *> *axsCachedPlaylist;

static void axs_reachwall_invalidatePlaylist(void) { axsCachedPlaylist = nil; }
static void axs_reachwall_invalidateGeometry(void) { axsCachedAppTop = 0; }

#pragma mark - Diagnostics

// SpringBoard's syslog is awkward to read on-device, so optionally mirror the
// handful of important state changes into a plain text file Filza can open.
// Off by default: file I/O plus NSStringFromCGRect on every hook firing was one
// of the measurable CPU costs. Any failure here is ignored: diagnostics must
// never be able to crash SpringBoard.
static void AXSLog(NSString *format, ...) {
    if (!axsDiagnosticsEnabled) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[ReachWall] %@", message);
    @try {
        if (!axsLogDirectory) axsLogDirectory = axs_reachwall_customWallpaperDirectory();
        if (!axsLogHandle) {
            [[NSFileManager defaultManager] createDirectoryAtPath:axsLogDirectory
                                       withIntermediateDirectories:YES
                                                         attributes:nil
                                                              error:NULL];
            NSString *path = [axsLogDirectory stringByAppendingPathComponent:@"diagnostics.log"];
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            }
            axsLogHandle = [NSFileHandle fileHandleForWritingAtPath:path];
            [axsLogHandle seekToEndOfFile];
        }
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];
        [axsLogHandle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    } @catch (__unused NSException *exception) {
    }
}

// Where the app's top edge ends up once Reachability is open (screen points).
static CGFloat axs_reachwall_appTop(void) {
    if (axsCachedAppTop > 0) return axsCachedAppTop;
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
    axsCachedAppTop = (CGFloat)offset;
    return axsCachedAppTop;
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

#pragma mark - CPU usage & thermal state

// System-wide CPU load from Mach host statistics (public API, no entitlements
// needed). Kept as natural_t deltas so the 32-bit tick counters wrap around
// correctly. The first call only establishes a baseline and returns -1.
static natural_t axsCPUIdleTicks = 0;
static natural_t axsCPUTotalTicks = 0;
static BOOL axsCPUHasBaseline = NO;

static double axs_reachwall_cpuUsagePercent(void) {
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    kern_return_t kr = host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO,
                                       (host_info_t)&info, &count);
    if (kr != KERN_SUCCESS) return -1.0;

    natural_t user = info.cpu_ticks[CPU_STATE_USER];
    natural_t system = info.cpu_ticks[CPU_STATE_SYSTEM];
    natural_t nice = info.cpu_ticks[CPU_STATE_NICE];
    natural_t idle = info.cpu_ticks[CPU_STATE_IDLE];
    natural_t total = user + system + nice + idle;

    natural_t dTotal = total - axsCPUTotalTicks;
    natural_t dIdle = idle - axsCPUIdleTicks;
    axsCPUTotalTicks = total;
    axsCPUIdleTicks = idle;

    if (!axsCPUHasBaseline) {
        axsCPUHasBaseline = YES;
        return -1.0;
    }
    if (dTotal == 0) return -1.0;
    double usage = 100.0 * (double)(dTotal - dIdle) / (double)dTotal;
    return MIN(MAX(usage, 0.0), 100.0);
}

// iOS exposes the device's thermal pressure as NSProcessInfoThermalState since
// iOS 11. Reading a literal Celsius value would require private IOKit sensor
// clients (fragile and easy to break across firmwares), so we show the official
// thermal level instead.
static NSString *axs_reachwall_thermalText(void) {
    switch ([NSProcessInfo processInfo].thermalState) {
        case NSProcessInfoThermalStateFair:    return @"发热 偏高";
        case NSProcessInfoThermalStateSerious: return @"发热 较高";
        case NSProcessInfoThermalStateCritical:return @"发热 严重";
        case NSProcessInfoThermalStateNominal:
        default:                               return @"发热 正常";
    }
}

#pragma mark - Device temperature (HID sensor, Celsius)

// iOS has no public temperature API. The HID event system exposes temperature
// sensor services (AppleVendor page 0xff00 / usage 5) whose events carry a
// Celsius reading. Symbols are resolved at runtime: no private IOKit header
// and no extra framework link are needed, so CI builds stay clean. If the API
// is unavailable or returns nothing, callers fall back to the thermal level.
typedef void *AXSHIDClientRef;
typedef void *AXSHIDEventRef;
typedef void *AXSHIDServiceRef;
typedef AXSHIDClientRef (*AXSHIDCreateFn)(CFAllocatorRef);
typedef void (*AXSHIDSetMatchingFn)(AXSHIDClientRef, CFDictionaryRef);
typedef CFArrayRef (*AXSHIDCopyServicesFn)(AXSHIDClientRef);
typedef AXSHIDEventRef (*AXSHIDCopyEventFn)(AXSHIDServiceRef, int64_t, int32_t, int64_t);
typedef double (*AXSHIDGetFloatFn)(AXSHIDEventRef, int32_t);

static AXSHIDCreateFn axsHIDCreate;
static AXSHIDSetMatchingFn axsHIDSetMatching;
static AXSHIDCopyServicesFn axsHIDCopyServices;
static AXSHIDCopyEventFn axsHIDCopyEvent;
static AXSHIDGetFloatFn axsHIDGetFloat;
static AXSHIDClientRef axsTempClient;
static CFArrayRef axsTempServices;
static NSTimeInterval axsTempLastDiscovery;
// A HID temperature query walks up to 24 sensor services. Sampling it on
// every timer tick was one of the measurable SpringBoard CPU costs, and the
// die temperature cannot meaningfully change within a few seconds anyway.
static double axsTempCachedCelsius = 0.0;
static NSTimeInterval axsTempLastRead = -1000.0;
static NSTimeInterval const AxsReachWallTemperatureSampleInterval = 8.0;

static void axs_reachwall_initTemperatureReader(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        axsHIDCreate = (AXSHIDCreateFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
        axsHIDSetMatching = (AXSHIDSetMatchingFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientSetMatching");
        axsHIDCopyServices = (AXSHIDCopyServicesFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
        axsHIDCopyEvent = (AXSHIDCopyEventFn)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyEvent");
        axsHIDGetFloat = (AXSHIDGetFloatFn)dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");
    });
}

// Returns NAN when no usable sensor reading is available. The client and the
// service list are cached (services rediscovered every 60s, as reference HID
// sensor readers do). The reading itself is cached for 8s: the HID query walks
// up to 24 sensor services and was one of the measurable CPU costs, while the
// die temperature cannot meaningfully change within a few seconds.
static double axs_reachwall_temperatureCelsius(void) {
    axs_reachwall_initTemperatureReader();
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - axsTempLastRead < AxsReachWallTemperatureSampleInterval) {
        return axsTempCachedCelsius;
    }
    axsTempLastRead = now;
    double result = NAN;
    if (axsHIDCreate && axsHIDSetMatching && axsHIDCopyServices &&
        axsHIDCopyEvent && axsHIDGetFloat) {
        if (!axsTempClient) {
            axsTempClient = axsHIDCreate(kCFAllocatorDefault);
            if (axsTempClient) {
                NSDictionary *matching = @{ @"PrimaryUsagePage": @(0xff00),
                                            @"PrimaryUsage": @(5) };
                axsHIDSetMatching(axsTempClient, (__bridge CFDictionaryRef)matching);
            }
        }
        if (axsTempClient && (!axsTempServices || now - axsTempLastDiscovery >= 60.0)) {
            if (axsTempServices) CFRelease(axsTempServices);
            axsTempServices = axsHIDCopyServices(axsTempClient);
            axsTempLastDiscovery = now;
        }
        if (axsTempServices) {
            // kIOHIDEventTypeTemperature = 15
            // kIOHIDEventFieldTemperatureLevel = IOHIDEventFieldBase(15) = 15 << 16
            enum { kAXSTemperatureEventType = 15, kAXSTemperatureField = 15 << 16 };
            CFIndex count = CFArrayGetCount(axsTempServices);
            for (CFIndex i = 0; i < count && i < 24; i++) {
                AXSHIDServiceRef service = (AXSHIDServiceRef)CFArrayGetValueAtIndex(axsTempServices, i);
                if (!service) continue;
                AXSHIDEventRef event = axsHIDCopyEvent(service, kAXSTemperatureEventType, 0, 0);
                if (!event) continue;
                double value = axsHIDGetFloat(event, kAXSTemperatureField);
                CFRelease(event);
                // Ignore zeros / out-of-range garbage and report the hottest die.
                if (isfinite(value) && value > 5.0 && value < 95.0 &&
                    (isnan(result) || value > result)) {
                    result = value;
                }
            }
        }
    }
    axsTempCachedCelsius = result;
    return result;
}

static NSString *axs_reachwall_temperatureText(void) {
    double celsius = axs_reachwall_temperatureCelsius();
    if (isfinite(celsius)) return [NSString stringWithFormat:@"温度 %.1f°C", celsius];
    return axs_reachwall_thermalText();
}

#pragma mark - Extra metrics, appearance helpers and status file

// Set by the periodic throttle check. When active, video playback and the
// expensive visual effects are suppressed until the device cools down or is
// charged, and the refresh timer is slowed further.
static BOOL axsThrottleActive = NO;
static BOOL axsHapticEnabled = YES;

static void axs_reachwall_haptic(void) {
    if (!axsHapticEnabled) return;
    @try {
        static UIImpactFeedbackGenerator *generator;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            generator = [[UIImpactFeedbackGenerator alloc]
                         initWithStyle:UIImpactFeedbackStyleLight];
        });
        [generator impactOccurred];
    } @catch (__unused NSException *exception) {
    }
}

static NSString *axs_reachwall_freeMemoryText(void) {
    vm_statistics_data_t info;
    mach_msg_type_number_t count = HOST_VM_INFO_COUNT;
    kern_return_t kr = host_statistics(mach_host_self(), HOST_VM_INFO,
                                       (host_info_t)&info, &count);
    if (kr != KERN_SUCCESS) return nil;
    if (vm_page_size == 0) return nil;
    double freeMB = (double)info.free_count * (double)vm_page_size / (1024.0 * 1024.0);
    if (!isfinite(freeMB) || freeMB < 0.0) return nil;
    return [NSString stringWithFormat:@"内存 %.0f MB", freeMB];
}

static NSString *axs_reachwall_freeStorageText(void) {
    NSDictionary *attributes = [[NSFileManager defaultManager]
        attributesOfFileSystemForPath:NSHomeDirectory() error:NULL];
    NSNumber *free = attributes[NSFileSystemFreeSize];
    if (![free isKindOfClass:[NSNumber class]]) return nil;
    double gb = free.doubleValue / (1024.0 * 1024.0 * 1024.0);
    if (!isfinite(gb) || gb < 0.0) return nil;
    return gb >= 10.0 ? [NSString stringWithFormat:@"存储 %.0f GB", gb]
                      : [NSString stringWithFormat:@"存储 %.1f GB", gb];
}

// Infer the active link from the interface list we already walk for the speed
// readout. No private framework or entitlement is required.
static NSString *axs_reachwall_networkTypeText(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0 || !list) return nil;
    BOOL wifi = NO, cellular = NO;
    for (struct ifaddrs *cursor = list; cursor; cursor = cursor->ifa_next) {
        if (!cursor->ifa_addr || cursor->ifa_addr->sa_family != AF_INET || !cursor->ifa_name) continue;
        NSString *name = [NSString stringWithUTF8String:cursor->ifa_name];
        if ([name hasPrefix:@"en"]) wifi = YES;
        else if ([name hasPrefix:@"pdp_ip"]) cellular = YES;
    }
    freeifaddrs(list);
    if (wifi) return @"网络 Wi-Fi";
    if (cellular) return @"网络 蜂窝";
    return @"网络 无连接";
}

static UIColor *axs_reachwall_colorFromHex(NSString *hex) {
    NSString *value = [[hex stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
    if ([value hasPrefix:@"#"]) value = [value substringFromIndex:1];
    if (value.length != 6) return UIColor.whiteColor;
    unsigned int rgb = 0;
    if (![[NSScanner scannerWithString:value] scanHexInt:&rgb]) return UIColor.whiteColor;
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1.0];
}

// Small plist consumed by the "run self check" button in the settings panel.
// Written only a few times per minute; never on a hot path.
static void axs_reachwall_writeStatus(NSDictionary *status) {
    @try {
        NSString *directory = axs_reachwall_customWallpaperDirectory();
        [[NSFileManager defaultManager] createDirectoryAtPath:directory
                               withIntermediateDirectories:YES attributes:nil error:NULL];
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:status
                            format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        [data writeToFile:[directory stringByAppendingPathComponent:@"status.plist"]
                  options:NSDataWritingAtomic error:NULL];
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - MediaRemote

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

// 2 = TogglePlayPause, 4 = NextTrack, 5 = PreviousTrack (MRMediaRemoteCommand).
typedef Boolean (*AXSMRSendCommand)(unsigned int, id);
static AXSMRSendCommand axs_reachwall_mrSendCommand(void) {
    static AXSMRSendCommand function = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
                              RTLD_NOW);
        if (handle) {
            function = (AXSMRSendCommand)dlsym(handle, "MRMediaRemoteSendCommand");
        }
    });
    return function;
}

static void axs_reachwall_sendMRCommand(unsigned int command) {
    AXSMRSendCommand function = axs_reachwall_mrSendCommand();
    if (!function) return;
    @try {
        function(command, nil);
    } @catch (__unused NSException *exception) {
    }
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
@property (nonatomic, strong) CAGradientLayer *axs_seamLayer;
// Overlays.
@property (nonatomic, strong) UIView *axs_infoBar;
@property (nonatomic, strong) UILabel *axs_infoLabel;
@property (nonatomic, strong) UIImageView *axs_infoIconView;
@property (nonatomic, assign) NSUInteger axs_infoLineCount;
@property (nonatomic, copy) NSString *axs_memoryText;
@property (nonatomic, copy) NSString *axs_storageText;
@property (nonatomic, copy) NSString *axs_carrierText;
// CPU needs two samples and the HID sensor read is comparatively heavier, so
// both texts are produced by the timer and cached on the container.
@property (nonatomic, copy) NSString *axs_cpuText;
@property (nonatomic, copy) NSString *axs_thermalText;
@property (nonatomic, strong) UIView *axs_musicBar;
@property (nonatomic, strong) UIImageView *axs_artworkView;
@property (nonatomic, strong) NSData *axs_lastArtworkData;
@property (nonatomic, strong) UILabel *axs_musicTitleLabel;
@property (nonatomic, strong) UILabel *axs_musicArtistLabel;
@property (nonatomic, strong) NSArray<UIView *> *axs_musicButtons;
@property (nonatomic, strong) NSArray<UIImageView *> *axs_musicIcons;
@property (nonatomic, assign) BOOL axs_musicControlsEnabled;
@property (nonatomic, strong) UIView *axs_quickBar;
@property (nonatomic, strong) NSArray<UIImageView *> *axs_quickIcons;
@property (nonatomic, strong) UIView *axs_progressTrack;
@property (nonatomic, strong) UIView *axs_progressFill;
@property (nonatomic, assign) double axs_musicDuration;
@property (nonatomic, assign) double axs_musicElapsed;
@property (nonatomic, strong) UIView *axs_longPressMenu;
- (NSInteger)axs_reachwall_longPressIndexAtPoint:(CGPoint)point;
- (void)axs_reachwall_showLongPressMenu:(BOOL)visible;
- (void)axs_reachwall_applyCornerRadius:(CGFloat)radius;
- (CGRect)axs_reachwall_contentRect;   // media strip, extends past the seam
- (CGRect)axs_reachwall_visibleRect;   // on-screen strip, for the overlays
- (CGFloat)axs_reachwall_realTop;
- (void)axs_reachwall_applyConfiguration;
- (void)axs_reachwall_updateInfoBar;
- (void)axs_reachwall_updateMusic:(nullable NSDictionary *)info;
- (NSInteger)axs_reachwall_quickIndexAtPoint:(CGPoint)point;
- (void)axs_reachwall_setQuickIndexHighlighted:(NSInteger)index;
- (NSInteger)axs_reachwall_musicControlIndexAtPoint:(CGPoint)point;
- (void)axs_reachwall_setMusicControlHighlighted:(NSInteger)index;
- (void)axs_reachwall_setMusicPlaying:(BOOL)playing;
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

static UIView *axs_reachwall_roundButton(NSString *symbol, UIImageView **outIcon) {
    UIView *circle = [[UIView alloc] initWithFrame:CGRectZero];
    circle.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.34];
    circle.layer.cornerRadius = 13.0;
    circle.userInteractionEnabled = NO;
    UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectZero];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.tintColor = UIColor.whiteColor;
    icon.image = [UIImage systemImageNamed:symbol] ?: [UIImage systemImageNamed:@"circle.fill"];
    icon.userInteractionEnabled = NO;
    [circle addSubview:icon];
    if (outIcon) *outIcon = icon;
    return circle;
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

        // Soft fade at the seam. The last ~14% of the media strip sits under
        // the system app card, so darkening it hides the hard edge without
        // touching any of Reachability's own views.
        CAGradientLayer *seam = [CAGradientLayer layer];
        seam.colors = @[
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.30].CGColor
        ];
        seam.locations = @[@0.0, @0.86, @1.0];
        seam.startPoint = CGPointMake(0.5, 0.0);
        seam.endPoint = CGPointMake(0.5, 1.0);
        seam.opacity = 0.0;
        [self.layer addSublayer:seam];
        self.axs_seamLayer = seam;

        UIView *infoBar = axs_reachwall_barBackground();
        // No dark panel behind the info text; the wallpaper shows through. A
        // soft shadow on the label keeps white text readable on light media.
        infoBar.backgroundColor = UIColor.clearColor;
        infoBar.clipsToBounds = NO;
        UILabel *infoLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        infoLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        infoLabel.textColor = UIColor.whiteColor;
        infoLabel.textAlignment = NSTextAlignmentLeft;
        infoLabel.numberOfLines = 0;
        infoLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        infoLabel.userInteractionEnabled = NO;
        infoLabel.layer.shadowColor = UIColor.blackColor.CGColor;
        infoLabel.layer.shadowOpacity = 0.9;
        infoLabel.layer.shadowRadius = 3.0;
        infoLabel.layer.shadowOffset = CGSizeZero;
        [infoBar addSubview:infoLabel];
        UIImageView *infoIcon = [[UIImageView alloc] initWithFrame:CGRectZero];
        infoIcon.contentMode = UIViewContentModeScaleAspectFit;
        infoIcon.tintColor = UIColor.whiteColor;
        infoIcon.image = [UIImage systemImageNamed:@"waveform.path.ecg"];
        infoIcon.userInteractionEnabled = NO;
        infoIcon.hidden = YES;
        [infoBar addSubview:infoIcon];
        [self addSubview:infoBar];
        self.axs_infoBar = infoBar;
        self.axs_infoLabel = infoLabel;
        self.axs_infoIconView = infoIcon;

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
        // Previous / play-pause / next. Drawn as plain views; the sendEvent:
        // hook hit-tests them manually (the container ignores touches).
        NSArray<NSString *> *musicSymbols = @[@"backward.fill", @"pause.fill", @"forward.fill"];
        NSMutableArray<UIView *> *buttons = [NSMutableArray array];
        NSMutableArray<UIImageView *> *icons = [NSMutableArray array];
        for (NSString *symbol in musicSymbols) {
            UIImageView *icon = nil;
            UIView *button = axs_reachwall_roundButton(symbol, &icon);
            [musicBar addSubview:button];
            [buttons addObject:button];
            if (icon) [icons addObject:icon];
        }
        UIView *progressTrack = [[UIView alloc] initWithFrame:CGRectZero];
        progressTrack.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];
        progressTrack.userInteractionEnabled = NO;
        UIView *progressFill = [[UIView alloc] initWithFrame:CGRectZero];
        progressFill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.85];
        progressFill.userInteractionEnabled = NO;
        [progressTrack addSubview:progressFill];
        [musicBar addSubview:progressTrack];
        self.axs_progressTrack = progressTrack;
        self.axs_progressFill = progressFill;

        [self addSubview:musicBar];
        self.axs_musicBar = musicBar;
        self.axs_artworkView = artwork;
        self.axs_musicTitleLabel = title;
        self.axs_musicArtistLabel = artist;
        self.axs_musicButtons = buttons;
        self.axs_musicIcons = icons;

        // Four round quick-action buttons: pause/resume, next wallpaper, mute
        // and blur. Same manual hit-testing approach as the music controls.
        UIView *quickBar = [[UIView alloc] initWithFrame:CGRectZero];
        quickBar.userInteractionEnabled = NO;
        quickBar.accessibilityElementsHidden = YES;
        [quickBar setIsAccessibilityElement:NO];
        NSMutableArray<UIImageView *> *quickIcons = [NSMutableArray array];
        NSArray<NSString *> *symbols = @[@"pause.fill", @"forward.fill",
                                         @"speaker.slash.fill", @"wand.and.rays"];
        for (NSString *symbol in symbols) {
            UIImageView *icon = nil;
            UIView *circle = axs_reachwall_roundButton(symbol, &icon);
            // No dark disc behind the quick actions: let the wallpaper show
            // through. A soft shadow on the glyph keeps it legible on light
            // wallpapers without reintroducing a visible black background.
            circle.backgroundColor = UIColor.clearColor;
            circle.layer.cornerRadius = 18.0;
            icon.layer.shadowColor = UIColor.blackColor.CGColor;
            icon.layer.shadowOpacity = 0.85;
            icon.layer.shadowRadius = 3.0;
            icon.layer.shadowOffset = CGSizeZero;
            [quickBar addSubview:circle];
            if (icon) [quickIcons addObject:icon];
        }
        [self addSubview:quickBar];
        self.axs_quickBar = quickBar;
        self.axs_quickIcons = quickIcons;
        quickBar.hidden = YES;

        // Long-press menu: a small temporary surface, hit-tested manually like
        // the other controls. It never sits behind the info bar or the quick
        // buttons, and disappears on the next tap.
        UIView *menu = [[UIView alloc] initWithFrame:CGRectZero];
        menu.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.22];
        menu.layer.cornerRadius = 12.0;
        menu.clipsToBounds = YES;
        menu.userInteractionEnabled = NO;
        menu.hidden = YES;
        for (NSString *title in @[@"下一张壁纸", @"静音切换", @"模糊切换"]) {
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
            label.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
            label.textColor = UIColor.whiteColor;
            label.textAlignment = NSTextAlignmentCenter;
            label.text = title;
            label.userInteractionEnabled = NO;
            label.layer.shadowColor = UIColor.blackColor.CGColor;
            label.layer.shadowOpacity = 0.9;
            label.layer.shadowRadius = 3.0;
            label.layer.shadowOffset = CGSizeZero;
            [menu addSubview:label];
        }
        [self addSubview:menu];
        self.axs_longPressMenu = menu;
    }
    return self;
}

- (NSInteger)axs_reachwall_longPressIndexAtPoint:(CGPoint)point {
    if (self.axs_longPressMenu.hidden) return -1;
    CGRect frame = [self.axs_longPressMenu convertRect:self.axs_longPressMenu.bounds toView:self];
    if (!CGRectContainsPoint(frame, point)) return -1;
    CGFloat rowH = frame.size.height / 3.0;
    NSInteger index = (NSInteger)((point.y - frame.origin.y) / MAX(rowH, 1.0));
    return (index >= 0 && index < 3) ? index : -1;
}

- (void)axs_reachwall_showLongPressMenu:(BOOL)visible {
    self.axs_longPressMenu.hidden = !visible;
    [self setNeedsLayout];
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
            ? [UIColor colorWithWhite:1.0 alpha:0.3]
            : UIColor.clearColor;
    }
}

- (NSInteger)axs_reachwall_musicControlIndexAtPoint:(CGPoint)point {
    if (self.axs_musicBar.hidden || !self.axs_musicControlsEnabled) return -1;
    for (NSUInteger i = 0; i < self.axs_musicButtons.count; i++) {
        UIView *circle = self.axs_musicButtons[i];
        CGRect frame = [circle convertRect:circle.bounds toView:self];
        if (CGRectContainsPoint(CGRectInset(frame, -6.0, -6.0), point)) return (NSInteger)i;
    }
    return -1;
}

- (void)axs_reachwall_setMusicControlHighlighted:(NSInteger)index {
    for (NSUInteger i = 0; i < self.axs_musicButtons.count; i++) {
        self.axs_musicButtons[i].backgroundColor = (i == (NSUInteger)index)
            ? [UIColor colorWithWhite:1.0 alpha:0.38]
            : [UIColor colorWithWhite:0.0 alpha:0.34];
    }
}

- (void)axs_reachwall_setMusicPlaying:(BOOL)playing {
    if (self.axs_musicIcons.count < 2) return;
    UIImageView *icon = self.axs_musicIcons[1];
    icon.image = [UIImage systemImageNamed:playing ? @"pause.fill" : @"play.fill"]
                 ?: [UIImage systemImageNamed:@"circle.fill"];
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
    BOOL vertical = [config axs_reachwall_boolForKey:@"infoVertical" defaultValue:YES];
    BOOL onLeft = [config axs_reachwall_boolForKey:@"infoOnLeft" defaultValue:YES];
    CGFloat width = visible.size.width;
    CGFloat margin = 12.0;
    CGFloat barWidth = MIN(width - margin * 2, 300.0);
    CGFloat barX = visible.origin.x + (width - barWidth) / 2.0;
    CGFloat topY = visible.origin.y + 10.0;
    CGFloat bottomY = CGRectGetMaxY(visible) - 10.0;
    BOOL musicControls = self.axs_musicControlsEnabled && !self.axs_musicBar.hidden;
    CGFloat musicH = musicControls ? 62.0 : 44.0;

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
        CGFloat y;
        if (atTop) {
            y = CGRectIsEmpty(quickFrame) ? bottomY - musicH : quickFrame.origin.y - musicH - 8.0;
        } else {
            y = CGRectIsEmpty(quickFrame) ? topY : CGRectGetMaxY(quickFrame) + 8.0;
        }
        musicFrame = CGRectMake(barX, y, barWidth, musicH);
    }
    self.axs_musicBar.frame = musicFrame;
    if (!CGRectIsEmpty(musicFrame)) {
        self.axs_artworkView.frame = CGRectMake(6.0, 6.0, 32.0, 32.0);
        CGFloat textX = 46.0;
        CGFloat textW = barWidth - textX - 8.0;
        self.axs_musicTitleLabel.frame = CGRectMake(textX, 5.0, textW, 18.0);
        self.axs_musicArtistLabel.frame = CGRectMake(textX, 23.0, textW, 15.0);
        // Three 26pt circles, evenly spaced, on the second row.
        CGFloat btnW = 26.0, gap = 26.0;
        CGFloat total = btnW * self.axs_musicButtons.count + gap * (self.axs_musicButtons.count - 1);
        CGFloat startX = (barWidth - total) / 2.0;
        for (NSUInteger i = 0; i < self.axs_musicButtons.count; i++) {
            UIView *button = self.axs_musicButtons[i];
            button.hidden = !musicControls;
            button.frame = CGRectMake(startX + i * (btnW + gap), 40.0, btnW, btnW);
            if (i < self.axs_musicIcons.count) {
                self.axs_musicIcons[i].frame = CGRectMake(6.0, 6.0, 14.0, 14.0);
            }
        }
        BOOL progressOn = [config axs_reachwall_boolForKey:@"showMusicProgress" defaultValue:YES]
                          && self.axs_musicDuration > 0.0;
        self.axs_progressTrack.hidden = !progressOn;
        if (progressOn) {
            CGFloat trackW = barWidth - 16.0;
            self.axs_progressTrack.frame = CGRectMake(8.0, musicH - 5.0, trackW, 3.0);
            double fraction = self.axs_musicElapsed / self.axs_musicDuration;
            fraction = MIN(MAX(fraction, 0.0), 1.0);
            self.axs_progressFill.frame = CGRectMake(0.0, 0.0, trackW * fraction, 3.0);
        }
    }

    // Info bar: by default a narrow vertical stack hugging one screen edge,
    // one item per line. The Dynamic Island sits in the top centre, so keeping
    // the stack within ~140pt of either edge avoids it completely.
    CGFloat lineH = 17.0;
    CGFloat infoW = vertical ? 132.0 : barWidth;
    CGFloat infoH = vertical ? (self.axs_infoLineCount * lineH + 10.0) : 26.0;
    if (infoH < 26.0) infoH = 26.0;
    CGFloat infoX = vertical
        ? (onLeft ? visible.origin.x + 10.0 : CGRectGetMaxX(visible) - infoW - 10.0)
        : barX;
    CGFloat infoY;
    if (!vertical) {
        infoY = atTop ? topY : bottomY - infoH;
    } else if (atTop) {
        infoY = topY;
    } else {
        // Bottom-aligned vertical stack must clear the music/quick bars, which
        // are horizontally centred and would otherwise overlap it.
        CGFloat obstacleTop = CGRectGetMaxY(visible);
        if (!CGRectIsEmpty(musicFrame)) obstacleTop = MIN(obstacleTop, musicFrame.origin.y);
        if (!CGRectIsEmpty(quickFrame)) obstacleTop = MIN(obstacleTop, quickFrame.origin.y);
        infoY = MIN(bottomY - infoH, obstacleTop - infoH - 8.0);
    }
    CGRect infoFrame = self.axs_infoBar.hidden ? CGRectZero
                                               : CGRectMake(infoX, infoY, infoW, infoH);
    if (!self.axs_infoBar.hidden) {
        // Manual fine positioning from the settings panel: negative = left/up.
        CGFloat offX = (CGFloat)[config axs_reachwall_doubleForKey:@"infoOffsetX"
                                                      defaultValue:0.0];
        CGFloat offY = (CGFloat)[config axs_reachwall_doubleForKey:@"infoOffsetY"
                                                      defaultValue:0.0];
        offX = MIN(MAX(offX, -160.0), 160.0);
        offY = MIN(MAX(offY, -160.0), 160.0);
        infoFrame.origin.x += offX;
        infoFrame.origin.y += offY;
        // Keep the bar inside the on-screen strip so it can never be dragged
        // out of view by an extreme slider value.
        CGFloat minX = visible.origin.x + 2.0;
        CGFloat maxX = MAX(minX, CGRectGetMaxX(visible) - infoW - 2.0);
        CGFloat minY = visible.origin.y + 2.0;
        CGFloat maxY = MAX(minY, CGRectGetMaxY(visible) - infoH - 2.0);
        infoFrame.origin.x = MIN(MAX(infoFrame.origin.x, minX), maxX);
        infoFrame.origin.y = MIN(MAX(infoFrame.origin.y, minY), maxY);
    }
    self.axs_infoBar.frame = infoFrame;
    self.axs_infoLabel.frame = vertical
        ? CGRectMake(7.0, 5.0, infoW - 14.0, MAX(infoH - 10.0, lineH))
        : CGRectMake(8.0, 0.0, barWidth - 16.0, 26.0);
    if (!self.axs_infoIconView.hidden && !CGRectIsEmpty(infoFrame)) {
        // Small badge in the top-right corner of the info stack; keeping it
        // outside the text column avoids squeezing the lines.
        self.axs_infoIconView.frame = CGRectMake(infoW - 20.0, 3.0, 14.0, 14.0);
    }
    if (!self.axs_longPressMenu.hidden) {
        CGFloat menuW = 180.0, menuH = 96.0;
        self.axs_longPressMenu.frame = CGRectMake(
            visible.origin.x + (width - menuW) / 2.0,
            visible.origin.y + (visible.size.height - menuH) / 2.0, menuW, menuH);
        CGFloat rowH = menuH / 3.0;
        for (NSUInteger i = 0; i < self.axs_longPressMenu.subviews.count; i++) {
            self.axs_longPressMenu.subviews[i].frame =
                CGRectMake(8.0, i * rowH, menuW - 16.0, rowH);
        }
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
    self.axs_seamLayer.frame = content;
    [CATransaction commit];
    for (CALayer *layer in self.axs_videoView.layer.sublayers) {
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            layer.frame = self.axs_videoView.bounds;
        }
    }
    [self axs_reachwall_layoutOverlays:visible];
}

- (void)axs_reachwall_applyCornerRadius:(CGFloat)radius {
    BOOL clip = radius > 0.01;
    for (UIView *view in @[self.axs_imageView, self.axs_videoView,
                           self.axs_blurView, self.axs_dimView]) {
        view.layer.cornerRadius = radius;
        view.layer.masksToBounds = clip;
    }
    for (CALayer *layer in @[self.axs_gradientLayer, self.axs_vignetteLayer,
                             self.axs_seamLayer]) {
        layer.cornerRadius = radius;
        layer.masksToBounds = clip;
    }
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
    if (axsThrottleActive) blur = 0.0;
    self.axs_blurView.alpha = blur;
    self.axs_blurView.hidden = blur < 0.01;

    CGFloat dim = (CGFloat)[config axs_reachwall_doubleForKey:@"effectDim" defaultValue:0.0];
    dim = MIN(MAX(dim, 0.0), 0.8);
    if (axsThrottleActive) dim = 0.0;
    self.axs_dimView.alpha = dim;
    self.axs_dimView.hidden = dim < 0.01;

    BOOL vignetteOn = [config axs_reachwall_boolForKey:@"effectVignette" defaultValue:NO]
                      && !axsThrottleActive;
    self.axs_vignetteLayer.opacity = vignetteOn ? 1.0 : 0.0;
    BOOL seamOn = [config axs_reachwall_boolForKey:@"effectSeamBlend" defaultValue:NO]
                  && !axsThrottleActive;
    self.axs_seamLayer.opacity = seamOn ? 1.0 : 0.0;

    CGFloat radius = (CGFloat)[config axs_reachwall_doubleForKey:@"wallpaperCornerRadius"
                                                    defaultValue:0.0];
    [self axs_reachwall_applyCornerRadius:MIN(MAX(radius, 0.0), 40.0)];

    BOOL vertical = [config axs_reachwall_boolForKey:@"infoVertical" defaultValue:YES];
    CGFloat fontSize = (CGFloat)[config axs_reachwall_doubleForKey:@"infoFontSize"
                                                      defaultValue:11.5];
    fontSize = MIN(MAX(fontSize, 9.0), 18.0);
    self.axs_infoLabel.numberOfLines = vertical ? 0 : 1;
    self.axs_infoLabel.textAlignment = vertical ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    self.axs_infoLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];

    UIColor *textColor = axs_reachwall_colorFromHex(
        [config axs_reachwall_stringForKey:@"infoTextColor" defaultValue:@"#FFFFFF"]);
    CGFloat opacity = (CGFloat)[config axs_reachwall_doubleForKey:@"infoOpacity"
                                                     defaultValue:1.0];
    opacity = MIN(MAX(opacity, 0.3), 1.0);
    self.axs_infoLabel.textColor = [textColor colorWithAlphaComponent:opacity];
    self.axs_infoIconView.tintColor = [textColor colorWithAlphaComponent:opacity];
    BOOL iconOn = [config axs_reachwall_boolForKey:@"infoIconEnabled" defaultValue:NO];
    NSString *iconName = [config axs_reachwall_stringForKey:@"infoIconName"
                                               defaultValue:@"waveform.path.ecg"];
    if (iconName.length == 0) iconName = @"waveform.path.ecg";
    if (![self.axs_infoIconView.accessibilityHint isEqualToString:iconName]) {
        self.axs_infoIconView.image = [UIImage systemImageNamed:iconName]
                                      ?: [UIImage systemImageNamed:@"waveform.path.ecg"];
        self.axs_infoIconView.accessibilityHint = iconName;
    }
    self.axs_infoIconView.hidden = !iconOn;

    BOOL showInfo = [config axs_reachwall_boolForKey:@"showInfoBar" defaultValue:YES];
    self.axs_infoBar.hidden = !showInfo;
    BOOL showMusic = [config axs_reachwall_boolForKey:@"showMusicBar" defaultValue:YES];
    self.axs_musicBar.hidden = !showMusic || self.axs_musicTitleLabel.text.length == 0;
    self.axs_musicControlsEnabled = [config axs_reachwall_boolForKey:@"showMusicControls"
                                                       defaultValue:YES];
    self.axs_quickBar.hidden = ![config axs_reachwall_boolForKey:@"showQuickLaunch" defaultValue:NO];
    self.axs_progressTrack.hidden = ![config axs_reachwall_boolForKey:@"showMusicProgress"
                                                         defaultValue:YES];

    [self axs_reachwall_showLongPressMenu:NO];
    [self axs_reachwall_updateInfoBar];
    [self setNeedsLayout];
}

- (void)axs_reachwall_updateInfoBar {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];

    if ([config axs_reachwall_boolForKey:@"infoClock" defaultValue:NO]) {
        if (!axsClockFormatter) {
            axsClockFormatter = [[NSDateFormatter alloc] init];
            axsClockFormatter.dateFormat = @"HH:mm";
        }
        [parts addObject:[axsClockFormatter stringFromDate:[NSDate date]] ?: @""];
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
    if ([config axs_reachwall_boolForKey:@"infoCPU" defaultValue:NO]) {
        // Value is refreshed by the timer; before the first two samples it is
        // nil, so show a placeholder instead of an empty line.
        [parts addObject:self.axs_cpuText ?: @"CPU --"];
    }
    if ([config axs_reachwall_boolForKey:@"infoThermal" defaultValue:NO]) {
        [parts addObject:self.axs_thermalText ?: axs_reachwall_thermalText()];
    }
    // These three are refreshed on a slower cadence by the timer, so appending
    // them here costs no syscalls on every label update.
    if ([config axs_reachwall_boolForKey:@"infoMemory" defaultValue:NO] && self.axs_memoryText) {
        [parts addObject:self.axs_memoryText];
    }
    if ([config axs_reachwall_boolForKey:@"infoStorage" defaultValue:NO] && self.axs_storageText) {
        [parts addObject:self.axs_storageText];
    }
    if ([config axs_reachwall_boolForKey:@"infoCarrier" defaultValue:NO] && self.axs_carrierText) {
        [parts addObject:self.axs_carrierText];
    }
    NSString *custom = [config axs_reachwall_stringForKey:@"infoCustomText" defaultValue:@""];
    if (custom.length > 0) [parts addObject:custom];

    BOOL vertical = [config axs_reachwall_boolForKey:@"infoVertical" defaultValue:YES];
    NSString *text = [parts componentsJoinedByString:vertical ? @"\n" : @"  ·  "];
    NSUInteger lineCount = vertical ? parts.count : 1;
    BOOL hidden = !([config axs_reachwall_boolForKey:@"showInfoBar" defaultValue:YES]
                    && parts.count > 0);
    // Avoid a label redraw and a layout pass when nothing actually changed.
    if (![self.axs_infoLabel.text isEqualToString:text]) self.axs_infoLabel.text = text;
    if (self.axs_infoLineCount != lineCount) {
        self.axs_infoLineCount = lineCount;
        [self setNeedsLayout];
    }
    self.axs_infoBar.hidden = hidden;
}

- (void)axs_reachwall_updateMusic:(nullable NSDictionary *)info {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    BOOL changed = NO;
    NSString *title = info[@"kMRMediaRemoteNowPlayingInfoTitle"];
    NSString *artist = info[@"kMRMediaRemoteNowPlayingInfoArtist"];
    if (![title isKindOfClass:[NSString class]]) title = nil;
    if (![artist isKindOfClass:[NSString class]]) artist = nil;

    id rate = info[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"];
    BOOL playing = [rate isKindOfClass:[NSNumber class]] && [rate doubleValue] > 0.01;
    [self axs_reachwall_setMusicPlaying:playing];

    id duration = info[@"kMRMediaRemoteNowPlayingInfoDuration"];
    id elapsed = info[@"kMRMediaRemoteNowPlayingInfoElapsedTime"];
    double newDuration = [duration isKindOfClass:[NSNumber class]] ? [duration doubleValue] : 0.0;
    double newElapsed = [elapsed isKindOfClass:[NSNumber class]] ? [elapsed doubleValue] : 0.0;
    if (!isfinite(newDuration) || newDuration < 0.0) newDuration = 0.0;
    if (!isfinite(newElapsed) || newElapsed < 0.0) newElapsed = 0.0;
    if (fabs(self.axs_musicDuration - newDuration) > 0.5 ||
        fabs(self.axs_musicElapsed - newElapsed) > 0.5) changed = YES;
    self.axs_musicDuration = newDuration;
    self.axs_musicElapsed = newElapsed;

    // Artwork decoding is the single most expensive part of a refresh. Only do
    // it when the bytes actually changed (same track keeps the same image).
    id artworkData = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
    NSData *data = [artworkData isKindOfClass:[NSData class]] ? artworkData : nil;
    if (data.length > 0 && ![data isEqualToData:self.axs_lastArtworkData]) {
        self.axs_artworkView.image = [UIImage imageWithData:data];
        self.axs_lastArtworkData = data;
    } else if (!data && self.axs_lastArtworkData) {
        self.axs_artworkView.image = nil;
        self.axs_lastArtworkData = nil;
    }

    NSString *displayTitle = title.length > 0 ? title : @"未在播放";
    NSString *displayArtist = artist ?: @"";
    if (![self.axs_musicTitleLabel.text isEqualToString:displayTitle]) {
        self.axs_musicTitleLabel.text = displayTitle;
        changed = YES;
    }
    if (![self.axs_musicArtistLabel.text isEqualToString:displayArtist]) {
        self.axs_musicArtistLabel.text = displayArtist;
        changed = YES;
    }
    BOOL show = [config axs_reachwall_boolForKey:@"showMusicBar" defaultValue:YES]
                && title.length > 0;
    if (self.axs_musicBar.hidden == show) {
        self.axs_musicBar.hidden = !show;
        changed = YES;
    }
    if (changed) [self setNeedsLayout];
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
@property (nonatomic, assign) BOOL gestureOnButton;
@property (nonatomic, assign) BOOL gestureDidSlide;
@property (nonatomic, assign) NSTimeInterval lastTapTime;
@property (nonatomic, assign) CGPoint lastTapPoint;
@property (nonatomic, assign) NSUInteger tapGeneration;
@property (nonatomic, assign) NSTimeInterval gestureStartTime;
@property (nonatomic, assign) BOOL gestureDidSwipe;
@property (nonatomic, assign) BOOL gestureLongPressShown;
@property (nonatomic, assign) BOOL parallaxRunning;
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
- (void)axs_reachwall_applyVideoPowerSave;
- (void)axs_reachwall_applyBlurPowerSave;
- (NSString *)axs_reachwall_currentMediaPath;
- (NSArray<NSString *> *)axs_reachwall_playlist;
- (void)axs_reachwall_startTimers;
- (void)axs_reachwall_stopTimers;
- (void)axs_reachwall_tick;
- (void)axs_reachwall_refreshMusic;
- (BOOL)axs_reachwall_interactionEnabled;
- (CGPoint)axs_reachwall_containerPointForScreenPoint:(CGPoint)screenPoint;
- (void)axs_reachwall_performQuickAction:(NSInteger)index;
- (void)axs_reachwall_performMusicCommand:(NSInteger)index;
- (void)axs_reachwall_handleTapAt:(CGPoint)point;
- (void)axs_reachwall_refreshFeatureFlags;
- (void)axs_reachwall_evaluateThrottle;
- (void)axs_reachwall_writeStatusNow;
- (nullable NSString *)axs_reachwall_scenarioMediaPath;
- (void)axs_reachwall_applyParallax;
- (void)axs_reachwall_stopParallax;
- (void)axs_reachwall_previousWallpaper;
- (void)axs_reachwall_performLongPressAction:(NSInteger)index;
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
        [self axs_reachwall_refreshFeatureFlags];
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

- (void)axs_reachwall_refreshFeatureFlags {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    BOOL lowPower = [config axs_reachwall_boolForKey:@"lowPowerMode" defaultValue:YES];
    BOOL interactions =
        [config axs_reachwall_boolForKey:@"tapToPause" defaultValue:NO] ||
        [config axs_reachwall_boolForKey:@"doubleTapToNext" defaultValue:NO] ||
        [config axs_reachwall_boolForKey:@"slideForBrightness" defaultValue:NO] ||
        [config axs_reachwall_boolForKey:@"showQuickLaunch" defaultValue:NO] ||
        [config axs_reachwall_boolForKey:@"swipeToNext" defaultValue:NO] ||
        [config axs_reachwall_boolForKey:@"longPressMenu" defaultValue:NO] ||
        [config axs_reachwall_boolForKey:@"showMusicControls" defaultValue:YES];
    axsLowPowerMode = lowPower;
    axsVideoPowerSave = [config axs_reachwall_boolForKey:@"videoPowerSave" defaultValue:YES];
    axsInteractionsActive = interactions;
    axsHapticEnabled = [config axs_reachwall_boolForKey:@"hapticEnabled" defaultValue:YES];
    axsDiagnosticsEnabled = [config axs_reachwall_boolForKey:@"diagnosticsEnabled" defaultValue:NO];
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
    BOOL wasLowPower = axsLowPowerMode;
    [self axs_reachwall_refreshFeatureFlags];
    axs_reachwall_invalidatePlaylist();
    self.player.muted = [[AxsReachWallConfig axs_reachwall_shared] axs_reachwall_isVideoMuted];
    [self axs_reachwall_applyVideoPowerSave];
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    if (container) {
        [container axs_reachwall_applyConfiguration];
        [self axs_reachwall_applyBlurPowerSave];
        if (self.isActive) {
            [self axs_reachwall_loadCurrentWallpaper];
            if (wasLowPower != axsLowPowerMode) [self axs_reachwall_startTimers];
        }
    }
    [self axs_reachwall_refreshMusic];
    [self axs_reachwall_applyParallax];
    [self axs_reachwall_evaluateThrottle];
    [self axs_reachwall_writeStatusNow];
}

#pragma mark - Automation, scenarios, parallax and status

- (void)axs_reachwall_writeStatusNow {
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    NSString *directory = axs_reachwall_customWallpaperDirectory();
    NSMutableDictionary *status = [NSMutableDictionary dictionary];
    status[@"loaded"] = @(YES);
    status[@"active"] = @(self.isActive);
    status[@"mediaPath"] = [self axs_reachwall_currentMediaPath] ?: @"";
    status[@"cpuText"] = container.axs_cpuText ?: @"";
    status[@"thermalText"] = container.axs_thermalText ?: @"";
    status[@"throttled"] = @(axsThrottleActive);
    status[@"logPath"] = [directory stringByAppendingPathComponent:@"diagnostics.log"];
    status[@"updated"] = [NSDate date];
    axs_reachwall_writeStatus(status);
}

// Checked every few timer ticks, not on every event. Both the HID temperature
// read and the battery value are cheap, and the client/services are cached.
- (void)axs_reachwall_evaluateThrottle {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    if (![config axs_reachwall_boolForKey:@"autoThrottleEnabled" defaultValue:YES]) {
        if (axsThrottleActive) {
            axsThrottleActive = NO;
            [self axs_reachwall_startTimers];
            [_wallpaperContainer axs_reachwall_applyConfiguration];
            [self axs_reachwall_loadCurrentWallpaper];
            [self axs_reachwall_writeStatusNow];
            AXSLog(@"throttle: off");
        }
        return;
    }
    double thermalLimit = [config axs_reachwall_doubleForKey:@"thermalThreshold" defaultValue:39.0];
    if (thermalLimit < 30.0 || thermalLimit > 60.0) thermalLimit = 39.0;
    double batteryLimit = [config axs_reachwall_doubleForKey:@"batteryThreshold" defaultValue:25.0];
    if (batteryLimit < 5.0 || batteryLimit > 50.0) batteryLimit = 25.0;
    double celsius = axs_reachwall_temperatureCelsius();
    UIDevice *device = [UIDevice currentDevice];
    if (!device.batteryMonitoringEnabled) device.batteryMonitoringEnabled = YES;
    CGFloat level = device.batteryLevel;
    BOOL shouldThrottle = (isfinite(celsius) && celsius > thermalLimit) ||
                          (level >= 0.0 && level * 100.0 < batteryLimit);
    if (shouldThrottle == axsThrottleActive) return;
    axsThrottleActive = shouldThrottle;
    [self axs_reachwall_startTimers];
    [_wallpaperContainer axs_reachwall_applyConfiguration];
    [self axs_reachwall_applyParallax];
    [self axs_reachwall_loadCurrentWallpaper];
    [self axs_reachwall_writeStatusNow];
    AXSLog(@"throttle: %d temp=%.1f battery=%.0f", axsThrottleActive, celsius, level * 100.0);
}

- (nullable NSString *)axs_reachwall_scenarioMediaPath {
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    if (![config axs_reachwall_boolForKey:@"scenarioEnabled" defaultValue:NO]) return nil;
    BOOL day = YES;
    if ([config axs_reachwall_boolForKey:@"scenarioMode" defaultValue:NO]) {
        UIDevice *device = [UIDevice currentDevice];
        if (!device.batteryMonitoringEnabled) device.batteryMonitoringEnabled = YES;
        UIDeviceBatteryState state = device.batteryState;
        day = (state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull);
    } else {
        NSInteger hour = [[NSCalendar currentCalendar] component:NSCalendarUnitHour
                                                         fromDate:[NSDate date]];
        NSInteger start = (NSInteger)[config axs_reachwall_doubleForKey:@"scenarioDayHour"
                                                            defaultValue:7.0];
        if (start < 0 || start > 23) start = 7;
        day = ((hour - start + 24) % 24) < 12;
    }
    NSString *key = day ? @"scenarioDayPath" : @"scenarioNightPath";
    NSString *path = [config axs_reachwall_stringForKey:key defaultValue:@""];
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;
    return path;
}

- (void)axs_reachwall_stopParallax {
    if (!self.parallaxRunning) return;
    self.parallaxRunning = NO;
    UIImageView *imageView = _wallpaperContainer.axs_imageView;
    [imageView.layer removeAllAnimations];
    imageView.transform = CGAffineTransformIdentity;
}

- (void)axs_reachwall_applyParallax {
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    if (!container) return;
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    BOOL enabled = [config axs_reachwall_boolForKey:@"parallaxEnabled" defaultValue:NO]
                   && !axsLowPowerMode && !axsThrottleActive && self.isActive
                   && !container.axs_imageView.hidden;
    if (!enabled) {
        [self axs_reachwall_stopParallax];
        return;
    }
    if (self.parallaxRunning) return;
    self.parallaxRunning = YES;
    // Compositor-driven, no per-frame main-thread work. Disabled in low power
    // mode and while throttled so it cannot reintroduce the heat problem.
    UIImageView *imageView = container.axs_imageView;
    [UIView animateWithDuration:18.0 delay:0.0
        options:UIViewAnimationOptionCurveLinear | UIViewAnimationOptionAutoreverse |
                UIViewAnimationOptionRepeat | UIViewAnimationOptionAllowUserInteraction
        animations:^{ imageView.transform = CGAffineTransformMakeScale(1.08, 1.08); }
        completion:nil];
}

- (void)axs_reachwall_previousWallpaper {
    NSArray<NSString *> *playlist = [self axs_reachwall_playlist];
    if (playlist.count < 2) {
        AXSLog(@"gesture: previous wallpaper (only one media file)");
        return;
    }
    self.playlistIndex = (self.playlistIndex + playlist.count - 1) % playlist.count;
    self.lastSlideshowSwitch = [NSDate date];
    [self axs_reachwall_loadCurrentWallpaper];
    AXSLog(@"gesture: previous wallpaper");
}

- (void)axs_reachwall_performLongPressAction:(NSInteger)index {
    axs_reachwall_haptic();
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    switch (index) {
        case 0:
            [self axs_reachwall_nextWallpaper];
            break;
        case 1:
            self.player.muted = !self.player.muted;
            break;
        case 2: {
            CGFloat next = container.axs_blurView.alpha > 0.01 ? 0.0 : 0.6;
            container.axs_blurView.alpha = next;
            container.axs_blurView.hidden = next < 0.01;
            break;
        }
        default:
            break;
    }
    [container axs_reachwall_showLongPressMenu:NO];
    AXSLog(@"long press action: %ld", (long)index);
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

        if (!alreadyShowing) {
            axs_reachwall_invalidateGeometry();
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
            [self axs_reachwall_loadCurrentWallpaper];
            [self axs_reachwall_startTimers];
            [self axs_reachwall_refreshMusic];
            [self axs_reachwall_writeStatusNow];
            [self axs_reachwall_applyParallax];
            // Check the thermal/battery state right away instead of waiting
            // for the fifth timer tick (up to 15s in low power mode).
            [self axs_reachwall_evaluateThrottle];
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
        // Only mark dirty: forcing layoutIfNeeded here added an extra layout
        // pass on every system layoutSubviews (measurable CPU while animating).
        [superview bringSubviewToFront:container];
        [container setNeedsLayout];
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
        [self axs_reachwall_stopParallax];
        [self axs_reachwall_stopVideo];
        [_wallpaperContainer axs_reachwall_showLongPressMenu:NO];
        axs_reachwall_invalidateGeometry();
        AxsReachWallWallpaperContainer *container = _wallpaperContainer;
        container.axs_imageView.image = nil;
        container.axs_imageView.hidden = YES;
        container.axs_videoView.hidden = YES;
        if (self.pinConstraints.count) {
            [NSLayoutConstraint deactivateConstraints:self.pinConstraints];
        }
        self.pinConstraints = nil;
        [container removeFromSuperview];
        [self axs_reachwall_writeStatusNow];
        AXSLog(@"deactivate");
    } @catch (NSException *exception) {
        AXSLog(@"deactivate exception: %@ %@", exception.name, exception.reason);
    }
}

- (void)axs_reachwall_stopVideo {
    [self axs_reachwall_stopParallax];
    [self.player pause];
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    self.playerLooper = nil;
    self.player = nil;
}

// A looping AVPlayer decodes and composites frames for as long as Reachability
// is open. Playing at 0.75x keeps the wallpaper alive while cutting roughly a
// quarter of that work; the looper still cycles normally at the slower rate.
- (void)axs_reachwall_applyVideoPowerSave {
    if (!self.player || self.player.rate <= 0.0) return;
    CGFloat rate = axsVideoPowerSave ? AxsReachWallPowerSavePlaybackRate : 1.0;
    if (fabs(self.player.rate - rate) > 0.01) self.player.rate = rate;
}

// A live UIVisualEffectView blur over a running video forces the GPU to
// re-blur every frame. Suppress it in low power mode and restore it when the
// media switches back to a still image.
- (void)axs_reachwall_applyBlurPowerSave {
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    if (!container) return;
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    CGFloat blur = (CGFloat)[config axs_reachwall_doubleForKey:@"effectBlur" defaultValue:0.0];
    blur = MIN(MAX(blur, 0.0), 1.0);
    if (axsThrottleActive ||
        (axsLowPowerMode && axsVideoPowerSave && !container.axs_videoView.hidden)) blur = 0.0;
    container.axs_blurView.alpha = blur;
    container.axs_blurView.hidden = blur < 0.01;
}

#pragma mark - Timers, info bar and music

// Fewer wake-ups is the single biggest lever on SpringBoard CPU time here.
// Even the fastest cadence is 2s now; low power (default) is 3s and the
// thermal/battery throttle is 6s.
static NSTimeInterval axs_reachwall_timerInterval(void) {
    if (axsThrottleActive) return 6.0;
    return axsLowPowerMode ? 3.0 : 2.0;
}

- (void)axs_reachwall_startTimers {
    [self axs_reachwall_stopTimers];
    self.refreshTick = 0;
    self.lastNetworkBytes = axs_reachwall_networkBytes();
    self.lastSlideshowSwitch = [NSDate date];
    NSTimeInterval interval = axs_reachwall_timerInterval();
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:interval repeats:YES
                                                        block:^(NSTimer *timer) {
        [weakSelf axs_reachwall_tick];
    }];
    // Let the system coalesce the wake-up with other timers: free battery save.
    self.refreshTimer.tolerance = interval * 0.25;
}

- (void)axs_reachwall_stopTimers {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)axs_reachwall_tick {
    if (!self.isActive) return;
    self.refreshTick += 1;
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;

    // Slower cadence for the syscall-backed metrics and the throttle check.
    if (self.refreshTick % 5 == 0) {
        if ([config axs_reachwall_boolForKey:@"infoMemory" defaultValue:NO])
            container.axs_memoryText = axs_reachwall_freeMemoryText();
        if ([config axs_reachwall_boolForKey:@"infoStorage" defaultValue:NO])
            container.axs_storageText = axs_reachwall_freeStorageText();
        if ([config axs_reachwall_boolForKey:@"infoCarrier" defaultValue:NO])
            container.axs_carrierText = axs_reachwall_networkTypeText();
        [self axs_reachwall_evaluateThrottle];
    }

    BOOL showInfo = [config axs_reachwall_boolForKey:@"showInfoBar" defaultValue:YES];
    // getifaddrs walks every interface; sample it on alternate ticks instead of
    // every wake-up. The label keeps the previous value in between.
    BOOL sampleSyscalls = (self.refreshTick % 2 == 0);
    if (showInfo && sampleSyscalls &&
        [config axs_reachwall_boolForKey:@"infoNetwork" defaultValue:YES]) {
        uint64_t bytes = axs_reachwall_networkBytes();
        uint64_t previous = self.lastNetworkBytes;
        self.lastNetworkBytes = bytes;
        container.axs_infoLabel.accessibilityHint = bytes > previous
            ? axs_reachwall_formatSpeed(bytes - previous) : @"0 B/s";
    }
    // CPU load needs a delta between two samples; alternate ticks are enough.
    BOOL cpuOn = showInfo && [config axs_reachwall_boolForKey:@"infoCPU" defaultValue:NO];
    if (cpuOn) {
        if (sampleSyscalls) {
            double usage = axs_reachwall_cpuUsagePercent();
            container.axs_cpuText = usage >= 0.0
                ? [NSString stringWithFormat:@"CPU %.0f%%", usage] : @"CPU --";
        }
    } else if (container.axs_cpuText) {
        axsCPUHasBaseline = NO;
        container.axs_cpuText = nil;
    }
    BOOL thermalOn = showInfo && [config axs_reachwall_boolForKey:@"infoThermal"
                                                     defaultValue:NO];
    if (thermalOn) {
        NSString *text = axs_reachwall_temperatureText();
        if (![container.axs_thermalText isEqualToString:text]) {
            container.axs_thermalText = text;
        }
    } else if (container.axs_thermalText) {
        container.axs_thermalText = nil;
    }
    if (showInfo) [container axs_reachwall_updateInfoBar];

    // Advance the progress bar locally; NowPlaying itself is polled slowly.
    if ([config axs_reachwall_boolForKey:@"showMusicProgress" defaultValue:YES] &&
        container.axs_musicDuration > 0.0 && !container.axs_musicBar.hidden) {
        container.axs_musicElapsed += axs_reachwall_timerInterval();
        container.axs_musicElapsed = MIN(container.axs_musicElapsed, container.axs_musicDuration);
        [container setNeedsLayout];
    }
    // status.plist is only consumed by the "run self check" button, so a
    // minute-scale write cadence is plenty and avoids constant file I/O.
    if (self.refreshTick % 20 == 0) [self axs_reachwall_writeStatusNow];

    // NowPlaying is polled at most every 6s (12s while throttled). Music
    // control taps trigger an explicit refresh, so feedback stays immediate.
    NSUInteger musicEvery = axsThrottleActive ? 2 : (axsLowPowerMode ? 2 : 3);
    if (self.refreshTick % musicEvery == 0) [self axs_reachwall_refreshMusic];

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
    if (!container || !self.isActive) return;
    BOOL needInfo = container.axs_musicControlsEnabled ||
                    [[AxsReachWallConfig axs_reachwall_shared]
                        axs_reachwall_boolForKey:@"showMusicBar" defaultValue:YES];
    if (!needInfo) return;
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
    return axsInteractionsActive;
}

- (BOOL)axs_reachwall_shouldBlockTapToClose {
    return self.isActive && axsInteractionsActive;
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
    if (![NSThread isMainThread] || !self.isActive || !axsInteractionsActive) return;
    if (event.type != UIEventTypeTouches || event.allTouches.count == 0) return;
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    if (!container || !container.superview) return;
    CGRect visible = [container axs_reachwall_visibleRect];
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    BOOL slideEnabled = [config axs_reachwall_boolForKey:@"slideForBrightness" defaultValue:NO];
    BOOL swipeEnabled = [config axs_reachwall_boolForKey:@"swipeToNext" defaultValue:NO];
    BOOL longPressEnabled = [config axs_reachwall_boolForKey:@"longPressMenu" defaultValue:NO];

    @try {
        for (UITouch *touch in event.allTouches) {
            // Stationary touches are only observed while the long-press menu
            // feature is on; otherwise skip them on this hot path.
            if (touch.phase == UITouchPhaseStationary && !longPressEnabled) continue;
            UIWindow *touchWindow = touch.window;
            if (!touchWindow) continue;
            CGPoint local = [touch locationInView:touchWindow];
            id<UICoordinateSpace> space = (touchWindow.screen ?: UIScreen.mainScreen).coordinateSpace;
            CGPoint screenPoint = [touchWindow convertPoint:local toCoordinateSpace:space];
            CGPoint point = [self axs_reachwall_containerPointForScreenPoint:screenPoint];
            if (!CGRectContainsPoint(visible, point)) continue;

            if (touch.phase == UITouchPhaseBegan) {
                self.gestureStart = point;
                self.gestureStartTime = event.timestamp;
                self.brightnessStart = UIScreen.mainScreen.brightness;
                self.gestureDidSlide = NO;
                self.gestureDidSwipe = NO;
                self.gestureLongPressShown = NO;
                self.gestureOnButton = NO;

                NSInteger menuIndex = [container axs_reachwall_longPressIndexAtPoint:point];
                if (menuIndex >= 0) {
                    self.gestureOnButton = YES;
                    [self axs_reachwall_performLongPressAction:menuIndex];
                    continue;
                }
                if (!container.axs_longPressMenu.hidden) {
                    [container axs_reachwall_showLongPressMenu:NO];
                    self.gestureOnButton = YES;
                    continue;
                }
                NSInteger music = [container axs_reachwall_musicControlIndexAtPoint:point];
                if (music >= 0) {
                    self.gestureOnButton = YES;
                    [container axs_reachwall_setMusicControlHighlighted:music];
                    [self axs_reachwall_performMusicCommand:music];
                    continue;
                }
                NSInteger quick = [container axs_reachwall_quickIndexAtPoint:point];
                if (quick >= 0) {
                    self.gestureOnButton = YES;
                    [container axs_reachwall_setQuickIndexHighlighted:quick];
                    [self axs_reachwall_performQuickAction:quick];
                }
            } else if (touch.phase == UITouchPhaseStationary) {
                if (longPressEnabled && !self.gestureOnButton && !self.gestureDidSlide &&
                    !self.gestureDidSwipe && !self.gestureLongPressShown &&
                    event.timestamp - self.gestureStartTime > 0.6) {
                    self.gestureLongPressShown = YES;
                    [container axs_reachwall_showLongPressMenu:YES];
                    axs_reachwall_haptic();
                }
            } else if (touch.phase == UITouchPhaseMoved) {
                if (self.gestureOnButton || self.gestureLongPressShown) continue;
                CGFloat dx = point.x - self.gestureStart.x;
                CGFloat dy = point.y - self.gestureStart.y;
                if (swipeEnabled && fabs(dx) > 60.0 && fabs(dx) > fabs(dy) * 1.3) {
                    self.gestureDidSwipe = YES;
                    continue;
                }
                if (!slideEnabled) continue;
                if (fabs(dy) > 16.0) {
                    self.gestureDidSlide = YES;
                    CGFloat height = MAX(visible.size.height, 1.0);
                    CGFloat brightness = self.brightnessStart - dy / height;
                    UIScreen.mainScreen.brightness = MIN(MAX(brightness, 0.05), 1.0);
                }
            } else if (touch.phase == UITouchPhaseEnded || touch.phase == UITouchPhaseCancelled) {
                [container axs_reachwall_setQuickIndexHighlighted:-1];
                [container axs_reachwall_setMusicControlHighlighted:-1];
                if (self.gestureDidSwipe && touch.phase == UITouchPhaseEnded) {
                    axs_reachwall_haptic();
                    if (point.x - self.gestureStart.x > 0) [self axs_reachwall_previousWallpaper];
                    else [self axs_reachwall_nextWallpaper];
                    continue;
                }
                if (!container.axs_longPressMenu.hidden) self.gestureOnButton = YES;
                if (self.gestureOnButton || self.gestureDidSlide || self.gestureLongPressShown) continue;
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
        else {
            [strongSelf.player play];
            [strongSelf axs_reachwall_applyVideoPowerSave];
        }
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

- (void)axs_reachwall_performMusicCommand:(NSInteger)index {
    axs_reachwall_haptic();
    // 5 = PreviousTrack, 2 = TogglePlayPause, 4 = NextTrack.
    unsigned int command = 2;
    if (index == 0) command = 5;
    else if (index == 2) command = 4;
    axs_reachwall_sendMRCommand(command);
    AXSLog(@"music command: %u", command);
    // Refresh promptly so the title/artwork/play-state reflect the tap; the
    // periodic poll is deliberately slow in low power mode.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf axs_reachwall_refreshMusic];
    });
}

- (void)axs_reachwall_performQuickAction:(NSInteger)index {
    AxsReachWallWallpaperContainer *container = _wallpaperContainer;
    AxsReachWallConfig *config = [AxsReachWallConfig axs_reachwall_shared];
    NSString *list = [config axs_reachwall_stringForKey:@"quickActions" defaultValue:@""];
    if (list.length > 0) {
        NSMutableArray<NSString *> *schemes = [NSMutableArray array];
        for (NSString *part in [list componentsSeparatedByString:@","]) {
            NSString *trimmed = [part stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) [schemes addObject:trimmed];
            if (schemes.count >= 4) break;
        }
        if (index >= 0 && index < (NSInteger)schemes.count) {
            NSURL *url = [NSURL URLWithString:schemes[index]];
            if (url) {
                axs_reachwall_haptic();
                @try {
                    [[UIApplication sharedApplication] openURL:url options:@{}
                                             completionHandler:nil];
                } @catch (__unused NSException *exception) {
                }
                AXSLog(@"quick action: open %@", schemes[index]);
            }
            return;
        }
    }
    axs_reachwall_haptic();
    switch (index) {
        case 0:
            if (self.player.rate > 0) [self.player pause];
            else {
                [self.player play];
                [self axs_reachwall_applyVideoPowerSave];
            }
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
    if (axsCachedPlaylist) return axsCachedPlaylist;
    NSString *directory = axs_reachwall_customWallpaperDirectory();
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *fileName in [[NSFileManager defaultManager]
                                contentsOfDirectoryAtPath:directory error:NULL]) {
        if (axs_reachwall_mediaTypeForPath(fileName) == AxsReachWallMediaTypeNone) continue;
        // Day/night scenario media are addressed by their own preference keys,
        // so they must not leak into the slideshow playlist.
        if ([fileName hasPrefix:@"day_"] || [fileName hasPrefix:@"night_"]) continue;
        [paths addObject:[directory stringByAppendingPathComponent:fileName]];
    }
    [paths sortUsingSelector:@selector(compare:)];
    axsCachedPlaylist = paths;
    return paths;
}

- (NSString *)axs_reachwall_currentMediaPath {
    NSString *scenario = [self axs_reachwall_scenarioMediaPath];
    if (scenario.length > 0) return scenario;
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
        if (type == AxsReachWallMediaTypeVideo && axsThrottleActive) {
            AXSLog(@"load media: video suppressed by thermal/battery throttle");
            [self axs_reachwall_loadSystemWallpaper];
            return;
        }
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
    [self axs_reachwall_applyBlurPowerSave];
    AXSLog(@"showImage: %@ frame=%@", image ? @"ok" : @"nil",
           NSStringFromCGRect(container.axs_imageView.frame));
    [self axs_reachwall_applyParallax];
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
        [self axs_reachwall_applyBlurPowerSave];
        [player play];
        self.player.rate = axsVideoPowerSave ? AxsReachWallPowerSavePlaybackRate : 1.0;
        AXSLog(@"showVideo: frame=%@ muted=%d",
               NSStringFromCGRect(container.axs_videoView.frame), player.muted);
    } @catch (NSException *exception) {
        AXSLog(@"video exception: %@ %@", exception.name, exception.reason);
        [self axs_reachwall_stopVideo];
        [self axs_reachwall_loadSystemWallpaper];
    }
}

@end
