//
//  Tweak.xm
//  GlobalBack
//
//  全局左滑返回（iOS 15.3.1 Rootless）
//
//  设计要点
//  --------
//  1. 不维护任何导航栈，也不模拟点击返回按钮：只调用 UINavigationController 原生的
//     -popViewControllerAnimated:，也就是系统「返回上一级」走的同一条代码路径。
//  2. 每个 UINavigationController 只创建一个 UIPanGestureRecognizer（挂在
//     navigationController.view 上，用关联对象保存，永不重建）。
//  3. 灵敏度 / 动画速度 / 黑名单在每次手势开始时直接按域名从 cfprefsd 读取，
//     设置页改动后通过 Darwin 通知即时刷新，无需 respring、也无需重开 App。
//  4. 手势 delegate 只在「横向、向右、不在系统边缘返回区域、不在滚动中」时放行，
//     纵向滚动直接失败，把触摸完整让给 UIScrollView。
//  5. 系统自带 App 默认一起生效（可用开关关掉）；桌面与「设置」本体永不注入。
//
//  关于 substrate
//  --------------
//  正常的 Theos 构建会用 <substrate.h> 里的 MSHookMessageEx 完成挂钩。
//  为了在缺少 substrate 开发头文件的环境里也能编译出同样的产物，下面提供了
//  一个等价的本地实现（基于 Objective-C runtime 的 method_setImplementation），
//  两者对 %hook 的语义完全一致。
//

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>

#if __has_include(<substrate.h>)
#import <substrate.h>
#else
#pragma mark - 本地 hook 兼容层

/// 等价的 MSHookMessageEx：保存原 IMP，再把 IMP 替换成 hook 实现。
///
/// 必须区分两种情况，否则会改到父类的实现：
///   - 该方法由本类自己实现：直接替换 IMP；
///   - 该方法继承自父类（例如 UINavigationController 的 -viewDidLoad: 其实
///     定义在 UIViewController 上）：往本类里新增一个覆盖方法，原实现指向
///     父类实现。这样钩子只作用于目标类，和 substrate 的行为一致。
static inline void MSHookMessageEx(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (!cls) {
        return;
    }

    Method method = class_getInstanceMethod(cls, sel);
    if (!method) {
        return;
    }

    if (class_addMethod(cls, sel, replacement, method_getTypeEncoding(method))) {
        // 方法来自父类：现在本类有了自己的实现，%orig 走父类实现。
        if (original) {
            *original = method_getImplementation(method);
        }
        return;
    }

    // 方法本来就在本类里：原地替换，返回旧实现。
    IMP previous = method_setImplementation(method, replacement);
    if (original) {
        *original = previous;
    }
}

#endif

#pragma mark - 常量

static NSString *const kGBPrefsDomain = @"com.ps.globalback";
static NSString *const kGBPrefsChangedNotification = @"com.ps.globalback/prefsChanged";

/// iOS 原生导航 push/pop 过渡时长约为 0.35 秒。
static const NSTimeInterval kGBNativeTransitionDuration = 0.35;
static const CGFloat kGBDefaultSensitivity = 1.0;
static const CGFloat kGBDefaultAnimationSpeed = 1.0;

/// 当前进程是否为苹果自带 App（Safari / 邮件 / 备忘录…），受「系统 App 也生效」开关控制。
static BOOL GBIsAppleSystemApp(void);

#pragma mark - 偏好读取（跨进程即时）

/// 直接走 cfprefsd 按域名读，不用 NSUserDefaults 实例缓存。
/// 这样「设置进程写入 → App 进程立刻读到」不依赖通知是否送达，改开关无需重开 App。
static id GBReadPref(NSString *key) {
    if (key.length == 0) {
        return nil;
    }

    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)kGBPrefsDomain);
    if (value) {
        return CFBridgingRelease(value);
    }

    // 兜底：cfprefsd 偶尔读不到（比如刚写完、或域被别的工具迁移过），直接读 plist 文件。
    static NSArray<NSString *> *candidatePaths = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        candidatePaths = @[
            [NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@.plist", kGBPrefsDomain],
            [NSString stringWithFormat:@"/var/jb/var/mobile/Library/Preferences/%@.plist", kGBPrefsDomain]
        ];
    });

    for (NSString *path in candidatePaths) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        id fileValue = [dict isKindOfClass:[NSDictionary class]] ? dict[key] : nil;
        if (fileValue) {
            return fileValue;
        }
    }

    return nil;
}

