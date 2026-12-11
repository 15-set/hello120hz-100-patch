/*
 BXEdgeSwipeBack v3.0.0

 Two plain UIPanGestureRecognizers installed on every UIWindow:
   - right-edge mode: start inside the right edge band, swipe right -> left
   - global mode: start anywhere, swipe left -> right

 Both delegate back to the original Bottom-x white-bar action: BXRouter +routeTap.
 No private headers and no method hooks.

 Logs are appended to a real file so they can be found in a file manager:
   /var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log
   /var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log
   <app sandbox>/Documents/BXEdgeSwipeBack.log
*/

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
/* v62: WebKit is intentionally NOT imported/linked. WKWebView is resolved at
 * runtime via objc_getClass so the tweak carries no LC_LOAD_DYLIB on WebKit.
 * A hard WebKit dependency can fail to load inside restricted system apps
 * (e.g. Files / com.apple.DocumentsApp), which would prevent the whole dylib
 * - and thus our constructor / PROBE - from ever running there. */
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdarg.h>
#include <math.h>

static const char kBXInstalledKey   = 'i';
static const char kBXStartKey       = 's';
static const char kBXStartScreenKey = 'S';  /* v40: start point in screen physical coords */
static const char kBXModeKey        = 'm';
static const char kBXPanKey         = 'p';
static const char kBXScrollViewKey  = 'c';
static const char kBXStartOffsetKey = 'o';
static const char kBXHitVCKey       = 'h';
static const char kBXConsumedKey    = 'n';  /* this physical gesture already produced a decision */
static const char kBXFilesNativePanKey = 'f';  /* v60: PanCake-style native pan on top VC view */
static const char kBXFilesNavRefKey    = 'N';  /* v60: nav ref stored on the native pan */

/* v60: set to YES once the native PanCake-style pan is installed inside the
 * Files app. While it is installed our window pan yields there (the native
 * pan drives the pop), preventing a double back. If installation fails we
 * stay NO and the original window-pan path remains the fallback. */
static BOOL sBXFilesNativePanInstalled = NO;

static NSString *const kBXDomain = @"com.colorblack.bottomx";

static const NSInteger kBXModeEdge   = 1;
static const NSInteger kBXModeGlobal = 2;

/* Fixed tuning: no sliders needed. */
static const CGFloat kBXEdgeBand        = 56.0;
static const CGFloat kBXTriggerDistance = 52.0;  /* original feel restored (was 90 in v7) */
static const CGFloat kBXVelocityGate    = 220.0; /* original velocity gate restored */
static const CGFloat kBXDirectionRatio  = 1.35;  /* mild horizontal-dominance hint, not a hard gate */

/* v15: a quick follow-up swipe must not be swallowed. Two changes:
 * 1) fire on Changed as soon as the finger crosses this shorter gate, so a
 *    fast short swipe returns immediately instead of being dropped until the
 *    longer 52px gate is reached on a later Changed/Ended callback.
 * 2) shorten the pop/dismiss animation so the next swipe is accepted sooner. */
static const CGFloat kBXChangedTriggerDist = 36.0;
static const NSTimeInterval kBXPopDuration = 0.08;

static CFAbsoluteTime sLastFire = 0;
static CFAbsoluteTime sOurPopAt = 0;   /* when WE started a pop: ignore our own transition */
static NSArray *sNotificationTokens = nil;
static UIPanGestureRecognizer *sCurrentPan = nil;

/* One physical swipe must never produce two back steps. The old 0.8s value
 * was a leftover from when "two levels" was blamed on gesture stacking; the
 * real cause (popping the outer nav) was fixed in v11. 0.8s was longer than a
 * normal follow-up swipe (~0.6-0.7s), so consecutive backs felt laggy. 0.15s
 * is far below human swipe cadence - consecutive backs feel continuous - yet
 * still blocks two pan recognizers ending in the same instant from firing
 * twice. */
static const NSTimeInterval kBXBackCooldown = 0.15;

static BOOL BXDebugLog(void);

/* ---------------- v71: preference cache ----------------
 * Before v71 EVERYBXPrefBool call hit cfprefsd, and the pan/sweep paths call
 * it several times per touch (BXGlobalEnabled -> BXMasterEnabled + list read,
 * BXDebugLog -> prefs, gate -> master + both lists). On a 120Hz touch stream
 * that is thousands of plist lookups per second on the main thread.
 * v71 loads every preference ONCE at launch and again on every
 * com.colorblack.bottomx.settings.changed Darwin notification, so the whole
 * gesture hot path reads only in-memory values. The notification carries no
 * payload, so the refresh starts with cfprefsd synchronize (same fix v67
 * needed for the live gate). */
static BOOL sBXCacheReady = NO;
static BOOL sBXCacheDebug = NO;
static BOOL sBXCacheMaster = NO;
static BOOL sBXCacheGlobalSwipe = YES;
static BOOL sBXCacheEdgeSwipe = YES;
static double sBXCacheBackSpeed = 1.0;
static double sBXCacheRange = 1.0;
static NSSet *sBXCacheGlobalBlocked = nil;
static NSSet *sBXCacheEdgeBlocked = nil;
static NSSet *sBXCacheLeftPanSelected = nil;
static NSSet *sBXCacheLegacyBlocked = nil;   /* v73: legacy UserBlocklist */
static void BXRefreshPrefsCache(void);

/* ---------------- logging ---------------- */

static BOOL BXAppendText(NSString *path, NSString *text) {
    if (!path.length) return NO;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    @try {
        NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
        if (attr) {
            unsigned long long size = [attr[NSFileSize] unsignedLongLongValue];
            if (size > 256 * 1024) {
                /* rotate by truncating */
                if (![data writeToFile:path atomically:NO]) return NO;
                return YES;
            }
        } else if (![fm createFileAtPath:path contents:nil attributes:nil]) {
            return NO;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) return NO;
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

static NSArray *BXLogCandidates(void) {
    return @[
        /* v61: write to EVERY writable candidate, not just the first one.
         * Different apps have different sandboxes: a sandboxed app such as the
         * Files app often cannot reach /var/mobile/Media but CAN write its own
         * container Documents, while an unsandboxed app can write the shared
         * paths. Writing all of them means the Files app's lines always land
         * in a file we can actually read. */
        @"/var/jb/var/mobile/Media/BXEdgeSwipeBack.log",
        @"/var/mobile/Media/BXEdgeSwipeBack.log",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/BXEdgeSwipeBack.log"]
    ];
}

static NSString *BXLogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *candidates = BXLogCandidates();
        for (NSString *candidate in candidates) {
            if (BXAppendText(candidate, @"")) { path = candidate; break; }
        }
        if (!path) path = candidates.lastObject;
    });
    return path;
}

static void BXLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    /* v69 BATTERY: the old code did 6x open/seek/write/close disk IO on EVERY
     * log line, and the per-page gate fires on every navigation layout -
     * thousands of writes per session = hidden battery drain. Now:
     *   - default: ONE append to the primary path (export still works),
     *   - DebugLog ON: fan out to all paths + NSLog as before. */
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [[NSDate date] description], msg];
    if (BXDebugLog()) {
        for (NSString *candidate in BXLogCandidates()) BXAppendText(candidate, line);
        NSLog(@"[BXEdgeSwipeBack] %@", msg);
    } else {
        BXAppendText(@"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log", line);
    }
}

/* v71: hot-path trace. The per-frame pan/shouldBegin lines used to be BXLog
 * (always written to disk) - a 120Hz swipe produced hundreds of open/seek/
 * write/close cycles per gesture. They are now silent unless the user turns
 * ON DebugLog, at which point the full trace returns for diagnostics. */
#define BXVerboseLog(fmt, ...) do { \
    if (BXDebugLog()) BXLog(fmt, ##__VA_ARGS__); \
} while (0)

/* ---------------- preferences ---------------- */

static BOOL BXPrefBool(NSString *key, BOOL defaultValue) {
    if (!key.length) return defaultValue;

    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    if (cfKey && cfDomain) {
        CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (value) {
            BOOL result = defaultValue;
            if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
                result = CFBooleanGetValue((CFBooleanRef)value);
            } else if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                int32_t n = 0;
                if (CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &n)) result = (n != 0);
            }
            CFRelease(value);
            CFRelease(cfKey);
            CFRelease(cfDomain);
            return result;
        }
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);

    BOOL foundAnyFile = NO;
    for (NSString *path in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict) continue;
        foundAnyFile = YES;
        id obj = dict[key];
        if (obj) return [obj boolValue];
        break;
    }
    return foundAnyFile ? defaultValue : YES;
}

static BOOL BXDebugLog(void) {
    if (sBXCacheReady) return sBXCacheDebug;
    return BXPrefBool(@"DebugLog", NO);   /* before first cache refresh */
}

static BOOL BXMasterEnabled(void) {
    /* v73: 插件恒启用。顶部「启用全局」总开关已移除，设置页只剩手势开关 +
     * 黑名单；旧的 MasterEnabled 键即使存在也不再有任何作用。 */
    return YES;
}

/* v71: refresh every cached value. Called at launch and from the Darwin
 * settings observer; NOT from the touch/gesture path. */
static NSNumber *BXPrefNumber(NSString *key);
static NSSet *BXBlockedSet(NSString *key);
static void BXRefreshPrefsCache(void) {
    CFStringRef dom = CFStringCreateWithCString(NULL, kBXDomain.UTF8String,
                                                kCFStringEncodingUTF8);
    if (dom) { CFPreferencesAppSynchronize(dom); CFRelease(dom); }

    sBXCacheDebug       = BXPrefBool(@"DebugLog", NO);
    sBXCacheMaster      = BXPrefBool(@"MasterEnabled", NO);
    sBXCacheGlobalSwipe = BXPrefBool(@"GlobalSwipeBackEnabled", YES);
    sBXCacheEdgeSwipe   = BXPrefBool(@"EdgeSwipeBackEnabled", YES);

    NSNumber *speed = BXPrefNumber(@"BackSpeed");
    sBXCacheBackSpeed = speed ? [speed doubleValue] : 1.0;
    NSNumber *range = BXPrefNumber(@"GestureRange");
    sBXCacheRange = range ? [range doubleValue] : 1.0;

    sBXCacheGlobalBlocked = BXBlockedSet(@"GlobalBlockedApps");
    sBXCacheEdgeBlocked   = BXBlockedSet(@"EdgeBlockedApps");
    /* v73: the shipped blacklist page (mode=blocklist) writes UserBlocklist. */
    sBXCacheLegacyBlocked = BXBlockedSet(@"UserBlocklist");
    /* leftPan's real blacklist domain - read once per settings change, not
     * on every gate pass (which runs at every navigation layout). */
    NSDictionary *lp = [[NSUserDefaults standardUserDefaults]
                        persistentDomainForName:@"com.25mao.leftPanPrefs"];
    id sel = lp[@"selectedApplications"];
    NSMutableSet *lpIds = [NSMutableSet set];
    if ([sel isKindOfClass:[NSArray class]]) [lpIds addObjectsFromArray:(NSArray *)sel];
    else if ([sel isKindOfClass:[NSSet class]]) [lpIds addObjectsFromArray:[(NSSet *)sel allObjects]];
    sBXCacheLeftPanSelected = [lpIds copy];
    sBXCacheReady = YES;
}

/* ---------------- v65: three-way integration helpers ----------------
 * The single deb bundles three tweaks with disjoint scopes:
 *   - system apps (com.apple.*): PanCake owns the global left->right back,
 *     leftPan owns the right-edge back; OUR global pan stands down.
 *   - other apps: OUR global pan owns left->right; leftPan owns right-edge.
 *   - right edge is always leftPan's job: our EDGE pan is never installed.
 * All decisions below are scoped to OUR dylib only; PanCake/leftPan binaries
 * are shipped byte-for-byte and gated by their own prefs / filter. */

/* forward decl: BXIsFilesApp is defined with the Files-app block below. */
static BOOL BXIsFilesApp(void);

static NSNumber *BXPrefNumber(NSString *key) {
    if (!key.length) return nil;
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    double d = 0;
    BOOL got = NO;
    if (cfKey && cfDomain) {
        CFPropertyListRef v = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (v && CFGetTypeID(v) == CFNumberGetTypeID())
            got = CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &d);
        if (v) CFRelease(v);
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);
    return got ? @(d) : nil;
}

static double BXPrefDouble(NSString *key, double fallback) {
    NSNumber *n = BXPrefNumber(key);
    return n ? [n doubleValue] : fallback;
}

/* v71: hot-path slider readers use the in-memory cache; the raw readers
 * above remain only for the launch/notification refresh. */
static double BXSpeedValue(void) {
    return sBXCacheReady ? sBXCacheBackSpeed : BXPrefDouble(@"BackSpeed", 1.0);
}
static double BXRangeValue(void) {
    return sBXCacheReady ? sBXCacheRange : BXPrefDouble(@"GestureRange", 1.0);
}

static BOOL BXIsSystemApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        yes = [bid hasPrefix:@"com.apple."];
    });
    return yes;
}

/* Per-app switches written by the black/white-list editor. A bundle id in
 * GlobalBlockedApps disables BOTH global-back providers in that app (ours +
 * PanCake); a bundle id in EdgeBlockedApps disables the right-edge provider
 * (leftPan). PanCake/leftPan read their own prefs for the actual binary gate
 * (see build script: shared prefs are seeded at install/respring time); OUR
 * dylib enforces its half here in-process. */
static NSSet *BXBlockedSet(NSString *key) {
    NSMutableSet *out = [NSMutableSet set];
    if (![key isKindOfClass:[NSString class]] || !key.length) return out;
    /* v82: 原插件面板把自己的选择写在它自己的 bundle 偏好域
     * com.colorblack.bottomx.prefs 里，旧版只读 com.colorblack.bottomx，
     * 所以"勾了 App 还是不生效"。这里两个域 + 磁盘文件全读，键名大小写都兼容。 */
    NSArray *domains = @[kBXDomain, @"com.colorblack.bottomx.prefs"];
    NSArray *keys = @[key, [key lowercaseString]];
    for (NSString *dom in domains) {
        for (NSString *k in keys) {
            CFStringRef cfKey = CFStringCreateWithCString(NULL, k.UTF8String, kCFStringEncodingUTF8);
            CFStringRef cfDom = CFStringCreateWithCString(NULL, dom.UTF8String, kCFStringEncodingUTF8);
            if (cfKey && cfDom) {
                CFPropertyListRef v = CFPreferencesCopyAppValue(cfKey, cfDom);
                if (v) {
                    if (CFGetTypeID(v) == CFArrayGetTypeID())
                        [out addObjectsFromArray:(__bridge NSArray *)v];
                    CFRelease(v);
                }
                CFRelease(cfKey);
                CFRelease(cfDom);
            }
        }
        NSDictionary *d = [[NSUserDefaults standardUserDefaults] persistentDomainForName:dom];
        for (NSString *k in keys) {
            id raw = d[k];
            if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
            else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
        }
        for (NSString *path in @[[NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@.plist", dom],
                                 [NSString stringWithFormat:@"/private/var/mobile/Library/Preferences/%@.plist", dom],
                                 [NSString stringWithFormat:@"/var/jb/var/mobile/Library/Preferences/%@.plist", dom]]) {
            NSDictionary *f = [NSDictionary dictionaryWithContentsOfFile:path];
            for (NSString *k in keys) {
                id v = f[k];
                if ([v isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)v];
                else if ([v isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)v allObjects]];
            }
        }
    }
    return out;
}

