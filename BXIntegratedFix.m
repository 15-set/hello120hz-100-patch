#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <stdlib.h>
#import <dlfcn.h>

/* iOS 公共 SDK 未导出分布式通知中心，直接引用符号会导致 dylib 绑定失败，
 * 因此运行时 dlsym 获取。 */
typedef CFNotificationCenterRef (*BXDistCenterFn)(void);
static CFNotificationCenterRef BXDistributedCenter(void) {
    static CFNotificationCenterRef center;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        BXDistCenterFn fn = (BXDistCenterFn)dlsym(RTLD_DEFAULT, "CFNotificationCenterGetDistributedCenter");
        if (!fn) {
            void *handle = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
                                  RTLD_LAZY);
            if (handle) fn = (BXDistCenterFn)dlsym(handle, "CFNotificationCenterGetDistributedCenter");
        }
        if (fn) center = fn();
    });
    return center;
}

/* 0.4.20 三合一整合协调层：原三套手势保持不变，在这里执行实时开关门控、
 * 同一次触摸的单提供方仲裁，以及两个整合黑名单的完整 App 枚举。 */

typedef NS_ENUM(NSInteger, BXOwner) {
    BXOwnerUnknown = 0,
    BXOwnerBXGlobal,
    BXOwnerBXEdge,
    BXOwnerPanCakeGlobal,
    BXOwnerPanCakeRestore,
    BXOwnerLeftPan,
    BXOwnerSileoFix,
    BXOwnerStock,
};

static const char kBXOwnerKey = 'o';
static const char kBXDecisionKey = 'd';
static const char kBXSuppressedKey = 's';
static const char kBXQueryKey = 'q';
static const char kBXSearchKey = 'c';
static const char kBXUpdaterKey = 'u';
static const char kBXSelectionKey = 'l';
static const char kBXPrefPatchedKey = 'p';
static const char kBXRetryKey = 'r';

static NSHashTable *sBXGestures;
static NSHashTable *sBXDisabledByUs;
/* v57: 创建时登记的全部识别器（弱引用），拨开关时直接遍历，无需按视图层级搜索。 */
static NSHashTable *sBXAllRecognizers;
static __weak UIGestureRecognizer *sBXActiveGesture;
static CFAbsoluteTime sBXActiveAt;
static IMP sBXOriginalShouldBegin;
static IMP sBXOriginalBXAction;
static BOOL sBXDelegateHooked;
static BOOL sBXPrefsHooked;
static dispatch_queue_t sBXHealQueue;
static NSDictionary *sBXProviderRules;
static BOOL sBXLoggedRulesReady;
static NSSet *sBXGlobalBlackSet;
static NSSet *sBXGlobalWhiteSet;
static NSInteger sBXGlobalListSource;   /* 0=本进程读取 1=SpringBoard 广播 */
static BOOL sBXSpringBoardLike;
static BOOL sBXDistListsRegistered;
static BOOL sBXLoggedHookStatus;
static void BXApplyMasterSwitch(void);

/* 只保留日志尾部：旧实现超过阈值直接清空，会把 loaded/ready 全冲掉。 */
static void BXTrimLog(NSString *path, NSFileManager *fm) {
    @try {
        NSDictionary *attributes = [fm attributesOfItemAtPath:path error:nil];
        unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
        if (size <= 262144) return;
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length > 131072) {
            NSData *tail = [data subdataWithRange:NSMakeRange(data.length - 131072, 131072)];
            [tail writeToFile:path atomically:NO];
        }
    } @catch (__unused NSException *e) { }
}

/* 日志统一放到系统日志目录，不再混在 Preferences 配置目录里。 */
static NSArray *BXLogPaths(void) {
    return @[
        @"/var/mobile/Library/Logs/BXGlobalBack.log",
    ];
}

static void BXLog(NSString *message) {
    NSData *data = [[message stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:@"/var/mobile/Library/Logs" withIntermediateDirectories:YES
                   attributes:nil error:nil];
    for (NSString *path in BXLogPaths()) {
        @try {
            if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
            BXTrimLog(path, fm);
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!fh) continue;
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } @catch (__unused NSException *e) { }
    }
}

#pragma mark - Preferences

static id BXReadValue(NSString *domain, NSString *key) {
    if (!domain.length || !key.length) return nil;
    CFStringRef cfDomain = (__bridge CFStringRef)domain;
    CFStringRef cfKey = (__bridge CFStringRef)key;
    CFPreferencesAppSynchronize(cfDomain);
    CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
    if (value) {
        id result = [(__bridge id)value copy];
        CFRelease(value);
        return result;
    }
    NSArray *paths = @[
        [NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@.plist", domain],
        [NSString stringWithFormat:@"/private/var/mobile/Library/Preferences/%@.plist", domain],
        [NSString stringWithFormat:@"/var/jb/var/mobile/Library/Preferences/%@.plist", domain],
        [NSString stringWithFormat:@"/private/var/jb/var/mobile/Library/Preferences/%@.plist", domain],
    ];
    for (NSString *path in paths) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        id result = dict[key];
        if (result) return result;
    }
    return nil;
}

static BOOL BXReadBool(NSString *domain, NSString *key, BOOL fallback) {
    id value = BXReadValue(domain, key);
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : fallback;
}

/* ===== v54: 回到 v42 原生手势逻辑，零状态机侵入 =====
 * 左滑方向由系统 _UINavigationInteractiveTransition 转场状态机判定。
 * v49-v53 在 sendEvent/touchBegan/handleNavigationTransition 里 setEnabled
 * 或拦 original，破坏了方向状态机 → “开→方向反、关→上一级还活”。
 * 正解：
 *  (a) 偏好实时化——leftPan suite 读 enabled 拿整合域实时值（对齐 pancake）；
 *  (b) 拨开关通知时，遍历全局识别器表 sBXGestures 对所有已登记识别器
 *      按实时开关 setEnabled——发生在手势之外，覆盖导航栈所有层级。
 * 全程不碰转场方法、不改方向状态机。 */
static BOOL BXLeftPanEnabledLive(void) {
    return BXReadBool(@"com.colorblack.bottomx", @"LeftPanEnabled",
                      BXReadBool(@"com.25mao.leftPanPrefs", @"enabled", YES));
}