static BOOL GBReadBool(NSString *key, BOOL fallback) {
    id value = GBReadPref(key);
    return value ? [value boolValue] : fallback;
}

static CGFloat GBReadNumber(NSString *key, CGFloat fallback) {
    id value = GBReadPref(key);
    return (value && [value isKindOfClass:[NSNumber class]]) ? (CGFloat)[value doubleValue] : fallback;
}

#pragma mark - 设置（跨进程热更新）

@interface GBGlobalBackSettings : NSObject
@property (nonatomic, assign) BOOL enabled;
/// 系统自带 App（Safari / 邮件 / 备忘录…）是否也启用全局返回。关闭后只影响第三方 App。
@property (nonatomic, assign) BOOL includeSystemApps;
/// 0.3 ~ 3.0，1.0 为原生手感；越小越容易触发。
@property (nonatomic, assign) CGFloat sensitivity;
/// 0.0 ~ 2.0，1.0 为原生速度；越小越慢（最慢 0.8s），越大越快。
@property (nonatomic, assign) CGFloat animationSpeed;
@property (nonatomic, copy) NSSet<NSString *> *disabledAppIdentifiers;

+ (instancetype)sharedSettings;
- (void)reload;
- (void)refreshIfStale;
- (BOOL)isApplicationDisabled:(NSString *)bundleIdentifier;
@end

@implementation GBGlobalBackSettings {
    CFTimeInterval _lastReloadTime;
}

+ (instancetype)sharedSettings {
    static GBGlobalBackSettings *sharedSettings = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedSettings = [[GBGlobalBackSettings alloc] init];
    });
    return sharedSettings;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self reload];
    }
    return self;
}

- (void)reload {
    // 全部走 cfprefsd，避免和宿主 App 的默认域混在一起，也避免实例缓存读到旧值。
    self.enabled = GBReadBool(@"Enabled", YES);
    self.includeSystemApps = GBReadBool(@"IncludeSystemApps", YES);

    CGFloat sensitivity = GBReadNumber(@"Sensitivity", kGBDefaultSensitivity);
    self.sensitivity = MIN(MAX(sensitivity, 0.3), 3.0);

    CGFloat speed = GBReadNumber(@"AnimationSpeed", kGBDefaultAnimationSpeed);
    self.animationSpeed = MIN(MAX(speed, 0.0), 2.0);

    id disabled = GBReadPref(@"DisabledApps");
    self.disabledAppIdentifiers = [NSSet setWithArray:[disabled isKindOfClass:[NSArray class]] ? disabled : @[]];

    _lastReloadTime = CFAbsoluteTimeGetCurrent();
}

- (void)refreshIfStale {
    // 手势触发频率很低，0.5 秒缓存既避免重复读盘，又保证改动最多半秒内生效。
    if (CFAbsoluteTimeGetCurrent() - _lastReloadTime > 0.5) {
        [self reload];
    }
}

- (BOOL)isApplicationDisabled:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) {
        return NO;
    }
    return [self.disabledAppIdentifiers containsObject:bundleIdentifier];
}

@end

#pragma mark - 动画时长缩放

/// 是否正在执行「带调速」的 pop。只在 GBPerformNativePop 的动画窗口内为 YES。
static BOOL GBAnimationOverrideActive = NO;
/// 对 UIKit 动画时长应用的倍率。
static CGFloat GBAnimationDurationScale = 1.0;
/// 用于避免连续两次返回时，前一次的延时关闭把后一次的缩放提前关掉。
static NSUInteger GBAnimationOverrideGeneration = 0;