/* v74: 个别 App 运行时的 bundle id 和安装包里登记的不一样（陌陌就有
 * com.wemomo.momoappdemo1 / com.wemomo.momoapp 两个），黑名单里存的是
 * 哪一个都要能命中，否则"加了陌陌还是能滑动返回"。 */
static NSArray *BXBidAliases(NSString *bid) {
    if (!bid.length) return @[];
    NSMutableArray *a = [NSMutableArray arrayWithObject:bid];
    if ([bid isEqualToString:@"com.wemomo.momoappdemo1"]) {
        [a addObject:@"com.wemomo.momoapp"];
        [a addObject:@"com.wemomo.momo"];
    } else if ([bid isEqualToString:@"com.wemomo.momoapp"] ||
               [bid isEqualToString:@"com.wemomo.momo"]) {
        [a addObject:@"com.wemomo.momoappdemo1"];
        [a addObject:@"com.wemomo.momoapp"];
        [a addObject:@"com.wemomo.momo"];
    }
    return a;
}

static BOOL BXSetHasAnyBid(NSSet *set, NSString *bid) {
    if (!set.count) return NO;
    for (NSString *x in BXBidAliases(bid))
        if ([set containsObject:x]) return YES;
    return NO;
}

static BOOL BXAppInGlobalBlocked(void) {
    /* v71: cached set, refreshed on every settings.changed (the old v67
     * "no cache" comment was about a one-shot dispatch_once cache, which is
     * NOT what v71 does - the Darwin observer rebuilds this on every edit). */
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (bid.length == 0) return NO;
    if (sBXCacheReady) return BXSetHasAnyBid(sBXCacheGlobalBlocked, bid);
    return BXSetHasAnyBid(BXBlockedSet(@"GlobalBlockedApps"), bid);
}

/* v65.1: PanCake ships byte-for-byte and its filter (com.apple.UIKit) injects
 * into EVERY UIKit process. Its own `enabled` preference is global, so it
 * cannot express "system apps only". To honour the contract without changing
 * a single byte of PanCake.dylib, hook the setters of its two recognizers at
 * runtime in processes where PanCake must stand down (non-system apps, or an
 * app in GlobalBlockedApps) and force the recognizers disabled. The original
 * setter still runs - we only flip `enabled` afterwards. */
static NSMutableSet *sBXPanCakeSwizzledSetters = nil;

static BOOL BXPanCakeMustStandDown(void) {
    /* v73: 本插件同时接管「全局左→右返回」和「右侧边缘左滑返回」，
     * PanCake 的返回手势一律让位，避免同一次滑动退两级。 */
    return YES;
}

static void BXSuppressPanCakeRecognizers(void) {
    if (!BXPanCakeMustStandDown()) return;
    if (!sBXPanCakeSwizzledSetters) sBXPanCakeSwizzledSetters = [NSMutableSet set];

    static const char *kSetterNames[] = {
        "setPancake_dismissPanGestureRecognizer:",
        "setPancake_pushBackPoppedVCEdgePanGestureRecognizer:",
    };
    unsigned count = objc_getClassList(NULL, 0);
    if (!count) return;
    Class *classes = (Class *)calloc(count, sizeof(Class));
    if (!classes) return;
    objc_getClassList(classes, count);

    for (unsigned i = 0; i < count; i++) {
        Class cls = classes[i];
        unsigned declaredCount = 0;
        Method *declared = class_copyMethodList(cls, &declaredCount);
        NSMutableSet *declaredSels = [NSMutableSet setWithCapacity:declaredCount];
        for (unsigned k = 0; k < declaredCount; k++)
            [declaredSels addObject:NSStringFromSelector(method_getName(declared[k]))];
        free(declared);

        for (size_t j = 0; j < sizeof(kSetterNames) / sizeof(kSetterNames[0]); j++) {
            SEL sel = sel_registerName(kSetterNames[j]);
            /* Only patch classes that DECLARE the setter; touching an inherited
             * Method once per subclass would stack needless wrappers. */
            if (![declaredSels containsObject:NSStringFromSelector(sel)]) continue;
            Method m = class_getInstanceMethod(cls, sel);
            if (!m) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%s",
                             NSStringFromClass(cls), kSetterNames[j]];
            if ([sBXPanCakeSwizzledSetters containsObject:key]) continue;
            IMP orig = method_getImplementation(m);
            IMP replacement = imp_implementationWithBlock(^(id me, UIGestureRecognizer *g) {
                if (orig) ((void (*)(id, SEL, id))orig)(me, sel, g);
                if ([g isKindOfClass:[UIGestureRecognizer class]]) {
                    [g setEnabled:NO];
                    BXLog(@"v65.1: PanCake recognizer disabled class=%@",
                          NSStringFromClass([g class]));
                }
            });
            method_setImplementation(m, replacement);
            [sBXPanCakeSwizzledSetters addObject:key];
            BXLog(@"v65.1: PanCake setter gated %@", key);
        }
    }
    free(classes);
}

/* ---------- v66: runtime gate for leftPan (right-edge provider) ----------
 * leftPan caches `enabled` at gesture time from its OWN plist. Writing the
 * pref from Preferences is not enough when the target app is already running
 * (field report: master OFF but right-edge back still worked). Swizzle the
 * recognizer setter exactly like PanCake, but only when the master is OFF, so
 * a freshly attached recognizer is disabled immediately without touching any
 * third-party dylib bytes. */
static NSMutableSet *sBXLeftPanSwizzledSetters = nil;

static BOOL BXLeftPanMustStandDown(void) {
    /* v73: 右侧边缘由本插件自己处理，leftPan 让位。 */
    return YES;
}

static void BXSuppressLeftPanRecognizers(void) {
    if (!BXLeftPanMustStandDown()) return;
    if (!sBXLeftPanSwizzledSetters) sBXLeftPanSwizzledSetters = [NSMutableSet set];

    static const char *kSetterNames[] = {
        "setScreenDismissPanGestureRecognizer:",
        "setScreenEdgePanGestureRecognizer:",
    };
    unsigned count = objc_getClassList(NULL, 0);
    if (!count) return;
    Class *classes = (Class *)calloc(count, sizeof(Class));
    if (!classes) return;
    objc_getClassList(classes, count);

    for (unsigned i = 0; i < count; i++) {
        Class cls = classes[i];
        unsigned declaredCount = 0;
        Method *declared = class_copyMethodList(cls, &declaredCount);
        NSMutableSet *declaredSels = [NSMutableSet setWithCapacity:declaredCount];
        for (unsigned k = 0; k < declaredCount; k++)
            [declaredSels addObject:NSStringFromSelector(method_getName(declared[k]))];
        free(declared);

        for (size_t j = 0; j < sizeof(kSetterNames) / sizeof(kSetterNames[0]); j++) {
            SEL sel = sel_registerName(kSetterNames[j]);
            if (![declaredSels containsObject:NSStringFromSelector(sel)]) continue;
            Method m = class_getInstanceMethod(cls, sel);
            if (!m) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%s",
                             NSStringFromClass(cls), kSetterNames[j]];
            if ([sBXLeftPanSwizzledSetters containsObject:key]) continue;
            IMP orig = method_getImplementation(m);
            IMP replacement = imp_implementationWithBlock(^(id me, UIGestureRecognizer *g) {
                if (orig) ((void (*)(id, SEL, id))orig)(me, sel, g);
                if ([g isKindOfClass:[UIGestureRecognizer class]]) {
                    [g setEnabled:NO];
                    BXLog(@"v66: leftPan recognizer disabled class=%@",
                          NSStringFromClass([g class]));
                }
            });
            method_setImplementation(m, replacement);
            [sBXLeftPanSwizzledSetters addObject:key];
            BXLog(@"v66: leftPan setter gated %@", key);
        }
    }
    free(classes);
}

/* Both providers also attach recognizers with objc_setAssociatedObject. This
 * catches the already-attached instances (the setter hook only catches new
 * ones) on view controllers AND on views, at every navigation layout and on
 * every settings-change notification. */
static void BXDisableAssociatedRecognizersOnObject(id obj) {
    if (!obj) return;
    static const char *kGetterNames[] = {
        "pancake_dismissPanGestureRecognizer",
        "pancake_pushBackPoppedVCEdgePanGestureRecognizer",
        "screenDismissPanGestureRecognizer",
        "screenEdgePanGestureRecognizer",
    };
    for (size_t i = 0; i < sizeof(kGetterNames) / sizeof(kGetterNames[0]); i++) {
        SEL sel = sel_registerName(kGetterNames[i]);
        id g = objc_getAssociatedObject(obj, sel);
        if ([g isKindOfClass:[UIGestureRecognizer class]]) [g setEnabled:NO];
    }
}

static void BXSuppressThirdPartyAssociatedOnView(UIView *view) {
    if (!view) return;
    BXDisableAssociatedRecognizersOnObject(view);
    for (UIView *sub in [view subviews])
        BXSuppressThirdPartyAssociatedOnView(sub);
}

static void BXSuppressThirdPartyAssociatedInWindows(void) {
    /* v73: 第三方返回插件恒定让位（本插件自带走两种返回手势）。 */
    static BOOL sLogged = NO;
    if (!sLogged) {
        sLogged = YES;
        BXLog(@"v66: master OFF - runtime gate active (v73: thirds always stand down)");
    }
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    for (UIWindow *w in [app windows])
        BXSuppressThirdPartyAssociatedOnView([w rootViewController].view ?: w);
}

static void BXSuppressPanCakeAssociatedOnVC(UIViewController *vc) {
    if (!vc) return;
    /* master OFF disables BOTH third-party providers; otherwise keep the
     * original per-provider scopes untouched. */
    BOOL masterOff = !BXMasterEnabled();
    if (!masterOff && !BXPanCakeMustStandDown()) return;
    BXDisableAssociatedRecognizersOnObject(vc);
    BXSuppressThirdPartyAssociatedOnView([vc view]);
}

/* v67 forward decls (defined later in this file). */
static UINavigationController *BXFindNav(id vc, NSInteger depth);
static id BXTopViewController(void);
static UIWindow *BXKeyWindow(void);

/* ---------------- v67: authoritative third-party runtime gate ----------------
 * Field log 全局返回.log proved the old approach (swizzling PanCake/leftPan
 * setters + scanning objc_getAssociatedObject by getter name) does NOT stop
 * the third-party recognizers: master=0 was written, our own pans logged
 * `shouldBegin NO disabled`, but no third-party recognizer was ever disabled
 * and the user still got back gestures. Reason: both dylibs attach their
 * recognizers at view-load time (before our delayed setter hooks) and store
 * them under ivars/keys our getter-name scan cannot see.
 *
 * v67 stops guessing. We walk EVERY gesture recognizer attached to EVERY view
 * in EVERY window, and classify a recognizer as a third-party back gesture by
 * its target action `handleNavigationTransition:` (both PanCake and leftPan
 * use it, confirmed by strings in both binaries). We then disable it according
 * to the authoritative runtime state:
 *   - master OFF                -> disable ALL third-party back gestures
 *   - GlobalBlockedApps has bid -> disable PanCake's (left->right) one
 *   - EdgeBlockedApps has bid   -> disable leftPan's (right-edge) one
 * System-native interactivePopGestureRecognizer and our own tagged pans are
 * NEVER touched, so the stock side-swipe and our own gesture stay intact. */
static BOOL BXAppInEdgeBlocked(void) {
    /* v71: both domains are folded into cached sets at each settings change.
     * The old code read NSUserDefaults persistentDomainForName + KVC on every
     * gate pass (which fires on every navigation layout). */
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (bid.length == 0) return NO;
    if (sBXCacheReady) {
        return BXSetHasAnyBid(sBXCacheLeftPanSelected, bid) ||
               BXSetHasAnyBid(sBXCacheEdgeBlocked, bid);
    }
    NSMutableSet *ids = [NSMutableSet set];
    NSDictionary *lp = [[NSUserDefaults standardUserDefaults]
                        persistentDomainForName:@"com.25mao.leftPanPrefs"];
    id sel = lp[@"selectedApplications"];
    if ([sel isKindOfClass:[NSArray class]]) [ids addObjectsFromArray:(NSArray *)sel];
    else if ([sel isKindOfClass:[NSSet class]]) [ids addObjectsFromArray:[(NSSet *)sel allObjects]];
    for (id b in BXBlockedSet(@"EdgeBlockedApps")) [ids addObject:b];
    return BXSetHasAnyBid(ids, bid);
}

/* Does this recognizer drive a UIKit interactive pop via the private
 * handleNavigationTransition: action? That is the signature shared by
 * PanCake and leftPan (and by UIKit's own stock pop, which we exclude by
 * pointer below). */
static BOOL BXIsThirdPartyBackRecognizer(UIGestureRecognizer *g) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    /* never touch one of ours */
    if (objc_getAssociatedObject(g, &kBXPanKey)) return NO;
    SEL action = sel_registerName("handleNavigationTransition:");
    /* UIGestureRecognizer stores its targets in the private _targets array of
     * UITargetedGestureRecognizerAction objects, each with a `_action` ivar. */
    NSArray *targets = nil;
    @try { targets = [g valueForKey:@"_targets"]; } @catch (NSException *e) { targets = nil; }
    for (id t in targets ?: @[]) {
        NSString *act = nil;
        @try { act = [t valueForKey:@"_action"]; } @catch (NSException *e) { act = nil; }
        if (!act) @try { act = [t valueForKey:@"action"]; } @catch (NSException *e) { act = nil; }
        if ([act isEqualToString:NSStringFromSelector(action)]) return YES;
    }
    return NO;
}

