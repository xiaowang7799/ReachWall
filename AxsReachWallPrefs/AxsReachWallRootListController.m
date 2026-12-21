#import "AxsReachWallRootListController.h"
#import "AxsReachWallPreferences.h"
#import "AxsReachWallConfig.h"
#import "AxsReachWallImageCell.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>

typedef NS_ENUM(NSInteger, AxsReachWallPickerPurpose) {
    AxsReachWallPickerPurposeWallpaper = 0,
    AxsReachWallPickerPurposeDay,
    AxsReachWallPickerPurposeNight,
    AxsReachWallPickerPurposeTheme,
};

@interface AxsReachWallRootListController () <AxsReachWallImageCellHandler>
@property (nonatomic, assign) AxsReachWallPickerPurpose axs_pickerPurpose;
@end

@implementation AxsReachWallRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *items = [[self loadSpecifiersFromPlistName:@"AxsReachWallRoot"
                                                           target:self] mutableCopy];
        [self axs_reachwall_addButton:@"使用系统壁纸" action:@selector(axs_reachwall_clearCustomWallpaper:) to:items];

        [items addObject:[PSSpecifier preferenceSpecifierNamed:@"情景壁纸" target:self
                     set:nil get:nil detail:nil cell:PSGroupCell edit:nil]];
        [self axs_reachwall_addButton:@"选择日间壁纸" action:@selector(axs_reachwall_chooseDay:) to:items];
        [self axs_reachwall_addButton:@"选择夜间壁纸" action:@selector(axs_reachwall_chooseNight:) to:items];
        [self axs_reachwall_addButton:@"清除情景壁纸" action:@selector(axs_reachwall_clearScenario:) to:items];

        [items addObject:[PSSpecifier preferenceSpecifierNamed:@"主题与自检" target:self
                     set:nil get:nil detail:nil cell:PSGroupCell edit:nil]];
        [self axs_reachwall_addButton:@"导出当前配置" action:@selector(axs_reachwall_exportTheme:) to:items];
        [self axs_reachwall_addButton:@"导入配置" action:@selector(axs_reachwall_importTheme:) to:items];
        [self axs_reachwall_addButton:@"运行自检" action:@selector(axs_reachwall_showStatus:) to:items];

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

- (void)axs_reachwall_presentPickerWithPurpose:(AxsReachWallPickerPurpose)purpose {
    self.axs_pickerPurpose = purpose;
    NSArray *types;
    if (purpose == AxsReachWallPickerPurposeTheme) {
        types = @[UTTypeData];
    } else {
        // Accept both still images and videos so the reachability area can show
        // either a picture or a looping video.
        types = @[UTTypeImage, UTTypeMovie];
    }
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:types asCopy:YES];
    picker.allowsMultipleSelection = NO;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)axs_reachwall_chooseWallpaperForSpecifier:(PSSpecifier *)specifier {
    [self axs_reachwall_presentPickerWithPurpose:AxsReachWallPickerPurposeWallpaper];
}

- (void)axs_reachwall_chooseDay:(id)sender {
    [self axs_reachwall_presentPickerWithPurpose:AxsReachWallPickerPurposeDay];
}

- (void)axs_reachwall_chooseNight:(id)sender {
    [self axs_reachwall_presentPickerWithPurpose:AxsReachWallPickerPurposeNight];
}

