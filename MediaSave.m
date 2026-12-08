#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <string.h>
#import "RegionMenu.h"

static NSString *const MotionKey = @"local.tiktok.save-motion";
static char ContentKey, ButtonKey;
static BOOL saving;

static id ObjectGetter(id object, NSString *name) {
    if (!object) return nil;
    SEL selector = NSSelectorFromString(name);
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    if (!method || method_getNumberOfArguments(method) != 2) return nil;
    char type[32] = {0};
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != '@' || type[1] == '?') return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static NSArray<NSURL *> *SourceURLs(id source) {
    NSArray *entries;
    if ([source isKindOfClass:NSURL.class] || [source isKindOfClass:NSString.class]) {
        entries = @[source];
    } else {
        entries = ObjectGetter(source, @"originURLList");
        if (![entries isKindOfClass:NSArray.class] || !entries.count) {
            entries = ObjectGetter(source, @"URLList");
        }
        if (![entries isKindOfClass:NSArray.class]) return @[];
    }
    NSMutableOrderedSet<NSURL *> *result = [NSMutableOrderedSet orderedSet];
    for (id item in entries) {
        NSURL *url = [item isKindOfClass:NSURL.class] ? item :
            [item isKindOfClass:NSString.class] ? [NSURL URLWithString:item] : nil;
        if (url.host.length && [url.scheme.lowercaseString isEqualToString:@"https"]) {
            [result addObject:url];
        }
    }
    return result.array;
}

static UIViewController *Presenter(UIWindow *window) {
    if (!window) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (scene.activationState != UISceneActivationStateForegroundActive ||
                ![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if (candidate.isKeyWindow) { window = candidate; break; }
            }
            if (window) break;
        }
    }
    UIViewController *current = window.rootViewController;
    while (current) {
        UIViewController *next = current.presentedViewController;
        if (!next && [current isKindOfClass:UINavigationController.class]) {
            next = ((UINavigationController *)current).visibleViewController;
        }
        if (!next && [current isKindOfClass:UITabBarController.class]) {
            next = ((UITabBarController *)current).selectedViewController;
        }
        if (!next || next == current) return current;
        current = next;
    }
    return nil;
}

static void Notice(UIWindow *window, NSString *text) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Сохранение медиа"
        message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"ОК" style:UIAlertActionStyleCancel handler:nil]];
    [Presenter(window) presentViewController:alert animated:YES completion:nil];
}

@interface MediaEntry : NSObject
@property(nonatomic, copy) NSArray<NSURL *> *urls;
@property(nonatomic) BOOL video;
@end

@implementation MediaEntry
@end

static MediaEntry *Entry(NSArray<NSURL *> *urls, BOOL video) {
    MediaEntry *entry = [MediaEntry new];
    entry.urls = urls;
    entry.video = video;
    return entry;
}

static NSArray<MediaEntry *> *MediaForAweme(id aweme) {
    NSArray *photos = ObjectGetter(ObjectGetter(aweme, @"photoAlbum"), @"photos");
    if ([photos isKindOfClass:NSArray.class] && photos.count) {
        NSMutableArray<MediaEntry *> *items = [NSMutableArray array];
        BOOL saveMotion = [NSUserDefaults.standardUserDefaults boolForKey:MotionKey];
        for (id photo in photos) {
            [items addObject:Entry(SourceURLs(ObjectGetter(photo, @"originPhotoURL")), NO)];
            if (saveMotion) {
                id motion = ObjectGetter(photo, @"dynamicImageURL");
                NSArray<NSURL *> *motionURLs = SourceURLs(motion);
                if (motionURLs.count) [items addObject:Entry(motionURLs, YES)];
            }
        }
        return items;
    }

    id video = ObjectGetter(aweme, @"video");
    if (!video) return @[];
    return @[Entry(SourceURLs(ObjectGetter(video, @"downloadNoWatermarkURL")), YES)];
}