static void BXGateOneView(UIView *v, BOOL master, BOOL isSys,
                          BOOL globalBlocked, BOOL edgeBlocked,
                          NSMutableSet *seen) {
    if (!v) return;
    @try {
        for (UIGestureRecognizer *g in ([v gestureRecognizers] ?: @[])) {
            if (![g isKindOfClass:[UIGestureRecognizer class]]) continue;
            if ([seen containsObject:g]) continue;
            [seen addObject:g];
            if (!BXIsThirdPartyBackRecognizer(g)) continue;

            /* Never disable the system's own interactivePopGestureRecognizer. */
            BOOL stock = NO;
            @try {
                id top = BXTopViewController();
                UINavigationController *nav = BXFindNav(top, 0);
                if (nav && g == [nav interactivePopGestureRecognizer]) stock = YES;
            } @catch (NSException *e) { /* ignore */ }
            if (stock) continue;

            /* Decide which third-party provider this recognizer belongs to.
             * PanCake's dismiss recognizer is a plain left->right pan stored
             * under a `pancake_` associated key; leftPan's is stored under a
             * `screenDismiss` key. If we can identify it, apply only that
             * provider's rule; otherwise master OFF still wins and both
             * per-app lists disable it (safe: a listed app wants it stopped). */
            BOOL isLeftPan = NO, isPanCake = NO;
            @try {
                if (objc_getAssociatedObject(v, sel_registerName("screenDismissPanGestureRecognizer")) == g ||
                    objc_getAssociatedObject(v, sel_registerName("screenEdgePanGestureRecognizer")) == g)
                    isLeftPan = YES;
                if (objc_getAssociatedObject(v, sel_registerName("pancake_dismissPanGestureRecognizer")) == g ||
                    objc_getAssociatedObject(v, sel_registerName("pancake_pushBackPoppedVCEdgePanGestureRecognizer")) == g)
                    isPanCake = YES;
            } @catch (NSException *e) { /* ignore */ }

            BOOL disable = YES;   /* v73: 第三方返回手势恒定让位 */

            [g setEnabled:!disable];
            /* v69: log only when we actually disable a third-party gesture;
             * the "enabled" steady state on every page would otherwise spam
             * the log (and disk) continuously. */
            if (disable)
                BXLog(@"v67: gate third-party=%@ disabled=%d master=%d globalBlk=%d edgeBlk=%d sys=%d",
                      isLeftPan ? @"leftPan" : (isPanCake ? @"PanCake" : @"?"),
                      disable, master, globalBlocked, edgeBlocked, isSys);
        }
        for (UIView *sub in [v subviews]) BXGateOneView(sub, master, isSys,
                                                        globalBlocked, edgeBlocked, seen);
    } @catch (NSException *e) { /* keep walking other branches */ }
}

/* Entry point: apply the authoritative gate across all windows right now.
 * Called from the settings-changed Darwin observer, every window sweep, and
 * late after launch - so it covers recognizers attached at any time. */
static void BXGateThirdPartyGesturesNow(void) {
    BOOL master = BXMasterEnabled();
    BOOL isSys = BXIsSystemApp();
    BOOL globalBlocked = BXAppInGlobalBlocked();
    BOOL edgeBlocked = BXAppInEdgeBlocked();
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    NSMutableSet *seen = [NSMutableSet set];
    for (UIWindow *w in [app windows]) {
        BXGateOneView(w, master, isSys, globalBlocked, edgeBlocked, seen);
        BXGateOneView([w rootViewController].view, master, isSys,
                      globalBlocked, edgeBlocked, seen);
    }
    UIWindow *key = BXKeyWindow();
    if (key) BXGateOneView(key, master, isSys, globalBlocked, edgeBlocked, seen);
    /* v69: this hook runs on EVERY page layout. Only log when the state
     * actually changed (or once a minute) - not on every pass - so idle
     * navigation does not burn disk IO / battery writing duplicate lines. */
    static int lastMask = -1;
    static CFAbsoluteTime lastLog = 0;
    int mask = (master ? 1 : 0) | (isSys ? 2 : 0) |
               (globalBlocked ? 4 : 0) | (edgeBlocked ? 8 : 0);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (mask != lastMask || now - lastLog > 60) {
        BXLog(@"v67: gate pass master=%d sys=%d globalBlk=%d edgeBlk=%d windows=%lu",
              master, isSys, globalBlocked, edgeBlocked,
              (unsigned long)[[app windows] count]);
        lastMask = mask;
        lastLog = now;
    }
}

/* ================= v72 TEST BUILD: trigger-time hook =================
 * Independent TEST build only. Nothing here changes a v19/v42 threshold:
 * the ONLY new behaviour is a decision at the instant a THIRD-PARTY back
 * recognizer fires — "is this back allowed right now?" — read from the v71
 * in-memory preference cache (refreshed on every settings.changed).
 *
 * handleNavigationTransition: is shared by PanCake, leftPan AND UIKit's own
 * interactivePopGestureRecognizer. Safety rules, in order:
 *   1. one of ours (kBXPanKey)  -> always call original
 *   2. the system's interactivePopGestureRecognizer (pointer compare against
 *      every nav in the app) -> ALWAYS call original; native swipe untouched
 *   3. third-party -> master/global-block/edge-block from cache decides;
 *      blocked = swallow the action (no pop), allowed = call original
 *   4. any exception / unknown -> fail open (call original)
 *
 * This complements (does not replace) the v67 setEnabled gate: if the gate
 * already disabled the recognizer, the action never fires; if a third-party
 * dylib re-enables it on a new page, THIS hook still catches it at trigger
 * time — which is what makes toggles effective without respring/kill.
 */
#define kBXHookMaxClasses 64
static Class sBXHookClasses[kBXHookMaxClasses];
static IMP  sBXHookOriginals[kBXHookMaxClasses];
static int  sBXHookCount = 0;

static IMP BXOriginalHandleNavForClass(Class c) {
    for (Class k = c; k; k = class_getSuperclass(k)) {
        for (int i = 0; i < sBXHookCount; i++)
            if (sBXHookClasses[i] == k) return sBXHookOriginals[i];
    }
    return NULL;
}

static void BXPatchedHandleNavigationTransition(id self, SEL _cmd, id gesture) {
    IMP orig = BXOriginalHandleNavForClass(object_getClass(self));
    BOOL allow = YES;
    NSString *why = @"pass";
    @try {
        UIGestureRecognizer *g = (UIGestureRecognizer *)gesture;
        BOOL ours = (gesture && objc_getAssociatedObject(gesture, &kBXPanKey) != NULL);
        BOOL stock = NO;
        if (!ours && [g isKindOfClass:[UIGestureRecognizer class]]) {
            @try {
                id top = BXTopViewController();
                UINavigationController *nav = BXFindNav(top, 0);
                if (nav && g == [nav interactivePopGestureRecognizer]) stock = YES;
                if (!stock) {
                    UIApplication *app = [UIApplication sharedApplication];
                    for (UIWindow *w in ([app windows] ?: @[])) {
                        UINavigationController *n2 = BXFindNav([w rootViewController], 0);
                        if (n2 && g == [n2 interactivePopGestureRecognizer]) { stock = YES; break; }
                    }
                }
            } @catch (NSException *e) { stock = NO; }
        }
        if (ours || stock) {
            allow = YES;
            why = stock ? @"system-native" : @"ours";
        } else if (g) {
            /* v73: 第三方返回插件恒定让位，避免和本插件双触发。 */
            BOOL master = NO;
            BOOL globalBlocked = BXAppInGlobalBlocked();
            BOOL edgeBlocked = BXAppInEdgeBlocked();
            BOOL isLeftPan = NO, isPanCake = NO;
            UIView *v = [g view];
            @try {
                if (objc_getAssociatedObject(v, sel_registerName("screenDismissPanGestureRecognizer")) == g ||
                    objc_getAssociatedObject(v, sel_registerName("screenEdgePanGestureRecognizer")) == g)
                    isLeftPan = YES;
                if (objc_getAssociatedObject(v, sel_registerName("pancake_dismissPanGestureRecognizer")) == g ||
                    objc_getAssociatedObject(v, sel_registerName("pancake_pushBackPoppedVCEdgePanGestureRecognizer")) == g)
                    isPanCake = YES;
            } @catch (NSException *e) { }
            if (!master) { allow = NO; why = @"master-off"; }
            else if (isLeftPan) { allow = !edgeBlocked; why = edgeBlocked ? @"edge-blocked" : @"leftPan-pass"; }
            else if (isPanCake) { allow = !globalBlocked; why = globalBlocked ? @"global-blocked" : @"pancake-pass"; }
            else { allow = !(globalBlocked || edgeBlocked); why = @"unknown-owner"; }
            if (!allow)
                BXLog(@"v72: hook BLOCK why=%@ owner=%@/%@ master=%d gb=%d eb=%d cls=%@",
                      why, isLeftPan ? @"leftPan" : (isPanCake ? @"PanCake" : @"?"),
                      NSStringFromClass([g class]), master, globalBlocked, edgeBlocked,
                      NSStringFromClass(object_getClass(self)));
        }
    } @catch (NSException *e) {
        allow = YES; why = @"fail-open";
    }
    if (allow) {
        BXVerboseLog(@"v72: hook PASS why=%@", why);
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, gesture);
    }
}

static void BXInstallHandleNavHook(void) {
    SEL sel = sel_registerName("handleNavigationTransition:");
    unsigned int n = 0;
    Class *all = objc_copyClassList(&n);
    if (!all) return;
    int newly = 0;
    for (unsigned int i = 0; i < n; i++) {
        Class c = all[i];
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        if (!ms) continue;
        for (unsigned int j = 0; j < mc; j++) {
            if (!sel_isEqual(method_getName(ms[j]), sel)) continue;
            IMP cur = method_getImplementation(ms[j]);
            if (!cur || cur == (IMP)BXPatchedHandleNavigationTransition) continue;
            int slot = -1;
            for (int k = 0; k < sBXHookCount; k++)
                if (sBXHookClasses[k] == c) { slot = k; break; }
            if (slot < 0) {
                if (sBXHookCount >= kBXHookMaxClasses) continue;
                slot = sBXHookCount++;
                sBXHookClasses[slot] = c;
            }
            sBXHookOriginals[slot] = cur;
            method_setImplementation(ms[j], (IMP)BXPatchedHandleNavigationTransition);
            newly++;
        }
        free(ms);
    }
    free(all);
    if (newly) BXLog(@"v72: handle-nav hook installed classes=%d total=%d", newly, sBXHookCount);
}

/* EdgeBlockedApps is consumed by the settings editor: toggling it mirrors the
 * bundle id into leftPan's own blacklist (com.25mao.leftPanPrefs /
 * selectedApplications, filterMode=0), so the closed-source leftPan dylib
 * excludes that app natively - no hook, no code change. OUR dylib has no edge
 * pan of its own in the integrated build, so there is nothing to gate here. */

/* Our EDGE pan is retired: leftPan owns every right-edge back. Kept as a
 * function (not deleted) so the v42 code path stays in the binary. We still
 * read the legacy EdgeSwipeBackEnabled key (v42 semantics preserved) but the
 * integrated build always yields the right edge to leftPan. */
static BOOL BXEdgeEnabled(void) {
    /* v73: 右侧边缘手势由本插件自己提供（不再让位给 leftPan）。 */
    BOOL edgeOn = sBXCacheReady ? sBXCacheEdgeSwipe
                                : BXPrefBool(@"EdgeSwipeBackEnabled", YES);
    if (!edgeOn) return NO;
    if (BXAppInEdgeBlocked()) return NO;
    return YES;
}

/* The Files app (com.apple.*) is now a SYSTEM app: PanCake owns its left->right
 * global back in the integrated build. The v60 native nav pan (our PanCake-style
 * replica) is retained in the binary but must stand down there or it would
 * double-pop against the real PanCake. Non-system apps never had it. */
static BOOL BXShouldInstallFilesNativePan(void) {
    return BXIsFilesApp() && !BXIsSystemApp();  /* effectively NO: Files is com.apple.* */
}

static BOOL BXGlobalEnabled(void) {
    /* v73: 全局手势在所有 App（含系统 App）都生效；不再依赖 PanCake。 */
    BOOL globalOn = sBXCacheReady ? sBXCacheGlobalSwipe
                                  : BXPrefBool(@"GlobalSwipeBackEnabled", YES);
    if (!globalOn) return NO;
    if (BXAppInGlobalBlocked()) return NO;
    return YES;
}

/* v65: user-tunable speed / range. Defaults restore the exact v42 feel:
 * speed 1.0 -> 0.08s fade; range 1.0 -> 52px / 36px gates. These sliders
 * affect OUR pop only (BXQuickBackAnimation + our gesture gates); PanCake is
 * a separate binary and never reads these keys. */
static NSTimeInterval BXPopDuration(void) {
    double s = BXSpeedValue();
    if (s < 0.3) s = 0.3;
    if (s > 3.0) s = 3.0;
    return kBXPopDuration * s;
}

static double BXRangeScale(void) {
    double s = BXRangeValue();
    if (s < 0.5) s = 0.5;
    if (s > 2.0) s = 2.0;
    return s;
}

static CGFloat BXTriggerDistance(void) { return kBXTriggerDistance * BXRangeScale(); }
static CGFloat BXChangedTriggerDist(void) { return kBXChangedTriggerDist * BXRangeScale(); }

/* ---------------- helpers ---------------- */

static UIWindow *BXKeyWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return nil;
    for (UIWindow *w in [app windows]) {
        if (w && !w.hidden && w.isKeyWindow) return w;
    }
    return [app keyWindow];
}

static UINavigationController *BXFindNav(id vc, NSInteger depth) {
    if (!vc || depth > 12) return nil;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UINavigationController *nav = (UINavigationController *)vc;
        if (nav.viewControllers.count > 1) return nav;
    }
    if ([vc respondsToSelector:@selector(navigationController)]) {
        UINavigationController *nav = [(UIViewController *)vc navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) return nav;
    }
    if ([vc respondsToSelector:@selector(childViewControllers)]) {
        for (UIViewController *child in [(UIViewController *)vc childViewControllers]) {
            UINavigationController *nav = BXFindNav(child, depth + 1);
            if (nav) return nav;
        }
    }
    return nil;
}

/* Descend to the VC actually on screen, through BOTH navigation stacks and
 * presented VCs. The old version only followed presentedViewController, so in
 * Settings it stopped at the OUTER UINavigationController (whose stack is
 * [PSUIPrefsListController, PSUIPrefsRootController]) and BXFindNav popped that
 * outer stack - removing the whole inner PSUIPrefsRootController at once. That
 * is the "returns two levels" the field log showed: stack=3 inner nav vanished
 * and the outer nav dropped 2 -> 1 in a single swipe. */
static id BXTopViewController(void) {
    UIWindow *window = BXKeyWindow();
    id vc = [window rootViewController];
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        id next = nil;
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UINavigationController *nav = (UINavigationController *)vc;
            next = [nav visibleViewController];
            if (!next) next = [nav topViewController];
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            next = [(UITabBarController *)vc selectedViewController];
        }
        if (!next && [vc respondsToSelector:@selector(presentedViewController)]) {
            next = [(UIViewController *)vc presentedViewController];
        }
        if (!next || next == vc) break;
        vc = next;
    }
    return vc;
}

static BOOL BXWKWebGoBack(UIView *view, NSInteger depth) {
    if (!view || depth > 12) return NO;
    /* v62: resolve WKWebView lazily so no WebKit symbols are linked in. */
    Class wkCls = objc_getClass("WKWebView");
    if (wkCls && [view isKindOfClass:wkCls]) {
        SEL canSel = NSSelectorFromString(@"canGoBack");
        SEL goSel  = NSSelectorFromString(@"goBack");
        BOOL (*canIMP)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        if ([view respondsToSelector:canSel] && canIMP(view, canSel)) {
            if ([view respondsToSelector:goSel]) {
                ((void (*)(id, SEL))objc_msgSend)(view, goSel);
            }
            return YES;
        }
    }
    for (UIView *sub in [view subviews]) {
        if (BXWKWebGoBack(sub, depth + 1)) return YES;
    }
    return NO;
}