static char kBXLeftPanDefaultsKey;
static IMP sBXOrigInitSuite;
static IMP sBXOrigObjectForKey;
static IMP sBXOrigDictionaryRep;
static BOOL BXIsLeftPanDefaults(id ud) {
    return ud && objc_getAssociatedObject(ud, &kBXLeftPanDefaultsKey) != nil;
}
static id BXPatchedInitSuite(id self, SEL _cmd, NSString *suite) {
    id ud = sBXOrigInitSuite ?
        ((id (*)(id, SEL, id))sBXOrigInitSuite)(self, _cmd, suite) : nil;
    if (ud && [suite isEqualToString:@"com.25mao.leftPanPrefs"])
        objc_setAssociatedObject(ud, &kBXLeftPanDefaultsKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return ud;
}
static id BXPatchedObjectForKey(id self, SEL _cmd, NSString *key) {
    if (BXIsLeftPanDefaults(self) && [key isEqualToString:@"enabled"])
        return @(BXLeftPanEnabledLive());
    return sBXOrigObjectForKey ?
        ((id (*)(id, SEL, id))sBXOrigObjectForKey)(self, _cmd, key) : nil;
}
static NSDictionary *BXPatchedDictionaryRep(id self, SEL _cmd) {
    NSDictionary *orig = sBXOrigDictionaryRep ?
        ((NSDictionary * (*)(id, SEL))sBXOrigDictionaryRep)(self, _cmd) : nil;
    if (!BXIsLeftPanDefaults(self)) return orig;
    NSMutableDictionary *m = orig ? [orig mutableCopy] : [NSMutableDictionary dictionary];
    m[@"enabled"] = @(BXLeftPanEnabledLive());
    return m;
}
static void BXHookLeftPanPrefs(void) {
    static BOOL installed;
    if (installed) return;
    Class cls = [NSUserDefaults class];
    Method a = class_getInstanceMethod(cls, sel_registerName("initWithSuiteName:"));
    Method b = class_getInstanceMethod(cls, @selector(objectForKey:));
    Method c = class_getInstanceMethod(cls, @selector(dictionaryRepresentation));
    if (!a || !b || !c) return;
    sBXOrigInitSuite = method_getImplementation(a);
    sBXOrigObjectForKey = method_getImplementation(b);
    sBXOrigDictionaryRep = method_getImplementation(c);
    method_setImplementation(a, (IMP)BXPatchedInitSuite);
    method_setImplementation(b, (IMP)BXPatchedObjectForKey);
    method_setImplementation(c, (IMP)BXPatchedDictionaryRep);
    installed = YES;
}

/* 前置声明：真实实现在下方 */
static BOOL BXOwnerAllowed(BXOwner owner);
static BXOwner BXTaggedOwner(id obj);
static BOOL BXAppExemptFromCoordinator(void);
static NSDictionary *BXReadProviderRules(void);

/* 拨开关时对所有已登记识别器按实时开关重设 enabled。
 * 只在通知回调/生命周期回调调用（手势进行之外），覆盖导航栈每一级。 */
static void BXApplyTaggedGestures(void) {
    if (BXAppExemptFromCoordinator()) return;
    if (!sBXProviderRules) sBXProviderRules = BXReadProviderRules();
    if (!sBXGestures) return;
    for (UIGestureRecognizer *g in sBXGestures) {
        BXOwner owner = BXTaggedOwner(g);
        if (!owner || owner == BXOwnerStock || owner == BXOwnerUnknown) continue;
        BOOL on = BXOwnerAllowed(owner);
        if (owner == BXOwnerLeftPan) on = BXLeftPanEnabledLive();
        if (g.enabled != on) g.enabled = on;
    }
}

static NSInteger BXReadInteger(NSString *domain, NSString *key, NSInteger fallback) {
    id value = BXReadValue(domain, key);
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : fallback;
}

static NSSet *BXReadIDSet(NSString *domain, NSString *key) {
    id raw = BXReadValue(domain, key);
    NSMutableSet *ids = [NSMutableSet set];
    if ([raw isKindOfClass:[NSArray class]] || [raw isKindOfClass:[NSSet class]]) {
        for (id bid in raw) {
            if ([bid isKindOfClass:[NSString class]]) [ids addObject:[bid lowercaseString]];
        }
    } else if ([raw isKindOfClass:[NSDictionary class]]) {
        for (id bid in (NSDictionary *)raw) {
            id enabled = [(NSDictionary *)raw objectForKey:bid];
            if ([bid isKindOfClass:[NSString class]] &&
                (![enabled respondsToSelector:@selector(boolValue)] || [enabled boolValue]))
                [ids addObject:[bid lowercaseString]];
        }
    }
    return ids;
}

static NSSet *BXReadGlobalBlocklist(void) {
    /* 整合版面板把勾选写入 GlobalBlockedApps；UserBlocklist 为旧面板兼容。 */
    NSMutableSet *ids = [NSMutableSet setWithSet:BXReadIDSet(@"com.colorblack.bottomx", @"GlobalBlockedApps")];
    [ids unionSet:BXReadIDSet(@"com.colorblack.bottomx", @"UserBlocklist")];
    return ids;
}

static NSSet *BXReadGlobalWhitelist(void) {
    return BXReadIDSet(@"com.colorblack.bottomx", @"UserWhitelist");
}

static NSDictionary *BXReadProviderRules(void) {
    return @{
        @"globalEnabled": @(BXReadBool(@"com.colorblack.bottomx", @"GlobalSwipeBackEnabled", YES)),
        @"pcEnabled": @(BXReadBool(@"com.colorblack.bottomx", @"PanCakeEnabled",
                                   BXReadBool(@"com.anthopak.pancake", @"enabled", YES))),
        @"pcWhole": @(BXReadBool(@"com.anthopak.pancake", @"backGestureOnWholePageEnabled", YES)),
        @"pcRestore": @(BXReadBool(@"com.anthopak.pancake", @"restorePreviousVCEnabled", YES)),
        @"lpEnabled": @(BXReadBool(@"com.colorblack.bottomx", @"LeftPanEnabled",
                                  BXReadBool(@"com.25mao.leftPanPrefs", @"enabled", YES))),
        @"lpFilter": @(BXReadInteger(@"com.25mao.leftPanPrefs", @"filterMode", 0)),
        @"pcIDs": BXReadIDSet(@"com.anthopak.pancake", @"blacklistedApps"),
        @"lpIDs": BXReadIDSet(@"com.25mao.leftPanPrefs", @"selectedApplications"),
    };
}

/* ---------------- 全局名单跨进程分发 ----------------
 * 工作版单插件的做法（二进制可证）：SpringBoard 读取 UserBlocklist/UserWhitelist 后
 * 通过分布式通知 bl.set 广播，普通 App 只接收缓存。App 自己直接读全局域在部分
 * 环境下拿不到数据，这正是整合版黑名单不生效的原因。 */

static NSSet *BXIDSetFromValue(id raw) {
    NSMutableSet *ids = [NSMutableSet set];
    if ([raw isKindOfClass:[NSArray class]] || [raw isKindOfClass:[NSSet class]]) {
        for (id bid in raw)
            if ([bid isKindOfClass:[NSString class]]) [ids addObject:[bid lowercaseString]];
    }
    return ids;
}

/* 诊断：把指定域的所有键值整体列出，定位系统 App 勾选存储位置。 */
static NSString *BXProbeAllKeys(NSString *domain) {
    CFStringRef app = (__bridge CFStringRef)domain;
    CFArrayRef keyList = CFPreferencesCopyKeyList(app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (!keyList) return @"none";
    NSMutableArray *parts = [NSMutableArray array];
    for (id key in (__bridge NSArray *)keyList) {
        if (![key isKindOfClass:[NSString class]]) continue;
        id value = BXReadValue(domain, key);
        if (!value) continue;
        NSString *text;
        if ([value isKindOfClass:[NSArray class]] || [value isKindOfClass:[NSSet class]]) {
            NSArray *items = [value isKindOfClass:[NSSet class]] ? [value allObjects] : (NSArray *)value;
            NSMutableArray *strs = [NSMutableArray array];
            for (id item in items) [strs addObject:[item description]];
            text = [NSString stringWithFormat:@"[%lu]%@", (unsigned long)items.count,
                    [strs componentsJoinedByString:@","]];
        } else {
            text = [value description];
        }
        if (text.length > 120) text = [[text substringToIndex:120] stringByAppendingString:@"..."];
        [parts addObject:[NSString stringWithFormat:@"%@=%@", key, text]];
    }
    CFRelease(keyList);
    NSString *result = parts.count ? [parts componentsJoinedByString:@" ; "] : @"empty";
    if (result.length > 1200) result = [[result substringToIndex:1200] stringByAppendingString:@"..."];
    return result;
}

static void BXApplyGlobalLists(NSSet *black, NSSet *white, NSInteger source) {
    black = black ?: [NSSet set];
    white = white ?: [NSSet set];
    /* App 自己读到空名单时不覆盖已收到的广播，避免把有效数据抹掉。 */
    if (source == 0 && !sBXSpringBoardLike && !black.count && !white.count &&
        (sBXGlobalBlackSet.count || sBXGlobalWhiteSet.count)) return;
    sBXGlobalBlackSet = black;
    sBXGlobalWhiteSet = white;
    sBXGlobalListSource = source;
    if (!sBXLoggedRulesReady) {
        sBXLoggedRulesReady = YES;
        NSString *bid = [[NSBundle mainBundle].bundleIdentifier lowercaseString] ?: @"";
        BOOL blackHit = [black containsObject:bid];
        BOOL whiteHit = [white containsObject:bid];
        BOOL systemApp = [bid hasPrefix:@"com.apple."] ||
                         [[NSBundle mainBundle].bundlePath hasPrefix:@"/Applications/"];
        NSString *blackText = [[[black allObjects] sortedArrayUsingSelector:@selector(compare:)]
                               componentsJoinedByString:@","];
        NSString *whiteText = [[[white allObjects] sortedArrayUsingSelector:@selector(compare:)]
                               componentsJoinedByString:@","];
        BXLog([NSString stringWithFormat:
            @"BX420Fix v59 ready bid=%@ blocked=%d sys=%d black=%d white=%d ids=%lu whiteIDs=%lu src=%ld blackIds=%@ whiteIds=%@ all=%@",
            bid, (systemApp || blackHit) && !whiteHit, systemApp, blackHit, whiteHit,
            (unsigned long)black.count, (unsigned long)white.count, (long)source,
            blackText, whiteText, BXProbeAllKeys(@"com.colorblack.bottomx")]);
    }
}

static void BXBroadcastGlobalLists(void) {
    if (!sBXSpringBoardLike) return;
    CFNotificationCenterRef center = BXDistributedCenter();
    if (!center) return;
    NSSet *black = BXReadGlobalBlocklist();
    NSSet *white = BXReadGlobalWhitelist();
    NSDictionary *payload = @{ @"black": [black allObjects], @"white": [white allObjects] };
    CFNotificationCenterPostNotification(center, CFSTR("com.colorblack.bottomx.bl.set"), NULL,
                                         (__bridge CFDictionaryRef)payload, true);
    BXApplyGlobalLists(black, white, 1);
}

static void BXRequestGlobalLists(void) {
    if (sBXSpringBoardLike) return;
    CFNotificationCenterRef center = BXDistributedCenter();
    if (!center) return;
    CFNotificationCenterPostNotification(center, CFSTR("com.colorblack.bottomx.bl.req"), NULL, NULL, true);
}

static void BXDistributedListsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                      const void *object, CFDictionaryRef userInfo) {
    if (!name) return;
    if (CFStringCompare(name, CFSTR("com.colorblack.bottomx.bl.set"), 0) == kCFCompareEqualTo) {
        NSDictionary *payload = (__bridge NSDictionary *)userInfo;
        NSSet *black = BXIDSetFromValue(payload[@"black"]);
        NSSet *white = BXIDSetFromValue(payload[@"white"]);
        static NSUInteger lastBlack, lastWhite;
        if (black.count != lastBlack || white.count != lastWhite) {
            lastBlack = black.count;
            lastWhite = white.count;
            BXLog([NSString stringWithFormat:@"BX420Fix v59 lists recv bid=%@ black=%lu white=%lu",
                   [[NSBundle mainBundle].bundleIdentifier lowercaseString] ?: @"",
                   (unsigned long)black.count, (unsigned long)white.count]);
        }
        dispatch_async(dispatch_get_main_queue(), ^{ BXApplyGlobalLists(black, white, 1); });
    } else if (CFStringCompare(name, CFSTR("com.colorblack.bottomx.bl.req"), 0) == kCFCompareEqualTo) {
        if (!sBXSpringBoardLike) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ BXBroadcastGlobalLists(); });
    }
}

static void BXRegisterDistributedLists(void) {
    if (sBXDistListsRegistered) return;
    sBXDistListsRegistered = YES;
    CFNotificationCenterRef center = BXDistributedCenter();
    if (!center) return;
    CFNotificationCenterAddObserver(center, NULL, BXDistributedListsChanged,
        CFSTR("com.colorblack.bottomx.bl.set"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, BXDistributedListsChanged,
        CFSTR("com.colorblack.bottomx.bl.req"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

static void BXEnsureDefaultPrefs(void) {
    /* 用户清空配置后只补缺失的默认值，不覆盖已有选择。 */
    NSString *domain = @"com.colorblack.bottomx";
    NSDictionary *defaults = @{
        @"MasterEnabled": @YES,
        @"GlobalSwipeBackEnabled": @YES,
        @"PanCakeEnabled": @YES,
        @"LeftPanEnabled": @YES,
    };
    for (NSString *key in defaults) {
        if (BXReadValue(domain, key) == nil)
            CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                     (__bridge CFPropertyListRef)defaults[key],
                                     (__bridge CFStringRef)domain);
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
}

static void BXSyncProviderSwitches(void) {
    /* 面板开关写入整合域，这里同步到两个子插件自己的域，注销后由它们自己生效。 */
    NSString *domain = @"com.colorblack.bottomx";
    id pc = BXReadValue(domain, @"PanCakeEnabled");
    if ([pc respondsToSelector:@selector(boolValue)]) {
        NSString *dst = @"com.anthopak.pancake";
        if (BXReadBool(dst, @"enabled", YES) != [pc boolValue]) {
            CFPreferencesSetAppValue(CFSTR("enabled"), (__bridge CFPropertyListRef)@([pc boolValue]),
                                     (__bridge CFStringRef)dst);
            CFPreferencesAppSynchronize((__bridge CFStringRef)dst);
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.anthopak.pancake/ReloadPrefs"), NULL, NULL, YES);
        }
    }
    id lp = BXReadValue(domain, @"LeftPanEnabled");
    if ([lp respondsToSelector:@selector(boolValue)]) {
        NSString *dst = @"com.25mao.leftPanPrefs";
        if (BXReadBool(dst, @"enabled", YES) != [lp boolValue]) {
            CFPreferencesSetAppValue(CFSTR("enabled"), (__bridge CFPropertyListRef)@([lp boolValue]),
                                     (__bridge CFStringRef)dst);
            CFPreferencesAppSynchronize((__bridge CFStringRef)dst);
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"), NULL, NULL, YES);
        }
    }
}

static void BXScheduleGlobalBlocklistReload(void) {
    if (!sBXHealQueue)
        sBXHealQueue = dispatch_queue_create("com.king.globalback.preferences.heal", DISPATCH_QUEUE_SERIAL);
    dispatch_async(sBXHealQueue, ^{
        BXEnsureDefaultPrefs();
        BXSyncProviderSwitches();
        NSDictionary *rules = BXReadProviderRules();
        NSSet *black = BXReadGlobalBlocklist();
        NSSet *white = BXReadGlobalWhitelist();
        dispatch_async(dispatch_get_main_queue(), ^{
            sBXProviderRules = rules;
            BXApplyMasterSwitch();
            BXApplyGlobalLists(black, white, 0);
            if (sBXSpringBoardLike) BXBroadcastGlobalLists();
            else BXRequestGlobalLists();
        });
    });
}

static BOOL BXAppExemptFromCoordinator(void) {
    /* Sileo 有独立的逐页返回修复，协调层不参与仲裁。进程内只需判定一次。
     * 重打包的 Sileo 用 com.golden.back，同样要豁免，否则逐页返回会一起被拦掉。 */
    static int cached = -1;
    if (cached < 0) {
        NSString *bid = [[NSBundle mainBundle].bundleIdentifier lowercaseString] ?: @"";
        cached = ([bid isEqualToString:@"com.cloud.timber"] ||
                  [bid isEqualToString:@"com.golden.back"]) ? 1 : 0;
    }
    return cached == 1;
}

static BOOL BXOwnerAllowed(BXOwner owner) {
    /* 后台缓存尚未就绪时仅第一次补读；正常手势只访问内存。 */
    if (!sBXProviderRules) sBXProviderRules = BXReadProviderRules();
    NSSet *globalBlack = sBXGlobalBlackSet ?: BXReadGlobalBlocklist();
    NSSet *globalWhite = sBXGlobalWhiteSet ?: BXReadGlobalWhitelist();
    NSString *bid = [[NSBundle mainBundle].bundleIdentifier lowercaseString] ?: @"";
    /* Sileo 由自带 BXSileoPackageBackFix 逐页处理，协调层不参与仲裁。 */
    if (BXAppExemptFromCoordinator()) return YES;
    /* 面板按安装路径判定“系统应用”：/Applications 下默认全部屏蔽。 */
    BOOL systemApp = [bid hasPrefix:@"com.apple."] ||
                     [[NSBundle mainBundle].bundlePath hasPrefix:@"/Applications/"];
    BOOL globalBlocked = (systemApp || [globalBlack containsObject:bid]) && ![globalWhite containsObject:bid];
    BOOL pcBlocked = [sBXProviderRules[@"pcIDs"] containsObject:bid];
    BOOL lpSelected = [sBXProviderRules[@"lpIDs"] containsObject:bid];
    switch (owner) {
        case BXOwnerBXGlobal:
            return [sBXProviderRules[@"globalEnabled"] boolValue] && !globalBlocked;
        case BXOwnerBXEdge:
            return NO; /* 按需求移除原右侧边缘左滑返回。 */
        case BXOwnerPanCakeGlobal:
            return [sBXProviderRules[@"pcEnabled"] boolValue] &&
                   [sBXProviderRules[@"pcWhole"] boolValue] && !pcBlocked;
        case BXOwnerPanCakeRestore:
            return [sBXProviderRules[@"pcEnabled"] boolValue] &&
                   [sBXProviderRules[@"pcRestore"] boolValue] && !pcBlocked;
        case BXOwnerSileoFix:
            /* Sileo 逐页修复库自己不读任何偏好，只能由协调层按“全局返回”开关和
             * 全局黑名单拦截，否则关闭总开关后它仍会触发。 */
            return [sBXProviderRules[@"globalEnabled"] boolValue] && !globalBlocked;
        case BXOwnerLeftPan: {
            if (![sBXProviderRules[@"lpEnabled"] boolValue]) return NO;
            BOOL whitelist = [sBXProviderRules[@"lpFilter"] integerValue] == 1;
            return whitelist ? lpSelected : !lpSelected;
        }
        case BXOwnerStock:
        case BXOwnerUnknown:
        default:
            return YES;
    }
}

static BOOL BXCurrentAppGlobalBlocked(void) {
    return !BXOwnerAllowed(BXOwnerBXGlobal);
}

static void BXLogDenied(BXOwner owner) {
    static NSMutableSet *logged;
    if (!logged) logged = [NSMutableSet set];
    NSString *key = [NSString stringWithFormat:@"%ld", (long)owner];
    if ([logged containsObject:key]) return;
    [logged addObject:key];
    NSString *bid = [[NSBundle mainBundle].bundleIdentifier lowercaseString] ?: @"";
    BOOL black = [sBXGlobalBlackSet containsObject:bid];
    BOOL white = [sBXGlobalWhiteSet containsObject:bid];
    BOOL systemApp = [bid hasPrefix:@"com.apple."] ||
                     [[NSBundle mainBundle].bundlePath hasPrefix:@"/Applications/"];
    BXLog([NSString stringWithFormat:@"BX420Fix v59 denied owner=%ld bid=%@ global=%d sys=%d black=%d white=%d",
           (long)owner, bid, (systemApp || black) && !white, systemApp, black, white]);
}

static void BXNotifyPanCakeReload(void) {
    @try {
        Class cls = objc_getClass("NSDistributedNotificationCenter");
        id nc = cls ? ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("defaultCenter")) : nil;
        if (nc) ((void (*)(id, SEL, id, id, id, BOOL))objc_msgSend)(nc,
            sel_registerName("postNotificationName:object:userInfo:deliverImmediately:"),
            @"com.anthopak.pancake.registerPrefs", nil, nil, YES);
    } @catch (__unused NSException *e) { }
}

static void BXSyncLeftPanEnabled(void) {
    NSString *domain = @"com.25mao.leftPanPrefs";
    /* v54: 权威值取整合域实时开关，不从左滑自己域回读。 */
    NSNumber *enabled = @(BXLeftPanEnabledLive());
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    for (NSString *dir in @[@"/var/mobile/Library/Preferences", @"/var/jb/var/mobile/Library/Preferences"]) {
        NSString *path = [dir stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]];
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:path];
        if (disk) [dict addEntriesFromDictionary:disk];
    }
    NSDictionary *current = [ud persistentDomainForName:domain];
    if (current) [dict addEntriesFromDictionary:current];
    dict[@"enabled"] = enabled;
    [ud setPersistentDomain:dict forName:domain];
    [ud synchronize];
    for (NSString *dir in @[@"/var/mobile/Library/Preferences", @"/var/jb/var/mobile/Library/Preferences"]) {
        NSString *path = [dir stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]];
        @try { [dict writeToFile:path atomically:YES]; } @catch (__unused NSException *e) { }
    }
    BXLog([NSString stringWithFormat:@"BX420Fix v59 leftPan enabled synced=%@", enabled]);
}

