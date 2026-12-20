#pragma once

#import <Foundation/Foundation.h>

@interface AxsReachWallConfig : NSObject
+ (instancetype)axs_reachwall_shared;
- (BOOL)axs_reachwall_isEnabled;
- (id)axs_reachwall_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)axs_reachwall_reload;
@end
