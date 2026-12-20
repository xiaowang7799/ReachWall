#import "AxsReachWallImageCell.h"
#import <UIKit/UIKit.h>

@interface AxsReachWallImageCell ()
@property (nonatomic, strong) UITapGestureRecognizer *tapRecognizer;
@end

@implementation AxsReachWallImageCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier
                     specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:identifier specifier:specifier];
    if (self) {
        _tapRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                             action:@selector(axs_reachwall_cellTapped:)];
        _tapRecognizer.cancelsTouchesInView = NO;
        [self.contentView addGestureRecognizer:_tapRecognizer];
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        [self axs_reachwall_reloadState];
    }
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    [self axs_reachwall_reloadState];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.handler = nil;
}

- (void)axs_reachwall_reloadState {
    self.textLabel.text = self.specifier.name ?: @"";
    self.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    self.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    if (self.handler && [self.handler respondsToSelector:@selector(axs_reachwall_wallpaperPathForSpecifier:)]) {
        NSString *path = [self.handler axs_reachwall_wallpaperPathForSpecifier:self.specifier];
        // Show the file name instead of the full absolute path, which would
        // be truncated in the narrow detail label.
        self.detailTextLabel.text = path.length > 0 ? path.lastPathComponent : @"未选择，点击选择图片或视频";
    } else {
        id detail = [self.specifier propertyForKey:@"detail"];
        NSString *detailText = ([detail isKindOfClass:[NSString class]]) ? detail : nil;
        self.detailTextLabel.text = (detailText.length > 0) ? detailText : @"未选择，点击选择图片或视频";
    }
}

- (void)axs_reachwall_cellTapped:(UITapGestureRecognizer *)recognizer {
    if (!self.handler) return;
    if ([self.handler respondsToSelector:@selector(axs_reachwall_chooseWallpaperForSpecifier:)]) {
        [self.handler axs_reachwall_chooseWallpaperForSpecifier:self.specifier];
    }
}

@end
