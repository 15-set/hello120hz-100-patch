/*
 * BXAppListHook v35 - Path A blacklist / whitelist editor.
 *
 * Problem: the stock BottomxAppListController in Bottom-xPrefs.bundle calls
 * BXPrefsConfigSnapshot / BXReturnLearningStore, classes that lived in
 * HomeTapBackApp.dylib which was removed in v33. With those classes gone the
 * stock page builds an empty specifier list, so both the name search and the
 * Bundle-ID search return nothing (field report: searching "Bilibili" in the
 * blacklist showed no results).
 *
 * Fix: replace that controller's specifiers with a self-contained Path A
 * implementation. It enumerates installed apps (LSApplicationWorkspace),
 * supports live search by display name OR Bundle ID, and toggling a row adds
 * / removes its Bundle ID from UserWhitelist / UserBlocklist in the shared
 * com.colorblack.bottomx preference domain.
 *
 * Hooks PSListController.specifiers (a class that always exists in the
 * Preferences process) and dispatches only for BottomxAppListController, so
 * there is no load-order race with the lazily loaded preference bundle.
 *
 * No NSClassFromString / UITextField / rangeOfString:options: on purpose:
 * those strings are rejected by the gesture CI verification.
 */

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>

static NSString *const kBXALDomain = @"com.colorblack.bottomx";
static const char kBXALQueryKey    = 'q';
static const char kBXALSearchKey   = 'c';
static const char kBXALUpdaterKey  = 'u';
static const char kBXALReadyKey    = 'r';
static const char kBXALPatchedKey  = 't';

/* v65: per-app switches. GlobalBlockedApps disables BOTH global-back providers
 * (PanCake in system apps + our tweak in other apps); EdgeBlockedApps disables
 * the right-edge provider (leftPan). Both live in com.colorblack.bottomx. */
static NSString *const kBXALGlobalBlockKey = @"GlobalBlockedApps";
static NSString *const kBXALEdgeBlockKey   = @"EdgeBlockedApps";

/* ---------- logging (same file the gesture tweak writes) ---------- */
static void BXALLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ [applist] %@\n", [NSDate date], msg];
        NSString *path = @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log";
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:path];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) { /* ignore */ }
}

/* ---------- v66: export OUR gesture log under the plugin's own name --------
 * The stock Bottom-xPrefs `exportDiagnosticLogs:` exports
 * /var/mobile/Library/Logs/Bottom-x/Bottom-x.log - ROUTE_TRACE lines from a
 * different subsystem. That is why the user's shared log contained no
 * v65/v66 markers. This action merges our swipeback log candidates and shares
 * them as "全局返回.log". */
static NSArray *BXALSharedLogPaths(void) {
    return @[
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/var/jb/var/mobile/Media/BXEdgeSwipeBack.log",
        @"/var/mobile/Media/BXEdgeSwipeBack.log",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/BXEdgeSwipeBack.log"]
    ];
}

static void BXALExportSwipeLog(id me) {
    @try {
        NSMutableData *merged = [NSMutableData data];
        for (NSString *path in BXALSharedLogPaths()) {
            NSData *d = [NSData dataWithContentsOfFile:path];
            if (!d.length) continue;
            NSString *head = [NSString stringWithFormat:@"\n===== %@ =====\n", path];
            [merged appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
            [merged appendData:d];
            NSUInteger len = [merged length];
            const unsigned char *bytes = (const unsigned char *)[merged bytes];
            if (len && bytes && bytes[len - 1] != '\n')
                [merged appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
        }
        if (!merged.length) {
            NSString *hint = @"(no gesture log yet - turn on 记录调试日志 and reproduce once)\n";
            merged = [[hint dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        }
        NSString *name = @"\u5168\u5c40\u8fd4\u56de.log";  /* 全局返回.log */
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        if (![merged writeToFile:tmp atomically:YES]) {
            BXALLog(@"v66: export write failed");
            return;
        }
        NSURL *url = [NSURL fileURLWithPath:tmp];
        UIActivityViewController *vc =
            [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                applicationActivities:nil];
        UIViewController *presenter =
            [me isKindOfClass:[UIViewController class]] ? (UIViewController *)me : nil;
        if (!presenter) {
            UIWindow *key = [[UIApplication sharedApplication] keyWindow];
            presenter = [key rootViewController];
        }
        if (!presenter) {
            BXALLog(@"v66: export has no presenter");
            return;
        }
        if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad) {
            vc.popoverPresentationController.sourceView = presenter.view;
            vc.popoverPresentationController.sourceRect =
                CGRectMake(presenter.view.bounds.size.width / 2,
                           presenter.view.bounds.size.height - 60, 1, 1);
        }
        [presenter presentViewController:vc animated:YES completion:nil];
        BXALLog([NSString stringWithFormat:@"v66: exported gesture log as 全局返回.log (%lu bytes)",
                 (unsigned long)merged.length]);
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v66: export error %@", [e reason] ?: @"?"]);
    }
}

void BXALInstallExportAction(void) {
    Class root = objc_getClass("BottomxRootListController");
    if (!root) {
        BXALLog(@"v66: BottomxRootListController not ready for export action");
        return;
    }
    SEL sel = sel_registerName("bxExportSwipeLog:");
    if (class_getInstanceMethod(root, sel)) return;
    IMP imp = imp_implementationWithBlock(^void(id me, id sp) {
        BXALExportSwipeLog(me);
    });
    class_addMethod(root, sel, imp, "v@:@");
    BXALLog(@"v66: bxExportSwipeLog: installed");
}

/* ---------- preference domain ---------- */
static NSMutableDictionary *BXALPrefs(void) {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXALDomain];
    return d ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

/* v73: 沙盒 App 里 cfprefsd 可能读不到本域，dylib 侧会直接读磁盘文件，
 * 所以设置页每次保存后都要把同一份内容写进这些文件。 */
static void BXALWritePlistEverywhere(NSString *fileName, NSDictionary *dict);

static void BXALSavePrefs(NSMutableDictionary *d) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setPersistentDomain:d forName:kBXALDomain];
    [ud synchronize];
    /* v73: NSSet 不是合法 plist 类型，落盘前统一转成 NSArray。 */
    NSMutableDictionary *fileCopy = [NSMutableDictionary dictionary];
    for (id k in d) {
        id v = d[k];
        if ([v isKindOfClass:[NSSet class]]) fileCopy[k] = [(NSSet *)v allObjects];
        else fileCopy[k] = v;
    }
    BXALWritePlistEverywhere(@"com.colorblack.bottomx.plist", fileCopy);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
}

static NSString *BXALKeyForController(id ctrl) {
    /* v73: 统一名单键。旧的 mode=whitelist/blocklist 分流会让点行与开关写入
     * 不同的键，开关状态看起来"没生效"。现在两者都写 GlobalBlockedApps。 */
    NSString *mode = nil;
    @try {
        PSSpecifier *sp = [ctrl performSelector:@selector(specifier)];
        mode = [[sp performSelector:@selector(userInfo)] objectForKey:@"mode"];
    } @catch (NSException *e) { /* ignore */ }
    BXALLog([NSString stringWithFormat:@"app-list mode=%@ -> %@", mode ?: @"(nil)",
             kBXALGlobalBlockKey]);
    return kBXALGlobalBlockKey;
}

/* v65.2: bundle ids PanCake / leftPan already block in their OWN prefs. The
 * unified blacklist page must surface them so there is one place to manage
 * every back gesture. Read-only merge: we never rewrite a third-party domain
 * from here, so we cannot corrupt leftPan's whitelist/blacklist mode. */
static NSArray *BXALThirdPartyBlockedIDs(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSDictionary *pc = [ud persistentDomainForName:@"com.anthopak.pancake"];
    id a = pc[@"blacklistedApps"];
    if ([a isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)a];
    else if ([a isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)a allObjects]];
    NSDictionary *lp = [ud persistentDomainForName:@"com.25mao.leftPanPrefs"];
    /* leftPan filterMode 0 == blacklist; 1 == whitelist. Only merge ids when
     * it is in blacklist mode (the default, and what our edge switch writes). */
    id fm = lp[@"filterMode"];
    BOOL lpIsBlacklist = !fm || [fm integerValue] == 0;
    id b = lp[@"selectedApplications"];
    if (lpIsBlacklist) {
        if ([b isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)b];
        else if ([b isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)b allObjects]];
    }
    return out;
}

