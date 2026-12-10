// 0aaa100hz —— Hello 120Hz 的 90/100Hz 档位扩展（独立补丁）
//
// 设计约束：
//   * 不修改、不替换原插件（cn.zqbb.fix120hz）的任何文件，可单独安装 / 卸载
//   * 只在内存里给设置面板的「优选帧率」列表追加 90 和 100 两档
//   * 选中 90 或 100 时，把刷新率上限钳制到对应值；选其它档位时本扩展完全不干预
//
// 进程角色：
//   Preferences            -> 追加 90 / 100 档 + 记录选择
//   SpringBoard/backboardd/replayd -> 钳制 PreferredFrameRateRange 上限

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// CAFrameRateRange 是纯 C 结构，这里自己声明，避免不同 SDK 头文件差异
typedef struct {
    float minimum;
    float maximum;
    float preferred;
} HZRange;

static NSString *const kDomain   = @"com.king.hz100";
static NSString *const kKeyCap   = @"hzCap";                     // 0 = 不干预，其它 = 上限 Hz
static NSString *const kNoteName = @"com.king.hz100.changed";
static NSString *const kPanelCls = @"hello120hzPreRootListController";
static NSString *const kOrigDom  = @"cn.zqbb.fix120hz";          // 原插件的设置域

static int gCap = 0;

// ---------------------------------------------------------------- 设置读取

static void hz_load_cap(void) {
    int cap = 0;
    CFPreferencesAppSynchronize((__bridge CFStringRef)kDomain);
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)kKeyCap,
                                                    (__bridge CFStringRef)kDomain);
    if (v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) {
            cap = [(__bridge NSNumber *)v intValue];
        }
        CFRelease(v);
    }
    if (cap < 0) cap = 0;
    if (cap > 0 && cap < 30) cap = 30;
    if (cap > 240) cap = 240;
    gCap = cap;
    NSLog(@"[HzExt] cap = %d", gCap);
}

static void hz_write_cap(int cap) {
    NSNumber *n = @(cap);
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeyCap, (__bridge CFNumberRef)n,
                             (__bridge CFStringRef)kDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kDomain);
    NSLog(@"[HzExt] wrote cap = %d", cap);
}

static void hz_broadcast(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kNoteName, NULL, NULL, true);
}

// ---------------------------------------------------------------- 通用 hook 工具

// 只 hook 类自己实现的方法，避免把父类方法一起改掉
static BOOL hz_hook_own(Class cls, SEL sel, IMP newImp, IMP *oldImp) {
    if (!cls) return NO;
    BOOL found = NO;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        if (sel_isEqual(method_getName(ms[i]), sel)) {
            if (oldImp) *oldImp = method_getImplementation(ms[i]);
            method_setImplementation(ms[i], newImp);
            found = YES;
            break;
        }
    }
    free(ms);
    return found;
}

// ---------------------------------------------------------------- 帧率钳制

static inline HZRange hz_clamp(HZRange r) {
    if (gCap <= 0) return r;
    float f = (float)gCap;
    if (r.maximum > 0.0f && r.maximum > f) r.maximum = f;
    if (r.preferred > f) r.preferred = f;
    if (r.minimum > 0.0f && r.minimum > f) r.minimum = f;
    return r;
}

typedef void (*RangeIMP)(id, SEL, HZRange);

static RangeIMP o_calayer = NULL;
static RangeIMP o_uiview  = NULL;
static RangeIMP o_link    = NULL;

static void hk_calayer(id self, SEL _cmd, HZRange r) {
    HZRange c = hz_clamp(r);
    if (o_calayer) o_calayer(self, _cmd, c);
}
static void hk_uiview(id self, SEL _cmd, HZRange r) {
    HZRange c = hz_clamp(r);
    if (o_uiview) o_uiview(self, _cmd, c);
}
static void hk_link(id self, SEL _cmd, HZRange r) {
    HZRange c = hz_clamp(r);
    if (o_link) o_link(self, _cmd, c);
}