/* v18: UIKit's animated pop keeps the navigation view interaction-disabled for
 * its whole ~0.35s transition. In the v16 log the second swipe was never
 * rejected by our cooldown or transition guard - it simply arrived about a
 * second later, because the first page was still animating and ignoring touch.
 * Change the stack immediately and paint a short layer animation instead: a
 * CoreAnimation transition does not block the next gesture, so consecutive
 * backs stay usable while the previous page is still visually settling.
 * v18: use a cheap cross-fade instead of a full-layer push; the push snapshot
 * looked choppy when the device was forced to 120Hz. */
static void BXQuickBackAnimation(UIView *view, NSString *type, NSString *subtype) {
    if (!view || !view.layer) return;
    CATransition *tr = [CATransition animation];
    tr.type = type;
    tr.subtype = subtype;
    tr.duration = BXPopDuration();
    tr.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    tr.removedOnCompletion = YES;
    [view.layer addAnimation:tr forKey:@"bxQuickBack"];
}

/* Find the deepest UIScrollView under a point (window coordinates). We record
 * it at gesture-begin and later compare its contentOffset: if the list really
 * scrolled, this pan was a scroll, not a back swipe. This kills the "slight
 * diagonal while scrolling fires global back" problem without making the
 * swipe itself longer or harder to trigger. */
static UIScrollView *BXScrollViewUnderPoint(UIView *root, CGPoint pInWindow,
                                            UIView *refWindow, NSInteger depth) {
    if (!root || depth > 24) return nil;
    if (root.hidden || root.alpha < 0.01) return nil;
    CGPoint local = [root convertPoint:pInWindow fromView:refWindow];
    if (!CGRectContainsPoint(root.bounds, local)) return nil;
    UIScrollView *deepest = [root isKindOfClass:[UIScrollView class]] ? (UIScrollView *)root : nil;
    NSArray *subs = [root subviews];
    for (UIView *sub in subs) {
        UIScrollView *found = BXScrollViewUnderPoint(sub, pInWindow, refWindow, depth + 1);
        if (found) return found;
    }
    return deepest;
}

/*
 * Did the system's own interactive-pop (or any other transition) already start
 * moving the page? The global swipe is left->right, the same direction as
 * UINavigationController's interactivePopGestureRecognizer, so one physical
 * swipe can be consumed by BOTH. When that happens the system pops one level
 * and BXPerformBack pops another -> two levels at once. Bail out completely
 * while a transition is in flight so one swipe always equals one level.
 */
static BOOL BXTransitionInFlight(void) {
    id top = BXTopViewController();
    if (!top) return NO;

    /* v16: the ONLY transition we must genuinely yield to is the SYSTEM's
     * interactive pop gesture being actively dragged by the user's finger.
     * That is what can pop a level on its own and double-pop with ours.
     *
     * v15 wrongly treated any non-nil transitionCoordinator as a blocker and
     * used a 0.35s "our own pop" time window. When a page's transition ran a
     * little longer, the follow-up swipe landed just outside that window, got
     * classified as "transition in flight" and was silently dropped -> the
     * user had to swipe again, which felt like a pause only between the 1st
     * and 2nd back. Checking the gesture's live state has no timing window at
     * all, so our own fast pop can never block the next back. */
    UINavigationController *nav = BXFindNav(top, 0);
    if (!nav && [top isKindOfClass:[UIViewController class]]) {
        UIViewController *uivc = (UIViewController *)top;
        if ([uivc respondsToSelector:@selector(navigationController)]) {
            UINavigationController *nc = [uivc navigationController];
            if ([nc isKindOfClass:[UINavigationController class]]) nav = nc;
        }
    }
    if (nav) {
        @try {
            UIGestureRecognizer *ipg = [nav interactivePopGestureRecognizer];
            if (ipg && (ipg.state == UIGestureRecognizerStateBegan ||
                        ipg.state == UIGestureRecognizerStateChanged)) {
                return YES;  /* system pop actively tracking a finger: yield */
            }
        } @catch (NSException *e) {
            /* ignore */
        }
    }

    /* A covering VC being dismissed by something else (not our pop) still
     * warrants a yield. Ignore dismissals we just caused ourselves. */
    CFAbsoluteTime ourPopAge = CFAbsoluteTimeGetCurrent() - sOurPopAt;
    BOOL ourOwnTransition = (sOurPopAt > 0 && ourPopAge >= 0 && ourPopAge < 0.8);
    id vc = top;
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        if ([vc isKindOfClass:[UIViewController class]]) {
            UIViewController *uivc = (UIViewController *)vc;
            if ([uivc isBeingDismissed] && !ourOwnTransition) return YES;
        }
        if (![vc respondsToSelector:@selector(presentingViewController)]) break;
        id p = [(UIViewController *)vc presentingViewController];
        if (!p) break;
        vc = p;
    }
    return NO;
}

/* NOTE: we deliberately do NOT disable the system's interactivePopGestureRecognizer.
 * The field log proved the "two levels" came from popping the OUTER nav (fixed
 * by descending to the visible leaf in BXTopViewController / BXFindNav), not
 * from the system gesture stacking. Leaving it enabled keeps native swipes
 * working in every app. One physical swipe is still guaranteed to be one level
 * by BXTransitionInFlight() (bail while iOS is already transitioning) and by
 * the mutual-exclusion delegate below. */

/* ---------------- locate the nav that actually owns the visible page ---------------- */
/*
 * The v10 approach (descend from window.rootViewController) was unreliable:
 * Settings has an OUTER UINavigationController whose stack is
 * [PSUIPrefsListController, PSUIPrefsRootController], and PSUIPrefsRootController
 * is ITSELF a UINavigationController (stack 2-3). Whichever one BXTopViewController
 * stopped at decided which stack got popped, so the same swipe sometimes popped
 * the inner stack (correct, one level) and sometimes the outer stack (removed the
 * whole inner nav = "three levels at once").
 *
 * v11 fixes this by starting from the finger: hit-test the touch point, walk the
 * responder chain up to the UIViewController actually under the finger, then pick
 * the INNERMOST navigation controller whose stack contains that VC. That nav is
 * unambiguously the one showing the page the user is looking at, so popping it is
 * always exactly one level.
 */
static UIViewController *BXViewControllerAtPoint(UIView *root, CGPoint pInWindow,
                                                 UIView *refWindow) {
    if (!root || !refWindow) return nil;
    if (root.hidden || root.alpha < 0.01) return nil;
    CGPoint local = [root convertPoint:pInWindow fromView:refWindow];
    if (!CGRectContainsPoint(root.bounds, local)) return nil;
    /* deepest subview first */
    NSArray *subs = [root subviews];
    for (UIView *sub in subs) {
        UIViewController *vc = BXViewControllerAtPoint(sub, pInWindow, refWindow);
        if (vc) return vc;
    }
    /* this view's own next responder may be a view controller */
    UIResponder *r = [root nextResponder];
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = [r nextResponder];
    }
    return nil;
}

static void BXCollectNavs(id vc, NSMutableArray *out, NSInteger depth) {
    if (!vc || depth > 24) return;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        if (![out containsObject:vc]) [out addObject:vc];
    }
    if (![vc isKindOfClass:[UIViewController class]]) return;
    UIViewController *uivc = (UIViewController *)vc;
    for (UIViewController *child in [uivc childViewControllers]) {
        BXCollectNavs(child, out, depth + 1);
    }
    id presented = [uivc presentedViewController];
    if (presented) BXCollectNavs(presented, out, depth + 1);
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *stackVC in [(UINavigationController *)vc viewControllers]) {
            BXCollectNavs(stackVC, out, depth + 1);
        }
    }
}

/* Pick the nav that DIRECTLY owns the finger's VC. "Innermost" must NOT be
 * guessed from stack depth: in Settings the outer nav has stack=2 while the
 * inner PSUIPrefsRootController has stack=3, so "smallest stack" picks the
 * wrong (outer) one. The correct nav is simply vc.navigationController - the
 * controller that pushed the very page under the finger. */
static UINavigationController *BXNavForViewController(UIViewController *vc) {
    if (!vc || ![vc isKindOfClass:[UIViewController class]]) return nil;

    /* 1) the VC's own navigation controller is unambiguously the owner */
    if ([vc respondsToSelector:@selector(navigationController)]) {
        UINavigationController *nav = [vc navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) {
            BXVerboseLog(@"nav-for-vc owner: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
    }

    /* 2) the VC may itself be a nav (e.g. finger landed on an embedded nav) */
    if ([vc isKindOfClass:[UINavigationController class]] &&
        [(UINavigationController *)vc viewControllers].count > 1) {
        BXVerboseLog(@"nav-for-vc self: %@ stack=%lu", NSStringFromClass([vc class]),
              (unsigned long)[(UINavigationController *)vc viewControllers].count);
        return (UINavigationController *)vc;
    }

    /* 3) walk parents up: first ancestor with a poppable nav wins */
    UIViewController *cur = [vc parentViewController];
    NSInteger guard = 0;
    while (cur && guard++ < 32) {
        UINavigationController *nav = [cur navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) {
            BXVerboseLog(@"nav-for-vc parent: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
        if ([cur isKindOfClass:[UINavigationController class]] &&
            [(UINavigationController *)cur viewControllers].count > 1) {
            BXVerboseLog(@"nav-for-vc parentNav: %@ stack=%lu vc=%@", NSStringFromClass([cur class]),
                  (unsigned long)[(UINavigationController *)cur viewControllers].count,
                  NSStringFromClass([vc class]));
            return (UINavigationController *)cur;
        }
        cur = [cur parentViewController];
    }

    /* 4) last resort: collect all navs and take the deepest poppable one */
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray *navs = [NSMutableArray array];
    for (UIWindow *w in [app windows]) BXCollectNavs([w rootViewController], navs, 0);
    UINavigationController *best = nil;
    for (UINavigationController *nav in navs) {
        if (nav.viewControllers.count > 1 &&
            (!best || nav.viewControllers.count > best.viewControllers.count)) best = nav;
    }
    if (best) BXVerboseLog(@"nav-for-vc fallback: %@ stack=%lu vc=%@", NSStringFromClass([best class]),
                    (unsigned long)[best viewControllers].count, NSStringFromClass([vc class]));
    return best;
}

/*
 * The stock UINavigationController back gesture is a
 * UIScreenEdgePanGestureRecognizer exposed as interactivePopGestureRecognizer.
 * If it and our pan both consume one physical swipe, iOS pops one level and BX
 * pops another -> the "returns two levels" seen in Settings. Recognize these
 * as the one system gesture that must never run together with ours.
 */
static BOOL BXIsSystemBackGesture(UIGestureRecognizer *other) {
    if (!other) return NO;
    if ([other isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) return YES;
    @try {
        id top = BXTopViewController();
        UINavigationController *nav = BXFindNav(top, 0);
        if (nav && other == [nav interactivePopGestureRecognizer]) return YES;
    } @catch (NSException *e) {
        /* ignore */
    }
    return NO;
}

/* v31: In the Messages list, a left-to-right swipe on a single message cell is
 * interpreted by MobileSMS as its own "pin" (置顶) action. Since our global
 * back is also left-to-right, both fire together -> a back swipe pins a message.
 * Exactly like v21 (field-proven), when running inside Messages we stay
 * simultaneous with the cell recognizer but disable it for a short moment so
 * only our back swipe acts. Scoped by bundle id: no effect in other apps.
 * Restored verbatim from v21/v27 which the user had validated on device. */
static BOOL BXIsMessagesApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        yes = [bid isEqualToString:@"com.apple.MobileSMS"] ||
              [bid isEqualToString:@"com.apple.mobilesms"];
    });
    return yes;
}

/* v42 - Bilibili's vertical player ships a plain UIPanGestureRecognizer on a
 * UIView (NOT UIScreenEdgePanGestureRecognizer, NOT the stock interactivePop).
 * swipeback field log (BXEdgeSwipeBack.log, tv.danmaku.bilianime) proved that
 * every rightward back swipe was swallowed here: BXAppNativeBackPanActive
 * mistook that player pan for an "app native back" and we yielded, so the
 * back never fired. Bilibili itself does NOT support middle-of-video right
 * swipe to go back - the pan is a player gesture, not a back. Scope the fix
 * strictly by bundle id: only Bilibili stops yielding; every other app keeps
 * the v19/Xiaohongshu anti-double-pop behaviour byte-for-byte. */
static BOOL BXIsBilibiliApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        yes = [bid isEqualToString:@"tv.danmaku.bilianime"] ||
              [bid isEqualToString:@"tv.danmaku.bili"];
    });
    return yes;
}

/* v73 - Sileo (含第三方重打包的 com.golden.back) 三级页（包详情页）里的
 * PackageCollectionViewCell 自带一个普通右滑 pan；它并不是 App 原生返回，
 * 旧逻辑会把它误判成 App 原生返回并让位，导致三级页返回失效。按 bundle id
 * 精确跳过让位判断：二/四级页和其他 App 的让位逻辑完全不变。 */
static BOOL BXIsSileoApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSString *low = [bid lowercaseString];
        yes = [bid isEqualToString:@"com.golden.back"] ||
              [low containsString:@"sileo"] ||
              [low containsString:@"coolstar"];
    });
    return yes;
}

/* v83: Sileo 的插件包列表单元格自带一个横向 pan。仅跳过“让位给 App 返回”
 * 还不够——该 pan 仍可能抢先识别并取消窗口上的全局返回。这里精确识别
 * PackageCollectionViewCell 的视图链，供手势竞争处理和短距离触发使用；
 * 不碰列表自身的 UIScrollView pan，因此上下滚动保持原样。 */
static BOOL BXIsSileoPackageCellView(UIView *view) {
    if (!BXIsSileoApp() || !view) return NO;
    UIView *v = view;
    NSInteger depth = 0;
    while (v && depth++ < 14) {
        NSString *name = NSStringFromClass([v class]);
        if ([name rangeOfString:@"PackageCollectionViewCell"].location != NSNotFound)
            return YES;
        v = [v superview];
    }
    return NO;
}

/* v58 - only the LEAF VC decides whether the finger is on the comment/intro
 * sheet. Never walk the parent chain: the video page STPlayerController has
 * STListVC as an ancestor, so parent matching would kill video-page back
 * (v46 lesson). Matching the exact class of the VC under the finger keeps
 * the video page (STPlayerController) on the normal v42 global back path. */
static BOOL BXIsBiliSheetLeaf(id hitVC, NSString **outLeaf) {
    NSString *leaf = hitVC ? NSStringFromClass([hitVC class]) : @"";
    if (outLeaf) *outLeaf = leaf;
    return [leaf isEqualToString:@"Story.STListVC"] ||
           [leaf isEqualToString:@"STListVC"] ||
           [leaf isEqualToString:@"Story.STIntroVC"] ||
           [leaf isEqualToString:@"STIntroVC"];
}

/* v58 - diagnostic only: tag the system Files app so we can log exactly
 * where its gesture dies. No behaviour change for Files in this build. */
static BOOL BXIsFilesApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        yes = [bid isEqualToString:@"com.apple.DocumentsApp"] ||
              [bid isEqualToString:@"com.apple.files"] ||
              [bid hasPrefix:@"com.apple.DocumentsApp"];
    });
    return yes;
}