static NSArray *BXPreferencePaths(NSString *domain) {
    return @[
        [NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@.plist", domain],
        [NSString stringWithFormat:@"/var/jb/var/mobile/Library/Preferences/%@.plist", domain],
    ];
}

static BOOL BXHealDomain(NSString *domain, NSDictionary *defaults, BOOL requireStandardFile) {
    NSArray *paths = BXPreferencePaths(domain);
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    /* rootless 先读、标准路径后读，最后由 CF/defaults 的当前值覆盖。 */
    for (NSString *path in [paths reverseObjectEnumerator]) {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:path];
        if (disk) [dict addEntriesFromDictionary:disk];
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSDictionary *current = [ud persistentDomainForName:domain];
    if (current) [dict addEntriesFromDictionary:current];

    BOOL changed = NO;
    NSMutableArray *restored = [NSMutableArray array];
    for (NSString *key in defaults) {
        id value = dict[key] ?: BXReadValue(domain, key);
        if (value) {
            dict[key] = value;
        } else {
            dict[key] = defaults[key];
            [restored addObject:key];
            changed = YES;
        }
    }
    BOOL standardExists = [[NSFileManager defaultManager] fileExistsAtPath:paths[0]];
    if (requireStandardFile && !standardExists) changed = YES;
    if (!changed) return NO;

    [ud setPersistentDomain:dict forName:domain];
    [ud synchronize];
    CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
    BOOL standardOK = NO;
    for (NSString *path in paths) {
        @try {
            BOOL ok = [dict writeToFile:path atomically:YES];
            if ([path isEqualToString:paths[0]]) standardOK = ok;
            if (ok) [[NSFileManager defaultManager] setAttributes:@{ NSFilePosixPermissions: @0644 }
                                                    ofItemAtPath:path error:nil];
        } @catch (__unused NSException *e) { }
    }
    BXLog([NSString stringWithFormat:@"BX420Fix v59 healed %@ keys=[%@] standardFile=%d",
           domain, [restored componentsJoinedByString:@","], standardOK]);
    return YES;
}

static NSUInteger BXHealPreferences(void) {
    NSUInteger changed = 0;
    if (BXHealDomain(@"com.anthopak.pancake", @{
        @"enabled": @YES,
        @"backGestureOnWholePageEnabled": @YES,
        @"restorePreviousVCEnabled": @YES,
        @"blacklistedApps": @[],
    }, NO)) changed |= 1;
    if (BXHealDomain(@"com.25mao.leftPanPrefs", @{
        @"enabled": @YES,
        @"sensitivity": @20,
        @"filterMode": @0,
        @"selectedApplications": @[],
    }, YES)) changed |= 2;
    if (BXHealDomain(@"com.colorblack.bottomx", @{
        @"MasterEnabled": @YES,
        @"GlobalSwipeBackEnabled": @YES,
    }, NO)) changed |= 4;
    return changed;
}

static void BXNotifyHealed(NSUInteger changed) {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (changed & 1) {
        CFNotificationCenterPostNotification(center, CFSTR("com.anthopak.pancake/ReloadPrefs"), NULL, NULL, YES);
        BXNotifyPanCakeReload();
    }
    if (changed & 2) {
        BXSyncLeftPanEnabled();
        CFNotificationCenterPostNotification(center, CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"), NULL, NULL, YES);
    }
    if (changed & 4)
        CFNotificationCenterPostNotification(center, CFSTR("com.colorblack.bottomx.settings.changed"), NULL, NULL, YES);
}

static BOOL BXAnyPreferenceFileMissing(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *domain in @[@"com.anthopak.pancake", @"com.25mao.leftPanPrefs", @"com.colorblack.bottomx"]) {
        NSArray *paths = BXPreferencePaths(domain);
        BOOL standard = [fm fileExistsAtPath:paths[0]];
        BOOL rootless = [fm fileExistsAtPath:paths[1]];
        if ([domain isEqualToString:@"com.25mao.leftPanPrefs"] ? !standard : (!standard && !rootless))
            return YES;
    }
    return NO;
}

static void BXSchedulePreferenceHeal(BOOL force) {
    if (!sBXHealQueue)
        sBXHealQueue = dispatch_queue_create("com.king.globalback.preferences.heal", DISPATCH_QUEUE_SERIAL);
    dispatch_async(sBXHealQueue, ^{
        if (!force && !BXAnyPreferenceFileMissing()) return;
        NSUInteger restored = BXHealPreferences();
        if (restored) dispatch_async(dispatch_get_main_queue(), ^{ BXNotifyHealed(restored); });
    });
}

static NSInteger BXCollectionCount(id value) {
    if ([value isKindOfClass:[NSArray class]] || [value isKindOfClass:[NSSet class]] ||
        [value isKindOfClass:[NSDictionary class]]) return (NSInteger)[value count];
    return -1;
}

static void BXLogPreferenceSnapshot(void) {
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
    id pcBlack = BXReadValue(@"com.anthopak.pancake", @"blacklistedApps");
    id lpBlack = BXReadValue(@"com.25mao.leftPanPrefs", @"selectedApplications");
    BXLog([NSString stringWithFormat:
        @"BX420Fix v59 prefs bid=%@ pc=%@ whole=%@ restore=%@ pcBlack=%ld lp=%@ filter=%@ lpBlack=%ld global=%@ edge=%@",
        bid,
        BXReadValue(@"com.anthopak.pancake", @"enabled"),
        BXReadValue(@"com.anthopak.pancake", @"backGestureOnWholePageEnabled"),
        BXReadValue(@"com.anthopak.pancake", @"restorePreviousVCEnabled"), (long)BXCollectionCount(pcBlack),
        BXReadValue(@"com.25mao.leftPanPrefs", @"enabled"),
        BXReadValue(@"com.25mao.leftPanPrefs", @"filterMode"), (long)BXCollectionCount(lpBlack),
        BXReadValue(@"com.colorblack.bottomx", @"GlobalSwipeBackEnabled"),
        BXReadValue(@"com.colorblack.bottomx", @"EdgeSwipeBackEnabled")]);
}

static void BXRefreshProviders(void) {
    BXSyncLeftPanEnabled();
    BXNotifyPanCakeReload();
}

static void BXPostChange(NSString *domain) {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterPostNotification(center, CFSTR("com.king.globalback.integrated.changed"), NULL, NULL, YES);
    if ([domain isEqualToString:@"com.anthopak.pancake"]) {
        CFNotificationCenterPostNotification(center, CFSTR("com.anthopak.pancake/ReloadPrefs"), NULL, NULL, YES);
        BXNotifyPanCakeReload();
    } else if ([domain isEqualToString:@"com.25mao.leftPanPrefs"]) {
        CFNotificationCenterPostNotification(center, CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"), NULL, NULL, YES);
    } else {
        CFNotificationCenterPostNotification(center, CFSTR("com.colorblack.bottomx.settings.changed"), NULL, NULL, YES);
    }
}

static void BXWriteIDs(NSString *domain, NSString *key, NSSet *ids) {
    NSArray *array = [[ids allObjects] sortedArrayUsingSelector:@selector(compare:)];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *dict = [[ud persistentDomainForName:domain] mutableCopy] ?: [NSMutableDictionary dictionary];
    dict[key] = array;
    [ud setPersistentDomain:dict forName:domain];
    [ud synchronize];
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)array,
                             (__bridge CFStringRef)domain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
    /* leftPan 直接读取 plist 文件；同步写标准路径，rootless 路径可写时也同步。 */
    for (NSString *dir in @[@"/var/mobile/Library/Preferences", @"/var/jb/var/mobile/Library/Preferences"]) {
        NSString *path = [dir stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]];
        @try { [dict writeToFile:path atomically:YES]; } @catch (__unused NSException *e) { }
    }
    BXPostChange(domain);
}