- (void)documentPicker:(UIDocumentPickerViewController *)picker
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    if (self.axs_pickerPurpose == AxsReachWallPickerPurposeTheme) {
        [self axs_reachwall_applyThemeFromURL:url];
        return;
    }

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
    AxsReachWallPickerPurpose purpose = self.axs_pickerPurpose;
    NSString *prefix = @"wallpaper";
    NSString *pathKey = @"customWallpaperPath";
    if (purpose == AxsReachWallPickerPurposeDay) {
        prefix = @"day";
        pathKey = @"scenarioDayPath";
    } else if (purpose == AxsReachWallPickerPurposeNight) {
        prefix = @"night";
        pathKey = @"scenarioNightPath";
    }
    NSString *savedName = [NSString stringWithFormat:@"%@_%@.%@",
                           prefix, [NSUUID UUID].UUIDString, ext];
    NSString *destinationPath = axs_reachwall_customWallpaperPathForName(savedName);
    NSString *destinationDirectory = [destinationPath stringByDeletingLastPathComponent];
    NSFileManager *manager = [NSFileManager defaultManager];
    NSError *error = nil;
    // A scenario holds exactly one media file: drop the previous one so the
    // playlist/slideshow never accumulates orphaned day/night copies.
    if (purpose != AxsReachWallPickerPurposeWallpaper) {
        id previous = axs_reachwall_readPreferences()[pathKey];
        if ([previous isKindOfClass:[NSString class]] && [previous length] > 0) {
            [manager removeItemAtPath:previous error:NULL];
        }
    }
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

    BOOL saved = NO;
    if (purpose == AxsReachWallPickerPurposeWallpaper) {
        NSString *typeValue = (mediaType == AxsReachWallMediaTypeVideo) ? @"video" : @"image";
        saved = axs_reachwall_writePreference(@"customWallpaperType", typeValue, &error) &&
                axs_reachwall_writePreference(pathKey, destinationPath, &error);
    } else {
        saved = axs_reachwall_writePreference(pathKey, destinationPath, &error);
    }
    if (!saved) {
        [self axs_reachwall_showAlertWithTitle:@"设置未保存" message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"];
        [self reloadSpecifiers];
        return;
    }
    [self reloadSpecifiers];
}

- (void)axs_reachwall_clearScenario:(id)sender {
    NSFileManager *manager = [NSFileManager defaultManager];
    for (NSString *key in @[@"scenarioDayPath", @"scenarioNightPath"]) {
        id stored = axs_reachwall_readPreferences()[key];
        if ([stored isKindOfClass:[NSString class]] && [stored length] > 0) {
            [manager removeItemAtPath:stored error:NULL];
        }
        axs_reachwall_writePreference(key, nil, NULL);
    }
    [self reloadSpecifiers];
}

#pragma mark - Themes and self check

- (NSSet<NSString *> *)axs_reachwall_allowedKeys {
    NSMutableSet<NSString *> *keys = [NSMutableSet setWithArray:
        @[@"customWallpaperType", @"scenarioDayPath", @"scenarioNightPath"]];
    for (PSSpecifier *specifier in [self specifiers]) {
        NSString *key = [specifier propertyForKey:@"key"];
        if (key.length > 0) [keys addObject:key];
    }
    return keys;
}

- (void)axs_reachwall_exportTheme:(id)sender {
    NSSet<NSString *> *allowed = [self axs_reachwall_allowedKeys];
    NSDictionary *current = axs_reachwall_readPreferences();
    NSMutableDictionary *theme = [NSMutableDictionary dictionary];
    for (NSString *key in current) {
        if ([allowed containsObject:key]) theme[key] = current[key];
    }
    NSString *directory = axs_reachwall_customWallpaperDirectory();
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                               withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *path = [directory stringByAppendingPathComponent:@"theme.plist"];
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:theme
                        format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
    if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:&error]) {
        [self axs_reachwall_showAlertWithTitle:@"导出失败"
                                      message:error.localizedDescription ?: @"无法写入配置文件。"];
        return;
    }
    UIActivityViewController *sheet = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    sheet.popoverPresentationController.sourceView = self.view;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)axs_reachwall_importTheme:(id)sender {
    [self axs_reachwall_presentPickerWithPurpose:AxsReachWallPickerPurposeTheme];
}