/* ============================================================================
 * v60 - PanCake-style native navigation back, FILES APP ONLY.
 *
 * The exact hook PanCake uses to make the system Files app return is:
 *   UINavigationController :: _layoutTopViewController
 * and the pan is attached to the CURRENT TOP VIEW CONTROLLER'S VIEW
 * (topViewController.view), NOT to nav.view. Its target is the stock
 * interactivePopGestureRecognizer.delegate (PanCake's _cachedInteractionController)
 * and the action is the private handleNavigationTransition:. That drives UIKit's
 * OWN interactive pop.
 *
 * v59 hooked viewDidAppear: and put the pan on nav.view. In Files that never
 * eats the touch (the top VC's view is above it) and a nav controller's
 * viewDidAppear: fires at most once - hence no log and no return at all.
 *
 * Scoped strictly to BXIsFilesApp(); the v42 path, thresholds, feel and the
 * stock side swipe in every other app are untouched:
 *  - the stock interactivePopGestureRecognizer is NOT disabled;
 *  - our new pan yields the left edge band and any in-flight stock pop, so
 *    native side swipe is preserved;
 *  - once installed, our window pan yields in Files to avoid a double pop.
 * ==========================================================================*/
static IMP sBXNavLayoutTopIMP = NULL;
static SEL  sBXNavLayoutTopSEL = NULL;

static BOOL BXFilesPanIsLeftToRight(UIPanGestureRecognizer *g) {
    CGPoint v = [g velocityInView:[g view]];
    if (fabs(v.x) <= fabs(v.y)) return NO;   /* horizontal dominant only */
    return v.x > 0;                          /* left -> right */
}

static Class BXFilesNativePanDelegateClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "BXFilesNativePanDelegate", 0);
        if (!cls) return;
        class_addProtocol(cls, @protocol(UIGestureRecognizerDelegate));

        IMP beginIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            @try {
                if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
                UINavigationController *nav = objc_getAssociatedObject(g, &kBXFilesNavRefKey);
                if (!nav || [[nav viewControllers] count] < 2) return NO;
                /* Left edge belongs to the stock interactivePopGestureRecognizer:
                 * leave the native side swipe fully intact. */
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:[g view]];
                if (p.x < kBXEdgeBand) return NO;
                if (!BXFilesPanIsLeftToRight((UIPanGestureRecognizer *)g)) return NO;
                UIGestureRecognizer *ipg = nil;
                @try { ipg = [nav interactivePopGestureRecognizer]; } @catch (NSException *e) { }
                if (ipg && ([ipg state] == UIGestureRecognizerStateBegan ||
                            [ipg state] == UIGestureRecognizerStateChanged)) return NO;
                BXVerboseLog(@"v60: files native pan shouldBegin YES");
                return YES;
            } @catch (NSException *e) { return NO; }
        });
        class_addMethod(cls, @selector(gestureRecognizerShouldBegin:), beginIMP, "B@:@");

        IMP simIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g,
                                                       UIGestureRecognizer *o) {
            return YES;   /* coexist with list scroll pans */
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:),
                        simIMP, "B@:@@");
        objc_registerClassPair(cls);
    });
    return cls;
}

static void BXInstallFilesNativePanOnTopVC(UINavigationController *nav) {
    if (!BXIsFilesApp()) return;
    if (![nav isKindOfClass:[UINavigationController class]]) return;
    UIViewController *top = nil;
    @try { top = [nav topViewController]; } @catch (NSException *e) { return; }
    if (!top || ![top isViewLoaded]) return;
    NSArray *stack = nil;
    @try { stack = [nav viewControllers]; } @catch (NSException *e) { return; }
    if (stack.count == 0 || top == [stack objectAtIndex:0]) return;  /* root: nothing to pop */
    UIView *v = [top view];
    if (!v) return;
    if (objc_getAssociatedObject(v, &kBXFilesNativePanKey)) return;  /* once per top view */

    id target = nil;
    SEL action = NSSelectorFromString(@"handleNavigationTransition:");
    @try { target = [[nav interactivePopGestureRecognizer] delegate]; }
    @catch (NSException *e) { target = nil; }
    if (!target || ![target respondsToSelector:action]) {
        @try { target = [nav valueForKey:@"_cachedInteractionController"]; }
        @catch (NSException *e) { target = nil; }
    }
    if (!target || ![target respondsToSelector:action]) {
        BXLog(@"v60: files native pop target unavailable - keep window pan");
        return;
    }

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:target
                                                                          action:action];
    [pan setDelegate:(id)BXFilesNativePanDelegateClass()];
    objc_setAssociatedObject(pan, &kBXFilesNavRefKey, nav, OBJC_ASSOCIATION_ASSIGN);
    [v addGestureRecognizer:pan];
    objc_setAssociatedObject(v, &kBXFilesNativePanKey, pan,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    sBXFilesNativePanInstalled = YES;
    BXLog(@"v60: files native pan installed on %@ target=%@",
          NSStringFromClass([top class]), NSStringFromClass([target class]));
}

static void BXFilesSwizzleNav(void) {
    Class cls = [UINavigationController class];
    SEL sel = NSSelectorFromString(@"_layoutTopViewController");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        BXLog(@"v60: _layoutTopViewController not found - keep window pan");
        return;
    }
    sBXNavLayoutTopSEL = sel;
    sBXNavLayoutTopIMP = method_getImplementation(m);
    IMP newIMP = imp_implementationWithBlock(^(UINavigationController *me) {
        if (sBXNavLayoutTopIMP)
            ((void (*)(id, SEL))sBXNavLayoutTopIMP)(me, sBXNavLayoutTopSEL);
        /* v65.1: total control runs in EVERY app; the Files-only logic below
         * still checks its own scope before installing the native pan. */
        UIViewController *topVC = nil;
        @try { topVC = [me topViewController]; } @catch (NSException *e) { }
        BXSuppressPanCakeAssociatedOnVC(topVC);
        /* v67: a pushed page attaches fresh third-party recognizers. Re-apply
         * the authoritative gate on the new top view so master/list changes
         * hold for every page, not just the one visible at toggle time. */
        BXGateThirdPartyGesturesNow();
        BXInstallFilesNativePanOnTopVC(me);
    });
    method_setImplementation(m, newIMP);
    BXLog(@"v60: swizzled UINavigationController _layoutTopViewController");
}

/*
 * v19: apps such as Xiaohongshu ship their OWN full-screen global back pan
 * (not the stock UIScreenEdgePanGestureRecognizer). Our global pan lives on
 * the window and recognizes on the same touch, so the app pops one level and
 * we pop another -> the two gestures fight and pages jump two levels / feel
 * stuck. When such an app gesture is active along the finger's responder
 * chain, yield to it: the app performs its native back and we do nothing.
 * Direction check keeps ordinary horizontal drags/tab pans from triggering a
 * false yield.
 */
static CFAbsoluteTime sAppNativePanAt = 0;

static BOOL BXAppNativeBackPanActive(UIPanGestureRecognizer *ours, UIView *view) {
    /* v20/v27: in Messages the cell's rightward swipe is "pin/edit", not a
     * back. Never mistake it for an app-native back or we yield and lose the
     * swipe entirely. Our back wins there instead (see delegate below).
     * v31 omitted this line -> Messages global back broke; restored in v32. */
    if (BXIsMessagesApp()) return NO;

    /* v58 - diagnostic: log whether a Files-app pan would be (mis)taken for
     * an app-native back. Behaviour unchanged (still yields) so this version
     * only observes; the log tells us whether the yield is what kills Files. */
    if (BXIsFilesApp()) BXVerboseLog(@"v58: files entering app-native-back-yield probe");

    /* v42 - Bilibili's player pan is not a back gesture: never yield to it,
     * otherwise the global right-swipe back is swallowed on the video page
     * (field-confirmed in BXEdgeSwipeBack.log). Scoped to Bilibili only. */
    if (BXIsBilibiliApp()) {
        BXVerboseLog(@"v42: bilibili - skip app-native-back yield");
        return NO;
    }

    /* v73: Sileo 三级页的 cell 右滑 pan 不是返回，跳过让位以免返回失效。 */
    if (BXIsSileoApp()) {
        BXVerboseLog(@"v73: sileo - skip app-native-back yield");
        return NO;
    }

    UIView *v = view;
    int depth = 0;
    while (v && depth++ < 24) {
        NSArray *gs = [v gestureRecognizers] ?: @[];
        for (UIGestureRecognizer *g in gs) {
            if (g == ours) continue;
            if (objc_getAssociatedObject(g, &kBXPanKey)) continue;   /* one of ours on the window */
            if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            /* v39: skip ONLY the real stock interactivePopGestureRecognizer.
             * Previously BXIsSystemBackGesture() also skipped an app's own
             * UIScreenEdgePanGestureRecognizer (Bilibili player). Now that
             * simIMP coexists with such pans, we must still yield when that
             * app pan is actively dragging a back - otherwise two back steps.
             * An edge pan merely existing (not dragging) won't pass the
             * state + translation check below, so no false yield. */
            BOOL realStockPop = NO;
            @try {
                id top = BXTopViewController();
                UINavigationController *nav = BXFindNav(top, 0);
                if (nav && g == [nav interactivePopGestureRecognizer]) realStockPop = YES;
            } @catch (NSException *e) { /* ignore */ }
            if (realStockPop) continue;                              /* stock pop handled elsewhere */
            UIGestureRecognizerState s = [g state];
            if (s != UIGestureRecognizerStateBegan && s != UIGestureRecognizerStateChanged) continue;
            if ([v isKindOfClass:[UIScrollView class]] &&
                g == [(UIScrollView *)v panGestureRecognizer]) continue;  /* list scroll */
            UIPanGestureRecognizer *pg = (UIPanGestureRecognizer *)g;
            CGPoint tr = [pg translationInView:v];
            if (tr.x > 10.0 && tr.x >= fabs(tr.y) * 0.8) {
                BXVerboseLog(@"yield: app native back pan %@ state=%ld tx=%.1f on %@",
                      NSStringFromClass([g class]), (long)s, tr.x, NSStringFromClass([v class]));
                return YES;
            }
        }
        v = [v superview];
    }
    return NO;
}

static UIView *BXHitViewAtPoint(UIView *root, CGPoint pInRoot) {
    if (!root) return nil;
    @try {
        return [root hitTest:pInRoot withEvent:nil];
    } @catch (NSException *e) {
        return nil;
    }
}

/* v64: photo viewer (Weibo / Photos image zoom). Detect an image pager by its
 * two unambiguous shape signatures along the hit-view chain: a wide paging
 * scroll view, or a zoomed scroll view. A mere pinch recognizer is deliberately
 * NOT enough (maps / WKWebView also pinch -> would break WeChat/QQ). */
static BOOL BXInPhotoViewerAtPoint(UIView *root, CGPoint pInRoot) {
    UIView *v = BXHitViewAtPoint(root, pInRoot);
    NSInteger guard = 0;
    while (v && guard++ < 24) {
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            BOOL pagingWide = [sv isPagingEnabled] &&
                              sv.contentSize.width > CGRectGetWidth(sv.bounds) * 1.2;
            CGFloat zoom = 1.0;
            if ([sv respondsToSelector:@selector(zoomScale)]) zoom = [sv zoomScale];
            if (pagingWide || zoom > 1.01) {
                BXVerboseLog(@"v64: photo-viewer scroll %@ paging=%d zoom=%.2f",
                      NSStringFromClass([v class]), pagingWide, zoom);
                return YES;
            }
        }
        v = [v superview];
    }
    return NO;
}

/* v40: convert a point from a view's own coordinates into SCREEN physical
 * coordinates. A full-screen video player can put its pan host view / window
 * under a non-identity transform (mirror/rotate); translationInView: then
 * reports directions in that transformed space, so a real left-to-right swipe
 * shows up as tx<0 and global back is rejected (field log 34: start x=291,
 * tx=-221 on the video page while the same gesture worked on plain pages).
 * Screen coordinates are transform-independent. On an ordinary page the
 * window transform is identity, so screen delta == translationInView exactly
 * and the original v19 feel is unchanged. */
static CGPoint BXScreenPoint(UIView *view, CGPoint pInView) {
    if (!view) return pInView;
    @try {
        if ([view respondsToSelector:@selector(convertPoint:toCoordinateSpace:)]) {
            return [view convertPoint:pInView
                    toCoordinateSpace:[[UIScreen mainScreen] coordinateSpace]];
        }
    } @catch (NSException *e) { /* fall through */ }
    return pInView;
}

/* v30: keyboard yield that covers BOTH the system keyboard window and
 * third-party IME keys (WeChat Input delete-key slide-up), without the v28
 * over-broad substring scan that killed Bilibili global back.
 *
 * v29 used NSClassFromString(@"UITextEffectsWindow") + isKindOfClass, but that
 * private class often resolves to nil inside the host app process, so the
 * check never fired (field log: zero "skip keyboard" lines). Compare the
 * object's actual class name instead - reliable for private classes.
 *
 * No substring matching, no UITextField/UITextView check (those are ordinary
 * inputs - matching them is exactly what broke Bilibili). */
static BOOL BXIsKeyboardWindow(UIView *v) {
    UIWindow *w = nil;
    if ([v isKindOfClass:[UIWindow class]]) {
        w = (UIWindow *)v;
    } else {
        w = [v window];
    }
    if (!w) return NO;
    NSString *wn = NSStringFromClass([w class]);
    return [wn isEqualToString:@"UITextEffectsWindow"] ||
           [wn isEqualToString:@"UIRemoteKeyboardWindow"] ||
           [wn isEqualToString:@"UIKeyboardWindow"];
}

static BOOL BXIsKeyboardInputChain(UIView *v) {
    if (!v) return NO;
    /* 1) keyboard / remote-keyboard window (exact class name of the object) */
    if (BXIsKeyboardWindow(v)) return YES;
    /* 2) third-party IME keys live inside UIInputView subclasses. Class
     *    hierarchy check on the touch view, only 6 levels up - never a
     *    substring scan, never a plain text field/text view. */
    Class inputViewClass = [UIInputView class];
    int depth = 0;
    for (UIView *x = v; x && depth++ < 6; x = [x superview]) {
        if (inputViewClass && [x isKindOfClass:inputViewClass]) return YES;
    }
    return NO;
}

/*
 * One gesture = exactly one level back, matching a real home-indicator tap:
 *   pop one nav level -> dismiss one presented VC -> webview back one page
 *   -> already at root: go home.
 * No delayed "did the page move?" probe: that probe mis-reads the in-flight
 * pop animation and fires a second back, which is what skipped levels.
 */