static NSString *LocalExtension(NSURLResponse *response, BOOL video) {
    NSDictionary<NSString *, NSString *> *byMIME = @{@"video/mp4": @"mp4",
        @"video/quicktime": @"mov", @"video/x-m4v": @"m4v", @"image/jpeg": @"jpg",
        @"image/png": @"png", @"image/heic": @"heic", @"image/heif": @"heif",
        @"image/webp": @"webp", @"image/gif": @"gif"};
    NSArray *allowed = video ? @[@"mp4", @"mov", @"m4v"] :
        @[@"jpeg", @"jpg", @"png", @"heic", @"heif", @"webp", @"gif"];
    NSString *mime = response.MIMEType.lowercaseString ?: @"";
    NSString *mapped = byMIME[mime];
    if (mapped) return [allowed containsObject:mapped] ? mapped : nil;
    if (mime.length && ![mime isEqualToString:@"application/octet-stream"] &&
        ![mime hasPrefix:video ? @"video/" : @"image/"]) return nil;
    NSString *ext = response.suggestedFilename.pathExtension.lowercaseString ?: @"";
    return [allowed containsObject:ext] ? ext : video ? @"mp4" : @"jpg";
}

static void SaveNext(NSArray<MediaEntry *> *items, NSUInteger itemIndex, NSUInteger mirrorIndex,
                     NSUInteger saved, UIWindow *window) {
    if (itemIndex >= items.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            saving = NO;
            Notice(window, [NSString stringWithFormat:@"Сохранено в «Фото»: %lu из %lu.",
                (unsigned long)saved, (unsigned long)items.count]);
        });
        return;
    }
    MediaEntry *item = items[itemIndex];
    if (mirrorIndex >= item.urls.count) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            SaveNext(items, itemIndex + 1, 0, saved, window);
        });
        return;
    }
    NSURLSessionDownloadTask *task = [NSURLSession.sharedSession downloadTaskWithURL:item.urls[mirrorIndex]
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (id)response : nil;
        NSString *ext = LocalExtension(response, item.video);
        if (error || !location || http.statusCode < 200 || http.statusCode >= 300 || !ext ||
            ![response.URL.scheme.lowercaseString isEqualToString:@"https"]) {
            SaveNext(items, itemIndex, mirrorIndex + 1, saved, window);
            return;
        }
        NSString *name = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:ext];
        NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
        if (![NSFileManager.defaultManager moveItemAtURL:location toURL:file error:NULL]) {
            SaveNext(items, itemIndex, mirrorIndex + 1, saved, window);
            return;
        }
        [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
            PHAssetCreationRequest *asset = [PHAssetCreationRequest creationRequestForAsset];
            PHAssetResourceType type = item.video ? PHAssetResourceTypeVideo : PHAssetResourceTypePhoto;
            [asset addResourceWithType:type fileURL:file options:nil];
        } completionHandler:^(BOOL success, NSError *saveError) {
            [NSFileManager.defaultManager removeItemAtURL:file error:NULL];
            if (success) SaveNext(items, itemIndex + 1, 0, saved + 1, window);
            else SaveNext(items, itemIndex, mirrorIndex + 1, saved, window);
        }];
    }];
    [task resume];
}

@interface MediaSaveButton : UIButton
@property(nonatomic, weak) UIView *mediaCell;
@end