#pragma mark - Gesture ownership and arbitration

static void BXTagGesture(UIGestureRecognizer *g, BXOwner owner) {
    if (!g || owner == BXOwnerUnknown || owner == BXOwnerStock) return;
    objc_setAssociatedObject(g, &kBXOwnerKey, @(owner), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!sBXGestures) sBXGestures = [NSHashTable weakObjectsHashTable];
    if (!sBXDisabledByUs) sBXDisabledByUs = [NSHashTable weakObjectsHashTable];
    [sBXGestures addObject:g];
}

static BXOwner BXTaggedOwner(id obj) {
    NSNumber *value = obj ? objc_getAssociatedObject(obj, &kBXOwnerKey) : nil;
    return value ? (BXOwner)value.integerValue : BXOwnerUnknown;
}

static BOOL BXIsTerminal(UIGestureRecognizerState state) {
    return state == UIGestureRecognizerStateEnded ||
           state == UIGestureRecognizerStateCancelled ||
           state == UIGestureRecognizerStateFailed;
}

static BOOL BXGateGesture(UIGestureRecognizer *g, BXOwner owner) {
    if (!g) return YES;
    if (BXAppExemptFromCoordinator()) return YES;
    (void)owner; /* 开关和黑名单由原提供方判断，这里只仲裁已开始的动作。 */
    UIGestureRecognizerState state = g.state;
    if (state == UIGestureRecognizerStatePossible) {
        if (sBXActiveGesture == g) {
            sBXActiveGesture = nil;
            sBXActiveAt = 0;
        }
        objc_setAssociatedObject(g, &kBXDecisionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(g, &kBXSuppressedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
    BOOL suppressed = [objc_getAssociatedObject(g, &kBXSuppressedKey) boolValue];
    if (BXIsTerminal(state)) {
        if (sBXActiveGesture == g) {
            sBXActiveGesture = nil;
            sBXActiveAt = 0;
        }
        objc_setAssociatedObject(g, &kBXDecisionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(g, &kBXSuppressedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return !suppressed;
    }
    if (state != UIGestureRecognizerStateBegan && state != UIGestureRecognizerStateChanged)
        return !suppressed;
    if (suppressed) return NO;
    BOOL accepted = [objc_getAssociatedObject(g, &kBXDecisionKey) boolValue];
    if (!accepted && owner != BXOwnerUnknown && owner != BXOwnerStock && !BXOwnerAllowed(owner)) {
        objc_setAssociatedObject(g, &kBXSuppressedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (sBXActiveGesture == g) { sBXActiveGesture = nil; sBXActiveAt = 0; }
        BXLogDenied(owner);
        return NO;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    UIGestureRecognizer *active = sBXActiveGesture;
    if (active && active != g) {
        UIGestureRecognizerState activeState = active.state;
        BOOL activeRunning = activeState == UIGestureRecognizerStateBegan ||
                             activeState == UIGestureRecognizerStateChanged;
        if (activeRunning && now - sBXActiveAt < 2.0) {
            objc_setAssociatedObject(g, &kBXSuppressedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return NO;
        }
        sBXActiveGesture = nil;
        sBXActiveAt = 0;
    }
    if (sBXActiveGesture != g && [g isKindOfClass:[UIPanGestureRecognizer class]] &&
        (owner == BXOwnerBXGlobal || owner == BXOwnerBXEdge)) {
        CGPoint t = [(UIPanGestureRecognizer *)g translationInView:g.view];
        CGFloat ax = fabs(t.x), ay = fabs(t.y);
        BOOL correctDirection = owner == BXOwnerBXGlobal ? t.x > 0 : t.x < 0;
        /* 原全局 pan 纵向滚动也会 Began；未形成水平返回前不得抢占其他提供方。 */
        if (ax < 8.0 || ax < ay * 1.2 || !correctDirection) return YES;
    }
    sBXActiveGesture = g;
    sBXActiveAt = now;
    objc_setAssociatedObject(g, &kBXDecisionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

static void BXFinishGesture(UIGestureRecognizer *g) {
    if (!g || (!BXIsTerminal(g.state) && g.state != UIGestureRecognizerStatePossible)) return;
    if (sBXActiveGesture == g) {
        sBXActiveGesture = nil;
        sBXActiveAt = 0;
    }
    objc_setAssociatedObject(g, &kBXDecisionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(g, &kBXSuppressedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static UIViewController *BXTopController(void) {
    UIWindow *window = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow && !w.hidden) { window = w; break; }
    }
    UIViewController *vc = window.rootViewController;
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        UIViewController *next = nil;
        if ([vc isKindOfClass:[UINavigationController class]])
            next = [(UINavigationController *)vc visibleViewController];
        else if ([vc isKindOfClass:[UITabBarController class]])
            next = [(UITabBarController *)vc selectedViewController];
        if (!next) next = vc.presentedViewController;
        if (!next || next == vc) break;
        vc = next;
    }
    return vc;
}

static UINavigationController *BXNavigationForGesture(UIGestureRecognizer *g) {
    UIResponder *r = g.view;
    NSInteger guard = 0;
    while (r && guard++ < 40) {
        if ([r isKindOfClass:[UIViewController class]]) {
            UIViewController *vc = (UIViewController *)r;
            if (vc.navigationController) return vc.navigationController;
            if ([vc isKindOfClass:[UINavigationController class]]) return (UINavigationController *)vc;
        }
        r = r.nextResponder;
    }
    UIViewController *top = BXTopController();
    return top.navigationController ?: ([top isKindOfClass:[UINavigationController class]] ?
                                       (UINavigationController *)top : nil);
}

static BOOL BXIsStockGesture(UIGestureRecognizer *g) {
    UINavigationController *nav = BXNavigationForGesture(g);
    return nav && g == nav.interactivePopGestureRecognizer;
}

static BXOwner BXOwnerFromAssociations(id obj, UIGestureRecognizer *g) {
    if (!obj || !g) return BXOwnerUnknown;
    static const struct { const char *name; BXOwner owner; } keys[] = {
        { "pancake_dismissPanGestureRecognizer", BXOwnerPanCakeGlobal },
        { "pancake_pushBackPoppedVCEdgePanGestureRecognizer", BXOwnerPanCakeRestore },
        { "screenDismissPanGestureRecognizer", BXOwnerLeftPan },
        { "screenEdgePanGestureRecognizer", BXOwnerLeftPan },
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        @try {
            if (objc_getAssociatedObject(obj, sel_registerName(keys[i].name)) == g) return keys[i].owner;
        } @catch (__unused NSException *e) { }
    }
    return BXOwnerUnknown;
}

static BXOwner BXOwnerForThirdParty(id target, UIGestureRecognizer *g) {
    BXOwner owner = BXTaggedOwner(g);
    if (owner != BXOwnerUnknown) return owner;
    /* Sileo 修复库的 pan 靠单例 delegate 识别，没有 associated object 可查。 */
    if ([g isKindOfClass:[UIPanGestureRecognizer class]] &&
        [NSStringFromClass([g delegate].class) isEqualToString:@"BXSileoPackageBackDelegate"]) {
        BXTagGesture(g, BXOwnerSileoFix);
        return BXOwnerSileoFix;
    }
    if (BXIsStockGesture(g)) return BXOwnerStock;
    UIViewController *top = BXTopController();
    UINavigationController *nav = BXNavigationForGesture(g);
    NSMutableArray *objects = [NSMutableArray arrayWithCapacity:8];
    for (id obj in @[target ?: [NSNull null], g.view ?: [NSNull null],
                     g.view.window ?: [NSNull null], top ?: [NSNull null], nav ?: [NSNull null]]) {
        if (obj != [NSNull null]) [objects addObject:obj];
    }
    UIResponder *r = g.view;
    NSInteger guard = 0;
    while (r && guard++ < 12) {
        [objects addObject:r];
        r = r.nextResponder;
    }
    for (id obj in objects) {
        owner = BXOwnerFromAssociations(obj, g);
        if (owner != BXOwnerUnknown) { BXTagGesture(g, owner); return owner; }
    }
    if ([g isKindOfClass:[UIScreenEdgePanGestureRecognizer class]] &&
        [(UIScreenEdgePanGestureRecognizer *)g edges] == UIRectEdgeRight) {
        BXTagGesture(g, BXOwnerPanCakeRestore);
        return BXOwnerPanCakeRestore;
    }
    return BXOwnerUnknown;
}

#pragma mark - Runtime hooks

static void BXHookProviderSetters(void) {
    static NSMutableSet *hooked;
    if (!hooked) hooked = [NSMutableSet set];
    static const struct { const char *name; BXOwner owner; } setters[] = {
        { "setPancake_dismissPanGestureRecognizer:", BXOwnerPanCakeGlobal },
        { "setPancake_pushBackPoppedVCEdgePanGestureRecognizer:", BXOwnerPanCakeRestore },
        { "setScreenDismissPanGestureRecognizer:", BXOwnerLeftPan },
        { "setScreenEdgePanGestureRecognizer:", BXOwnerLeftPan },
    };
    Class targets[] = { [UIView class], [UINavigationController class] };
    for (size_t i = 0; i < sizeof(targets) / sizeof(targets[0]); i++) {
        Class cls = targets[i];
        for (size_t k = 0; k < sizeof(setters) / sizeof(setters[0]); k++) {
            SEL sel = sel_registerName(setters[k].name);
            Method method = class_getInstanceMethod(cls, sel);
            if (!method) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%s", NSStringFromClass(cls), setters[k].name];
            if ([hooked containsObject:key]) continue;
            IMP original = method_getImplementation(method);
            BXOwner owner = setters[k].owner;
            IMP replacement = imp_implementationWithBlock(^void(id me, UIGestureRecognizer *g) {
                if (original) ((void (*)(id, SEL, id))original)(me, sel, g);
                if (![g isKindOfClass:[UIGestureRecognizer class]]) return;
                BXTagGesture(g, owner);
                /* leftPan 在装载时一次性读取自己的 plist、之后不再热加载，
                 * 所以这里在每次被赋值识别器时直接按整合域强制 enabled。 */
                if (g.enabled != BXOwnerAllowed(owner)) g.enabled = BXOwnerAllowed(owner);
            });
            method_setImplementation(method, replacement);
            [hooked addObject:key];
        }
    }
}

static void BXHookHandleNavigationTransition(void) {
    static NSMutableSet *hooked;
    if (!hooked) hooked = [NSMutableSet set];
    SEL selector = sel_registerName("handleNavigationTransition:");
    const char *names[] = { "_UINavigationInteractiveTransitionBase", "_UINavigationInteractiveTransition" };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        Class cls = objc_getClass(names[i]);
        if (!cls) continue;
        Method method = class_getInstanceMethod(cls, selector);
        if (!method) continue;
        Class superCls = class_getSuperclass(cls);
        if (superCls && class_getInstanceMethod(superCls, selector) == method) continue;
        NSString *key = NSStringFromClass(cls);
        if ([hooked containsObject:key]) continue;
        IMP original = method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^void(id me, UIGestureRecognizer *g) {
            BXOwner owner = [g isKindOfClass:[UIGestureRecognizer class]] ?
                            BXOwnerForThirdParty(me, g) : BXOwnerUnknown;
            BOOL pass = YES;
            if (owner != BXOwnerUnknown) pass = BXGateGesture(g, owner);
            if (pass && original) ((void (*)(id, SEL, id))original)(me, selector, g);
            if (owner != BXOwnerUnknown) BXFinishGesture(g);
        });
        method_setImplementation(method, replacement);
        [hooked addObject:key];
    }
}

static BXOwner BXOwnerForOwnPan(UIPanGestureRecognizer *pan) {
    UIView *view = pan.view;
    CGPoint translation = [pan translationInView:view];
    /* 方向一旦形成就优先于起点：全局手势从右边缘向右滑仍是全局手势。 */
    if (translation.x > 0.5) return BXOwnerBXGlobal;
    if (translation.x < -0.5) return BXOwnerBXEdge;
    BXOwner tagged = BXTaggedOwner(pan);
    if (tagged == BXOwnerBXGlobal || tagged == BXOwnerBXEdge) return tagged;
    CGPoint point = [pan locationInView:view];
    BOOL edge = view && CGRectGetWidth(view.bounds) > 0.0 &&
                point.x >= CGRectGetWidth(view.bounds) - 80.0;
    return edge ? BXOwnerBXEdge : BXOwnerBXGlobal;
}

static BOOL BXPatchedOwnShouldBegin(id self, SEL _cmd, UIGestureRecognizer *g) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]])
        return sBXOriginalShouldBegin ?
            ((BOOL (*)(id, SEL, id))sBXOriginalShouldBegin)(self, _cmd, g) : YES;
    BXOwner owner = BXOwnerForOwnPan((UIPanGestureRecognizer *)g);
    /* 先判黑名单，再问原方法：原方法自身会因开关关闭返回 NO，不能因此跳过屏蔽。 */
    if (BXCurrentAppGlobalBlocked()) {
        BXLogDenied(owner);
        return NO;
    }
    BOOL result = sBXOriginalShouldBegin ?
        ((BOOL (*)(id, SEL, id))sBXOriginalShouldBegin)(self, _cmd, g) : YES;
    if (!result) {
        /* 豁免 App（Sileo）改由触摸跟踪处理，关闭原 pan 以免重复返回。 */
        if (BXAppExemptFromCoordinator()) return NO;
        return NO;
    }
    if (BXAppExemptFromCoordinator()) return NO;
    BXTagGesture(g, owner);
    return YES;
}

static CFAbsoluteTime sBXLastPopAt;
static IMP sBXOriginalPop;

static void BXCollectNavs(UIViewController *vc, NSMutableArray *out) {
    if (!vc) return;
    if ([vc isKindOfClass:[UINavigationController class]]) [out addObject:vc];
    for (UIViewController *child in vc.childViewControllers) BXCollectNavs(child, out);
    if ([vc isKindOfClass:[UITabBarController class]])
        BXCollectNavs(((UITabBarController *)vc).selectedViewController, out);
    BXCollectNavs(vc.presentedViewController, out);
}

static UINavigationController *BXActiveNavigation(void) {
    UIWindow *key = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows)
        if (w.isKeyWindow) { key = w; break; }
    if (!key) key = [UIApplication sharedApplication].windows.firstObject;
    NSMutableArray *navs = [NSMutableArray array];
    BXCollectNavs(key.rootViewController, navs);
    UINavigationController *best = nil;
    for (UINavigationController *nav in navs) {
        if (nav.viewControllers.count <= 1) continue;
        if (!nav.view.window) continue;
        best = nav;
    }
    return best;
}

static void BXPatchedPop(id self, SEL _cmd, BOOL animated) {
    sBXLastPopAt = CFAbsoluteTimeGetCurrent();
    if (sBXOriginalPop) ((void (*)(id, SEL, BOOL))sBXOriginalPop)(self, _cmd, animated);
}

static void BXHookPopObserver(void) {
    static BOOL once;
    if (once) return;
    once = YES;
    Method m = class_getInstanceMethod([UINavigationController class], @selector(popViewControllerAnimated:));
    if (!m) return;
    sBXOriginalPop = method_getImplementation(m);
    method_setImplementation(m, (IMP)BXPatchedPop);
}

static void BXPatchedOwnAction(id self, SEL _cmd, UIPanGestureRecognizer *g) {
    BXOwner owner = BXOwnerForOwnPan(g);
    if (BXAppExemptFromCoordinator()) {
        static NSInteger lastState = -1;
        if ((NSInteger)g.state != lastState) {
            lastState = (NSInteger)g.state;
            BXLog([NSString stringWithFormat:@"BX420Fix v59 exempt pan state=%ld orig=%d",
                   (long)g.state, sBXOriginalBXAction != NULL]);
        }
    }
    if (!BXAppExemptFromCoordinator() &&
        (owner == BXOwnerBXEdge ||
         (owner == BXOwnerBXGlobal && BXCurrentAppGlobalBlocked()))) {
        BXLogDenied(owner);
        BXFinishGesture(g);
        return;
    }
    BXTagGesture(g, owner);
    BOOL pass = BXGateGesture(g, owner);
    if (pass && sBXOriginalBXAction)
        ((void (*)(id, SEL, id))sBXOriginalBXAction)(self, _cmd, g);
    BXFinishGesture(g);
}

static IMP sBXOriginalSendEvent;
static CGPoint sBXTrackStart;
static BOOL sBXTracking;
static BOOL sBXTrackFired;

static void BXPatchedSendEvent(UIWindow *win, SEL _cmd, UIEvent *event) {
    @try {
        if (BXAppExemptFromCoordinator()) {
            for (UITouch *touch in [event allTouches]) {
                CGPoint p = [touch locationInView:win];
                if (touch.phase == UITouchPhaseBegan) {
                    sBXTrackStart = p;
                    sBXTracking = YES;
                    sBXTrackFired = NO;
                } else if (touch.phase == UITouchPhaseMoved) {
                    /* 与全局手势一致：滑动过程中越过阈值立即返回，不等抬手。 */
                    CGFloat dx = p.x - sBXTrackStart.x;
                    CGFloat dy = p.y - sBXTrackStart.y;
                    if (sBXTracking && !sBXTrackFired && dx > 55 && dx > fabs(dy) * 1.5 &&
                        CFAbsoluteTimeGetCurrent() - sBXLastPopAt > 0.25) {
                        UINavigationController *nav = BXActiveNavigation();
                        if (nav.viewControllers.count > 1) {
                            sBXTrackFired = YES;
                            BXLog([NSString stringWithFormat:
                                @"BX420Fix v59 tracker pop bid=%@ dx=%.0f dy=%.0f level=%lu",
                                [[NSBundle mainBundle].bundleIdentifier lowercaseString] ?: @"",
                                dx, dy, (unsigned long)nav.viewControllers.count]);
                            [nav popViewControllerAnimated:YES];
                        } else {
                            BXLog([NSString stringWithFormat:
                                @"BX420Fix v59 tracker skip bid=%@ dx=%.0f nav=%d count=%lu",
                                [[NSBundle mainBundle].bundleIdentifier lowercaseString] ?: @"",
                                dx, nav != nil, (unsigned long)nav.viewControllers.count]);
                        }
                    }
                } else if (touch.phase == UITouchPhaseEnded ||
                           touch.phase == UITouchPhaseCancelled) {
                    sBXTracking = NO;
                }
            }
        }
    } @catch (__unused NSException *e) { }
    if (sBXOriginalSendEvent)
        ((void (*)(id, SEL, id))sBXOriginalSendEvent)(win, _cmd, event);
}

static void BXHookSendEvent(void) {
    static BOOL once;
    if (once) return;
    once = YES;
    Method m = class_getInstanceMethod([UIWindow class], @selector(sendEvent:));
    if (!m) return;
    sBXOriginalSendEvent = method_getImplementation(m);
    method_setImplementation(m, (IMP)BXPatchedSendEvent);
}

static IMP sBXOriginalAddGesture;

static NSString *BXPanActionName(UIGestureRecognizer *g) {
    @try {
        NSArray *targets = [g valueForKey:@"_targets"];
        for (id target in targets) {
            NSString *cls = NSStringFromClass(object_getClass([target valueForKey:@"_target"]));
            Ivar iv = class_getInstanceVariable(object_getClass(target), "_action");
            if (!iv) continue;
            SEL sel = *(SEL *)((char *)(__bridge void *)target + ivar_getOffset(iv));
            if (sel) return [NSString stringWithFormat:@"%@.%@", cls, NSStringFromSelector(sel)];
        }
    } @catch (__unused NSException *e) { }
    return @"";
}

/* 返回识别器归属：1=全局 2=pancake 3=左滑 4=Sileo逐页修复 0=其它 */
static NSInteger BXPanOwnerKind(UIGestureRecognizer *g) {
    id delegate = g.delegate;
    if (delegate && [NSStringFromClass([delegate class]) isEqualToString:@"BXEdgePanV3Delegate"])
        return 1;
    if (delegate && [NSStringFromClass([delegate class]) isEqualToString:@"BXSileoPackageBackDelegate"])
        return 4;
    NSString *action = [BXPanActionName(g) lowercaseString];
    if ([action containsString:@"pancake"]) return 2;
    if ([action containsString:@"screen"] || [action containsString:@"leftpan"]) return 3;
    return 0;
}

/* 主动通过 associated object 识别左滑识别器。
 * leftPan 用 Logos %property 把识别器关联到 UINavigationController 上，
 * key 为 screenDismissPanGestureRecognizer / screenEdgePanGestureRecognizer。
 * 这个函数在手势触发之外也能识别，用于拨开关时主动标记。 */
static BXOwner BXLeftPanByAssociation(UIGestureRecognizer *g) {
    if (!g) return BXOwnerUnknown;
    if (![g isKindOfClass:[UIPanGestureRecognizer class]] &&
        ![g isKindOfClass:[UIScreenEdgePanGestureRecognizer class]])
        return BXOwnerUnknown;
    
    // 收集可能关联的对象：view、window、navigationController
    NSMutableArray *objects = [NSMutableArray arrayWithCapacity:8];
    if (g.view) [objects addObject:g.view];
    if (g.view.window) [objects addObject:g.view.window];
    
    // 从 responder chain 找 UINavigationController
    UIResponder *r = g.view;
    NSInteger guard = 0;
    while (r && guard++ < 20) {
        if ([r isKindOfClass:[UINavigationController class]]) {
            [objects addObject:r];
            break;
        }
        if ([r isKindOfClass:[UIViewController class]]) {
            UINavigationController *nav = [(UIViewController *)r navigationController];
            if (nav) { [objects addObject:nav]; break; }
        }
        r = r.nextResponder;
    }
    
    // 检查 associated object
    static const char *keys[] = {
        "screenDismissPanGestureRecognizer",
        "screenEdgePanGestureRecognizer",
    };
    for (id obj in objects) {
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
            @try {
                if (objc_getAssociatedObject(obj, sel_registerName(keys[i])) == g)
                    return BXOwnerLeftPan;
            } @catch (__unused NSException *e) { }
        }
    }
    return BXOwnerUnknown;
}

/* v57 兜底识别：leftPan 完整复制了系统返回手势的 action（handleNavigationTransition:），
 * 但它是加在导航控制器视图上的自定义 pan；通过和系统原生 interactivePopGestureRecognizer
 * 对比把原生侧滑排除掉。 */
static BXOwner BXLeftPanByHeuristic(UIGestureRecognizer *g) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return BXOwnerUnknown;
    id delegate = g.delegate;
    NSString *delegateClass = delegate ? NSStringFromClass([delegate class]) : @"";
    /* leftPan 复制系统返回手势：delegate 是 _UINavigationInteractiveTransition */
    if (![delegateClass containsString:@"NavigationInteractiveTransition"]) return BXOwnerUnknown;
    NSString *action = [BXPanActionName(g) lowercaseString];
    if (![action containsString:@"handlenavigationtransition"]) return BXOwnerUnknown;
    UINavigationController *nav = nil;
    UIResponder *r = g.view;
    NSInteger guard = 0;
    while (r && guard++ < 30) {
        if ([r isKindOfClass:[UINavigationController class]]) { nav = (UINavigationController *)r; break; }
        if ([r isKindOfClass:[UIViewController class]]) {
            nav = [(UIViewController *)r navigationController];
            if (nav) break;
        }
        r = r.nextResponder;
    }
    if (!nav) return BXOwnerUnknown;
    if (nav.interactivePopGestureRecognizer == g) return BXOwnerUnknown;
    return BXOwnerLeftPan;
}

/* v57: 单个识别器按当前开关状态落一次 enabled。创建时和拨开关时都走这里。 */
static void BXGateSingleGesture(UIGestureRecognizer *g) {
    if (!g || BXAppExemptFromCoordinator()) return;
    BXOwner owner = BXTaggedOwner(g);
    if (owner == BXOwnerUnknown) {
        owner = BXLeftPanByAssociation(g);
        if (owner == BXOwnerUnknown) owner = BXLeftPanByHeuristic(g);
        if (owner != BXOwnerUnknown) BXTagGesture(g, owner);
    }
    NSInteger kind = BXPanOwnerKind(g);
    if (!kind && owner == BXOwnerLeftPan) kind = 3;
    if (!kind) return;
    BOOL on = YES;
    if (kind == 1 || kind == 4) on = sBXProviderRules ? [sBXProviderRules[@"globalEnabled"] boolValue]
                                                      : BXReadBool(@"com.colorblack.bottomx", @"GlobalSwipeBackEnabled", YES);
    else if (kind == 2) on = sBXProviderRules ? [sBXProviderRules[@"pcEnabled"] boolValue]
                                              : BXReadBool(@"com.colorblack.bottomx", @"PanCakeEnabled", YES);
    else on = sBXProviderRules ? [sBXProviderRules[@"lpEnabled"] boolValue]
                               : BXReadBool(@"com.colorblack.bottomx", @"LeftPanEnabled", YES);
    if (g.enabled != on) {
        if (kind == 3)
            BXLog([NSString stringWithFormat:@"BX420Fix v59 gate(leftPan) g=%p cls=%@ %d->%d",
                  g, NSStringFromClass([g class]), g.enabled, on]);
        g.enabled = on;
    }
}

/* 三个开关直接作用到对应识别器的 enabled，绕开各子插件自己的偏好缓存。 */
static BOOL BXOwnerEnabledValue(BXOwner owner, BOOL globalOn, BOOL pancakeOn, BOOL leftOn) {
    switch (owner) {
        case BXOwnerBXGlobal: return globalOn;
        case BXOwnerSileoFix: return globalOn;
        case BXOwnerPanCakeGlobal:
        case BXOwnerPanCakeRestore: return pancakeOn;
        case BXOwnerLeftPan: return leftOn;
        default: return YES;
    }
}

static void BXGateViewTree(UIView *v, BOOL globalOn, BOOL pancakeOn, BOOL leftOn,
                           NSInteger depth, NSInteger *budget,
                           NSInteger *lpFound, NSInteger *lpChanged) {
    if (!v || depth > 6 || *budget <= 0) return;
    for (UIGestureRecognizer *g in v.gestureRecognizers) {
        *budget -= 1;
        BXOwner owner = BXTaggedOwner(g);
        /* 未标记的识别器尝试通过 associated object 识别左滑 */
        if (owner == BXOwnerUnknown) {
            owner = BXLeftPanByAssociation(g);
            if (owner != BXOwnerUnknown) BXTagGesture(g, owner);
        }
        if (!owner || owner == BXOwnerStock) continue;
        BOOL on = BXOwnerEnabledValue(owner, globalOn, pancakeOn, leftOn);
        if (owner == BXOwnerLeftPan && lpFound) (*lpFound)++;
        if (g.enabled != on) {
            if (owner == BXOwnerLeftPan && lpChanged) {
                (*lpChanged)++;
                BXLog([NSString stringWithFormat:@"BX420Fix v59 MS lp-toggle(subview) g=%p cls=%@ %d->%d leftOn=%d depth=%ld",
                      g, NSStringFromClass([g class]), g.enabled, on, leftOn, (long)depth]);
            }
            g.enabled = on;
        }
    }
    for (UIView *sub in v.subviews) {
        *budget -= 1;
        if (*budget <= 0) return;
        BXGateViewTree(sub, globalOn, pancakeOn, leftOn, depth + 1, budget, lpFound, lpChanged);
    }
}

static void BXApplyMasterSwitch(void) {
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
    if (BXAppExemptFromCoordinator()) {
        BXLog([NSString stringWithFormat:@"BX420Fix v59 MS skip(exempt) bid=%@", bid]);
        return;
    }
    BOOL globalOn = sBXProviderRules ? [sBXProviderRules[@"globalEnabled"] boolValue]
                                     : BXReadBool(@"com.colorblack.bottomx", @"GlobalSwipeBackEnabled", YES);
    BOOL pancakeOn = sBXProviderRules ? [sBXProviderRules[@"pcEnabled"] boolValue]
                                      : BXReadBool(@"com.colorblack.bottomx", @"PanCakeEnabled", YES);
    BOOL leftOn = sBXProviderRules ? [sBXProviderRules[@"lpEnabled"] boolValue]
                                   : BXReadBool(@"com.colorblack.bottomx", @"LeftPanEnabled", YES);
    NSInteger lpFound = 0, lpChanged = 0, scanned = 0;
    /* v57: 先遍历创建时登记的全部识别器，不受视图层级深度限制。 */
    NSArray *registered = nil;
    if (sBXAllRecognizers) { @synchronized (sBXAllRecognizers) { registered = sBXAllRecognizers.allObjects; } }
    for (UIGestureRecognizer *g in registered) {
        scanned++;
        BXOwner owner = BXTaggedOwner(g);
        if (owner == BXOwnerUnknown) {
            owner = BXLeftPanByAssociation(g);
            if (owner == BXOwnerUnknown) owner = BXLeftPanByHeuristic(g);
            if (owner != BXOwnerUnknown) BXTagGesture(g, owner);
        }
        NSInteger kind = BXPanOwnerKind(g);
        if (!kind && owner == BXOwnerLeftPan) kind = 3;
        if (!kind) continue;
        BOOL on = g.enabled;
        if (kind == 1 || kind == 4) on = globalOn;
        else if (kind == 2) on = pancakeOn;
        else if (kind == 3) on = leftOn;
        if (kind == 3) {
            lpFound++;
            if (g.enabled != on) {
                lpChanged++;
                BXLog([NSString stringWithFormat:@"BX420Fix v59 MS lp-toggle(reg) g=%p cls=%@ %d->%d leftOn=%d",
                      g, NSStringFromClass([g class]), g.enabled, on, leftOn]);
            }
        }
        if (g.enabled != on) g.enabled = on;
    }
    NSArray *windows = [UIApplication sharedApplication].windows;
    for (UIWindow *w in windows) {
        NSInteger budget = 3000;
        for (UIGestureRecognizer *g in w.gestureRecognizers) {
            scanned++;
            /* 未标记的识别器尝试通过 associated object 识别左滑 */
            BXOwner owner = BXTaggedOwner(g);
            if (owner == BXOwnerUnknown) {
                owner = BXLeftPanByAssociation(g);
                if (owner != BXOwnerUnknown) BXTagGesture(g, owner);
            }
            NSInteger kind = BXPanOwnerKind(g);
            BOOL on = g.enabled;
            if (kind == 1 || kind == 4) on = globalOn;
            else if (kind == 2) on = pancakeOn;
            else if (kind == 3) on = leftOn;
            if (kind == 3) {
                lpFound++;
                if (g.enabled != on) {
                    lpChanged++;
                    BXLog([NSString stringWithFormat:@"BX420Fix v59 MS lp-toggle(win) g=%p cls=%@ %d->%d leftOn=%d",
                          g, NSStringFromClass([g class]), g.enabled, on, leftOn]);
                }
            }
            if (kind && g.enabled != on) g.enabled = on;
        }
        /* leftPan 的识别器挂在普通子视图上，窗口层扫不到，需要下钻。 */
        BXGateViewTree(w, globalOn, pancakeOn, leftOn, 0, &budget, &lpFound, &lpChanged);
    }
    BXLog([NSString stringWithFormat:@"BX420Fix v59 MS summary bid=%@ leftOn=%d win=%lu scanned=%ld lpFound=%ld lpChanged=%ld tagged=%lu",
          bid, leftOn, (unsigned long)windows.count, (long)scanned, (long)lpFound, (long)lpChanged,
          (unsigned long)sBXGestures.count]);
}

static void BXPatchedAddGesture(id self, SEL _cmd, UIGestureRecognizer *g) {
    if (sBXOriginalAddGesture)
        ((void (*)(id, SEL, id))sBXOriginalAddGesture)(self, _cmd, g);
    if (!g) return;
    /* v57: 所有加入视图的手势都登记到弱引用表，拨开关时不再依赖视图层级深度去搜索。 */
    if (sBXAllRecognizers) { @synchronized (sBXAllRecognizers) { [sBXAllRecognizers addObject:g]; } }
    BXGateSingleGesture(g);
}

static void BXHookAddGesture(void) {
    static BOOL once;
    if (once) return;
    once = YES;
    Method m = class_getInstanceMethod([UIView class], @selector(addGestureRecognizer:));
    if (!m) return;
    sBXOriginalAddGesture = method_getImplementation(m);
    method_setImplementation(m, (IMP)BXPatchedAddGesture);
}

/* Hook UIGestureRecognizer 的 setEnabled:，当 leftPan 试图启用识别器时按开关 veto。
 * leftPan 在 viewWillAppear 等时机可能重新启用识别器，这里确保开关关闭时保持禁用。 */
static IMP sBXOriginalSetEnabled = NULL;
static BOOL sBXSettingEnabled = NO;

static void BXPatchedSetEnabled(id self, SEL _cmd, BOOL enabled) {
    if (sBXSettingEnabled) {
        /* 我们自己设置的，直接放行 */
        if (sBXOriginalSetEnabled) ((void (*)(id, SEL, BOOL))sBXOriginalSetEnabled)(self, _cmd, enabled);
        return;
    }
    UIGestureRecognizer *g = (UIGestureRecognizer *)self;
    BXOwner owner = BXTaggedOwner(g);
    /* 未标记的识别器尝试通过 associated object 识别左滑 */
    if (owner == BXOwnerUnknown) {
        owner = BXLeftPanByAssociation(g);
        if (owner != BXOwnerUnknown) BXTagGesture(g, owner);
    }
    if (owner == BXOwnerLeftPan) {
        BOOL leftOn = sBXProviderRules ? [sBXProviderRules[@"lpEnabled"] boolValue]
                                       : BXReadBool(@"com.colorblack.bottomx", @"LeftPanEnabled", YES);
        BXLog([NSString stringWithFormat:@"BX420Fix v59 SE leftPan setEnabled g=%p cls=%@ req=%d leftOn=%d cur=%d",
              g, NSStringFromClass([g class]), enabled, leftOn, g.enabled]);
        if (!leftOn && enabled) {
            /* 开关关闭时 veto 启用 */
            BXLog([NSString stringWithFormat:@"BX420Fix v59 leftPan setEnabled vetoed"]);
            enabled = NO;
        }
    }
    if (sBXOriginalSetEnabled) ((void (*)(id, SEL, BOOL))sBXOriginalSetEnabled)(self, _cmd, enabled);
}

static void BXHookSetEnabled(void) {
    static BOOL once;
    if (once) return;
    once = YES;
    Method m = class_getInstanceMethod([UIGestureRecognizer class], @selector(setEnabled:));
    if (!m) return;
    sBXOriginalSetEnabled = method_getImplementation(m);
    method_setImplementation(m, (IMP)BXPatchedSetEnabled);
}

static void BXHookOwnDelegate(void) {
    if (sBXDelegateHooked) return;
    Class cls = objc_getClass("BXEdgePanV3Delegate");
    if (!cls) {
        if (!sBXLoggedHookStatus) {
            sBXLoggedHookStatus = YES;
            BXLog([NSString stringWithFormat:@"BX420Fix v59 hook miss class bid=%@",
                   [NSBundle mainBundle].bundleIdentifier ?: @""]);
        }
        return;
    }
    Method begin = class_getInstanceMethod(cls, @selector(gestureRecognizerShouldBegin:));
    Method action = class_getInstanceMethod(cls, sel_registerName("bx_handlePanV3:"));
    if (!begin || !action) {
        if (!sBXLoggedHookStatus) {
            sBXLoggedHookStatus = YES;
            BXLog([NSString stringWithFormat:@"BX420Fix v59 hook miss method bid=%@ begin=%d action=%d",
                   [NSBundle mainBundle].bundleIdentifier ?: @"", begin != NULL, action != NULL]);
        }
        return;
    }
    sBXOriginalShouldBegin = method_getImplementation(begin);
    sBXOriginalBXAction = method_getImplementation(action);
    method_setImplementation(begin, (IMP)BXPatchedOwnShouldBegin);
    method_setImplementation(action, (IMP)BXPatchedOwnAction);
    sBXDelegateHooked = YES;
    sBXLoggedHookStatus = YES;
    BXLog([NSString stringWithFormat:@"BX420Fix v59 own delegate hooked bid=%@",
           [NSBundle mainBundle].bundleIdentifier ?: @""]);
}

/* Sileo 逐页修复库（BXSileoPackageBackFix.dylib）不读任何偏好、也不监听设置变更通知，
 * 只靠 UIWindow.sendEvent: 自装 pan 触发淡出返回。这里补上总开关与黑名单门控；
 * 对 Sileo 本体仍保持豁免，避免逐页返回一起失效。 */
static IMP sBXOriginalSileoShouldBegin;
static BOOL sBXSileoDelegateHooked;

static BOOL BXPatchedSileoShouldBegin(id self, SEL _cmd, UIGestureRecognizer *g) {
    BOOL allowed = g ? BXOwnerAllowed(BXOwnerSileoFix) : YES;
    if (!allowed) {
        BXLogDenied(BXOwnerSileoFix);
        return NO;
    }
    return sBXOriginalSileoShouldBegin ?
        ((BOOL (*)(id, SEL, id))sBXOriginalSileoShouldBegin)(self, _cmd, g) : YES;
}

static void BXHookSileoFixDelegate(void) {
    if (sBXSileoDelegateHooked) return;
    Class cls = objc_getClass("BXSileoPackageBackDelegate");
    if (!cls) return;
    SEL sel = @selector(gestureRecognizerShouldBegin:);
    BOOL own = NO;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++)
        if (method_getName(list[i]) == sel) { own = YES; break; }
    free(list);
    Method begin = class_getInstanceMethod(cls, sel);
    if (!begin) return;
    /* 继承来的实现不能直接改，否则会影响父类全部子类；复制一份到本类再替换。 */
    if (!own) {
        if (!class_addMethod(cls, sel, method_getImplementation(begin),
                             method_getTypeEncoding(begin))) return;
        begin = class_getInstanceMethod(cls, sel);
    }
    sBXOriginalSileoShouldBegin = method_setImplementation(begin, (IMP)BXPatchedSileoShouldBegin);
    sBXSileoDelegateHooked = YES;
    BXLog([NSString stringWithFormat:@"BX420Fix v59 sileo delegate hooked bid=%@ own=%d",
           [NSBundle mainBundle].bundleIdentifier ?: @"", own]);
}