static void hz_install_frame_hooks(void) {
    SEL sel = @selector(setPreferredFrameRateRange:);

    Class c = objc_getClass("CALayer");
    IMP old = NULL;
    if (hz_hook_own(c, sel, (IMP)hk_calayer, &old)) { o_calayer = (RangeIMP)old; NSLog(@"[HzExt] hooked CALayer"); }

    c = objc_getClass("UIView");
    old = NULL;
    if (hz_hook_own(c, sel, (IMP)hk_uiview, &old)) { o_uiview = (RangeIMP)old; NSLog(@"[HzExt] hooked UIView"); }

    c = objc_getClass("CADisplayLink");
    old = NULL;
    if (hz_hook_own(c, sel, (IMP)hk_link, &old)) { o_link = (RangeIMP)old; NSLog(@"[HzExt] hooked CADisplayLink"); }
}

// ---------------------------------------------------------------- 设置面板

// 所有 PSSpecifier / PSListController 相关类型都走动态消息，
// 这样在 SpringBoard 里加载时不会因为找不到 Preferences 符号而失败。

typedef id   (*Msg0)(id, SEL);
typedef id   (*Msg1)(id, SEL, id);
typedef void (*Void2)(id, SEL, id, id);
typedef NSArray *(*SpecsIMP)(id, SEL);

static void hz_try_hook_panel(void);

static double hz_value_of(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v doubleValue];
    if ([v isKindOfClass:[NSString class]]) {
        NSScanner *sc = [NSScanner scannerWithString:(NSString *)v];
        double d = 0;
        if ([sc scanDouble:&d]) return d;
    }
    return -1.0;
}

static BOOL hz_spec_in_orig_domain(id spec) {
    if (!spec || ![spec respondsToSelector:@selector(propertyForKey:)]) return NO;
    @try {
        id d = ((Msg1)objc_msgSend)(spec, @selector(propertyForKey:), @"defaults");
        if ([d isKindOfClass:[NSString class]]) return [(NSString *)d isEqualToString:kOrigDom];
    } @catch (__unused NSException *e) {}
    return NO;
}