/// 在缩放窗口内把动画时长按倍率缩放。
///
/// 缩放窗口是按「整 App 生效」来 hook 的，所以只碰导航转场量级的时长（0.20~0.60s，
/// 系统 push/pop 约 0.35s）。否则一次返回后的几百毫秒里，App 自己的加载动画、
/// 弹层动画也会被一起加减速，看起来像随机抽风。
static inline NSTimeInterval GBScaleDuration(NSTimeInterval duration) {
    if (!GBAnimationOverrideActive || duration <= 0.0) {
        return duration;
    }
    if (duration < 0.20 || duration > 0.60) {
        return duration;
    }
    return duration * GBAnimationDurationScale;
}

/// 把滑块值映射成过渡时长。
/// speed >= 1：0.35s -> 约 0.05s（接近瞬发）
/// speed <  1：0.35s -> 0.8s（最慢）
static NSTimeInterval GBTransitionDurationForSpeed(CGFloat speed) {
    if (speed >= 1.0) {
        CGFloat factor = 1.0 + (speed - 1.0) * 5.0;
        return MAX(kGBNativeTransitionDuration / factor, 0.05);
    }
    return MIN(kGBNativeTransitionDuration + (1.0 - speed) * 0.45, 0.8);
}

/// 调用系统原生的 pop，并在动画期间缩放 UIKit 的动画时长。
static void GBPerformNativePop(UINavigationController *navigationController, CGFloat speed) {
    if (!navigationController || navigationController.viewControllers.count <= 1) {
        return;
    }

    NSTimeInterval duration = GBTransitionDurationForSpeed(speed);
    if (duration <= 0.09) {
        // 足够快时直接无动画返回，避免出现一闪而过的过渡。
        [navigationController popViewControllerAnimated:NO];
        return;
    }

    GBAnimationDurationScale = duration / kGBNativeTransitionDuration;
    GBAnimationOverrideActive = YES;
    NSUInteger generation = ++GBAnimationOverrideGeneration;

    // 仍然是系统原生的 pop；只是在调用窗口内把过渡动画的时长按倍率缩放。
    [navigationController popViewControllerAnimated:YES];

    // 过渡动画通常在本次调用栈内同步创建；留一点余量，兼容部分 UIKit
    // 版本在下一个 runloop 才创建动画的情况。
    NSTimeInterval window = MIN(duration + 0.12, 1.2);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(window * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (GBAnimationOverrideGeneration == generation) {
            GBAnimationOverrideActive = NO;
            GBAnimationDurationScale = 1.0;
        }
    });
}

#pragma mark - 手势识别器

/// 向上查找触摸点所在的 UIScrollView（UITableView / UICollectionView / WKWebView 内部滚动视图）。
static UIScrollView *GBScrollViewAtPoint(UIView *rootView, CGPoint point) {
    UIView *view = [rootView hitTest:point withEvent:nil];
    while (view) {
        if ([view isKindOfClass:[UIScrollView class]]) {
            return (UIScrollView *)view;
        }
        view = view.superview;
    }
    return nil;
}

/// 这些控制器的页面不适合整页返回（播放器、系统弹窗等）。
static BOOL GBIsViewControllerExcluded(UIViewController *viewController) {
    static NSSet<NSString *> *excludedClassNames = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        excludedClassNames = [NSSet setWithArray:@[
            @"AVPlayerViewController",
            @"AVFullScreenViewController",
            @"UIAlertController",
            @"UIActivityViewController",
            @"UIDocumentPickerViewController",
            @"QLPreviewController",
            @"UIImagePickerController",
            @"PUPhotoPickerHostViewController"
        ]];
    });

    for (Class cls = [viewController class]; cls; cls = class_getSuperclass(cls)) {
        if ([excludedClassNames containsObject:NSStringFromClass(cls)]) {
            return YES;
        }
    }
    return NO;
}