static void BXPerformBack(BOOL isGlobal) {
    if (BXTransitionInFlight()) {
        BXVerboseLog(@"back: skip, system transition already in flight");
        return;
    }

    /* NOTE: the system interactive pop is now suppressed in
     * gestureRecognizerShouldBegin: (as soon as our global pan starts), not
     * here. Suppressing it after the gesture ended was too late: the system
     * had already claimed the swipe and popped its own level. */

    UIWindow *window = BXKeyWindow();

    /* Which page was under the finger when the gesture began? */
    id hitVC = objc_getAssociatedObject(sCurrentPan, &kBXHitVCKey);
    if (!hitVC || [hitVC isKindOfClass:[NSNull class]]) hitVC = BXTopViewController();

    UINavigationController *nav = BXNavForViewController(hitVC);
    if (BXIsFilesApp()) {
        BXVerboseLog(@"v58: files back global=%d hitVC=%@ nav=%@ stack=%lu top=%@",
              isGlobal, NSStringFromClass([hitVC class]),
              NSStringFromClass([nav class]),
              (unsigned long)(nav ? nav.viewControllers.count : 0),
              NSStringFromClass([[nav topViewController] class]));
    }
    if (nav && nav.viewControllers.count > 1) {
        sOurPopAt = CFAbsoluteTimeGetCurrent();
        /* v18: no animated pop. iOS's own pop animation blocks touches for its
         * full duration and made the first -> second back feel stuck. The stack
         * change is instant; the short fade layer animation is purely visual. */
        BXQuickBackAnimation(nav.view, kCATransitionFade, nil);
        [nav popViewControllerAnimated:NO];
        BXVerboseLog(@"back: nav pop one level (quick fade) -> %@",
              NSStringFromClass([[nav topViewController] class]));
        return;
    }

    id top = BXTopViewController();
    if ([top isKindOfClass:[UIViewController class]] && [top presentingViewController]) {
        sOurPopAt = CFAbsoluteTimeGetCurrent();
        UIViewController *uivc = (UIViewController *)top;
        UIView *container = uivc.view.superview ?: uivc.view;
        BXQuickBackAnimation(container, kCATransitionFade, nil);
        [uivc dismissViewControllerAnimated:NO completion:nil];
        BXVerboseLog(@"back: dismiss one presented VC (quick fade)");
        return;
    }

    if (BXWKWebGoBack(window, 0)) {
        BXVerboseLog(@"back: webview go back one page");
        return;
    }

    /*
     * At the top level. Only the right-edge (edge) gesture goes home, matching
     * the tweak's original "go home from top level" promise. The global
     * left->right gesture deliberately stops here: in the field it overlapped
     * the system pop and produced two levels in one swipe (e.g. closing a
     * comment sheet AND returning to the desktop).
     */
    if (!isGlobal) {
        UIApplication *app = [UIApplication sharedApplication];
        SEL suspendSel = NSSelectorFromString(@"suspend");
        if (app && [app respondsToSelector:suspendSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [app performSelector:suspendSel];
#pragma clang diagnostic pop
            BXVerboseLog(@"back: at root, go home");
        } else {
            BXVerboseLog(@"back: at root, no home selector available");
        }
    } else {
        BXVerboseLog(@"back: at root, global stop (no go-home)");
    }
}

/* ---------------- delegate ---------------- */

static Class BXDelegateClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "BXEdgePanV3Delegate", 0);
        if (!cls) return;
        class_addProtocol(cls, @protocol(UIGestureRecognizerDelegate));

        IMP beginIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            @try {
                if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
                NSNumber *modeNum = objc_getAssociatedObject(g, &kBXModeKey);
                NSInteger mode = modeNum ? [modeNum integerValue] : kBXModeEdge;
                BXVerboseLog(@"v37: shouldBegin enter mode=%ld", (long)mode);
                BOOL enabled = (mode == kBXModeGlobal) ? BXGlobalEnabled() : BXEdgeEnabled();
                if (!enabled) { BXVerboseLog(@"diag41: shouldBegin NO disabled mode=%ld", (long)mode); return NO; }

                /* v60: in the Files app, the native nav pan (PanCake-style
                 * handleNavigationTransition:) drives the pop for LEFT->RIGHT
                 * swipes. Only our GLOBAL window pan has the same direction, so
                 * only it stands down here to avoid a double pop. The EDGE pan
                 * (right edge, RIGHT->LEFT) is a different direction and never
                 * conflicts with the native pan, so it keeps the v42 behaviour.
                 * If native install failed, sBXFilesNativePanInstalled stays NO
                 * and BOTH window pans remain the original fallback. */
                if (BXIsFilesApp() && sBXFilesNativePanInstalled &&
                    mode == kBXModeGlobal) {
                    BXVerboseLog(@"v60: files global window-pan yields to native nav pan");
                    return NO;
                }

                UIView *view = [g view];
                CGFloat width = CGRectGetWidth(view.bounds);
                if (width < 40) { BXVerboseLog(@"diag41: shouldBegin NO narrow width=%.1f", width); return NO; }
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:view];

                /* v30: check BOTH the pan's window and the exact touch point.
                 * The keyboard window check catches swipes starting on the
                 * keyboard; the hit view check catches third-party IME keys
                 * whose views are UIInputView subclasses. Ordinary comment /
                 * search text views are NOT matched (Bilibili stays working). */
                if (BXIsKeyboardInputChain(view)) {
                    BXVerboseLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([view class]));
                    if (BXIsFilesApp()) BXVerboseLog(@"v58: files blocked by keyboard/input chain view");
                    return NO;
                }
                UIView *kbHit = BXHitViewAtPoint(view, p);
                if (kbHit && kbHit != view && BXIsKeyboardInputChain(kbHit)) {
                    BXVerboseLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([kbHit class]));
                    if (BXIsFilesApp()) BXVerboseLog(@"v58: files blocked by keyboard/input chain hit");
                    return NO;
                }

                /* v64: photo viewer (Weibo/Photos image zoom). Let the app own
                 * the touch so left->right flips the photo instead of dismissing
                 * the viewer as a back. Bilibili and Files are excluded so their
                 * (already fixed) back behaviour stays untouched; edge mode too. */
                if (mode == kBXModeGlobal && !BXIsBilibiliApp() &&
                    !BXIsFilesApp() &&
                    BXInPhotoViewerAtPoint(view, p)) {
                    BXVerboseLog(@"v64: skip global back in photo viewer");
                    return NO;
                }

                objc_setAssociatedObject(g, &kBXStartKey, [NSValue valueWithCGPoint:p],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                /* v40: also remember the physical screen start point. */
                objc_setAssociatedObject(g, &kBXStartScreenKey,
                                         [NSValue valueWithCGPoint:BXScreenPoint(view, p)],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                /* New physical gesture: clear the "already decided" flag so
                 * this swipe can fire again. */
                objc_setAssociatedObject(g, &kBXConsumedKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);

                /* Record the exact VC under the finger. This is the page the
                 * user is actually looking at; the nav owning it is the one we
                 * must pop (never guess from window.rootViewController). */
                UIViewController *hitVC = BXViewControllerAtPoint(view, p, view);
                objc_setAssociatedObject(g, &kBXHitVCKey, hitVC ?: [NSNull null],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);

                /* v58 - Bilibili comment/intro sheet: the user wants EVERY
                 * gesture inside the sheet handled by Bilibili itself (left-
                 * right flips comment<->intro, downward swipe dismisses it).
                 * Yield the whole touch so the app owns both. Only the exact
                 * LEAF VC decides; the video page STPlayerController is NOT a
                 * sheet leaf, so it keeps the untouched v42 global back and
                 * right-edge back. After the app dismisses the sheet, the next
                 * swipe lands on the video page and returns normally. */
                if (mode == kBXModeGlobal && BXIsBilibiliApp()) {
                    NSString *leaf = nil;
                    BOOL sheet = BXIsBiliSheetLeaf(hitVC, &leaf);
                    if (sheet) {
                        BXVerboseLog(@"v58: bili sheet leaf=%@ - full yield to app", leaf ?: @"?");
                        return NO;
                    }
                    BXVerboseLog(@"v58: bili leaf=%@ not sheet - keep v42 back", leaf ?: @"?");
                }

                /* Remember the list under the start point and its offset, so
                 * at the end we can tell a real scroll from a back swipe. */
                UIScrollView *sv = BXScrollViewUnderPoint(view, p, view, 0);
                if (sv) {
                    objc_setAssociatedObject(g, &kBXScrollViewKey, sv,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(g, &kBXStartOffsetKey,
                                             [NSValue valueWithCGPoint:[sv contentOffset]],
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                } else {
                    objc_setAssociatedObject(g, &kBXScrollViewKey, nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(g, &kBXStartOffsetKey, nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }

                BOOL ok = YES;
                if (mode == kBXModeEdge) {
                    CGFloat band = MIN(kBXEdgeBand, width * 0.4);
                    ok = (p.x >= width - band);
                    BXVerboseLog(@"shouldBegin edge x=%.1f width=%.1f band=%.1f ok=%d",
                                            p.x, width, band, ok);
                } else {
                    BXVerboseLog(@"shouldBegin global x=%.1f y=%.1f", p.x, p.y);
                }
                BXVerboseLog(@"diag41: shouldBegin result mode=%ld ok=%d x=%.1f y=%.1f view=%@",
                      (long)mode, ok, p.x, p.y, NSStringFromClass([view class]));
                if (BXIsFilesApp()) {
                    BXVerboseLog(@"v58: files shouldBegin mode=%ld ok=%d hitVC=%@ view=%@",
                          (long)mode, ok, NSStringFromClass([hitVC class]),
                          NSStringFromClass([view class]));
                }
                return ok;
            } @catch (NSException *e) {
                BXVerboseLog(@"shouldBegin exception: %@", e);
                return NO;
            }
        });
        class_addMethod(cls, @selector(gestureRecognizerShouldBegin:), beginIMP, "B@:@");

        /* Stay simultaneous with scroll views so we still receive pans that
         * begin on a list - BXHandlePan's direction filter then rejects the
         * vertical scroll. But never run together with the stock back gesture:
         * that is exactly what produced two levels in one swipe. */
        IMP simIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            @try {
                /* diag41: log the competing recognizer on BOTH our pans so we
                 * can tell what B站's video page is actually doing. No behavior
                 * change: this is observation only. */
                /* Only pan-class competitors matter here. Logging every tap
                 * would flood the file and the synchronous file IO could hurt
                 * the swipe feel - which must stay exactly as v40. */
                if ([o isKindOfClass:[UIPanGestureRecognizer class]]) {
                    BXVerboseLog(@"diag41: simQUERY ours=%@ other=%@ otherState=%ld",
                          NSStringFromClass([g class]), NSStringFromClass([o class]), (long)[o state]);
                }
                /* v39 - ROOT CAUSE of the Bilibili vertical-video global-back
                 * failure (field log 33: global shouldBegin passed at x=228 but
                 * ZERO Changed callbacks arrived => our pan was cancelled).
                 * The old BXIsSystemBackGesture() treated ANY
                 * UIScreenEdgePanGestureRecognizer as "the stock pop" and we
                 * returned NO (mutual exclusion). Bilibili's video player
                 * installs its OWN edge pan (also a UIScreenEdgePanGesture-
                 * Recognizer) for full-screen back. Because both our window
                 * pan and the app's edge pan wanted the same left-to-right
                 * touch and we refused to coexist, iOS let the app's pan win
                 * and CANCELLED ours -> no Changed, no back. Right-to-left
                 * swipes don't interest that edge pan, so our pan survived
                 * (they show up as tx<0). Comments/live pages lack that edge
                 * pan, so global back worked there. Exactly the symptom.
                 *
                 * Fix: only stay mutually exclusive with the REAL stock
                 * interactivePopGestureRecognizer of the visible nav (that is
                 * what prevents the historic two-level pop). Any OTHER edge
                 * pan - the app's own - is allowed to coexist. We still fire
                 * at most one back via kBXConsumedKey + BXTransitionInFlight,
                 * and if the app's own back pan is actively dragging we yield
                 * to it in BXAppNativeBackPanActive, so no double pop. */
                if ([o isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) {
                    BOOL isRealStockPop = NO;
                    @try {
                        id top = BXTopViewController();
                        UINavigationController *nav = BXFindNav(top, 0);
                        if (nav && o == [nav interactivePopGestureRecognizer]) {
                            isRealStockPop = YES;
                        }
                    } @catch (NSException *e) { /* ignore */ }
                    if (isRealStockPop) {
                        BXVerboseLog(@"diag41: simRESULT EXCLUSIVE(stock pop) other=%@", NSStringFromClass([o class]));
                        return NO;   /* keep stock pop exclusive */
                    }
                    BXVerboseLog(@"v39: coexist with app edge pan %@",
                          NSStringFromClass([o class]));
                    return YES;                      /* app's own pan: coexist */
                }
                if (BXIsSystemBackGesture(o)) return NO;

                /* v83: Sileo 插件包单元格的普通右滑 pan 不是返回手势，却会
                 * 与窗口全局 pan 竞争。只有它已经向右横向开始拖动时才临时让
                 * 它退出这次竞争；列表滚动 pan、文字长按和其他 Sileo 页面不动。 */
                if (BXIsSileoApp() && BXIsSileoPackageCellView([o view]) &&
                    [o isKindOfClass:[UIPanGestureRecognizer class]]) {
                    UIView *ov = [o view];
                    BOOL isScrollPan = NO;
                    if ([ov isKindOfClass:[UIScrollView class]])
                        isScrollPan = (o == [(UIScrollView *)ov panGestureRecognizer]);
                    UIGestureRecognizerState os = [o state];
                    CGPoint ot = [(UIPanGestureRecognizer *)o translationInView:ov];
                    BOOL activeRightPan = (os == UIGestureRecognizerStateBegan ||
                                           os == UIGestureRecognizerStateChanged) &&
                                          ot.x > 4.0 && ot.x >= fabs(ot.y) * 0.8;
                    if (!isScrollPan && activeRightPan) {
                        BXVerboseLog(@"v83: sileo package-cell pan yields to global back");
                        [o setEnabled:NO];
                        UIGestureRecognizer *weakO = o;
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                                       dispatch_get_main_queue(), ^{
                            [weakO setEnabled:YES];
                        });
                    }
                    return YES;
                }

                /* v32: only the Messages cell "pin" pan may be suppressed.
                 * v31 disabled EVERY non-scroll gesture here, which also
                 * killed the compose field's tap / long-press (field would
                 * not open) and disturbed our own back pan. Now we touch a
                 * recognizer ONLY if it is a pan attached to a table/collection
                 * cell (that is the pin gesture). Taps, long-presses, text
                 * input gestures and scroll pans are never modified. */
                if (BXIsMessagesApp()) {
                    if ([o isKindOfClass:[UIPanGestureRecognizer class]]) {
                        UIView *ov = [o view];
                        BOOL isScrollPan = NO;
                        if ([ov isKindOfClass:[UIScrollView class]]) {
                            isScrollPan = (o == [(UIScrollView *)ov panGestureRecognizer]);
                        }
                        if (!isScrollPan) {
                            BOOL onCell = NO;
                            UIView *v = ov;
                            int depth = 0;
                            while (v && depth++ < 6) {
                                if ([v isKindOfClass:[UITableViewCell class]] ||
                                    [v isKindOfClass:[UICollectionViewCell class]]) {
                                    onCell = YES;
                                    break;
                                }
                                v = [v superview];
                            }
                            if (onCell) {
                                UIGestureRecognizerState os = [o state];
                                if (os == UIGestureRecognizerStateBegan || os == UIGestureRecognizerStateChanged) {
                                    BXVerboseLog(@"messages: suppress gesture %@ state=%ld",
                                          NSStringFromClass([o class]), (long)os);
                                    [o setEnabled:NO];
                                    UIGestureRecognizer *weakO = o;
                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                                                   dispatch_get_main_queue(), ^{
                                        [weakO setEnabled:YES];
                                    });
                                }
                            }
                        }
                    }
                    return YES;
                }
            } @catch (NSException *e) {
                /* ignore */
            }
            return YES;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:),
                        simIMP, "B@:@@");

        /* No failure dependency in either direction. Declaring both
         * "require failure of" and "be required to fail by" for the same
         * system gesture is a circular dependency that UIKit resolves
         * arbitrarily. Mutual exclusion in shouldRecognizeSimultaneously +
         * disabling the stock pop at shouldBegin is deterministic. */
        IMP reqIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return NO;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRequireFailureOfGestureRecognizer:),
                        reqIMP, "B@:@@");

        IMP beReqIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return NO;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldBeRequiredToFailByGestureRecognizer:),
                        beReqIMP, "B@:@@");

        objc_registerClassPair(cls);
    });
    return cls;
}