static BOOL hz_in_hello_panel(id self) {
    if (!self) return NO;
    Class panel = objc_getClass(kPanelCls.UTF8String);
    if (panel && [self isKindOfClass:panel]) return YES;

    // 面板内部可能还有别的控制器类，用类名前缀兜底
    NSString *cn = NSStringFromClass([self class]).lowercaseString;
    if ([cn containsString:@"hello120hz"]) return YES;

    if ([self isKindOfClass:[UIViewController class]]) {
        @try {
            UINavigationController *nav = [(UIViewController *)self navigationController];
            for (UIViewController *vc in nav.viewControllers) {
                if (panel && [vc isKindOfClass:panel]) return YES;
            }
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

// 一组 values 是否「帧率档位」：含 120，且含 60 或 80，且全是数字
static BOOL hz_rate_values(NSArray *vals) {
    if (![vals isKindOfClass:[NSArray class]] || vals.count < 2 || vals.count > 12) return NO;
    BOOL hasLow = NO, has120 = NO;
    for (id v in vals) {
        double d = hz_value_of(v);
        if (d < 0) return NO;
        if (d > 59.5 && d < 80.5) hasLow = YES;
        if (d > 119.5 && d < 120.5) has120 = YES;
    }
    return hasLow && has120;
}

static BOOL hz_is_rate_list(id spec) {
    if (!spec || ![spec respondsToSelector:@selector(values)]) return NO;
    NSArray *vals = nil;
    @try { vals = ((Msg0)objc_msgSend)(spec, @selector(values)); } @catch (__unused NSException *e) {}
    return hz_rate_values(vals);
}

// 本扩展改过的 specifier 打个标记，后续选择时据此识别（不依赖 defaults 属性）
static const void *kOwnedKey = &kOwnedKey;

static BOOL hz_spec_owned(id spec) {
    return [objc_getAssociatedObject(spec, kOwnedKey) boolValue];
}

static void hz_mark_owned(id spec) {
    objc_setAssociatedObject(spec, kOwnedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL hz_is_target_list(id spec, id owner) {
    if (hz_spec_owned(spec)) return YES;
    if (!hz_is_rate_list(spec)) return NO;
    return hz_spec_in_orig_domain(spec) || hz_in_hello_panel(owner);
}

// 用 120 的标题做模板："120 Hz" -> "90 Hz" / "100 Hz"
static NSString *hz_title_for(NSString *tpl, int hz) {
    NSString *num = [NSString stringWithFormat:@"%d", hz];
    if ([tpl isKindOfClass:[NSString class]] && tpl.length > 0) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"[0-9]+"
                                                                           options:0 error:nil];
        NSString *t = [re stringByReplacingMatchesInString:tpl options:0
                                                     range:NSMakeRange(0, tpl.length)
                                              withTemplate:num];
        if (t.length > 0) return t;
    }
    return [NSString stringWithFormat:@"%@ Hz", num];
}

// 在 values / titles 中补齐 90、100 两档；没有变化返回 NO
static BOOL hz_build_patch(NSArray *vals, NSArray *titles,
                           NSArray **outVals, NSArray **outTitles) {
    if (!hz_rate_values(vals)) return NO;

    BOOL has90 = NO, has100 = NO;
    for (id v in vals) {
        double d = hz_value_of(v);
        if (d > 89.5 && d < 90.5) has90 = YES;
        if (d > 99.5 && d < 100.5) has100 = YES;
    }
    if (has90 && has100) return NO;

    NSMutableArray *nv = [vals mutableCopy];
    BOOL hasTitles = ([titles isKindOfClass:[NSArray class]] && titles.count == vals.count);
    NSMutableArray *nt = hasTitles ? [titles mutableCopy] : nil;

    // 找 120 那一档的标题做模板
    NSString *tpl = nil;
    if (hasTitles) {
        for (NSUInteger i = 0; i < vals.count; i++) {
            double d = hz_value_of(vals[i]);
            if (d > 119.5 && d < 120.5) { tpl = titles[i]; break; }
        }
    }

    for (int hz = 90; hz <= 100; hz += 10) {
        if (hz == 90 && has90) continue;
        if (hz == 100 && has100) continue;

        // 插到最后一个小于该档位的值后面，保持递增
        NSUInteger at = 0;
        for (NSUInteger i = 0; i < nv.count; i++) {
            if (hz_value_of(nv[i]) < (double)hz - 0.5) at = i + 1;
        }

        id proto = nv.firstObject;
        if ([proto isKindOfClass:[NSString class]]) {
            [nv insertObject:[NSString stringWithFormat:@"%d", hz] atIndex:at];
        } else {
            [nv insertObject:@(hz) atIndex:at];
        }
        if (nt) [nt insertObject:hz_title_for(tpl, hz) atIndex:at];

        NSLog(@"[HzExt] 插入 %dHz 到位置 %lu", hz, (unsigned long)at);
    }

    *outVals = nv;
    *outTitles = nt;
    NSLog(@"[HzExt] 帧率列表 -> %@", nv);
    return YES;
}

// 直接改一个已存在的 specifier
static void hz_patch_spec(id spec, id owner) {
    if (!hz_is_target_list(spec, owner)) return;

    NSArray *vals = nil, *titles = nil;
    @try { vals = ((Msg0)objc_msgSend)(spec, @selector(values)); } @catch (__unused NSException *e) {}
    if ([spec respondsToSelector:@selector(titles)]) {
        @try { titles = ((Msg0)objc_msgSend)(spec, @selector(titles)); } @catch (__unused NSException *e) {}
    }

    NSArray *nv = nil, *nt = nil;
    if (!hz_build_patch(vals, titles, &nv, &nt)) return;

    hz_mark_owned(spec);
    @try {
        ((Void2)objc_msgSend)(spec, @selector(setValues:titles:), nv, nt);
    } @catch (__unused NSException *e) {}
}

static void hz_patch_array(NSArray *arr, id owner) {
    if (![arr isKindOfClass:[NSArray class]]) return;
    for (id s in arr) hz_patch_spec(s, owner);
}

// ---- PSSpecifier::setValues:titles:
// 面板构建帧率列表的必经之路；在这一层改参数，比事后改 specifiers 更可靠。

static void (*o_setvals_spec)(id, SEL, id, id) = NULL;

static void hk_setvals_spec(id self, SEL _cmd, id values, id titles) {
    hz_try_hook_panel();
    if ([values isKindOfClass:[NSArray class]]) {
        BOOL mine = hz_spec_owned(self);
        if (!mine) {
            @try {
                if (hz_spec_in_orig_domain(self)) {
                    mine = YES;
                } else if ([self respondsToSelector:@selector(target)]) {
                    id tgt = ((Msg0)objc_msgSend)(self, @selector(target));
                    mine = hz_in_hello_panel(tgt);
                }
            } @catch (__unused NSException *e) {}
        }

        NSArray *nv = nil, *nt = nil;
        if (mine && hz_build_patch(values, titles, &nv, &nt)) {
            hz_mark_owned(self);
            values = nv;
            titles = nt;
        }
    }
    if (o_setvals_spec) o_setvals_spec(self, _cmd, values, titles);
}

// ---- specifiers

static SpecsIMP o_specs_panel = NULL;
static SpecsIMP o_specs_ps    = NULL;
static SpecsIMP o_specs_li    = NULL;

static NSArray *hk_specs_panel(id self, SEL _cmd) {
    NSArray *r = o_specs_panel ? o_specs_panel(self, _cmd) : nil;
    hz_patch_array(r, self);
    return r;
}

static NSArray *hk_specs_ps(id self, SEL _cmd) {
    // PSListItemsController 的父 specifier 必须在原实现构造行之前改掉
    Class li = objc_getClass("PSListItemsController");
    if (li && [self isKindOfClass:li] && [self respondsToSelector:@selector(specifier)]) {
        @try { hz_patch_spec(((Msg0)objc_msgSend)(self, @selector(specifier)), self); }
        @catch (__unused NSException *e) {}
    }
    NSArray *r = o_specs_ps ? o_specs_ps(self, _cmd) : nil;
    hz_patch_array(r, self);
    return r;
}

static NSArray *hk_specs_li(id self, SEL _cmd) {
    if ([self respondsToSelector:@selector(specifier)]) {
        @try { hz_patch_spec(((Msg0)objc_msgSend)(self, @selector(specifier)), self); }
        @catch (__unused NSException *e) {}
    }
    NSArray *r = o_specs_li ? o_specs_li(self, _cmd) : nil;
    hz_patch_array(r, self);
    return r;
}

// ---- setSpecifier:（PSListItemsController 初始化时先改父 specifier）

static void (*o_setspec_li)(id, SEL, id) = NULL;
static void hk_setspec_li(id self, SEL _cmd, id spec) {
    hz_patch_spec(spec, self);
    if (o_setspec_li) o_setspec_li(self, _cmd, spec);
}

// ---- setPreferenceValue:specifier:

static void (*o_setpref_panel)(id, SEL, id, id) = NULL;
static void (*o_setpref_ps)(id, SEL, id, id)    = NULL;
static void (*o_setpref_li)(id, SEL, id, id)    = NULL;

static void hz_set_pref(id self, SEL _cmd, id value, id spec,
                        void (*orig)(id, SEL, id, id)) {
    if (hz_is_target_list(spec, self)) {
        double d = hz_value_of(value);
        int cap = 0;
        if (d > 89.5 && d < 90.5) cap = 90;
        else if (d > 99.5 && d < 100.5) cap = 100;
        hz_write_cap(cap);
        gCap = cap;
        hz_broadcast();
    }
    if (orig) orig(self, _cmd, value, spec);
}

static void hk_setpref_panel(id self, SEL _cmd, id value, id spec) {
    hz_set_pref(self, _cmd, value, spec, o_setpref_panel);
}
static void hk_setpref_ps(id self, SEL _cmd, id value, id spec) {
    hz_set_pref(self, _cmd, value, spec, o_setpref_ps);
}
static void hk_setpref_li(id self, SEL _cmd, id value, id spec) {
    hz_set_pref(self, _cmd, value, spec, o_setpref_li);
}

static void hz_install_panel_hooks(void) {
    Class ps    = objc_getClass("PSListController");
    Class li    = objc_getClass("PSListItemsController");
    Class specC = objc_getClass("PSSpecifier");
    SEL specs   = @selector(specifiers);
    SEL setpref = @selector(setPreferenceValue:specifier:);

    IMP old = NULL;
    if (specC && hz_hook_own(specC, @selector(setValues:titles:), (IMP)hk_setvals_spec, &old)) {
        o_setvals_spec = (void (*)(id, SEL, id, id))old;
        NSLog(@"[HzExt] hooked PSSpecifier setValues:titles:");
    }
    if (ps && hz_hook_own(ps, specs, (IMP)hk_specs_ps, &old)) {
        o_specs_ps = (SpecsIMP)old;
        NSLog(@"[HzExt] hooked PSListController specifiers");
    }
    if (li && hz_hook_own(li, specs, (IMP)hk_specs_li, &old)) {
        o_specs_li = (SpecsIMP)old;
        NSLog(@"[HzExt] hooked PSListItemsController specifiers");
    }

    if (ps && hz_hook_own(ps, setpref, (IMP)hk_setpref_ps, &old)) {
        o_setpref_ps = (void (*)(id, SEL, id, id))old;
        NSLog(@"[HzExt] hooked PSListController setPreferenceValue:");
    }
    if (li && hz_hook_own(li, setpref, (IMP)hk_setpref_li, &old)) {
        o_setpref_li = (void (*)(id, SEL, id, id))old;
        NSLog(@"[HzExt] hooked PSListItemsController setPreferenceValue:");
    }

    if (li && hz_hook_own(li, @selector(setSpecifier:), (IMP)hk_setspec_li, &old)) {
        o_setspec_li = (void (*)(id, SEL, id))old;
        NSLog(@"[HzExt] hooked PSListItemsController setSpecifier:");
    }

    hz_try_hook_panel();
}

// 面板类属于 PreferenceBundle，是懒加载的，等它第一次出现时再补 hook
static BOOL gPanelHooked = NO;

static void hz_try_hook_panel(void) {
    if (gPanelHooked) return;
    Class panel = objc_getClass(kPanelCls.UTF8String);
    if (!panel) return;
    gPanelHooked = YES;

    IMP old = NULL;
    if (hz_hook_own(panel, @selector(specifiers), (IMP)hk_specs_panel, &old)) {
        o_specs_panel = (SpecsIMP)old;
        NSLog(@"[HzExt] hooked %@ specifiers", kPanelCls);
    }
    if (hz_hook_own(panel, @selector(setPreferenceValue:specifier:), (IMP)hk_setpref_panel, &old)) {
        o_setpref_panel = (void (*)(id, SEL, id, id))old;
        NSLog(@"[HzExt] hooked %@ setPreferenceValue:", kPanelCls);
    }
}

// ---------------------------------------------------------------- 通知 + 入口

static void hz_note_cb(CFNotificationCenterRef center, void *observer, CFStringRef name,
                       const void *object, CFDictionaryRef info) {
    hz_load_cap();
}

static BOOL hz_is_preferences(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    return [bid isEqualToString:@"com.apple.Preferences"];
}

__attribute__((constructor))
static void hz_init(void) {
    @autoreleasepool {
        hz_load_cap();

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                                        hz_note_cb, (__bridge CFStringRef)kNoteName, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        if (hz_is_preferences()) {
            hz_install_panel_hooks();
        } else {
            hz_install_frame_hooks();
        }
        NSLog(@"[HzExt] loaded in %@ (cap=%d)", NSProcessInfo.processInfo.processName, gCap);
    }
}
