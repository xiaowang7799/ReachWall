#import "AxsReachWallRootListController.h"
#import "AxsReachWallPreferences.h"
#import "AxsReachWallConfig.h"
#import "AxsReachWallImageCell.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>

@interface AxsReachWallRootListController () <AxsReachWallImageCellHandler>
@end

@implementation AxsReachWallRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *items = [[self loadSpecifiersFromPlistName:@"AxsReachWallRoot"
                                                           target:self] mutableCopy];
        [self axs_reachwall_addButton:@"使用系统壁纸" action:@selector(axs_reachwall_clearCustomWallpaper:) to:items];
        [items addObject:[PSSpecifier preferenceSpecifierNamed:@"关于我们" target:self
                     set:nil get:nil detail:nil cell:PSGroupCell edit:nil]];
        [self axs_reachwall_addButton:@"Sileo 越狱源" action:@selector(axs_reachwall_openRepository:) to:items];
        [self axs_reachwall_addButton:@"TG分享频道" action:@selector(axs_reachwall_openTelegram:) to:items];
        [self axs_reachwall_addButton:@"QQ交流群组" action:@selector(axs_reachwall_openQQ:) to:items];
        _specifiers = items;
    }
    return _specifiers;
}

- (void)axs_reachwall_addButton:(NSString *)title action:(SEL)action to:(NSMutableArray *)items {
    PSSpecifier *item = [PSSpecifier preferenceSpecifierNamed:title target:self
                          set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    item.buttonAction = action;
    [items addObject:item];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return nil;
    return axs_reachwall_readPreferences()[key] ?: [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return;
    NSError *error = nil;
    if (!axs_reachwall_writePreference(key, value, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self reloadSpecifiers];
    }
}

- (void)axs_reachwall_showAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)axs_reachwall_chooseWallpaperForSpecifier:(PSSpecifier *)specifier {
    // Accept both still images and videos so the reachability area can show
    // either a picture or a looping video.
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeImage, UTTypeMovie] asCopy:YES];
    picker.allowsMultipleSelection = NO;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)picker
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;

    // asCopy:YES returns a URL inside our own container, which is not
    // security-scoped; startAccessingSecurityScopedResource then returns NO.
    // Treat that as normal and rely on the actual read attempt below.
    BOOL authorized = [url startAccessingSecurityScopedResource];

    // Classify by the file extension, which is authoritative for the saved
    // media. Fall back to the picker's declared type when there is no extension.
    NSString *fileName = url.lastPathComponent;
    AxsReachWallMediaType mediaType = axs_reachwall_mediaTypeForPath(fileName);
    NSString *ext = fileName.pathExtension.lowercaseString;
    if (mediaType == AxsReachWallMediaTypeNone) {
        // No recognizable extension: read the file's UTI via resource values.
        // NSURLTypeIdentifierKey returns a plain NSString on every SDK.
        NSString *typeIdentifier = nil;
        NSDictionary *values = [url resourceValuesForKeys:@[NSURLTypeIdentifierKey] error:NULL];
        id contentType = values[NSURLTypeIdentifierKey];
        if ([contentType isKindOfClass:[NSString class]]) {
            typeIdentifier = contentType;
        }
        if (UTTypeMovie && [typeIdentifier isEqualToString:UTTypeMovie.identifier]) {
            mediaType = AxsReachWallMediaTypeVideo;
            if (ext.length == 0) ext = @"mov";
        } else {
            mediaType = AxsReachWallMediaTypeImage;
            if (ext.length == 0) ext = @"png";
        }
    }

    NSData *mediaData = [NSData dataWithContentsOfURL:url];
    if (mediaData.length == 0) {
        if (authorized) [url stopAccessingSecurityScopedResource];
        [self axs_reachwall_showAlertWithTitle:@"读取失败" message:@"无法读取该文件，请换一个再试。"];
        return;
    }

    // Validate the payload before persisting it. A corrupt file would leave
    // the reachability area blank (or a video that never plays).
    BOOL valid = NO;
    NSString *invalidMessage = nil;
    if (mediaType == AxsReachWallMediaTypeVideo) {
        AVAsset *asset = [AVAsset assetWithURL:url];
        valid = asset.isPlayable && asset.duration.value > 0;
        invalidMessage = @"无法播放该视频，请换一个再试。";
    } else {
        valid = [UIImage imageWithData:mediaData] != nil;
        invalidMessage = @"无法读取该图片，请换一张再试。";
    }
    if (!valid) {
        if (authorized) [url stopAccessingSecurityScopedResource];
        [self axs_reachwall_showAlertWithTitle:@"无效文件" message:invalidMessage];
        return;
    }

    // Give every selection a unique name and keep the previously picked media
    // in the same directory. The slideshow walks this directory in order, so
    // users can build a playlist simply by picking files repeatedly.
    NSString *savedName = [NSString stringWithFormat:@"wallpaper_%@.%@",
                           [NSUUID UUID].UUIDString, ext];
    NSString *destinationPath = axs_reachwall_customWallpaperPathForName(savedName);
    NSString *destinationDirectory = [destinationPath stringByDeletingLastPathComponent];
    NSFileManager *manager = [NSFileManager defaultManager];
    NSError *error = nil;
    if (![manager createDirectoryAtPath:destinationDirectory
            withIntermediateDirectories:YES attributes:nil error:&error]) {
        if (authorized) [url stopAccessingSecurityScopedResource];
        [self axs_reachwall_showAlertWithTitle:@"保存失败" message:error.localizedDescription ?: @"无法创建壁纸保存目录。"];
        return;
    }

    if (![mediaData writeToFile:destinationPath options:NSDataWritingAtomic error:&error]) {
        if (authorized) [url stopAccessingSecurityScopedResource];
        [self axs_reachwall_showAlertWithTitle:@"保存失败" message:error.localizedDescription ?: @"无法保存选择的文件。"];
        return;
    }
    if (authorized) [url stopAccessingSecurityScopedResource];

    NSString *typeValue = (mediaType == AxsReachWallMediaTypeVideo) ? @"video" : @"image";
    if (!axs_reachwall_writePreference(@"customWallpaperType", typeValue, &error) ||
        !axs_reachwall_writePreference(@"customWallpaperPath", destinationPath, &error)) {
        [self axs_reachwall_showAlertWithTitle:@"设置未保存" message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"];
        [self reloadSpecifiers];
        return;
    }
    [self reloadSpecifiers];
}