static void BXGateTaggedGesture(UIGestureRecognizer *g) {
    if (![g isKindOfClass:[UIGestureRecognizer class]]) return;
    BXOwner owner = BXTaggedOwner(g);
    if (owner != BXOwnerLeftPan && owner != BXOwnerPanCakeGlobal &&
        owner != BXOwnerPanCakeRestore && owner != BXOwnerSileoFix) return;
    if (BXAppExemptFromCoordinator()) return;
    BOOL allowed = BXOwnerAllowed(owner);
    if (g.enabled != allowed) g.enabled = allowed;
}

/* 只用于定位 leftPan 的 delegate 类名：一次性打印实现了
 * gestureRecognizerShouldBegin: 的类，便于后续精确挂接。 */
static void BXLogProviderDelegateClass(UIGestureRecognizer *g, id delegate) {
    static NSMutableSet *seen;
    if (!delegate) return;
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return;
    if (![delegate respondsToSelector:@selector(gestureRecognizerShouldBegin:)]) return;
    /* setDelegate: 通常早于子插件的属性回填，这里顺带完成归属标记。 */
    BXOwner owner = BXOwnerForThirdParty(nil, g);
    if (owner != BXOwnerLeftPan && owner != BXOwnerPanCakeGlobal &&
        owner != BXOwnerPanCakeRestore && owner != BXOwnerSileoFix) return;
    if (!seen) seen = [NSMutableSet set];
    NSString *name = NSStringFromClass([delegate class]);
    if ([seen containsObject:name]) return;
    [seen addObject:name];
    BXLog([NSString stringWithFormat:@"BX420Fix v59 delegate pan=%@ owner=%ld",
           name, (long)owner]);
}