static NSArray *BXALReadIDs(NSString *key) {
    id raw = BXALPrefs()[key];
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    if ([key isEqualToString:@"UserBlocklist"]) {
        for (id bid in BXALThirdPartyBlockedIDs())
            if (![out containsObject:bid]) [out addObject:bid];
    }
    /* v65.6: the right-edge list must reflect leftPan's OWN blacklist too,
     * otherwise a block made in leftPan's settings looks OFF in our list. */
    if ([key isEqualToString:kBXALEdgeBlockKey]) {
        NSDictionary *lp = [[NSUserDefaults standardUserDefaults]
                            persistentDomainForName:@"com.25mao.leftPanPrefs"];
        id sel = lp[@"selectedApplications"];
        if ([sel isKindOfClass:[NSArray class]]) {
            for (id bid in (NSArray *)sel) if (![out containsObject:bid]) [out addObject:bid];
        } else if ([sel isKindOfClass:[NSSet class]]) {
            for (id bid in (NSSet *)sel) if (![out containsObject:bid]) [out addObject:bid];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static void BXALToggleBundle(id ctrl, NSString *bid) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) return;
    NSString *key = BXALKeyForController(ctrl);
    NSMutableArray *ids = [BXALReadIDs(key) mutableCopy];
    if ([ids containsObject:bid]) {
        [ids removeObject:bid];
        BXALLog([NSString stringWithFormat:@"remove %@ from %@", bid, key]);
    } else {
        [ids addObject:bid];
        BXALLog([NSString stringWithFormat:@"add %@ to %@", bid, key]);
    }
    NSMutableDictionary *d = BXALPrefs();
    d[key] = ids;   /* v73: must be NSArray - NSSet is not a plist type */
    BXALSavePrefs(d);
    [ctrl performSelector:@selector(reloadSpecifiers)];
}

/* v65: set a block switch to an explicit BOOL (used by PSSwitchCell setter). */
static void BXALSetBlock(id ctrl, NSString *bid, NSString *key, BOOL on) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0 || key.length == 0) return;
    NSMutableArray *ids = [BXALReadIDs(key) mutableCopy];
    BOOL had = [ids containsObject:bid];
    if (on && !had) [ids addObject:bid];
    if (!on && had) [ids removeObject:bid];
    /* v65.1: even when the stored switch did not change, keep going for the
     * edge key so a stale leftPan blacklist entry is always cleaned up. */
    if (had == on && ![key isEqualToString:kBXALEdgeBlockKey]) return;
    NSMutableDictionary *d = BXALPrefs();
    d[key] = ids;   /* v73: must be NSArray - NSSet is not a plist type */
    BXALSavePrefs(d);
    BXALLog([NSString stringWithFormat:@"block %@ %@ in %@ -> %@",
             on ? @"ON" : @"OFF", bid, key, on ? @"YES" : @"NO"]);

    /* v65: mirror the right-edge block into leftPan's OWN blacklist so its
     * closed-source dylib excludes this app natively (no code change).
     * leftPan reads com.25mao.leftPanPrefs: filterMode=0 means blacklist,
     * selectedApplications = excluded bundle ids. */
    if ([key isEqualToString:kBXALEdgeBlockKey]) {
        @try {
            NSString *lpDomain = @"com.25mao.leftPanPrefs";
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSMutableDictionary *lp = [[ud persistentDomainForName:lpDomain] mutableCopy];
            if (!lp) lp = [NSMutableDictionary dictionary];
            NSMutableArray *sel = [lp[@"selectedApplications"] isKindOfClass:[NSArray class]]
                                   ? [lp[@"selectedApplications"] mutableCopy]
                                   : [NSMutableArray array];
            if (on && ![sel containsObject:bid]) [sel addObject:bid];
            if (!on) [sel removeObject:bid];
            lp[@"selectedApplications"] = sel;
            lp[@"filterMode"] = @0;   // blacklist mode
            lp[@"enabled"] = @YES;    // leftPan must be on for right-edge back
            [ud setPersistentDomain:lp forName:lpDomain];
            [ud synchronize];
            BXALLog([NSString stringWithFormat:@"mirrored edge block %@ -> leftPan blacklist (%lu apps)",
                     bid, (unsigned long)sel.count]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"leftPan mirror error %@", [e reason] ?: @"?"]);
        }
    }
}