@implementation MediaSaveButton
- (void)saveCurrent {
    if (saving) { Notice(self.window, @"Дождитесь завершения текущего сохранения."); return; }
    UIView *cell = self.mediaCell;
    id configured = objc_getAssociatedObject(cell, &ContentKey);
    id controllerModel = ObjectGetter(ObjectGetter(cell, @"viewController"), @"model");
    BOOL storyCell = [cell isKindOfClass:NSClassFromString(@"TTKStoryDetailTableViewCell")];
    id aweme = storyCell ? ObjectGetter(configured, @"currentPlayingStory") ?: configured : configured;
    NSArray<MediaEntry *> *items = MediaForAweme(aweme);
    if (!items.count) {
        aweme = storyCell ? ObjectGetter(controllerModel, @"currentPlayingStory") ?: controllerModel : controllerModel;
        items = MediaForAweme(aweme);
    }
    BOOL hasSource = NO;
    for (MediaEntry *item in items) {
        if (item.urls.count) { hasSource = YES; break; }
    }
    if (!hasSource) { Notice(self.window, @"TikTok не предоставил исходное фото или видео без водяного знака."); return; }

    saving = YES;
    UIWindow *window = self.window;
    NSArray<MediaEntry *> *selection = items;
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
        if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            SaveNext(selection, 0, 0, 0, window);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                saving = NO;
                Notice(window, @"Разрешите приложению добавлять файлы в «Фото» в настройках iOS.");
            });
        }
    }];
}
@end

static void ConfigureButton(UIView *cell, id model) {
    objc_setAssociatedObject(cell, &ContentKey, model, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    MediaSaveButton *button = objc_getAssociatedObject(cell, &ButtonKey);
    if (button || ![cell isKindOfClass:UIView.class]) return;

    button = [[MediaSaveButton alloc] initWithFrame:CGRectZero];
    button.mediaCell = cell;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.accessibilityLabel = @"Сохранить медиа";
    button.tintColor = UIColor.whiteColor;
    button.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
    button.layer.cornerRadius = 22;
    [button setImage:[UIImage systemImageNamed:@"arrow.down.to.line"] forState:UIControlStateNormal];
    [button addTarget:button action:@selector(saveCurrent) forControlEvents:UIControlEventTouchUpInside];
    [cell addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.topAnchor constraintEqualToAnchor:cell.safeAreaLayoutGuide.topAnchor constant:56],
        [button.trailingAnchor constraintEqualToAnchor:cell.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [button.widthAnchor constraintEqualToConstant:44],
        [button.heightAnchor constraintEqualToConstant:44]
    ]];
    objc_setAssociatedObject(cell, &ButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void InstallCellHook(Class cls, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), "v24@0:8@16")) return;
    IMP original = method_getImplementation(method);
    IMP hook = imp_implementationWithBlock(^(UIView *cell, id model) {
        ((void (*)(id, SEL, id))original)(cell, selector, model);
        if (NSThread.isMainThread) ConfigureButton(cell, model);
    });
    if (!class_addMethod(cls, selector, hook, method_getTypeEncoding(method))) {
        class_replaceMethod(cls, selector, hook, method_getTypeEncoding(method));
    }
}

static void OpenSettings(void) {
    BOOL motion = [NSUserDefaults.standardUserDefaults boolForKey:MotionKey];
    UIAlertController *settings = [UIAlertController alertControllerWithTitle:@"Сохранение медиа"
        message:@"Откройте пост или историю и нажмите кнопку со стрелкой. Фото сохраняются из исходного источника. Видео сохраняются, когда TikTok предоставляет вариант без водяного знака."
        preferredStyle:UIAlertControllerStyleAlert];
    [settings addAction:[UIAlertAction actionWithTitle:motion ? @"Не сохранять видео движения" : @"Сохранять видео движения"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            [NSUserDefaults.standardUserDefaults setBool:!motion forKey:MotionKey];
        }]];
    [settings addAction:[UIAlertAction actionWithTitle:@"Готово" style:UIAlertActionStyleCancel handler:nil]];
    [Presenter(nil) presentViewController:settings animated:YES completion:nil];
}

__attribute__((constructor))
static void StartMediaSave(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSString *name in @[@"AWEFeedViewTemplateCell", @"AWEAwemeDetailTableViewCell",
                                 @"TTKStoryDetailTableViewCell"]) {
            Class cls = NSClassFromString(name);
            if (!cls) continue;
            InstallCellHook(cls, @"configWithModel:");
            InstallCellHook(cls, @"configureWithModel:");
        }
        TRMInstall(^{ OpenSettings(); }, [UIImage systemImageNamed:@"arrow.down.to.line"]);
    });
}
