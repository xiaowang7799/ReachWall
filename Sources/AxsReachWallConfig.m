#import "AxsReachWallConfig.h"
#import "AxsReachWallPreferences.h"

@interface AxsReachWallConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void axs_reachwall_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    AxsReachWallConfig *config = (__bridge AxsReachWallConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config axs_reachwall_reload];
    });
}

@implementation AxsReachWallConfig

+ (instancetype)axs_reachwall_shared {
    static AxsReachWallConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.axs.reachwall.preferences", DISPATCH_QUEUE_SERIAL);
        [self axs_reachwall_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_reachwall_preferencesDidChange,
            (__bridge CFStringRef)AxsReachWallPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self axs_reachwall_reload]; });
    }
    return self;
}

- (void)axs_reachwall_reload {
    self.snapshot = axs_reachwall_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:AxsReachWallPreferencesChanged object:self];
    });
}

- (id)axs_reachwall_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)axs_reachwall_isEnabled {
    id value = [self axs_reachwall_valueForKey:@"enabled" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (NSString *)axs_reachwall_customWallpaperPathValue {
    id value = [self axs_reachwall_valueForKey:@"customWallpaperPath" defaultValue:nil];
    if ([value isKindOfClass:[NSString class]]) {
        return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return @"";
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