- (void)axs_reachwall_applyThemeFromURL:(NSURL *)url {
    if (![url.pathExtension.lowercaseString isEqualToString:@"plist"]) {
        [self axs_reachwall_showAlertWithTitle:@"无效文件" message:@"请选择导出的 .plist 配置文件。"];
        return;
    }
    NSData *data = [NSData dataWithContentsOfURL:url];
    id decoded = data.length > 0 ? [NSPropertyListSerialization propertyListWithData:data
                                      options:0 format:NULL error:NULL] : nil;
    if (![decoded isKindOfClass:[NSDictionary class]]) {
        [self axs_reachwall_showAlertWithTitle:@"无效文件" message:@"无法读取该配置文件。"];
        return;
    }
    NSSet<NSString *> *allowed = [self axs_reachwall_allowedKeys];
    NSDictionary *theme = decoded;
    NSUInteger applied = 0;
    for (NSString *key in theme) {
        if (![allowed containsObject:key]) continue;
        if (axs_reachwall_writePreference(key, theme[key], NULL)) applied += 1;
    }
    [self reloadSpecifiers];
    [self axs_reachwall_showAlertWithTitle:@"导入完成"
        message:[NSString stringWithFormat:@"已应用 %lu 项设置，重新打开便捷访问即可生效。",
                 (unsigned long)applied]];
}

- (void)axs_reachwall_showStatus:(id)sender {
    NSString *directory = axs_reachwall_customWallpaperDirectory();
    NSString *statusPath = [directory stringByAppendingPathComponent:@"status.plist"];
    NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:statusPath];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"偏好文件：%@", axs_reachwall_preferencesPath()]];
    [lines addObject:[NSString stringWithFormat:@"媒体目录：%@", directory]];
    NSArray *media = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:NULL] ?: @[];
    NSUInteger mediaCount = 0;
    for (NSString *name in media) {
        if (axs_reachwall_mediaTypeForPath(name) != AxsReachWallMediaTypeNone) mediaCount += 1;
    }
    [lines addObject:[NSString stringWithFormat:@"已选媒体：%lu 个", (unsigned long)mediaCount]];
    NSString *logPath = [directory stringByAppendingPathComponent:@"diagnostics.log"];
    [lines addObject:[NSString stringWithFormat:@"日志路径：%@", logPath]];
    if (status.count > 0) {
        id loaded = status[@"loaded"];
        [lines addObject:[NSString stringWithFormat:@"注入状态：%@",
            ([loaded isKindOfClass:[NSNumber class]] && [loaded boolValue]) ? @"已加载" : @"未知"]];
        id active = status[@"active"];
        [lines addObject:[NSString stringWithFormat:@"便捷访问：%@",
            ([active isKindOfClass:[NSNumber class]] && [active boolValue]) ? @"已开启" : @"未开启"]];
        NSString *mediaName = [status[@"mediaPath"] isKindOfClass:[NSString class]]
            ? [status[@"mediaPath"] lastPathComponent] : nil;
        [lines addObject:[NSString stringWithFormat:@"当前媒体：%@", mediaName ?: @"系统壁纸"]];
        NSString *cpu = [status[@"cpuText"] isKindOfClass:[NSString class]] ? status[@"cpuText"] : nil;
        NSString *temp = [status[@"thermalText"] isKindOfClass:[NSString class]] ? status[@"thermalText"] : nil;
        [lines addObject:[NSString stringWithFormat:@"运行状态：%@  %@", cpu ?: @"CPU --", temp ?: @"温度 --"]];
        NSString *throttle = [status[@"throttled"] isKindOfClass:[NSNumber class]] && [status[@"throttled"] boolValue]
            ? @"已降级" : @"正常";
        [lines addObject:[NSString stringWithFormat:@"功耗策略：%@", throttle]];
    } else {
        [lines addObject:@"尚无运行记录：请先开启一次便捷访问，或开启「写入诊断日志」。"];
    }
    [self axs_reachwall_showAlertWithTitle:@"运行自检" message:[lines componentsJoinedByString:@"\n"]];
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