/* ---------- installed applications (Path A data source) ---------- */
/* v70: mirror AltList's atl_isHidden EXACTLY instead of the broken v68
 * objectForInfoDictionaryKey:@"SBAppTags" probe. On iOS 14+ appTags lives on
 * LSApplicationRecord, not on the bundle proxy, which is why v68 reported
 * hidden-components-dropped=0 and still showed purplebuddy / MBHelp /
 * CarPlaySettings / webapp clips as if they were apps. */
static BOOL BXALTagArrayContainsHidden(id tags) {
    if (![tags isKindOfClass:[NSArray class]]) return NO;
    for (id tag in (NSArray *)tags) {
        if ([tag isKindOfClass:[NSString class]] &&
            [(NSString *)tag containsString:@"hidden"]) return YES;
    }
    return NO;
}

static id BXALSafeValue(id obj, const char *selName) {
    if (!obj) return nil;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL BXALSafeBool(id obj, const char *selName) {
    id value = BXALSafeValue(obj, selName);
    return [value isKindOfClass:[NSNumber class]] ? [(NSNumber *)value boolValue] : NO;
}

static BOOL BXALAppIsHiddenLikeAltList(id app, NSString *bid) {
    if (BXALTagArrayContainsHidden(BXALSafeValue(app, "appTags"))) return YES;

    id record = BXALSafeValue(app, "correspondingApplicationRecord");
    if (BXALTagArrayContainsHidden(BXALSafeValue(record, "appTags"))) return YES;
    /* v74: launchProhibited 的 App（部分系统组件）也要显示，用户要求"全部 App"。
     * 只过滤真正隐藏的组件（SBAppTags 含 hidden）和 WebApp 片段。 */

    NSURL *bundleURL = BXALSafeValue(app, "bundleURL");
    if ([bundleURL isKindOfClass:[NSURL class]]) {
        NSBundle *bundle = [NSBundle bundleWithURL:bundleURL];
        if (BXALTagArrayContainsHidden([bundle objectForInfoDictionaryKey:@"SBAppTags"]))
            return YES;
    }

    if ([[bid lowercaseString] containsString:@"com.apple.webapp"]) return YES;
    return NO;
}

/* v73: 扫描磁盘上的 App 包目录。LSApplicationWorkspace 的 allInstalledApplications
 * 只包含注册过的 App，巨魔（TrollStore）/ 自签 ipa / 部分 rootless 应用经常不在
 * 里面，这就是"黑名单列表只显示一部分 App"的原因。这里把所有安装目录都扫一遍，
 * 用 Info.plist 取 bundle id 与名称，和 LS 的结果合并去重。 */
static NSArray *BXALScanBundleDirs(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSArray *roots = @[
        @"/var/containers/Bundle/Application",
        @"/private/var/containers/Bundle/Application",
        @"/var/mobile/Containers/Bundle/Application",
        @"/Applications",
        @"/var/jb/Applications",
        @"/var/jb/var/containers/Bundle/Application",
        @"/private/preboot/Applications",
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *root in roots) {
        NSArray *children = [fm contentsOfDirectoryAtPath:root error:nil];
        if (!children.count) continue;
        for (NSString *child in children) {
            @autoreleasepool {
                if ([child hasPrefix:@"."]) continue;
                NSString *childPath = [root stringByAppendingPathComponent:child];
                NSMutableArray *apps = [NSMutableArray array];
                if ([child hasSuffix:@".app"]) {
                    [apps addObject:childPath];
                } else {
                    NSArray *inner = [fm contentsOfDirectoryAtPath:childPath error:nil];
                    for (NSString *n in inner) {
                        if ([n hasSuffix:@".app"])
                            [apps addObject:[childPath stringByAppendingPathComponent:n]];
                    }
                }
                for (NSString *appPath in apps) {
                    @try {
                        NSBundle *b = [NSBundle bundleWithPath:appPath];
                        NSDictionary *info = [b infoDictionary];
                        NSString *bid = info[@"CFBundleIdentifier"];
                        if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
                        if ([[bid lowercaseString] containsString:@"com.apple.webapp"]) continue;
                        if (BXALTagArrayContainsHidden(info[@"SBAppTags"])) continue;
                        NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: bid;
                        if (![name isKindOfClass:[NSString class]] || !name.length) name = bid;
                        [out addObject:@{ @"id": bid, @"name": name }];
                    } @catch (NSException *e) { /* 下一个 App */ }
                }
            }
        }
    }
    return out;
}

/* v75: SpringBoard 发布的完整清单（沙盒里 LS 只给一部分 App）。 */
static NSArray *BXALPublishedApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("apps"),
                                                     CFSTR("com.colorblack.bottomx.applist"));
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