/// 灵敏度 → 需要的横向位移（pt）。
/// 基准 72pt；0.3 时约 28pt（下限），3.0 时约 216pt（上限 240pt）。
static CGFloat GBRequiredTranslationForSensitivity(CGFloat sensitivity) {
    CGFloat base = 72.0;
    return MIN(MAX(base * sensitivity, 28.0), 240.0);
}

@interface GBGlobalBackGesture : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UINavigationController *navigationController;
@property (nonatomic, strong) UIPanGestureRecognizer *panGestureRecognizer;
@property (nonatomic, strong) UIScrollView *suspendedScrollView;
/// 本次手势是否已经触发过一次 pop（保证一次手势只返回一级）。
@property (nonatomic, assign) BOOL popTriggered;
@end

@implementation GBGlobalBackGesture

- (void)dealloc {
    [self resumeSuspendedScrollView];
}

#pragma mark UIGestureRecognizerDelegate

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.panGestureRecognizer) {
        return YES;
    }

    GBGlobalBackSettings *settings = [GBGlobalBackSettings sharedSettings];
    [settings refreshIfStale];

    if (!settings.enabled) {
        return NO;
    }

    // 关掉「系统 App 也生效」时，苹果自带 App 内不做任何事。
    if (!settings.includeSystemApps && GBIsAppleSystemApp()) {
        return NO;
    }

    UINavigationController *navigationController = self.navigationController;
    if (!navigationController || !navigationController.isViewLoaded) {
        return NO;
    }

    NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
    if ([settings isApplicationDisabled:bundleIdentifier]) {
        return NO;
    }

    // 只有存在可返回的层级时才识别；在顶层滑动直接终止，不会回桌面、不会做任何事。
    if (navigationController.viewControllers.count <= 1) {
        return NO;
    }

    // 正在转场（push / pop / 模态）时不参与，避免打断系统动画。
    if (navigationController.transitionCoordinator) {
        return NO;
    }
    if (navigationController.isBeingPresented || navigationController.isBeingDismissed) {
        return NO;
    }

    // 有模态页面时不响应，避免在弹窗 / 表单 / 分享面板上误返回。
    if (navigationController.presentedViewController) {
        return NO;
    }

    UIViewController *topViewController = navigationController.topViewController;
    if (!topViewController || topViewController.isBeingPresented || topViewController.isBeingDismissed) {
        return NO;
    }
    if ([topViewController isKindOfClass:[UIInputViewController class]]) {
        return NO;
    }
    if (GBIsViewControllerExcluded(topViewController)) {
        return NO;
    }

    // 方向判断：必须是向右的横向手势。
    // 同时看位移和速度；纵向滚动（列表上下滑）时这里直接失败，把触摸交给 UIScrollView。
    UIPanGestureRecognizer *panGestureRecognizer = (UIPanGestureRecognizer *)gestureRecognizer;
    CGPoint translation = [panGestureRecognizer translationInView:navigationController.view];
    CGPoint velocity = [panGestureRecognizer velocityInView:navigationController.view];

    if (translation.x <= 0) {
        return NO;
    }
    BOOL horizontallyDominant =
        (fabs(translation.x) > fabs(translation.y) * 1.2) ||
        (fabs(velocity.x) > fabs(velocity.y) * 1.5);
    if (!horizontallyDominant) {
        return NO;
    }

    // 屏幕最左侧交给系统原生的边缘返回手势，避免两套手势同时驱动转场。
    CGPoint location = [gestureRecognizer locationInView:navigationController.view];
    UIGestureRecognizer *nativeEdgeGesture = navigationController.interactivePopGestureRecognizer;
    if (nativeEdgeGesture && nativeEdgeGesture.enabled && location.x <= 22.0) {
        return NO;
    }

    // 滑杆、开关、分段控件本身要响应横向拖动，不能抢。
    UIView *hitView = [navigationController.view hitTest:location withEvent:nil];
    if ([hitView isKindOfClass:[UISlider class]] ||
        [hitView isKindOfClass:[UISwitch class]] ||
        [hitView isKindOfClass:[UISegmentedControl class]]) {
        return NO;
    }

    // 滚动视图正在拖动 / 减速时不触发，优先保证滚动流畅。
    UIScrollView *scrollView = GBScrollViewAtPoint(navigationController.view, location);
    if (scrollView) {
        if (scrollView.isDragging || scrollView.isDecelerating || scrollView.isTracking) {
            return NO;
        }
        // 横向可滚动的容器（轮播、分页）不在最左侧时，右滑表示往回滚，不返回。
        BOOL horizontallyScrollable = scrollView.contentSize.width > scrollView.bounds.size.width + 1.0;
        if (horizontallyScrollable && scrollView.contentOffset.x > 1.0) {
            return NO;
        }
    }

    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // 只允许和滚动视图的 pan 并行识别：纵向滚动会被 shouldBegin 拒绝，
    // 横向滑动则由我们接管，这样列表不会把整页返回手势抢走。
    if ([otherGestureRecognizer isKindOfClass:[UIPanGestureRecognizer class]] &&
        [otherGestureRecognizer.view isKindOfClass:[UIScrollView class]]) {
        return YES;
    }
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // 系统边缘返回手势优先；它成功时我们的手势失败，不会双重 pop。
    if (otherGestureRecognizer == self.navigationController.interactivePopGestureRecognizer) {
        return YES;
    }
    if ([otherGestureRecognizer isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) {
        return YES;
    }
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return NO;
}