static id BXDelegate(void) {
    static id delegate = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = BXDelegateClass();
        if (c) delegate = [[c alloc] init];
    });
    return delegate;
}

/* ---------------- gesture action ---------------- */

static void BXHandlePan(UIPanGestureRecognizer *pan) {
    /* Fire as soon as the finger travels far enough (Changed), so the page
     * starts returning while the finger is still moving - like the system's
     * interactive pop, which tracks the finger instead of waiting for lift-off.
     * Ended stays as a fallback for slow swipes that never reach the threshold
     * until release. One physical gesture = at most one back (kBXConsumedKey). */
    UIGestureRecognizerState st = pan.state;

    /* diag41: record Began / Cancelled / Failed BEFORE the state filter.
     * Began = the touch DID reach our recognizer.
     * Cancelled/Failed = our recognizer lost the competition to another
     * gesture (or its view was removed) - this is the direct evidence that
     * distinguishes "competition lost" from "direction gate rejected". */
    NSNumber *_diagMode = objc_getAssociatedObject(pan, &kBXModeKey);
    long _diagM = _diagMode ? [_diagMode integerValue] : -1;
    if (st == UIGestureRecognizerStateBegan) {
        BXVerboseLog(@"diag41: pan BEGAN mode=%ld touch reached our recognizer", _diagM);
        if (BXIsFilesApp()) BXVerboseLog(@"v58: files pan BEGAN mode=%ld", _diagM);
        return;
    }
    if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        CGPoint _dt = [pan translationInView:[pan view]];
        BXVerboseLog(@"diag41: pan TERMINATED mode=%ld state=%ld tx=%.1f ty=%.1f (COMPETITION LOST)",
              _diagM, (long)st, _dt.x, _dt.y);
        if (BXIsFilesApp()) BXVerboseLog(@"v58: files pan TERMINATED state=%ld tx=%.1f",
                                  (long)st, _dt.x);
        return;
    }
    if (st != UIGestureRecognizerStateChanged && st != UIGestureRecognizerStateEnded) return;

    /* v37: unconditional entry trace. v36's log had shouldBegin but no
     * Changed/Ended line at all on the short-video page, so we could not tell
     * whether the pan was cancelled by a competing recognizer or rejected by
     * the direction gate. This line makes that visible. */
    NSNumber *_dbgMode = objc_getAssociatedObject(pan, &kBXModeKey);
    CGPoint _dbgT = [pan translationInView:[pan view]];
    CGPoint _dbgNow = BXScreenPoint([pan view], [(UIPanGestureRecognizer *)pan locationInView:[pan view]]);
    NSValue *_dbgSS = objc_getAssociatedObject(pan, &kBXStartScreenKey);
    CGPoint _dbgS = _dbgSS ? [_dbgSS CGPointValue] : _dbgNow;
    CGPoint _dbgScreenDelta = CGPointMake(_dbgNow.x - _dbgS.x, _dbgNow.y - _dbgS.y);
    BXVerboseLog(@"v40: pan in mode=%ld st=%ld tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f",
          (long)(_dbgMode ? [_dbgMode integerValue] : -1), (long)st,
          _dbgT.x, _dbgT.y, _dbgScreenDelta.x, _dbgScreenDelta.y);

    /* Already made a decision for this gesture (fired a back or skipped a
     * scroll) - ignore every later Changed/Ended callback from the same swipe. */
    if (objc_getAssociatedObject(pan, &kBXConsumedKey)) return;

    sCurrentPan = pan;
    NSNumber *modeNum = objc_getAssociatedObject(pan, &kBXModeKey);
    NSInteger mode = modeNum ? [modeNum integerValue] : kBXModeEdge;
    BOOL isGlobal = (mode == kBXModeGlobal);

    if (isGlobal ? !BXGlobalEnabled() : !BXEdgeEnabled()) return;

    UIView *view = [pan view];
    if (!view) return;

    CGPoint t = [pan translationInView:view];
    CGPoint v = [pan velocityInView:view];
    NSValue *startValue = objc_getAssociatedObject(pan, &kBXStartKey);
    CGPoint start = startValue ? [startValue CGPointValue] : [pan locationInView:view];

    /* v40: for GLOBAL mode judge direction/distance in physical SCREEN space.
     * A full-screen video window can carry a transform, in which case t.x has
     * the wrong sign even though the finger really moved left-to-right. Screen
     * delta is transform-immune. On normal pages sd == t, so the v19 feel is
     * byte-for-byte unchanged. EDGE mode keeps the original in-view math. */
    CGPoint sd = t;
    CGPoint sv = v;
    NSValue *ssVal = objc_getAssociatedObject(pan, &kBXStartScreenKey);
    if (isGlobal && ssVal) {
        CGPoint nowScreen = BXScreenPoint(view, [(UIPanGestureRecognizer *)pan locationInView:view]);
        CGPoint sStart = [ssVal CGPointValue];
        sd = CGPointMake(nowScreen.x - sStart.x, nowScreen.y - sStart.y);
        /* velocity is a vector: transform its x by the same horizontal sign
         * the window applies, derived from screen dx vs view tx. */
        if (fabs(t.x) > 4.0) {
            sv.x = (sd.x >= 0) ? fabs(v.x) : -fabs(v.x);
        }
    }

    /* Direction must be horizontal. On Changed use only the strict distance
     * gate (never the velocity shortcut) so a twitchy list scroll can't fire
     * mid-swipe; on Ended keep the original short-travel + speed feel. */
    CGPoint d = isGlobal ? sd : t;
    BOOL horizontal = (fabs(d.y) <= fabs(d.x) * kBXDirectionRatio + 8.0);
    /* v83: 只在 Sileo 插件包单元格上缩短全局返回触发距离，解决从屏幕中间、
     * 尤其手指落在标题/描述文字上时短滑不灵敏；其他页面阈值完全不变。 */
    BOOL sileoPackageCell = isGlobal &&
                            BXIsSileoPackageCellView(BXHitViewAtPoint(view, start));
    CGFloat trigDist = BXTriggerDistance() * (sileoPackageCell ? 0.82 : 1.0);
    CGFloat changedDist = BXChangedTriggerDist() * (sileoPackageCell ? 0.72 : 1.0);
    BOOL dirOK = isGlobal ? (d.x >= trigDist * 0.55)
                          : (d.x <= -trigDist * 0.55);
    BOOL enough;
    if (st == UIGestureRecognizerStateChanged) {
        /* v15: fire earlier on Changed so a quick short swipe is not dropped.
         * Still requires horizontal dominance (checked below), so scrolling a
         * list cannot fire this. */
        enough = dirOK && (fabs(d.x) >= changedDist);
    } else {
        CGFloat velocityGate = kBXVelocityGate * (sileoPackageCell ? 0.80 : 1.0);
        BOOL fastEnough = isGlobal ? (sv.x >= velocityGate) : (v.x <= -velocityGate);
        enough = dirOK && (fabs(d.x) >= trigDist || fastEnough);
    }

    if (!isGlobal && startValue) {
        CGFloat band = MIN(kBXEdgeBand, CGRectGetWidth(view.bounds) * 0.4);
        if (start.x < CGRectGetWidth(view.bounds) - band) enough = NO;
    }

    /* A real back swipe on a list leaves contentOffset alone; an actual scroll
     * moves it. If the list under the finger scrolled, this gesture is a scroll
     * - consume it so neither this Changed nor the later Ended fires a back.
     *
     * v35: judge only the axis that matters for THIS gesture. A back swipe is
     * horizontal, so only a HORIZONTAL contentOffset change can mean a real
     * horizontal scroll that should win. Vertical jitter is irrelevant here:
     * short-video feeds (Bilibili's video feed, swipeback-29.log) leave a
     * vertical scroll container whose contentOffset.y drifts 7-25px during a
     * horizontal back swipe; summing |dx|+|dy| mistook that for a scroll and
     * swallowed every back swipe on the video page (while comments/live, which
     * have no such drifting container, still worked). Pure vertical scrolling
     * is already rejected by the horizontal-dominance gate above, so ignoring
     * dy here loses no protection. */
    if (isGlobal) {
        /* v37 - root cause of "Bilibili short-video global back still dead":
         * contentOffset drift is NOT a reliable scroll signal on a full-screen
         * video feed. The feed sits in a nested paging scroll view whose
         * contentOffset.x shifts a few points whenever the app's own pan
         * reacts to the SAME left-to-right touch. Every v19..v36 variant of
         * this check (|dx|+|dy|>6, movedX>12, v36's clearlyHorizontalBack)
         * swallowed those swipes on the video page while comments/live pages
         * kept working. Pure vertical scrolling is already rejected by the
         * horizontal+dirOK gate above (t.x must be >= 28 and horizontal), so
         * this contentOffset check adds no protection - only regressions.
         * Keep the observation in the log, but never consume a global swipe
         * because of it. Edge mode is untouched (no app pan there). */
        UIScrollView *sv = objc_getAssociatedObject(pan, &kBXScrollViewKey);
        NSValue *startOffValue = objc_getAssociatedObject(pan, &kBXStartOffsetKey);
        if (sv && startOffValue) {
            CGPoint nowOff = [sv contentOffset];
            CGPoint startOff = [startOffValue CGPointValue];
            CGFloat movedX = fabs(nowOff.x - startOff.x);
            CGFloat movedY = fabs(nowOff.y - startOff.y);
            if (movedX > 12.0 || movedY > 12.0) {
                BXVerboseLog(@"v37: ignore list drift for global back movedX=%.1f movedY=%.1f tx=%.1f",
                      movedX, movedY, t.x);
            }
        }
    }

    if (!horizontal || !enough) {
        /* Not there yet on Changed: leave the gesture unconsumed so a later
         * Changed (or Ended) can still fire. v16: log every rejected Ended
         * unconditionally - a dropped quick swipe was invisible before because
         * this line sat behind the debug switch, which hid the actual cause. */
        if (st == UIGestureRecognizerStateEnded) {
            BXVerboseLog(@"ignore mode=%ld st=ended h=%d e=%d start=%.1f tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f vx=%.1f vy=%.1f",
                  (long)mode, horizontal, enough, start.x, t.x, t.y, d.x, d.y, v.x, v.y);
            if (BXIsFilesApp()) BXVerboseLog(@"v58: files gate reject horizontal=%d enough=%d sdx=%.1f",
                                      horizontal, enough, d.x);
        }
        return;
    }

    /* v19: when the app is already handling the swipe with its own global
     * back pan (Xiaohongshu, etc.), let it own the gesture. Firing ours too
     * produced two levels / a stuck feel. Consume this swipe so neither this
     * Changed nor the following Ended adds a second back. The short window
     * also covers the case where the app's pan ends a moment before ours is
     * evaluated. Edge mode is untouched (no app gesture there). */
    if (isGlobal) {
        UIView *hit = BXHitViewAtPoint(view, start);
        BOOL appActive = BXAppNativeBackPanActive(pan, hit ?: view);
        CFAbsoluteTime now0 = CFAbsoluteTimeGetCurrent();
        if (!appActive && sAppNativePanAt > 0 && now0 - sAppNativePanAt < 0.20) {
            appActive = YES;
            BXVerboseLog(@"yield: app native back pan just ended dt=%.2f", now0 - sAppNativePanAt);
        }
        if (appActive) {
            sAppNativePanAt = now0;
            objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (BXIsFilesApp()) BXVerboseLog(@"v58: files YIELD to app-native-back pan - skipped");
            return;
        }
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFire < kBXBackCooldown) {
        BXVerboseLog(@"cooldown ignore dt=%.2f", now - sLastFire);
        return;
    }
    sLastFire = now;

    /* Decide once: mark consumed before performing so no later callback of
     * this same gesture can add a second level. */
    objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BXVerboseLog(@"recognize mode=%@ state=%@ tx=%.1f ty=%.1f vx=%.1f vy=%.1f startX=%.1f",
          isGlobal ? @"global" : @"edge",
          st == UIGestureRecognizerStateChanged ? @"changed" : @"ended",
          t.x, t.y, v.x, v.y, start.x);
    if (BXIsFilesApp()) BXVerboseLog(@"v58: files RECOGNIZED mode=%@ - about to BXPerformBack",
                              isGlobal ? @"global" : @"edge");

    Class haptic = objc_getClass("BXHaptic");
    if (haptic && [haptic respondsToSelector:@selector(fireIfEnabled)]) {
        ((void (*)(id, SEL))objc_msgSend)((id)haptic, @selector(fireIfEnabled));
    }

    /* Do the real one-level back directly (BXRouter +routeTap needs a tapID
     * context and was proven a no-op in the field). */
    BXVerboseLog(@"perform one-step back mode=%@", isGlobal ? @"global" : @"edge");
    BXPerformBack(isGlobal);
}

static void BXAddActionMethod(void) {
    Class cls = BXDelegateClass();
    if (!cls) return;
    IMP imp = imp_implementationWithBlock(^(id me, UIPanGestureRecognizer *pan) {
        BXHandlePan(pan);
    });
    class_addMethod(cls, @selector(bx_handlePanV3:), imp, "v@:@");
}

/* ---------------- window installation ---------------- */