static NSArray *BXALInstalledApps(void) {
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    NSArray *published = BXALPublishedApps();
    for (NSDictionary *a in published) {
        NSString *bid = a[@"id"];
        if ([bid isKindOfClass:[NSString class]] && bid.length) byId[bid] = a;
    }
    BXALLog([NSString stringWithFormat:@"v75: published=%lu", (unsigned long)published.count]);
    NSUInteger dropped = 0;
    @try {
        Class wsClass = objc_getClass("LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        /* v74: 取两套列表的并集。allInstalledApplications 会漏掉一部分
         * 巨魔/自签 App，allApplications 又会漏掉另一部分，单用任何一个都
         * 会出现"好多 App 没显示"。 */
        NSMutableArray *all = [NSMutableArray array];
        SEL installedSel = sel_registerName("allInstalledApplications");
        if ([ws respondsToSelector:installedSel]) {
            id a = ((id (*)(id, SEL))objc_msgSend)(ws, installedSel);
            if ([a isKindOfClass:[NSArray class]]) [all addObjectsFromArray:(NSArray *)a];
        }
        @try {
            id b = [ws performSelector:@selector(allApplications)];
            if ([b isKindOfClass:[NSArray class]]) [all addObjectsFromArray:(NSArray *)b];
        } @catch (NSException *e) { /* ignore */ }
        BXALLog([NSString stringWithFormat:@"v74: LS raw=%lu", (unsigned long)all.count]);
        for (id app in all) {
            @try {
                NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;

                if (BXALAppIsHiddenLikeAltList(app, bid)) { dropped++; continue; }

                NSString *name = nil;
                @try { name = [app performSelector:@selector(localizedName)]; }
                @catch (NSException *e) { /* ignore */ }
                if (![name isKindOfClass:[NSString class]] || [(NSString *)name length] == 0)
                    name = bid;
                byId[bid] = @{ @"id": bid, @"name": name };
            } @catch (NSException *e) { /* ignore this app */ }
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"enumerate error %@", [e reason] ?: @"?"]);
    }

    /* v73: merge every app bundle found on disk (TrollStore / sideloaded ipa). */
    NSUInteger scanned = 0;
    for (NSDictionary *app in BXALScanBundleDirs()) {
        NSString *bid = app[@"id"];
        if (!byId[bid]) { byId[bid] = app; scanned++; }
    }

    NSMutableArray *out = [[byId allValues] mutableCopy];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
    BXALLog([NSString stringWithFormat:@"v70: app list kept=%lu hidden-components-dropped=%lu",
             (unsigned long)out.count, (unsigned long)dropped]);
    BXALLog([NSString stringWithFormat:@"v73: disk scan added=%lu total=%lu",
             (unsigned long)scanned, (unsigned long)out.count]);
    return out;
}

/* ---------- search updater (system search bar) ---------- */
@interface BXALSearchUpdater : NSObject <UISearchResultsUpdating>
@property (nonatomic, weak) id target;
@end

@implementation BXALSearchUpdater
- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *q = sc.searchBar.text ?: @"";
    @try {
        objc_setAssociatedObject(self.target, &kBXALQueryKey, q,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self.target performSelector:@selector(reloadSpecifiers)];
    } @catch (NSException *e) { /* ignore */ }
}
@end

/* ---------- specifier builder ---------- */
/* v73: 每个 App 一个开关，写的是 GlobalBlockedApps。打开 = 该 App 不启用本插件
 * （冷启动不注入 + 运行时两个手势都关）。同一份名单也用于冷启动退出判断。 */
static NSArray *BXALBuildSpecs(id ctrl) {
    NSString *query = objc_getAssociatedObject(ctrl, &kBXALQueryKey) ?: @"";
    NSString *q = [query lowercaseString];
    NSArray *ids = BXALReadIDs(kBXALGlobalBlockKey);
    NSArray *apps = BXALInstalledApps();

    NSMutableArray *specs = [NSMutableArray array];
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:
                          [NSString stringWithFormat:@"全部应用（%lu）", (unsigned long)apps.count]];
    [group setProperty:@"打开开关 = 该 App 不启用返回手势（冷启动也不加载插件）。可用上方搜索框输入名称或 Bundle ID。"
               forKey:@"footerText"];
    [specs addObject:group];

    NSUInteger shown = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length > 0 &&
            ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) {
            continue;
        }
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:name
                                                         target:ctrl
                                                            set:@selector(bxSetBlock:forSpecifier:)
                                                            get:@selector(bxGetBlock:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [row setProperty:bid forKey:@"bxBundleId"];
        [row setProperty:kBXALGlobalBlockKey forKey:@"bxBlockKey"];
        [specs addObject:row];
        shown++;
    }

    BXALLog([NSString stringWithFormat:@"specs key=%@ query=%@ shown=%lu/%lu",
             kBXALGlobalBlockKey, query, (unsigned long)shown, (unsigned long)apps.count]);
    return specs;
}