/* 兜底：原模块可能晚于三次重试才创建 delegate 类，setDelegate: 时再尝试挂接。 */
static void BXHookGestureDelegateSetter(void) {
    static BOOL once;
    if (once) return;
    once = YES;
    Method method = class_getInstanceMethod([UIGestureRecognizer class], @selector(setDelegate:));
    if (!method) return;
    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^void(UIGestureRecognizer *me, id delegate) {
        if (original) ((void (*)(id, SEL, id))original)(me, @selector(setDelegate:), delegate);
        BXHookOwnDelegate();
        BXHookSileoFixDelegate();
        BXLogProviderDelegateClass(me, delegate);
        BXGateTaggedGesture(me);
    });
    method_setImplementation(method, replacement);
}

#pragma mark - Complete application lists

static void BXAddApp(NSMutableDictionary *byId, NSString *bid, NSString *name) {
    if (![bid isKindOfClass:[NSString class]] || !bid.length) return;
    if (![name isKindOfClass:[NSString class]] || !name.length) name = bid;
    NSDictionary *old = byId[bid];
    if (!old || ([old[@"name"] isEqualToString:bid] && ![name isEqualToString:bid]))
        byId[bid] = @{ @"id": bid, @"name": name };
}

static id BXSend0(id object, const char *name) {
    if (!object) return nil;
    SEL sel = sel_registerName(name);
    return [object respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(object, sel) : nil;
}

static void BXAddBundleAtPath(NSMutableDictionary *byId, NSString *path) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [path stringByAppendingPathComponent:@"Info.plist"]];
    if (![info isKindOfClass:[NSDictionary class]]) return;
    NSString *bid = info[@"CFBundleIdentifier"];
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: bid;
    @try {
        NSBundle *bundle = [NSBundle bundleWithPath:path];
        NSDictionary *localized = bundle.localizedInfoDictionary;
        name = localized[@"CFBundleDisplayName"] ?: localized[@"CFBundleName"] ?: name;
    } @catch (__unused NSException *e) { }
    BXAddApp(byId, bid, name);
}