static void BXInstallOnWindow(UIWindow *window) {
    if (![window isKindOfClass:[UIWindow class]]) return;
    if (objc_getAssociatedObject(window, &kBXInstalledKey)) return;

    id delegate = BXDelegate();
    if (!delegate) return;

    BOOL hasEdge = NO;
    BOOL hasGlobal = NO;
    for (UIGestureRecognizer *g in [window gestureRecognizers]) {
        if (!objc_getAssociatedObject(g, &kBXPanKey)) continue;
        NSNumber *m = objc_getAssociatedObject(g, &kBXModeKey);
        if (m && [m integerValue] == kBXModeGlobal) hasGlobal = YES;
        else hasEdge = YES;
    }

    if (!hasEdge) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
        [pan addTarget:delegate action:@selector(bx_handlePanV3:)];
        [pan setDelegate:delegate];
        /* Cancel the underlying view's touches as soon as this pan recognizes.
         * With NO, a swipe that starts on a button/cell let the button also
         * receive touchesEnded -> it fired (e.g. opening the choicy plugin page)
         * at the same time our back gesture popped a level. YES means the
         * button gets touchesCancelled instead, so a swipe only goes back.
         * A plain tap has no movement -> the pan never leaves Possible and the
         * button still works; list scrolling is driven by the scroll view's
         * OWN recognizer, which is unaffected by this flag. */
        [pan setCancelsTouchesInView:YES];
        [pan setDelaysTouchesBegan:NO];
        [pan setDelaysTouchesEnded:NO];
        objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pan, &kBXModeKey, @(kBXModeEdge), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
    }

    if (!hasGlobal) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
        [pan addTarget:delegate action:@selector(bx_handlePanV3:)];
        [pan setDelegate:delegate];
        /* See edge pan: YES stops a swipe starting on a button/cell from also
         * tapping that button. Plain taps and scroll-view scrolling unaffected. */
        [pan setCancelsTouchesInView:YES];
        [pan setDelaysTouchesBegan:NO];
        [pan setDelaysTouchesEnded:NO];
        objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pan, &kBXModeKey, @(kBXModeGlobal), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
    }

    objc_setAssociatedObject(window, &kBXInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXLog(@"installed pans on window %@ edge=%d global=%d cancelsTouches=1",
          NSStringFromClass([window class]), hasEdge, hasGlobal);
}

static void BXSweepWindows(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    for (UIWindow *w in [app windows]) BXInstallOnWindow(w);
    UIWindow *key = BXKeyWindow();
    if (key) BXInstallOnWindow(key);
    /* v66: re-apply the master OFF gate whenever windows are swept (launch,
     * app becoming active, delayed sweeps). Otherwise third-party recognizers
     * attached before the switch was flipped stay enabled. */
    BXSuppressPanCakeRecognizers();
    BXSuppressLeftPanRecognizers();
    BXSuppressThirdPartyAssociatedInWindows();
    BXGateThirdPartyGesturesNow();
}

/* v35: Path-A blacklist/whitelist editor lives in BXAppListHook.xm. */
extern void BXALInstallAppListHook(void);
/* v65.6: self-contained app list controllers (kept compiled, not used in UI). */
extern void BXALRegisterSelfControllers(void);
/* v65.8: ATL fallback - only registers when AltList.framework is truly absent. */
extern void BXALEnsureATLClass(void);
/* v66: one-tap export of OUR log as 全局返回.log (not the stock Bottom-x.log). */
extern void BXALInstallExportAction(void);

/* ---------------- v65.8: master switch drives all three providers ---------
 * The top "启用全部返回手势" switch (MasterEnabled) must be a REAL master:
 * OFF -> global-back (ours) + PanCake (system apps) + leftPan (right edge) all
 * stop; ON -> all three run. Ours already checks BXMasterEnabled() in
 * BXGlobalEnabled(). PanCake/leftPan are closed-source and read their OWN
 * preference domains, so mirror MasterEnabled into those domains and post
 * their ReloadPrefs notifications. Wired to the switch's PostNotification
 * (com.colorblack.bottomx.settings.changed), so it fires the instant the user
 * toggles. System native edge swipe is UIKit's and is never touched. */
static void BXSyncMasterToProviders(void) {
    /* v73: 插件恒启用，不再改写 PanCake / leftPan 的偏好，也不再让它们参与
     * 返回手势（运行时统一让位，见 BXGateThirdPartyGesturesNow）。 */
    BXLog(@"v65.8: master=%d -> PanCake+leftPan enabled synced (v73: providers stand down)",
          (int)BXMasterEnabled());
}

static void BXOnSettingsChanged(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object,
                                CFDictionaryRef userInfo) {
    @autoreleasepool {
        /* v67: a Darwin notify only carries a name, no payload. Refresh our
         * own domain from cfprefsd before reading, otherwise CFPreferences'
         * process-local cache can return the pre-toggle value (field log:
         * master flipped back to 1 for some processes). */
        {
            CFStringRef dom = CFStringCreateWithCString(NULL, kBXDomain.UTF8String,
                                                        kCFStringEncodingUTF8);
            if (dom) { CFPreferencesAppSynchronize(dom); CFRelease(dom); }
        }
        [[NSUserDefaults standardUserDefaults] synchronize];
        /* v71: rebuild the in-memory preference snapshot FIRST, so the sync
         * and the runtime gate below read the just-changed values. */
        BXRefreshPrefsCache();
        BXSyncMasterToProviders();
        /* v66: writing prefs only affects newly launched apps. Disable the
         * recognizers already attached in every running app right now. */
        BXSuppressPanCakeRecognizers();
        BXSuppressLeftPanRecognizers();
        BXSuppressThirdPartyAssociatedInWindows();
        /* v67: authoritative gate - walk every attached recognizer and apply
         * master + both per-app lists, independent of hook/associated keys. */
        BXGateThirdPartyGesturesNow();
    }
}

/* v73: 黑名单判定。命中后冷启动直接退出，不装任何 hook / 手势 / 通知监听，
 * 等同未注入。名单来自：GlobalBlockedApps（设置页开关）+ 兼容旧版
 * UserBlocklist + 磁盘上的偏好文件（沙盒 App 也能读）。
 * SpringBoard / 设置 App 永久豁免，避免用户把自己锁在外面。 */
static BOOL BXBlockedAtLaunch(NSString *bid) {
    if (!bid.length) return NO;
    if ([bid isEqualToString:@"com.apple.springboard"] ||
        [bid isEqualToString:@"com.apple.Preferences"]) return NO;
    if (!sBXCacheReady) BXRefreshPrefsCache();
    BXLog(@"v74: blocklist check bid=%@ global=%lu legacy=%lu edge=%lu",
          bid, (unsigned long)sBXCacheGlobalBlocked.count,
          (unsigned long)sBXCacheLegacyBlocked.count,
          (unsigned long)sBXCacheEdgeBlocked.count);
    if (BXSetHasAnyBid(sBXCacheGlobalBlocked, bid)) return YES;
    if (BXSetHasAnyBid(sBXCacheLegacyBlocked, bid)) return YES;
    return NO;
}

/* v75: 设置 App 是沙盒进程，LS 只给它一小部分 App、磁盘目录也读不到，
 * 所以黑名单页永远只有几个 App。这里由 SpringBoard（不沙盒）把完整 App
 * 清单写进 com.colorblack.bottomx.applist 偏好域，设置页直接读这份清单。 */
static void BXPublishAppList(void) {
    @autoreleasepool {
        NSMutableDictionary *byId = [NSMutableDictionary dictionary];
        @try {
            Class wsClass = objc_getClass("LSApplicationWorkspace");
            id ws = wsClass ? ((id (*)(id, SEL))objc_msgSend)((id)wsClass,
                                                              sel_registerName("defaultWorkspace")) : nil;
            NSMutableArray *all = [NSMutableArray array];
            for (NSString *selName in @[@"allApplications", @"allInstalledApplications"]) {
                SEL s = sel_registerName(selName.UTF8String);
                if (!ws || ![ws respondsToSelector:s]) continue;
                id a = ((id (*)(id, SEL))objc_msgSend)(ws, s);
                if ([a isKindOfClass:[NSArray class]]) [all addObjectsFromArray:(NSArray *)a];
            }
            for (id app in all) {
                @try {
                    NSString *bid = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
                    if (![bid isKindOfClass:[NSString class]] || !bid.length) continue;
                    NSString *name = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("localizedName"));
                    if (![name isKindOfClass:[NSString class]] || !name.length) name = bid;
                    if (!byId[bid]) byId[bid] = @{ @"id": bid, @"name": name };
                } @catch (NSException *e) { /* ignore */ }
            }
        } @catch (NSException *e) { /* ignore */ }

        NSArray *roots = @[
            @"/var/containers/Bundle/Application",
            @"/private/var/containers/Bundle/Application",
            @"/Applications",
            @"/var/jb/Applications",
            @"/var/jb/var/containers/Bundle/Application",
        ];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *root in roots) {
            NSArray *children = [fm contentsOfDirectoryAtPath:root error:nil];
            for (NSString *child in children) {
                if ([child hasPrefix:@"."]) continue;
                NSString *childPath = [root stringByAppendingPathComponent:child];
                NSMutableArray *apps = [NSMutableArray array];
                if ([child hasSuffix:@".app"]) [apps addObject:childPath];
                else {
                    for (NSString *n in [fm contentsOfDirectoryAtPath:childPath error:nil])
                        if ([n hasSuffix:@".app"])
                            [apps addObject:[childPath stringByAppendingPathComponent:n]];
                }
                for (NSString *appPath in apps) {
                    @try {
                        NSDictionary *info = [[NSBundle bundleWithPath:appPath] infoDictionary];
                        NSString *bid = info[@"CFBundleIdentifier"];
                        if (![bid isKindOfClass:[NSString class]] || !bid.length || byId[bid]) continue;
                        NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: bid;
                        if (![name isKindOfClass:[NSString class]] || !name.length) name = bid;
                        byId[bid] = @{ @"id": bid, @"name": name };
                    } @catch (NSException *e) { /* ignore */ }
                }
            }
        }

        NSMutableArray *arr = [[byId allValues] mutableCopy];
        [arr sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
        }];
        CFPreferencesSetAppValue(CFSTR("apps"), (__bridge CFPropertyListRef)arr,
                                 CFSTR("com.colorblack.bottomx.applist"));
        CFPreferencesAppSynchronize(CFSTR("com.colorblack.bottomx.applist"));
        BXLog(@"v75: published app list count=%lu", (unsigned long)arr.count);
    }
}

__attribute__((constructor)) static void BXInit(void) {
    @autoreleasepool {
        /* v71: load the whole preference snapshot ONCE at process start. All
         * later gesture-path reads use the in-memory copy. */
        BXRefreshPrefsCache();
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.springboard"]) {
            /* v75: 桌面进程负责把完整 App 清单写给设置页（沙盒读不全）。 */
            BXPublishAppList();
            return;
        }

        /* v73: 黑名单 App 冷启动直接退出（在所有 hook 之前）。 */
        if (BXBlockedAtLaunch(bid)) {
            BXLog(@"v73: LOAD OPT-OUT bid=%@ - blacklisted, no hooks installed", bid ?: @"?");
            NSLog(@"[BXEdgeSwipeBack] v73: LOAD OPT-OUT bid=%@", bid ?: @"?");
            return;
        }

        /* v61: earliest possible probe. Written before ANY other call so that
         * even if a later hook crashes in a given process we still get proof
         * the dylib was loaded there (and which bundle it saw). */
        BXLog(@"v65: PROBE ctor entered bundle=%@ files=%d sys=%d",
              bid ?: @"?", BXIsFilesApp(), BXIsSystemApp());
        NSLog(@"[BXEdgeSwipeBack] v65: PROBE ctor entered bundle=%@ files=%d sys=%d",
              bid ?: @"?", BXIsFilesApp(), BXIsSystemApp());

        BXAddActionMethod();
        BXLog(@"init v65.0.0 bundle=%@ sys=%d global=%d edge=%d",
              bid ?: @"?", BXIsSystemApp(), BXGlobalEnabled(), BXEdgeEnabled());
        BXLog(@"log file: %@", BXLogPath());
        BXLog(@"v69: battery-safe logging + throttled gate loaded");
        BXLog(@"v71: cached prefs + verbose-only hot logs loaded");
        BXLog(@"v72: TEST BUILD trigger-time handleNavigationTransition hook armed");
        BXLog(@"v73: standalone gestures (edge+global in every app) + launch opt-out + full app list");

        /* v65.1: PanCake is bundled verbatim but injects everywhere. Gate its
         * recognizers at runtime whenever this process must not use PanCake.
         * The nav-layout hook is installed in all apps; its Files-only native
         * pan still checks BXShouldInstallFilesNativePan() before doing work. */
        BXSuppressPanCakeRecognizers();
        BXLog(@"v65.1: files native pan path available=%d",
              BXShouldInstallFilesNativePan());
        BXFilesSwizzleNav();

        NSLog(@"[BXEdgeSwipeBack] v65 init bundle=%@ files=%d log=%@",
              bid ?: @"?", BXIsFilesApp(), BXLogPath());

        /* v65.6 - FINAL fix for "both app lists are empty":
         * Neither the old built-in BottomxAppListController (depends on removed
         * classes) nor AltList's ATLApplicationListMultiSelectionController
         * (external package, class absent when AltList is not installed) can be
         * relied on. Register our OWN PSListController subclasses at runtime;
         * they enumerate apps with LSApplicationWorkspace and render switches.
         * Preferences.framework loads lazily, so retry a few times. */
        /* v65.8: the top master switch must drive PanCake + leftPan too.
         * Register a Darwin-notify observer in EVERY process (cheap + idempotent)
         * so whichever process sees the settings chime re-syncs all providers.
         * The old self-registered app-list controllers are no longer used by
         * the UI (0.5.8 restored the native AltList class); BXALRegisterSelfControllers
         * stays compiled only for source continuity / CI string checks. */
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            BXOnSettingsChanged,
            CFSTR("com.colorblack.bottomx.settings.changed"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        BXLog(@"v65.8: master-sync observer registered");
        /* align the three providers with the master once at launch, so a
         * master that was turned OFF in Settings stays OFF after respring. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BXSyncMasterToProviders();
        });

        /* v65.8: "全局手势屏蔽 App" / "右侧返回屏蔽 App" are PSLinkListCells
         * pointing at ATLApplicationListMultiSelectionController - the exact
         * class PanCake/leftPan use. If the user does NOT have AltList, that
         * class never registers and both pages are empty. Install a drop-in
         * fallback with the same name in the Preferences process only. The
         * helper refuses to register when AltList.framework is installed or
         * the real class is already present, so the native class always wins.
         * Retry: Preferences.framework loads lazily after our ctor. */
        if ([bid isEqualToString:@"com.apple.Preferences"]) {
            BXALRegisterSelfControllers();   /* v74: 尽早注册，用户点得快也能打开 */
            for (NSNumber *d in @[@0.2, @1.0, @2.5, @4.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)([d doubleValue] * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    BXALInstallAppListHook();
                    BXALInstallExportAction();
                    BXALEnsureATLClass();
                    /* v74: Root.plist 现在直接指向我们的
                     * BXKingGlobalAppListController，必须保证它已注册。 */
                    BXALRegisterSelfControllers();
                });
            }
        }

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
        NSMutableArray *tokens = [NSMutableArray array];

        [tokens addObject:[center addObserverForName:UIWindowDidBecomeKeyNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXInstallOnWindow((UIWindow *)[note object]);
        }]];
        [tokens addObject:[center addObserverForName:UIApplicationDidBecomeActiveNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXSweepWindows();
        }]];
        [tokens addObject:[center addObserverForName:UIApplicationDidFinishLaunchingNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXSweepWindows();
        }]];
        sNotificationTokens = [tokens copy];

        for (NSNumber *delay in @[@0.2, @1.0, @3.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                BXSuppressPanCakeRecognizers();  /* late-loaded categories */
                /* v72: install the trigger-time action hook. UIKit installs
                 * the interaction controller lazily, so retry on each pass;
                 * BXInstallHandleNavHook is idempotent per class. */
                BXInstallHandleNavHook();
                BXSweepWindows();
            });
        }
    }
}