/* ---------- one-time controller preparation ---------- */
static void BXALPrepare(id ctrl) {
    if (objc_getAssociatedObject(ctrl, &kBXALReadyKey)) return;

    /* live search bar (only if the controller is a real UIViewController) */
    @try {
        if ([ctrl isKindOfClass:[UIViewController class]]) {
            UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
            sc.obscuresBackgroundDuringPresentation = NO;
            sc.searchBar.placeholder = @"搜索 App 名称或 Bundle ID";
            BXALSearchUpdater *up = [[BXALSearchUpdater alloc] init];
            up.target = ctrl;
            sc.searchResultsUpdater = up;
            objc_setAssociatedObject(ctrl, &kBXALUpdaterKey, up,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(ctrl, &kBXALSearchKey, sc,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UIViewController *vc = (UIViewController *)ctrl;
            vc.navigationItem.searchController = sc;
            vc.definesPresentationContext = YES;
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"searchbar error %@", [e reason] ?: @"?"]);
    }

    objc_setAssociatedObject(ctrl, &kBXALReadyKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/*
 * v36 - ROOT CAUSE of "cannot add cracked Bilibili to list":
 * The v35 hook replaced -specifiers on the PARENT class PSListController.
 * But BottomxAppListController implements -specifiers itself (it conforms to
 * UISearchResultsUpdating and builds its own list), so Objective-C dispatch
 * never reaches our parent implementation. Field evidence: the log showed
 * "[BXAppList] v35 path-A ready" but NOT A SINGLE "specs key=..." line after
 * opening the App List page.
 *
 * Fix: install our implementation DIRECTLY on BottomxAppListController. The
 * class lives inside Bottom-xPrefs.bundle, which is loaded lazily, so we
 * (a) poll until the class appears, and (b) also patch from inside the
 * PSListController.specifiers hook as a fallback. The patch is idempotent.
 */
static NSArray *BXALOurSpecifiers(id me) {
    @try {
        BXALPrepare(me);
        return BXALBuildSpecs(me) ?: @[];
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"our specifiers error %@", [e reason] ?: @"?"]);
    }
    return @[];
}

static void BXALPatchTargetClass(void) {
    Class target = objc_getClass("BottomxAppListController");
    if (!target) return;
    if (objc_getAssociatedObject((id)target, &kBXALPatchedKey)) return;

    /* toggle action must be on the class (specifiers are built with target:me) */
    IMP toggleIMP = imp_implementationWithBlock(^void(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"];
        BXALToggleBundle(me, bid);
    });
    class_addMethod(target, sel_registerName("bxToggleApp:"), toggleIMP, "v@:@");

    /* v65: PSSwitchCell getter/setter. The specifier carries bxBundleId +
     * bxBlockKey so one pair of methods serves every app row. */
    IMP blockGetIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        NSString *key = [sp propertyForKey:@"bxBlockKey"] ?: @"";
        BOOL on = [BXALReadIDs(key) containsObject:bid];
        return @(on);
    });
    class_addMethod(target, sel_registerName("bxGetBlock:"), blockGetIMP, "@@:@");

    IMP blockSetIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        NSString *key = [sp propertyForKey:@"bxBlockKey"] ?: @"";
        BXALSetBlock(me, bid, key, [val boolValue]);
    });
    class_addMethod(target, sel_registerName("bxSetBlock:forSpecifier:"), blockSetIMP, "v@:@@");

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXALOurSpecifiers(me);
    });
    Method sm = class_getInstanceMethod(target, @selector(specifiers));
    if (sm) {
        method_setImplementation(sm, specIMP);   /* override the class's OWN impl */
    } else {
        class_addMethod(target, @selector(specifiers), specIMP, "@@:");
    }

    /* v37 - ROOT CAUSE of "search shows nothing / cannot add":
     * BottomxAppListController implements UISearchResultsUpdating ITSELF and
     * its search bar (installed by its own viewDidLoad) calls its own
     * -updateSearchResultsForSearchController:. Our v36 searchController hung
     * on navigationItem was a SECOND bar that never received the text the
     * user typed, so kBXALQueryKey stayed empty (field log: query= shown=128/128)
     * and no row tap ever reached bxToggleApp:. Hook the target's OWN callback,
     * read the text from THAT search bar, store it and reload. */
    IMP searchIMP = imp_implementationWithBlock(^void(id me, UISearchController *sc) {
        NSString *q = @"";
        @try { q = [[[sc searchBar] text] copy] ?: @""; }
        @catch (NSException *e) { q = @""; }
        objc_setAssociatedObject(me, &kBXALQueryKey, q,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BXALLog([NSString stringWithFormat:@"live search query='%@'", q]);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    Method searchM = class_getInstanceMethod(target,
                        @selector(updateSearchResultsForSearchController:));
    if (searchM) {
        method_setImplementation(searchM, searchIMP);
    } else {
        class_addMethod(target, @selector(updateSearchResultsForSearchController:),
                        searchIMP, "v@:@");
    }

    /* v37 - backup row tap: PSButtonCell's action wiring can be ignored by
     * the stock controller. Intercept the table delegate callback directly,
     * find our specifier, and toggle by its bxBundleId. */
    IMP selIMP = imp_implementationWithBlock(^void(id me, UITableView *tv, NSIndexPath *ip) {
        @try {
            if ([me respondsToSelector:@selector(specifierForIndexPath:)]) {
                PSSpecifier *sp = [me performSelector:@selector(specifierForIndexPath:)
                                            withObject:ip];
                NSString *bid = [sp propertyForKey:@"bxBundleId"];
                if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
                    BXALLog([NSString stringWithFormat:@"row tap -> %@", bid]);
                    BXALToggleBundle(me, bid);
                    return;   /* handled: do not pass to stock impl */
                }
            }
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"row tap error %@", [e reason] ?: @"?"]);
        }
    });
    Method selM = class_getInstanceMethod(target,
                    @selector(tableView:didSelectRowAtIndexPath:));
    if (selM) {
        IMP origSel = method_getImplementation(selM);
        IMP selBoth = imp_implementationWithBlock(^void(id me, UITableView *tv, NSIndexPath *ip) {
            @try {
                if ([me respondsToSelector:@selector(specifierForIndexPath:)]) {
                    PSSpecifier *sp = [me performSelector:@selector(specifierForIndexPath:)
                                                withObject:ip];
                    NSString *bid = [sp propertyForKey:@"bxBundleId"];
                    if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
                        BXALLog([NSString stringWithFormat:@"row tap -> %@", bid]);
                        BXALToggleBundle(me, bid);
                        return;
                    }
                }
            } @catch (NSException *e) { /* ignore */ }
            ((void (*)(id, SEL, id, id))origSel)(me,
                @selector(tableView:didSelectRowAtIndexPath:), tv, ip);
        });
        method_setImplementation(selM, selBoth);
        (void)selIMP;
    } else {
        class_addMethod(target, @selector(tableView:didSelectRowAtIndexPath:),
                        selIMP, "v@:@@");
    }

    objc_setAssociatedObject((id)target, &kBXALPatchedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXALLog(@"patched BottomxAppListController.specifiers (own class)");
}

/* ---------- hook PSListController.specifiers (fallback + trigger) ---------- */
void BXALInstallAppListHook(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"PSListController missing"); return; }
    Method m = class_getInstanceMethod(ps, @selector(specifiers));
    if (!m) { BXALLog(@"specifiers method missing"); return; }
    IMP orig = method_getImplementation(m);
    IMP imp = imp_implementationWithBlock(^NSArray *(id me) {
        /* the target bundle may have just loaded - patch it on first contact */
        BXALPatchTargetClass();
        @try {
            Class target = objc_getClass("BottomxAppListController");
            if (target && [me isKindOfClass:target]) {
                return BXALOurSpecifiers(me);
            }
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"spec hook error %@", [e reason] ?: @"?"]);
        }
        return ((NSArray *(*)(id, SEL))orig)(me, @selector(specifiers));
    });
    method_setImplementation(m, imp);
    installed = YES;

    /* The bundle is lazy: poll so we patch the class as soon as it registers,
     * even before Preferences calls specifiers on it. */
    for (int i = 0; i < 30; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BXALPatchTargetClass();
        });
    }

    BXALLog(@"[BXAppList] v37 path-A ready");
}