static void BXScanApps(NSMutableDictionary *byId) {
    NSArray *roots = @[
        @"/System/Applications", @"/Applications", @"/var/jb/Applications",
        @"/System/Library/CoreServices", @"/System/Library/Input Methods",
        @"/var/containers/Bundle/Application", @"/private/var/containers/Bundle/Application",
        @"/var/mobile/Containers/Bundle/Application", @"/private/preboot/Applications",
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *root in roots) {
        NSArray *children = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            if ([child hasPrefix:@"."]) continue;
            NSString *path = [root stringByAppendingPathComponent:child];
            if ([child hasSuffix:@".app"]) {
                BXAddBundleAtPath(byId, path);
            } else {
                for (NSString *inner in [fm contentsOfDirectoryAtPath:path error:nil] ?: @[])
                    if ([inner hasSuffix:@".app"])
                        BXAddBundleAtPath(byId, [path stringByAppendingPathComponent:inner]);
            }
        }
    }
}

static NSArray *BXAllApplications(BOOL includePublished) {
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    if (includePublished) {
        id published = BXReadValue(@"com.colorblack.bottomx.applist", @"apps");
        if ([published isKindOfClass:[NSArray class]]) {
            for (NSDictionary *app in (NSArray *)published)
                if ([app isKindOfClass:[NSDictionary class]]) BXAddApp(byId, app[@"id"], app[@"name"]);
        }
    }
    @try {
        Class cls = objc_getClass("LSApplicationWorkspace");
        id workspace = cls ? ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("defaultWorkspace")) : nil;
        const char *selectors[] = { "allInstalledApplications", "allApplications", "allVisibleApplications" };
        for (size_t i = 0; i < sizeof(selectors) / sizeof(selectors[0]); i++) {
            id apps = BXSend0(workspace, selectors[i]);
            if (![apps isKindOfClass:[NSArray class]]) continue;
            for (id app in (NSArray *)apps) {
                @try { BXAddApp(byId, BXSend0(app, "bundleIdentifier"), BXSend0(app, "localizedName")); }
                @catch (__unused NSException *e) { }
            }
        }
    } @catch (__unused NSException *e) { }
    BXScanApps(byId);
    NSArray *apps = [byId allValues];
    return [apps sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
}

static void BXPublishApplications(void) {
    if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.apple.springboard"]) return;
    NSArray *apps = BXAllApplications(NO);
    if (!apps.count) {
        BXLog(@"BX420Fix v59 SpringBoard app enumeration returned zero; kept previous list");
        return;
    }
    NSDictionary *published = @{ @"apps": apps };
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setPersistentDomain:published forName:@"com.colorblack.bottomx.applist"];
    [ud synchronize];
    CFPreferencesSetAppValue(CFSTR("apps"), (__bridge CFPropertyListRef)apps,
                             CFSTR("com.colorblack.bottomx.applist"));
    CFPreferencesAppSynchronize(CFSTR("com.colorblack.bottomx.applist"));
    for (NSString *dir in @[@"/var/mobile/Library/Preferences", @"/var/jb/var/mobile/Library/Preferences"]) {
        NSString *path = [dir stringByAppendingPathComponent:@"com.colorblack.bottomx.applist.plist"];
        @try {
            [published writeToFile:path atomically:YES];
            [[NSFileManager defaultManager] setAttributes:@{ NSFilePosixPermissions: @0644 }
                                             ofItemAtPath:path error:nil];
        } @catch (__unused NSException *e) { }
    }
    BXLog([NSString stringWithFormat:@"BX420Fix v59 SpringBoard published apps=%lu",
           (unsigned long)apps.count]);
}

@interface BXSearchUpdater : NSObject <UISearchResultsUpdating>
@property(nonatomic, weak) id target;
@end
@implementation BXSearchUpdater
- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    if (!self.target) return;
    objc_setAssociatedObject(self.target, &kBXQueryKey, sc.searchBar.text ?: @"", OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self.target performSelector:@selector(reloadSpecifiers)];
}
@end

static NSString *BXDomainForController(id me, NSString **keyOut) {
    NSString *domain = nil, *key = nil;
    @try {
        id sp = [me performSelector:@selector(specifier)];
        domain = [sp propertyForKey:@"defaults"];
        key = [sp propertyForKey:@"key"];
    } @catch (__unused NSException *e) { }
    if (![domain isKindOfClass:[NSString class]] || !domain.length) {
        NSString *title = [me title] ?: @"";
        BOOL pancake = [title localizedCaseInsensitiveContainsString:@"pancake"];
        domain = pancake ? @"com.anthopak.pancake" : @"com.25mao.leftPanPrefs";
        key = pancake ? @"blacklistedApps" : @"selectedApplications";
    }
    if (keyOut) *keyOut = key;
    return domain;
}