- (NSString *)axs_reachwall_wallpaperPathForSpecifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return @"";
    id value = axs_reachwall_readPreferences()[key];
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

- (void)axs_reachwall_clearCustomWallpaper:(id)sender {
    NSFileManager *manager = [NSFileManager defaultManager];
    // Capture the path before clearing the preference, otherwise the file
    // cannot be located once the key is removed.
    id stored = axs_reachwall_readPreferences()[@"customWallpaperPath"];
    NSString *current = [stored isKindOfClass:[NSString class]] ? stored : nil;

    NSError *error = nil;
    if (!axs_reachwall_writePreference(@"customWallpaperPath", nil, &error) ||
        !axs_reachwall_writePreference(@"customWallpaperType", nil, &error)) {
        [self axs_reachwall_showAlertWithTitle:@"设置未保存" message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"];
        [self reloadSpecifiers];
        return;
    }
    if (current.length > 0) [manager removeItemAtPath:current error:NULL];
    // "Use system wallpaper" clears the whole playlist, not just the current
    // entry, otherwise a later slideshow would resurrect the old media.
    NSString *mediaDirectory = axs_reachwall_customWallpaperDirectory();
    for (NSString *fileName in [manager contentsOfDirectoryAtPath:mediaDirectory error:NULL]) {
        if (axs_reachwall_mediaTypeForPath(fileName) != AxsReachWallMediaTypeNone) {
            [manager removeItemAtPath:[mediaDirectory stringByAppendingPathComponent:fileName] error:NULL];
        }
    }
    // Also clean up the legacy fixed-name file from older versions.
    [manager removeItemAtPath:axs_reachwall_legacyWallpaperPath() error:NULL];
    [self reloadSpecifiers];
}

- (void)axs_reachwall_openURL:(NSURL *)url fallback:(NSURL *)fallback {
    if (!url) return;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        if (fallback) {
            [self axs_reachwall_openURL:fallback fallback:nil];
        } else {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法打开链接"
                message:@"请确认已安装对应应用。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        }
    }];
}

- (void)axs_reachwall_openRepository:(id)sender {
    NSString *source = @"https://axs66.github.io/pro";
    // Encode the entire URL as a path component, including its own delimiters.
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                              @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *encoded = [source stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSURL *primary = [NSURL URLWithString:[@"sileo://source/" stringByAppendingString:encoded]];
    [self axs_reachwall_openURL:primary fallback:[NSURL URLWithString:source]];
}

- (void)axs_reachwall_openTelegram:(id)sender {
    [self axs_reachwall_openURL:[NSURL URLWithString:@"tg://resolve?domain=wxfx8"]
                   fallback:[NSURL URLWithString:@"https://t.me/wxfx8"]];
}

- (void)axs_reachwall_openQQ:(id)sender {
    [self axs_reachwall_openURL:[NSURL URLWithString:@"mqqapi://card/show_pslcard?src_type=internal&version=1&uin=678055716&card_type=group&source=qrcode"] fallback:nil];
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    if ([cell isKindOfClass:[AxsReachWallImageCell class]]) {
        AxsReachWallImageCell *imageCell = (AxsReachWallImageCell *)cell;
        imageCell.handler = self;
        [imageCell axs_reachwall_reloadState];
    }
}


@end