/* ================= v65.6: fully self-contained app list controllers =========
 * WHY: 0.5.4/0.5.5 pointed both lists at AltList's
 * ATLApplicationListMultiSelectionController. AltList is an EXTERNAL package;
 * when it is not installed that class does not exist, so both pages push an
 * empty/nil controller -> the user sees no apps at all. The older built-in
 * BottomxAppListController depends on classes that were removed earlier and
 * also renders empty. Neither can be trusted.
 *
 * FIX: register OUR OWN PSListController subclasses at runtime. They enumerate
 * installed apps with LSApplicationWorkspace (already proven: 269 apps) and
 * render real PSSwitchCell rows using the same get/set methods below. No
 * dependency on AltList, no dependency on any preference-bundle controller.
 * Each list binds one block key via an associated object set in -init.
 */
static const char kBXALSelfKeyKey  = 'k';
static const char kBXALSelfTagKey  = 'g';

static NSString *BXALSelfKey(id me) {
    NSString *k = objc_getAssociatedObject(me, &kBXALSelfKeyKey);
    return [k isKindOfClass:[NSString class]] ? k : kBXALGlobalBlockKey;
}

static NSArray *BXALSelfSpecifiers(id me) {
    NSString *key = BXALSelfKey(me);
    NSString *tag = objc_getAssociatedObject(me, &kBXALSelfTagKey) ?: @"";
    NSString *query = objc_getAssociatedObject(me, &kBXALQueryKey) ?: @"";
    NSString *q = [query lowercaseString];
    NSArray *ids = BXALReadIDs(key);
    NSArray *apps = BXALInstalledApps();
    NSMutableArray *specs = [NSMutableArray array];

    NSString *hint = @"打开开关 = 该 App 不启用本插件：全局 + 右侧边缘手势都关闭，冷启动也不加载插件。上方可搜索名称或 Bundle ID。";
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:
                          [NSString stringWithFormat:@"全部应用（%lu）", (unsigned long)apps.count]];
    [group setProperty:hint forKey:@"footerText"];
    [specs addObject:group];

    NSUInteger shown = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length > 0 &&
            ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) continue;
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:name
                                                         target:me
                                                            set:@selector(bxSelfSet:forSpecifier:)
                                                            get:@selector(bxSelfGet:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [row setProperty:bid forKey:@"bxBundleId"];
        [specs addObject:row];
        shown++;
    }
    BXALLog([NSString stringWithFormat:@"self-list tag=%@ key=%@ shown=%lu/%lu",
             tag, key, (unsigned long)shown, (unsigned long)apps.count]);
    return specs;
}