static NSArray *BXBuildAppSpecifiers(id me) {
    NSString *key = nil;
    NSString *domain = BXDomainForController(me, &key);
    NSSet *selected = BXReadIDSet(domain, key);
    objc_setAssociatedObject(me, &kBXSelectionKey, selected, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSArray *apps = BXAllApplications(YES);
    BXLog([NSString stringWithFormat:@"BX420Fix v59 app list domain=%@ count=%lu",
           domain, (unsigned long)apps.count]);
    if (!apps.count && !objc_getAssociatedObject(me, &kBXRetryKey)) {
        objc_setAssociatedObject(me, &kBXRetryKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.king.globalback.integrated.applist.reload"), NULL, NULL, YES);
        __weak id weakMe = me;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakMe performSelector:@selector(reloadSpecifiers)];
        });
    }
    NSString *query = objc_getAssociatedObject(me, &kBXQueryKey) ?: @"";
    NSString *lower = query.lowercaseString;
    NSMutableArray *specs = [NSMutableArray array];
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:
        [NSString stringWithFormat:@"全部应用（含系统 App，共 %lu 个）", (unsigned long)apps.count]];
    [group setProperty:@"打开开关 = 在该 App 内停用对应手势。支持搜索名称或 Bundle ID。"
               forKey:@"footerText"];
    [specs addObject:group];
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"], *name = app[@"name"];
        if (lower.length && ![name.lowercaseString containsString:lower] &&
            ![bid.lowercaseString containsString:lower]) continue;
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:name target:me
            set:@selector(bx420Set:forSpecifier:) get:@selector(bx420Get:)
            detail:nil cell:PSSwitchCell edit:nil];
        [row setProperty:bid forKey:@"bx420Bid"];
        [row setProperty:domain forKey:@"bx420Domain"];
        [row setProperty:key forKey:@"bx420Key"];
        [specs addObject:row];
    }
    if ([me isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)me;
        if (!vc.navigationItem.searchController) {
            UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
            sc.obscuresBackgroundDuringPresentation = NO;
            sc.searchBar.placeholder = @"搜索 App 名称或 Bundle ID";
            BXSearchUpdater *updater = [[BXSearchUpdater alloc] init];
            updater.target = me;
            sc.searchResultsUpdater = updater;
            objc_setAssociatedObject(me, &kBXUpdaterKey, updater, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(me, &kBXSearchKey, sc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            vc.navigationItem.searchController = sc;
            vc.definesPresentationContext = YES;
        }
    }
    return specs;
}

static NSNumber *BXGetApp(id me, PSSpecifier *sp) {
    NSSet *selected = objc_getAssociatedObject(me, &kBXSelectionKey);
    NSString *bid = [sp propertyForKey:@"bx420Bid"];
    if (!selected) selected = BXReadIDSet([sp propertyForKey:@"bx420Domain"], [sp propertyForKey:@"bx420Key"]);
    return @([selected containsObject:bid]);
}

static void BXSetApp(id me, NSNumber *value, PSSpecifier *sp) {
    NSString *bid = [sp propertyForKey:@"bx420Bid"];
    NSString *domain = [sp propertyForKey:@"bx420Domain"];
    NSString *key = [sp propertyForKey:@"bx420Key"];
    NSMutableSet *selected = [BXReadIDSet(domain, key) mutableCopy];
    if (value.boolValue) [selected addObject:bid]; else [selected removeObject:bid];
    objc_setAssociatedObject(me, &kBXSelectionKey, selected, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXWriteIDs(domain, key, selected);
}

static void BXSearchText(id me, UISearchController *sc) {
    objc_setAssociatedObject(me, &kBXQueryKey, sc.searchBar.text ?: @"", OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [me performSelector:@selector(reloadSpecifiers)];
}

static void BXHookPreferenceList(void) {
    if (sBXPrefsHooked) return;
    Class cls = objc_getClass("BXIntegratedAppListController");
    if (!cls) return;
    IMP specsIMP = imp_implementationWithBlock(^NSArray *(id me) { return BXBuildAppSpecifiers(me); });
    /* class_addMethod 返回 NO 才表示本类已有实现；继承的方法必须在本类覆盖，
     * 不能直接 method_setImplementation 修改 PSListController 父类。 */
    if (!class_addMethod(cls, @selector(specifiers), specsIMP, "@@:")) {
        Method specs = class_getInstanceMethod(cls, @selector(specifiers));
        if (specs) method_setImplementation(specs, specsIMP);
    }
    IMP getIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) { return BXGetApp(me, sp); });
    IMP setIMP = imp_implementationWithBlock(^void(id me, NSNumber *value, PSSpecifier *sp) {
        BXSetApp(me, value, sp);
    });
    IMP searchIMP = imp_implementationWithBlock(^void(id me, UISearchController *sc) { BXSearchText(me, sc); });
    class_addMethod(cls, @selector(bx420Get:), getIMP, "@@:@");
    class_addMethod(cls, @selector(bx420Set:forSpecifier:), setIMP, "v@:@@");
    SEL search = @selector(updateSearchResultsForSearchController:);
    if (!class_addMethod(cls, search, searchIMP, "v@:@")) {
        Method searchMethod = class_getInstanceMethod(cls, search);
        if (searchMethod) method_setImplementation(searchMethod, searchIMP);
    }
    objc_setAssociatedObject((id)cls, &kBXPrefPatchedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    sBXPrefsHooked = YES;
    BXLog(@"BX420Fix v59 app-list controller patched (system apps included)");
}

/* ===== v59: authoritative hot-reload for EVERY process =====
 * Field symptom: the left-pan toggle applied instantly in Settings.app but
 * NOT in other already-running apps -- those only updated after killing the
 * app (cold start re-read prefs). Root cause: when the user flips the switch
 * the Darwin notify is broadcast, but a suspended app does not run its main
 * queue; on return to foreground -DidBecomeActive used the CACHED
 * sBXProviderRules (old value), so BXApplyMasterSwitch wrote the recognizers
 * back to the stale state.
 *
 * Fix: one helper that re-reads the authoritative integrated-domain prefs,
 * mirrors the switch into the closed-source provider domain (write-only, no
 * read-back -> no feedback loop), clears veto state and re-applies ALL tagged
 * recognizers. Called from settings-change AND from both foreground paths.
 * NOTE: BXNotifyPanCakeReload() is deliberately NOT called here -- it posts
 * com.anthopak.pancake.registerPrefs which this very observer listens to;
 * calling it here would create an infinite notification loop. Pancake reload
 * stays confined to the Settings process in BXSettingsChanged.
 */
static void BXHotReloadAuthoritative(void) {
    sBXProviderRules = BXReadProviderRules();
    BXSyncLeftPanEnabled();          /* write-only mirror; posts no notify */
    sBXActiveGesture = nil;
    sBXActiveAt = 0;
    [sBXDisabledByUs removeAllObjects];
    BXApplyMasterSwitch();
    BXApplyTaggedGestures();
    BOOL dbgLeftOn = sBXProviderRules ? [sBXProviderRules[@"lpEnabled"] boolValue]
                                      : BXReadBool(@"com.colorblack.bottomx", @"LeftPanEnabled", YES);
    BXLog([NSString stringWithFormat:@"BX420Fix v59 hotreload bid=%@ leftOn=%d",
           [NSBundle mainBundle].bundleIdentifier ?: @"?", dbgLeftOn]);
}

#pragma mark - Install

static void BXSettingsChanged(CFNotificationCenterRef center, void *observer,
                              CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    BOOL pancake = name && (CFStringCompare(name, CFSTR("com.anthopak.pancake/ReloadPrefs"), 0) == kCFCompareEqualTo ||
                            CFStringCompare(name, CFSTR("com.anthopak.pancake.registerPrefs"), 0) == kCFCompareEqualTo);
    BOOL leftPan = name && CFStringCompare(name, CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"), 0) == kCFCompareEqualTo;
    BOOL preferencesProcess = [[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.apple.Preferences"];
    dispatch_async(dispatch_get_main_queue(), ^{
        /* v55: 拨完开关立刻刷新门控缓存 + 遍历全局识别器表重设 enabled。
         * 覆盖导航栈所有层级；发生在通知回调、手势进行之外，不碰方向状态机。 */
        BOOL dbgLeftOn = BXReadBool(@"com.colorblack.bottomx", @"LeftPanEnabled", YES);
        BXLog([NSString stringWithFormat:@"BX420Fix v59 settings-changed name=%@ bid=%@ leftOn=%d pref=%d lp=%d pc=%d",
              (__bridge NSString *)name, [NSBundle mainBundle].bundleIdentifier, dbgLeftOn, leftPan, pancake, preferencesProcess]);
        BXScheduleGlobalBlocklistReload();
        if (preferencesProcess && pancake) BXNotifyPanCakeReload();  /* 仅设置进程,防通知环 */
        BXHotReloadAuthoritative();
        /* 两轮延迟复查，覆盖晚创建的页面/识别器，仍只重读权威、不碰方向状态机。 */
        for (int i = 1; i <= 2; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ BXHotReloadAuthoritative(); });
        }
    });
}

__attribute__((constructor)) static void BXInit(void) {
    @autoreleasepool {
        NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
        if ([[NSBundle mainBundle].bundlePath hasSuffix:@".appex"] ||
            [bid containsString:@"MessagesNotificationViewService"]) return;
        BXHookLeftPanPrefs();
        if (!sBXGestures) sBXGestures = [NSHashTable weakObjectsHashTable];
        if (!sBXDisabledByUs) sBXDisabledByUs = [NSHashTable weakObjectsHashTable];
        if (!sBXAllRecognizers) sBXAllRecognizers = [NSHashTable weakObjectsHashTable];
        NSString *lowerBid = [bid lowercaseString] ?: @"";
        sBXSpringBoardLike = [lowerBid isEqualToString:@"com.apple.springboard"] ||
                             [lowerBid isEqualToString:@"com.apple.preferences"];
        BXLog([NSString stringWithFormat:@"BX420Fix v59 enter bid=%@", bid]);
        BXRegisterDistributedLists();
        BXSchedulePreferenceHeal(YES);
        BXScheduleGlobalBlocklistReload();
        BXHookGestureDelegateSetter();
        BXHookSendEvent();
        BXHookAddGesture();
        BXHookSetEnabled();
        BXHookPopObserver();
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
                BXSchedulePreferenceHeal(NO);
                BXHookProviderSetters();
                BXHookHandleNavigationTransition();
                BXHookOwnDelegate();
                BXHookSileoFixDelegate();
                BXHotReloadAuthoritative();   /* v59: 回前台重读权威,不再用旧缓存 */
            }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
                /* 与原模块的窗口安装同批通知；异步到本轮回转后，兼容晚创建的代理类。 */
                dispatch_async(dispatch_get_main_queue(), ^{
                    BXHookProviderSetters();
                    BXHookHandleNavigationTransition();
                    BXHookOwnDelegate();
                    BXHookSileoFixDelegate();
                    BXHotReloadAuthoritative();   /* v59: 回前台重读权威 */
                });
            }];
        CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
        const CFStringRef names[] = {
            CFSTR("com.colorblack.bottomx.settings.changed"),
            CFSTR("com.anthopak.pancake/ReloadPrefs"),
            CFSTR("com.anthopak.pancake.registerPrefs"),
            CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"),
            CFSTR("com.king.globalback.integrated.changed"),
        };
        for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++)
            CFNotificationCenterAddObserver(center, NULL, BXSettingsChanged, names[i], NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ BXRefreshProviders(); });
        /* 底包 BXBLPageHost 已能生成含系统 App 的完整行；本补丁只协调手势，
         * 不再替换 specifiers、搜索控制器或发布第二份 App 列表。 */
        for (NSNumber *delay in @[@0.2, @1.0, @3.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                BXHookProviderSetters();
                BXHookHandleNavigationTransition();
                BXHookOwnDelegate();
                BXHookSileoFixDelegate();
            });
        }
        BXLog([NSString stringWithFormat:@"BX420Fix v59 loaded bid=%@ sb=%d blFix=1", bid, sBXSpringBoardLike]);
    }
}
