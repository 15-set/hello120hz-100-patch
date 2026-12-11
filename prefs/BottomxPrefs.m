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

static BOOL BXBoolPref(NSString *key, BOOL def) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)kDom);
    BOOL r = def;
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) r = CFBooleanGetValue((CFBooleanRef)v);
        else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
            int32_t n = 0;
            if (CFNumberGetValue((CFNumberRef)v, kCFNumberSInt32Type, &n)) r = n != 0;
        }
        CFRelease(v);
    }
    if (!v) {
        id raw = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kDom][key];
        if ([raw isKindOfClass:[NSNumber class]]) r = [raw boolValue];
    }
    return r;
}

static void BXSetBoolPref(NSString *key, BOOL value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             value ? kCFBooleanTrue : kCFBooleanFalse,
                             (__bridge CFStringRef)kDom);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kDom);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *d = [[ud persistentDomainForName:kDom] mutableCopy] ?: [NSMutableDictionary dictionary];
    d[key] = @(value);
    [ud setPersistentDomain:d forName:kDom];
    [ud synchronize];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
}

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

/* 根页面：specifiers 自己构建（不依赖 PSListController 的 Root.plist 懒加载，
 * 上一版交给系统自动读 plist 结果就是一片白板）。 */
@interface BottomxRootListController : PSListController
@end

@implementation BottomxRootListController {
    NSArray *_bxSpecs;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"全局返回";
}

- (NSArray *)specifiers {
    if (_bxSpecs) return _bxSpecs;
    NSMutableArray *specs = [NSMutableArray array];

    PSSpecifier *g1 = [PSSpecifier groupSpecifierWithName:@"返回手势"];
    [g1 setProperty:@"右侧边缘左滑、或在屏幕任意位置从左往右滑动，都等同于点一下小白条：逐级返回上一级，一次手势只退一级。列表上滚动不会误触发返回。"
            forKey:@"footerText"];
    [specs addObject:g1];

    PSSpecifier *edge = [PSSpecifier preferenceSpecifierNamed:@"右侧边缘左滑返回"
                                                       target:self
                                                          set:@selector(bxSetSwitch:forSpecifier:)
                                                          get:@selector(bxGetSwitch:)
                                                       detail:nil
                                                         cell:PSSwitchCell
                                                         edit:nil];
    [edge setProperty:@"EdgeSwipeBackEnabled" forKey:@"key"];
    [specs addObject:edge];

    PSSpecifier *glob = [PSSpecifier preferenceSpecifierNamed:@"全局返回"
                                                       target:self
                                                          set:@selector(bxSetSwitch:forSpecifier:)
                                                          get:@selector(bxGetSwitch:)
                                                       detail:nil
                                                         cell:PSSwitchCell
                                                         edit:nil];
    [glob setProperty:@"GlobalSwipeBackEnabled" forKey:@"key"];
    [specs addObject:glob];

    PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"应用列表"];
    [g2 setProperty:@"黑名单：打开的 App 冷启动不加载本插件（等同未注入），开关实时生效，注销或杀后台重开彻底生效。"
            forKey:@"footerText"];
    [specs addObject:g2];

    Class listCls = NSClassFromString(@"BottomxAppListController");
    if (listCls) {
        PSSpecifier *link = [PSSpecifier preferenceSpecifierNamed:@"黑名单 App（不作用于勾选）"
                                                          target:self
                                                             set:NULL
                                                             get:NULL
                                                          detail:listCls
                                                            cell:PSLinkCell
                                                            edit:nil];
        [specs addObject:link];
    }

    _bxSpecs = specs;
    return _bxSpecs;
}

- (id)bxGetSwitch:(PSSpecifier *)sp {
    NSString *key = [sp propertyForKey:@"key"] ?: @"";
    return @(BXBoolPref(key, YES));
}

- (void)bxSetSwitch:(NSNumber *)val forSpecifier:(PSSpecifier *)sp {
    NSString *key = [sp propertyForKey:@"key"] ?: @"";
    if (key.length) BXSetBoolPref(key, [val boolValue]);
}
@end

/* 黑名单页 */
@interface BottomxAppListController : PSListController <UISearchResultsUpdating>
@end

@implementation BottomxAppListController {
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