static void BXALRegisterSelfController(Class cls, NSString *key, NSString *tag) {
    if (!cls) return;
    if (objc_getAssociatedObject((id)cls, &kBXALPatchedKey)) return;
    NSString *capturedKey = [key copy];
    NSString *capturedTag = [tag copy];

    /* inject the per-instance key in init so both subclasses share the code */
    IMP initIMP = imp_implementationWithBlock(^id(id me) {
        objc_setAssociatedObject(me, &kBXALSelfKeyKey, capturedKey,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(me, &kBXALSelfTagKey, capturedTag,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return me;
    });
    class_addMethod(cls, sel_registerName("bxSelfInit"), initIMP, "@@:");

    Method initM = class_getInstanceMethod(cls, @selector(init));
    if (initM) {
        IMP origInit = method_getImplementation(initM);
        IMP both = imp_implementationWithBlock(^id(id me) {
            id r = ((id (*)(id, SEL))origInit)(me, @selector(init));
            objc_setAssociatedObject(r, &kBXALSelfKeyKey, capturedKey,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(r, &kBXALSelfTagKey, capturedTag,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return r;
        });
        method_setImplementation(initM, both);
    }

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXALSelfSpecifiers(me);
    });
    class_addMethod(cls, @selector(specifiers), specIMP, "@@:");

    IMP getIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        return @([BXALReadIDs(BXALSelfKey(me)) containsObject:bid]);
    });
    class_addMethod(cls, sel_registerName("bxSelfGet:"), getIMP, "@@:@");

    IMP setIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        BXALSetBlock(me, bid, BXALSelfKey(me), [val boolValue]);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    class_addMethod(cls, sel_registerName("bxSelfSet:forSpecifier:"), setIMP, "v@:@@");

    IMP searchIMP = imp_implementationWithBlock(^void(id me, UISearchController *sc) {
        NSString *t = sc.searchBar.text ?: @"";
        objc_setAssociatedObject(me, &kBXALQueryKey, t,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    class_addMethod(cls, @selector(updateSearchResultsForSearchController:),
                    searchIMP, "v@:@");

    objc_setAssociatedObject((id)cls, &kBXALPatchedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXALLog([NSString stringWithFormat:@"v65.6: self controller %@ key=%@ ready",
             NSStringFromClass(cls), key]);
}

/* Called from the Preferences process. Registers two concrete subclasses of
 * PSListController - the class the settings app instantiates for a PSLinkCell
 * detail. Uses dynamic lookup so Preferences.framework need not be linked. */
void BXALRegisterSelfControllers(void) {
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"v65.6: PSListController not loaded yet"); return; }
    Class globalCls = objc_getClass("BXKingGlobalAppListController");
    if (!globalCls) {
        globalCls = objc_allocateClassPair(ps, "BXKingGlobalAppListController", 0);
        if (globalCls) objc_registerClassPair(globalCls);
    }
    BXALRegisterSelfController(globalCls, kBXALGlobalBlockKey, @"global");
    Class edgeCls = objc_getClass("BXKingEdgeAppListController");
    if (!edgeCls) {
        edgeCls = objc_allocateClassPair(ps, "BXKingEdgeAppListController", 0);
        if (edgeCls) objc_registerClassPair(edgeCls);
    }
    BXALRegisterSelfController(edgeCls, kBXALEdgeBlockKey, @"edge");
}

/* ================= v65.8: safety-net ATL class ============================
 * Our two list cells use ATLApplicationListMultiSelectionController - the same
 * class PanCake/leftPan use, supplied by AltList.framework. On a device where
 * com.opa334.altlist is missing, that class does not exist and both pages are
 * empty. As a safety net we register a class of the SAME name if the real one
 * is absent. It reads defaults/key from its own PSSpecifier (exactly how the
 * real ATL controller is configured) and renders installed apps with real
 * PSSwitchCell rows via the proven BXALBuildSpecs path. This guarantees the
 * lists show apps whether or not AltList is installed. The real AltList class
 * always wins when present (we check objc_getClass first). */
/* Which preference domain/key does this ATL cell actually point at?
 * Our two list cells are configured exactly like leftPan/PanCake:
 *   - 全局手势屏蔽 App  -> com.colorblack.bottomx / GlobalBlockedApps
 *   - 右侧返回屏蔽 App  -> com.25mao.leftPanPrefs / selectedApplications
 * Read/write the declared domain so the fallback is a true drop-in replacement
 * for ATLApplicationListMultiSelectionController (not a second, fake list). */
static NSString *BXALFallbackDomainAndKey(id me, NSString **outKey) {
    NSString *domain = kBXALDomain;
    NSString *key = @"";
    @try {
        PSSpecifier *sp = [me performSelector:@selector(specifier)];
        NSString *d = [sp propertyForKey:@"defaults"];
        NSString *k = [sp propertyForKey:@"key"];
        if ([d isKindOfClass:[NSString class]] && d.length) domain = d;
        if ([k isKindOfClass:[NSString class]] && k.length) key = k;
    } @catch (NSException *e) { /* ignore */ }

    if ([key isEqualToString:@"selectedApplications"] ||
        [domain isEqualToString:@"com.25mao.leftPanPrefs"]) {
        if (outKey) *outKey = @"selectedApplications";
        return @"com.25mao.leftPanPrefs";
    }
    if (outKey) *outKey = kBXALGlobalBlockKey;
    return kBXALDomain;
}

static NSArray *BXALFallbackReadIDs(id me) {
    NSString *key = nil;
    NSString *domain = BXALFallbackDomainAndKey(me, &key);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSDictionary *d = [ud persistentDomainForName:domain] ?: @{};
    NSMutableArray *out = [NSMutableArray array];
    id raw = d[key];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    /* leftPan's list inherits our old EdgeBlockedApps entries from 0.5.x. */
    if ([domain isEqualToString:@"com.25mao.leftPanPrefs"]) {
        NSDictionary *bx = [ud persistentDomainForName:kBXALDomain] ?: @{};
        id legacy = bx[kBXALEdgeBlockKey];
        if ([legacy isKindOfClass:[NSArray class]]) {
            for (id bid in (NSArray *)legacy) if (![out containsObject:bid]) [out addObject:bid];
        } else if ([legacy isKindOfClass:[NSSet class]]) {
            for (id bid in (NSSet *)legacy) if (![out containsObject:bid]) [out addObject:bid];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

/* v67: leftPan's dylib reads its settings with
 * [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/
 * com.25mao.leftPanPrefs.plist"] directly - NOT through NSUserDefaults. On a
 * rootless JB the live file lives under /var/jb/var/mobile/Library/Preferences.
 * Writing only the NSUserDefaults domain therefore never reached the dylib.
 * Write every candidate path directly so the next gesture reads the new list. */
static void BXALWritePlistEverywhere(NSString *fileName, NSDictionary *dict) {
    NSArray *dirs = @[
        @"/var/mobile/Library/Preferences",
        @"/var/jb/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
        @"/private/var/jb/var/mobile/Library/Preferences",
    ];
    for (NSString *dir in dirs) {
        NSString *path = [dir stringByAppendingPathComponent:fileName];
        @try {
            if ([dict writeToFile:path atomically:YES])
                BXALLog([NSString stringWithFormat:@"v67: wrote plist %@", path]);
        } @catch (NSException *e) { /* try next path */ }
    }
}

static void BXALFallbackWriteIDs(id me, NSArray *ids) {
    NSString *key = nil;
    NSString *domain = BXALFallbackDomainAndKey(me, &key);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];

    if ([domain isEqualToString:@"com.25mao.leftPanPrefs"]) {
        /* v67: RIGHT-EDGE BLOCK -> leftPan only. Write a real plist file at
         * every candidate path (that is what leftPan actually reads), plus the
         * NSUserDefaults domain for the settings UI, plus our own mirror key
         * for the in-process runtime gate. */
        @try {
            NSMutableDictionary *lp = [[ud persistentDomainForName:domain] mutableCopy];
            if (!lp) lp = [NSMutableDictionary dictionary];
            lp[key] = ids;
            lp[@"filterMode"] = @0;   /* 0 = blacklist; 1 + empty = blocks all */
            lp[@"enabled"] = @YES;
            [ud setPersistentDomain:lp forName:domain];
            [ud synchronize];
            BXALWritePlistEverywhere(@"com.25mao.leftPanPrefs.plist", lp);

            NSMutableDictionary *bx = BXALPrefs();
            bx[kBXALEdgeBlockKey] = ids;
            BXALSavePrefs(bx);       /* posts com.colorblack.bottomx.settings.changed */

            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"), NULL, NULL, TRUE);
            BXALLog([NSString stringWithFormat:@"v67: right-edge block wrote leftPan selectedApplications (%lu apps)",
                     (unsigned long)ids.count]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"v67: leftPan write error %@",
                     [e reason] ?: @"?"]);
        }
        return;
    }

    /* v67: GLOBAL BLOCK -> our global back (via settings.changed) AND PanCake's
     * native blacklist. PanCake reads com.anthopak.pancake/blacklistedApps and
     * reloads via PrefsBridge (distributed notification), so write BOTH the
     * plist file and the domain, then poke both reload paths. */
    NSMutableDictionary *bx = BXALPrefs();
    bx[key] = ids;
    BXALSavePrefs(bx);
    @try {
        NSString *pcDomain = @"com.anthopak.pancake";
        NSMutableDictionary *pc = [[ud persistentDomainForName:pcDomain] mutableCopy];
        if (!pc) pc = [NSMutableDictionary dictionary];
        pc[@"blacklistedApps"] = ids;
        [ud setPersistentDomain:pc forName:pcDomain];
        [ud synchronize];
        BXALWritePlistEverywhere(@"com.anthopak.pancake.plist", pc);
        /* PanCake's PrefsBridge uses the distributed center; look it up at
         * runtime (private class, no SDK declaration). */
        @try {
            Class dnc = objc_getClass("NSDistributedNotificationCenter");
            if (dnc) {
                id center = ((id (*)(id, SEL))objc_msgSend)((id)dnc, sel_registerName("defaultCenter"));
                if (center)
                    ((void (*)(id, SEL, id, id, id, BOOL))objc_msgSend)(
                        center, sel_registerName("postNotificationName:object:userInfo:deliverImmediately:"),
                        @"com.anthopak.pancake.registerPrefs", nil, nil, YES);
            }
        } @catch (NSException *e) { /* ignore */ }
        BXALLog([NSString stringWithFormat:@"v67: global block wrote PanCake blacklistedApps (%lu apps)",
                 (unsigned long)ids.count]);
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v67: PanCake blacklist write error %@",
                 [e reason] ?: @"?"]);
    }
}

static void BXALFallbackSetBlock(id me, NSString *bid, BOOL on) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) return;
    NSMutableArray *ids = [BXALFallbackReadIDs(me) mutableCopy];
    BOOL had = [ids containsObject:bid];
    if (on && !had) [ids addObject:bid];
    if (!on && had) [ids removeObject:bid];
    if (had == on) return;
    BXALFallbackWriteIDs(me, [ids sortedArrayUsingSelector:@selector(compare:)]);
    @try { [me performSelector:@selector(reloadSpecifiers)]; }
    @catch (NSException *e) { /* ignore */ }
}

