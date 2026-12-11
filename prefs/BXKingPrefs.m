/*
 * 全局返回 设置面板（自带 PreferenceBundle）
 * 根页面走标准 PSListController + Root.plist（与原插件一致，稳定）；
 * 只自定义「黑名单 App」页，列表数据来自桌面进程发布的完整清单。
 */
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kDom = @"com.colorblack.bottomx";
static NSString *const kAppsDom = @"com.colorblack.bottomx.applist";

static NSArray *BXBlockedIDs(void) {
    NSMutableArray *out = [NSMutableArray array];
    CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("GlobalBlockedApps"),
                                                    (__bridge CFStringRef)kDom);
    if (v) {
        if (CFGetTypeID(v) == CFArrayGetTypeID()) [out addObjectsFromArray:(__bridge NSArray *)v];
        CFRelease(v);
    }
    if (!out.count) {
        id raw = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kDom][@"GlobalBlockedApps"];
        if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    }
    return out;
}

static void BXSaveBlockedIDs(NSArray *ids) {
    NSArray *arr = [ids sortedArrayUsingSelector:@selector(compare:)];
    CFPreferencesSetAppValue(CFSTR("GlobalBlockedApps"),
                             (__bridge CFPropertyListRef)arr,
                             (__bridge CFStringRef)kDom);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kDom);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *d = [[ud persistentDomainForName:kDom] mutableCopy] ?: [NSMutableDictionary dictionary];
    d[@"GlobalBlockedApps"] = arr;
    [ud setPersistentDomain:d forName:kDom];
    [ud synchronize];
    for (NSString *p in @[@"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
                          @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"])
        [d writeToFile:p atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
}

static NSArray *BXPublishedApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("apps"), (__bridge CFStringRef)kAppsDom);
    if (v) {
        if (CFGetTypeID(v) == CFArrayGetTypeID()) {
            for (id d in (__bridge NSArray *)v) {
                if (![d isKindOfClass:[NSDictionary class]]) continue;
                NSString *bid = d[@"id"];
                NSString *name = d[@"name"];
                if (![bid isKindOfClass:[NSString class]] || !bid.length) continue;
                if (![name isKindOfClass:[NSString class]] || !name.length) name = bid;
                [out addObject:@{ @"id": bid, @"name": name }];
            }
        }
        CFRelease(v);
    }
    return out;
}

static NSArray *BXLocalApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        Class wsC = objc_getClass("LSApplicationWorkspace");
        id ws = wsC ? ((id (*)(id, SEL))objc_msgSend)((id)wsC, sel_registerName("defaultWorkspace")) : nil;
        NSMutableArray *all = [NSMutableArray array];
        for (NSString *s in @[@"allApplications", @"allInstalledApplications"]) {
            SEL sel = sel_registerName(s.UTF8String);
            if (!ws || ![ws respondsToSelector:sel]) continue;
            id a = ((id (*)(id, SEL))objc_msgSend)(ws, sel);
            if ([a isKindOfClass:[NSArray class]]) [all addObjectsFromArray:(NSArray *)a];
        }
        NSMutableDictionary *byId = [NSMutableDictionary dictionary];
        for (id app in all) {
            @try {
                NSString *bid = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
                if (![bid isKindOfClass:[NSString class]] || !bid.length) continue;
                NSString *name = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("localizedName"));
                if (![name isKindOfClass:[NSString class]] || !name.length) name = bid;
                byId[bid] = @{ @"id": bid, @"name": name };
            } @catch (NSException *e) { /* ignore */ }
        }
        [out addObjectsFromArray:[byId allValues]];
    } @catch (NSException *e) { /* ignore */ }
    return out;
}

static NSArray *BXAllApps(void) {
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    for (NSDictionary *a in BXPublishedApps()) byId[a[@"id"]] = a;
    for (NSDictionary *a in BXLocalApps()) if (!byId[a[@"id"]]) byId[a[@"id"]] = a;
    return [[byId allValues] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
}

/* 根页面：只声明类，specifiers 交给 PSListController 读本 bundle 的 Root.plist */
@interface BXKingRootController : PSListController
@end

@implementation BXKingRootController
@end

/* 黑名单页 */
@interface BXKingAppListController : PSListController <UISearchResultsUpdating>
@end

@implementation BXKingAppListController {
    NSString *_query;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"黑名单 App";
    if (@available(iOS 13.0, *)) {
        UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
        sc.obscuresBackgroundDuringPresentation = NO;
        sc.searchResultsUpdater = self;
        sc.searchBar.placeholder = @"搜索 App 名称或 Bundle ID";
        self.navigationItem.searchController = sc;
        self.definesPresentationContext = YES;
    }
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    _query = [sc.searchBar.text copy];
    [self reloadSpecifiers];
}

- (NSArray *)specifiers {
    NSArray *apps = BXAllApps();
    NSArray *ids = BXBlockedIDs();
    NSString *q = [_query lowercaseString] ?: @"";

    NSMutableArray *specs = [NSMutableArray array];
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:
                      [NSString stringWithFormat:@"全部应用（%lu） · 已选 %lu",
                       (unsigned long)apps.count, (unsigned long)ids.count]];
    [g setProperty:@"打开开关 = 该 App 不启用返回手势（冷启动也不加载插件）。"
           forKey:@"footerText"];
    [specs addObject:g];

    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length && ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) continue;
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:name
                                                         target:self
                                                            set:@selector(bxSetBlock:forSpecifier:)
                                                            get:@selector(bxGetBlock:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [row setProperty:bid forKey:@"bxBundleId"];
        [specs addObject:row];
    }
    return specs;
}

- (id)bxGetBlock:(PSSpecifier *)sp {
    NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
    return @([BXBlockedIDs() containsObject:bid]);
}

- (void)bxSetBlock:(NSNumber *)val forSpecifier:(PSSpecifier *)sp {
    NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
    if (!bid.length) return;
    NSMutableArray *ids = [BXBlockedIDs() mutableCopy];
    if ([val boolValue]) { if (![ids containsObject:bid]) [ids addObject:bid]; }
    else [ids removeObject:bid];
    BXSaveBlockedIDs(ids);
    dispatch_async(dispatch_get_main_queue(), ^{ [self reloadSpecifiers]; });
}
@end