#pragma mark 手势处理

- (void)handlePanGesture:(UIPanGestureRecognizer *)gestureRecognizer {
    UINavigationController *navigationController = self.navigationController;
    if (!navigationController) {
        return;
    }

    switch (gestureRecognizer.state) {
        case UIGestureRecognizerStateBegan: {
            self.popTriggered = NO;
            [self suspendScrollViewIfNeededForGesture:gestureRecognizer];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (self.popTriggered) {
                break;
            }

            GBGlobalBackSettings *settings = [GBGlobalBackSettings sharedSettings];
            CGPoint translation = [gestureRecognizer translationInView:navigationController.view];
            CGPoint velocity = [gestureRecognizer velocityInView:navigationController.view];

            CGFloat requiredTranslation = GBRequiredTranslationForSensitivity(settings.sensitivity);
            // 快速轻扫时允许用略短的距离判定；灵敏度拉满后仍需足够距离，避免误触。
            CGFloat flingTranslation = MAX(requiredTranslation * 0.6, 44.0);

            BOOL shouldPop = (translation.x >= requiredTranslation) ||
                             (velocity.x >= 950.0 && translation.x >= flingTranslation);

            if (shouldPop && navigationController.viewControllers.count > 1) {
                self.popTriggered = YES;
                GBPerformNativePop(navigationController, settings.animationSpeed);
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            self.popTriggered = NO;
            [self resumeSuspendedScrollView];
            break;
        }
        default:
            break;
    }
}

#pragma mark 滚动视图协作

- (void)suspendScrollViewIfNeededForGesture:(UIPanGestureRecognizer *)gestureRecognizer {
    UINavigationController *navigationController = self.navigationController;
    if (!navigationController) {
        return;
    }

    CGPoint location = [gestureRecognizer locationInView:navigationController.view];
    UIScrollView *scrollView = GBScrollViewAtPoint(navigationController.view, location);
    if (!scrollView) {
        return;
    }
    if (scrollView.panGestureRecognizer == gestureRecognizer) {
        return;
    }

    // 横向滑动已经判定成功，暂停滚动视图的 pan，避免边返回边滚动。
    self.suspendedScrollView = scrollView;
    scrollView.panGestureRecognizer.enabled = NO;
}

- (void)resumeSuspendedScrollView {
    UIScrollView *scrollView = self.suspendedScrollView;
    if (!scrollView) {
        return;
    }
    scrollView.panGestureRecognizer.enabled = YES;
    self.suspendedScrollView = nil;
}

@end

#pragma mark - 挂载

static const void *kGBGestureAssociationKey = &kGBGestureAssociationKey;

static void GBInstallGlobalBackGestureIfNeeded(UINavigationController *navigationController) {
    if (!navigationController || !navigationController.isViewLoaded) {
        return;
    }

    GBGlobalBackGesture *gesture = objc_getAssociatedObject(navigationController, kGBGestureAssociationKey);
    if (gesture) {
        // 视图被重新加载时补挂回新的 view（手势对象本身不重建）。
        if (gesture.panGestureRecognizer.view != navigationController.view) {
            [navigationController.view addGestureRecognizer:gesture.panGestureRecognizer];
        }
        return;
    }

    gesture = [[GBGlobalBackGesture alloc] init];
    gesture.navigationController = navigationController;

    UIPanGestureRecognizer *panGesture =
        [[UIPanGestureRecognizer alloc] initWithTarget:gesture action:@selector(handlePanGesture:)];
    panGesture.delegate = gesture;
    panGesture.maximumNumberOfTouches = 1;
    panGesture.minimumNumberOfTouches = 1;
    // 手势真正成立（也就是要返回）时取消下层触摸，避免返回过程中
    // 列表 cell / 按钮收到抬手事件而误触发选中或点击。
    // 纵向滚动时本手势会在 shouldBegin 阶段失败，触摸仍然完整交给 UIScrollView。
    panGesture.cancelsTouchesInView = YES;
    panGesture.delaysTouchesBegan = NO;
    panGesture.delaysTouchesEnded = NO;
    gesture.panGestureRecognizer = panGesture;

    [navigationController.view addGestureRecognizer:panGesture];
    objc_setAssociatedObject(navigationController, kGBGestureAssociationKey, gesture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - 进程过滤

/// 苹果自带 App：iOS 15 上部分自带 App 在 /Applications，部分在 /System/Applications。
static BOOL GBIsAppleSystemApp(void) {
    static NSInteger cached = -1;
    if (cached < 0) {
        NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
        BOOL isSystemApp = [bundlePath hasPrefix:@"/Applications/"] ||
                           [bundlePath hasPrefix:@"/private/Applications/"] ||
                           [bundlePath hasPrefix:@"/System/Applications/"];
        cached = isSystemApp ? 1 : 0;
    }
    return cached == 1;
}

/// 这些宿主永远不装钩子：桌面（避免影响上滑/切换器）、设置面板本体（它自己就是导航栈，
/// 再叠一层返回手势会让改完设置往回跳）。
static NSSet<NSString *> *GBNeverInjectedIdentifiers(void) {
    static NSSet<NSString *> *identifiers = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        identifiers = [NSSet setWithArray:@[
            @"com.apple.springboard",
            @"com.apple.Preferences"
        ]];
    });
    return identifiers;
}

/// 除桌面、设置面板、App 扩展和无 UIApplication 的进程之外，其它 App 全部安装手势。
static BOOL GBShouldInstallInThisProcess(void) {
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *bundleIdentifier = bundle.bundleIdentifier;
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    if ([GBNeverInjectedIdentifiers() containsObject:bundleIdentifier]) {
        return NO;
    }

    NSString *bundlePath = bundle.bundlePath;
    if (bundlePath.length == 0) {
        return NO;
    }

    // 扩展进程（通知服务、键盘等）没有自己的导航栈，不处理。
    if ([bundlePath hasSuffix:@".appex"] || [bundlePath containsString:@"/AppExtensions/"]) {
        return NO;
    }

    // 只处理带 UIApplication 的普通 App。
    if (NSClassFromString(@"UIApplication") == Nil) {
        return NO;
    }

    return YES;
}

#pragma mark - 偏好变更通知

static void GBPrefsChangedCallback(CFNotificationCenterRef center,
                                   void *observer,
                                   CFStringRef name,
                                   const void *object,
                                   CFDictionaryRef userInfo) {
    [[GBGlobalBackSettings sharedSettings] reload];
}

#pragma mark - 钩子

%hook UINavigationController

- (void)viewDidLoad {
    %orig;
    GBInstallGlobalBackGestureIfNeeded(self);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    // 兜底：部分 App 会在运行中替换 navigationController.view。
    GBInstallGlobalBackGestureIfNeeded(self);
}

%end

%hook UIView

+ (void)animateWithDuration:(NSTimeInterval)duration animations:(void (^)(void))animations {
    %orig(GBScaleDuration(duration), animations);
}

+ (void)animateWithDuration:(NSTimeInterval)duration animations:(void (^)(void))animations completion:(void (^)(BOOL finished))completion {
    %orig(GBScaleDuration(duration), animations, completion);
}

+ (void)animateWithDuration:(NSTimeInterval)duration
                      delay:(NSTimeInterval)delay
                    options:(UIViewAnimationOptions)options
                 animations:(void (^)(void))animations
                 completion:(void (^)(BOOL finished))completion {
    %orig(GBScaleDuration(duration), delay, options, animations, completion);
}

+ (void)animateWithDuration:(NSTimeInterval)duration
                      delay:(NSTimeInterval)delay
     usingSpringWithDamping:(CGFloat)dampingRatio
      initialSpringVelocity:(CGFloat)velocity
                    options:(UIViewAnimationOptions)options
                 animations:(void (^)(void))animations
                 completion:(void (^)(BOOL finished))completion {
    %orig(GBScaleDuration(duration), delay, dampingRatio, velocity, options, animations, completion);
}

+ (void)transitionWithView:(UIView *)view
                  duration:(NSTimeInterval)duration
                   options:(UIViewAnimationOptions)options
                animations:(void (^)(void))animations
                completion:(void (^)(BOOL finished))completion {
    %orig(view, GBScaleDuration(duration), options, animations, completion);
}

%end

%hook UIViewPropertyAnimator

- (instancetype)initWithDuration:(NSTimeInterval)duration
                           curve:(UIViewAnimationCurve)curve
                      animations:(void (^)(void))animations {
    return %orig(GBScaleDuration(duration), curve, animations);
}

- (instancetype)initWithDuration:(NSTimeInterval)duration
                  controlPoint1:(CGPoint)controlPoint1
                  controlPoint2:(CGPoint)controlPoint2
                      animations:(void (^)(void))animations {
    return %orig(GBScaleDuration(duration), controlPoint1, controlPoint2, animations);
}

- (instancetype)initWithDuration:(NSTimeInterval)duration
                    dampingRatio:(CGFloat)ratio
                      animations:(void (^)(void))animations {
    return %orig(GBScaleDuration(duration), ratio, animations);
}

+ (instancetype)runningPropertyAnimatorWithDuration:(NSTimeInterval)duration
                                              delay:(NSTimeInterval)delay
                                            options:(UIViewAnimationOptions)options
                                         animations:(void (^)(void))animations
                                         completion:(void (^)(BOOL finished))completion {
    return %orig(GBScaleDuration(duration), delay, options, animations, completion);
}

%end

%hook CATransaction

+ (void)setAnimationDuration:(CFTimeInterval)duration {
    %orig(GBScaleDuration(duration));
}

%end

%ctor {
    @autoreleasepool {
        if (!GBShouldInstallInThisProcess()) {
            return;
        }

        [[GBGlobalBackSettings sharedSettings] reload];

        // 设置面板改动后通过 Darwin 通知跨进程热更新，不需要 respring。
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        GBPrefsChangedCallback,
                                        (__bridge CFStringRef)kGBPrefsChangedNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        // 从后台回到前台时再兜底刷新一次。
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            [[GBGlobalBackSettings sharedSettings] reload];
        }];

        %init;
    }
}
