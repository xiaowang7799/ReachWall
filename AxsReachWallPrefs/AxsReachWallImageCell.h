#pragma once

#import <Foundation/Foundation.h>
#import <Preferences/PSTableCell.h>
#import <Preferences/PSSpecifier.h>

NS_ASSUME_NONNULL_BEGIN

@protocol AxsReachWallImageCellHandler <NSObject>
- (void)axs_reachwall_chooseWallpaperForSpecifier:(PSSpecifier *)specifier;
- (NSString *)axs_reachwall_wallpaperPathForSpecifier:(PSSpecifier *)specifier;
@end

@interface AxsReachWallImageCell : PSTableCell
@property (nonatomic, weak) id<AxsReachWallImageCellHandler> handler;
- (void)axs_reachwall_reloadState;
@end

NS_ASSUME_NONNULL_END