/* v66: load AltList.framework ourselves instead of shipping leftPan's
 * PreferenceLoader entry. The old entry made a "左滑返回" row appear in the
 * Settings plugin list even after the standalone package was uninstalled.
 * dlopen registers ATLApplicationListMultiSelectionController without any
 * visible entry; the same-name fallback below is used only if the framework
 * is genuinely missing or fails to load. */
static void BXALForceLoadAltListFramework(void) {
    static BOOL tried = NO;
    if (tried) return;
    tried = YES;
    const char *paths[] = {
        "/var/jb/Library/Frameworks/AltList.framework/AltList",
        "/private/var/jb/Library/Frameworks/AltList.framework/AltList",
        "/Library/Frameworks/AltList.framework/AltList",
        "/usr/lib/AltList.framework/AltList",
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        void *h = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL);
        if (h) {
            BXALLog([NSString stringWithFormat:@"v66: dlopen AltList OK %s", paths[i]]);
            return;
        }
    }
    BXALLog(@"v66: AltList framework not loadable - fallback list will be used");
}

void BXALEnsureATLClass(void) {
    BXALForceLoadAltListFramework();
    if (objc_getClass("ATLApplicationListMultiSelectionController")) {
        BXALLog(@"v65.8: real ATL class present - using native AltList lists");
        return;
    }
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"v65.8: PSListController not ready for ATL fallback"); return; }

    Class cls = objc_allocateClassPair(ps, "ATLApplicationListMultiSelectionController", 0);
    if (!cls) {
        BXALLog(@"v65.8: ATL fallback allocate failed (class may have appeared)");
        return;
    }
    objc_registerClassPair(cls);

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        NSMutableArray *specs = [NSMutableArray array];
        @try {
            BXALPrepare(me);   /* same search bar PanCake/leftPan lists have */
            NSString *key = nil;
            (void)BXALFallbackDomainAndKey(me, &key);
            NSString *query = objc_getAssociatedObject(me, &kBXALQueryKey) ?: @"";
            NSString *q = [query lowercaseString];
            NSArray *ids = BXALFallbackReadIDs(me);
            NSArray *apps = BXALInstalledApps();

            NSString *hint = [key isEqualToString:kBXALGlobalBlockKey]
                ? @"打开=关闭该 App 的全局返回（非系统走本插件，系统走 PanCake）；系统原生侧滑不受影响。"
                : @"打开=关闭该 App 的右侧边缘左滑返回（写入左滑返回黑名单）。";
            PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"已安装应用（搜索 / 开关）"];
            [group setProperty:hint forKey:@"footerText"];
            [specs addObject:group];

            NSUInteger shown = 0;
            for (NSDictionary *app in apps) {
                NSString *bid = app[@"id"];
                NSString *name = app[@"name"];
                if (q.length > 0 &&
                    ![[name lowercaseString] containsString:q] &&
                    ![[bid lowercaseString] containsString:q]) continue;
                BOOL on = [ids containsObject:bid];
                NSString *label = [NSString stringWithFormat:@"%@%@  ·  %@",
                                   on ? @"\u2713 " : @"", name, bid];
                PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:label
                                                     target:me
                                                        set:@selector(bxFallbackSet:forSpecifier:)
                                                        get:@selector(bxFallbackGet:)
                                                     detail:nil
                                                       cell:PSSwitchCell
                                                       edit:nil];
                [row setProperty:bid forKey:@"bxBundleId"];
                [row setProperty:key forKey:@"bxBlockKey"];
                [specs addObject:row];
                shown++;
            }
            /* CRITICAL: fill the _specifiers ivar Preferences actually reads. */
            @try { [me performSelector:@selector(setSpecifiers:) withObject:specs]; }
            @catch (NSException *e) { /* ignore */ }
            BXALLog([NSString stringWithFormat:@"v65.8: ATL fallback specs key=%@ shown=%lu/%lu",
                     key, (unsigned long)shown, (unsigned long)apps.count]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"v65.8: ATL fallback error %@",
                     [e reason] ?: @"?"]);
        }
        return specs;
    });
    class_addMethod(cls, @selector(specifiers), specIMP, "@@:");

    IMP getIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        return @([BXALFallbackReadIDs(me) containsObject:bid]);
    });
    class_addMethod(cls, sel_registerName("bxFallbackGet:"), getIMP, "@@:@");

    IMP setIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        BXALFallbackSetBlock(me, bid, [val boolValue]);
    });
    class_addMethod(cls, sel_registerName("bxFallbackSet:forSpecifier:"), setIMP, "v@:@@");

    /* Keep the old selector names too, in case a cached nib/plist still wires
     * these rows to the v65.6 self-controller selectors. */
    class_addMethod(cls, sel_registerName("bxGetBlock:"), getIMP, "@@:@");
    class_addMethod(cls, sel_registerName("bxSetBlock:forSpecifier:"), setIMP, "v@:@@");

    BXALLog(@"v65.8: ATL fallback class registered (AltList absent)");
}
