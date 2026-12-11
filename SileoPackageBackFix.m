#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

/* 仅作为 0.4.16 的附加补丁在 Sileo 进程加载。原 BXEdgeSwipeBack.dylib
 * 不替换；只接管软件源分类的第三级插件列表页中部左→右返回。 */

static const CGFloat kBXSLeftBand = 24.0;
static const CGFloat kBXSRightBand = 56.0;
static const char kBXSInstalledKey = 'i';
static const char kBXSConsumedKey = 'c';
static IMP sBXSOriginalShouldBegin = NULL;
static BOOL sBXSHooked = NO;

static BOOL BXSIsSileo(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[[NSBundle mainBundle] bundleIdentifier] lowercaseString] ?: @"";
        yes = [bid isEqualToString:@"com.golden.back"] ||
              [bid containsString:@"sileo"] || [bid containsString:@"coolstar"];
    });
    return yes;
}

static UINavigationController *BXSNavigationAtPoint(UIView *root, CGPoint point);

static BOOL BXSVisibleListCell(UIView *view, NSInteger depth) {
    if (!view || depth > 40 || view.hidden || view.alpha < 0.01) return NO;
    if (view.window && ([view isKindOfClass:[UICollectionViewCell class]] ||
                        [view isKindOfClass:[UITableViewCell class]])) return YES;
    for (UIView *sub in view.subviews) {
        if (BXSVisibleListCell(sub, depth + 1)) return YES;
    }
    return NO;
}

static UIView *BXSHitView(UIView *root, CGPoint point) {
    @try { return [root hitTest:point withEvent:nil]; }
    @catch (__unused NSException *e) { return nil; }
}

static BOOL BXSMiddlePackagePoint(UIView *view, CGPoint p) {
    if (!view || CGRectGetWidth(view.bounds) < 80.0) return NO;
    CGFloat width = CGRectGetWidth(view.bounds);
    if (p.x < kBXSLeftBand || p.x >= width - kBXSRightBand) return NO;
    UIView *root = view.window ?: view;
    if (!BXSVisibleListCell(root, 0)) return NO;
    /* 软件源=1、源详情=2、分类插件列表=3。只接管这个第三页，
     * 不再猜测具体单元格类名；第二页和插件详情页均不走本补丁。 */
    UINavigationController *nav = BXSNavigationAtPoint(view, p);
    return nav && nav.viewControllers.count == 3;
}

static BOOL BXSMiddlePackageTouch(UIGestureRecognizer *recognizer) {
    if (![recognizer isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    UIView *view = [recognizer view];
    CGPoint p = [(UIPanGestureRecognizer *)recognizer locationInView:view];
    return BXSMiddlePackagePoint(view, p);
}

static BOOL BXSPatchedOriginalShouldBegin(id self, SEL _cmd, UIGestureRecognizer *recognizer) {
    /* 让 0.4.16 原全局 pan 在这次触摸中退出，避免与本补丁重复返回。
     * 左右边缘和其他视图仍完整走原实现。 */
    if (BXSMiddlePackageTouch(recognizer)) return NO;
    if (sBXSOriginalShouldBegin)
        return ((BOOL (*)(id, SEL, id))sBXSOriginalShouldBegin)(self, _cmd, recognizer);
    return YES;
}

static void BXSHookOriginalDelegate(void) {
    if (sBXSHooked) return;
    Class cls = NSClassFromString(@"BXEdgePanV3Delegate");
    if (!cls) return;
    Method method = class_getInstanceMethod(cls, @selector(gestureRecognizerShouldBegin:));
    if (!method) return;
    sBXSOriginalShouldBegin = method_getImplementation(method);
    if (!sBXSOriginalShouldBegin) return;
    method_setImplementation(method, (IMP)BXSPatchedOriginalShouldBegin);
    sBXSHooked = YES;
}

static UIViewController *BXSVisibleController(void) {
    UIWindow *window = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (!w.hidden && w.isKeyWindow) { window = w; break; }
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

static UINavigationController *BXSNavigationAtPoint(UIView *root, CGPoint point) {
    UIView *hit = BXSHitView(root, point);
    UIResponder *responder = hit;
    NSInteger guard = 0;
    while (responder && guard++ < 40) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            UIViewController *vc = (UIViewController *)responder;
            UINavigationController *nav = vc.navigationController;
            if (nav.viewControllers.count > 1) return nav;
        }
        responder = [responder nextResponder];
    }
    UIViewController *top = BXSVisibleController();
    UINavigationController *nav = top.navigationController;
    if (nav.viewControllers.count > 1) return nav;
    if ([top isKindOfClass:[UINavigationController class]] &&
        [(UINavigationController *)top viewControllers].count > 1)
        return (UINavigationController *)top;
    return nil;
}

@interface BXSileoPackageBackDelegate : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)bxs_handlePan:(UIPanGestureRecognizer *)pan;
@end

@implementation BXSileoPackageBackDelegate

+ (instancetype)shared {
    static BXSileoPackageBackDelegate *delegate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ delegate = [[self alloc] init]; });
    return delegate;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    UIView *root = gestureRecognizer.view;
    CGPoint point = [touch locationInView:root];
    if (!BXSMiddlePackagePoint(root, point)) return NO;

    /* 在触摸落下时就建立优先级，而不是等单元格 pan 已经 Began 后再禁用它。
     * 这样文字、标题和单元格空白上的第一次滑动就不会被随机抢占。 */
    UIView *hit = BXSHitView(root, point);
    NSInteger depth = 0;
    for (UIView *v = hit; v && depth++ < 24; v = v.superview) {
        for (UIGestureRecognizer *other in v.gestureRecognizers ?: @[]) {
            if (other == gestureRecognizer) continue;
            BOOL competingSwipe = [other isKindOfClass:[UIPanGestureRecognizer class]] ||
                                  [other isKindOfClass:[UISwipeGestureRecognizer class]];
            if (!competingSwipe) continue;
            if ([v isKindOfClass:[UIScrollView class]] &&
                other == [(UIScrollView *)v panGestureRecognizer]) continue;
            @try { [other requireGestureRecognizerToFail:gestureRecognizer]; }
            @catch (__unused NSException *e) { }
        }
    }
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (!BXSMiddlePackageTouch(gestureRecognizer)) return NO;
    UIView *view = gestureRecognizer.view;
    CGPoint p = [(UIPanGestureRecognizer *)gestureRecognizer locationInView:view];
    CGPoint velocity = [(UIPanGestureRecognizer *)gestureRecognizer velocityInView:view];
    /* 明显垂直滚动或反向横滑直接失败，把触摸还给列表；其余右滑由本补丁优先判断。 */
    if (velocity.x < -10.0 ||
        (fabs(velocity.y) > fabs(velocity.x) * 1.6 && fabs(velocity.y) > 30.0)) return NO;
    if (!BXSNavigationAtPoint(view, p)) return NO;
    objc_setAssociatedObject(gestureRecognizer, &kBXSConsumedKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
        shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    if (![other isKindOfClass:[UIPanGestureRecognizer class]]) return YES;
    UIView *view = other.view;
    if ([view isKindOfClass:[UIScrollView class]] &&
        other == [(UIScrollView *)view panGestureRecognizer]) return YES;

    UIGestureRecognizerState state = other.state;
    CGPoint t = [(UIPanGestureRecognizer *)other translationInView:view];
    BOOL activeRight = (state == UIGestureRecognizerStateBegan ||
                        state == UIGestureRecognizerStateChanged) &&
                       t.x > 4.0 && t.x >= fabs(t.y) * 0.8;
    if (activeRight) {
        __weak UIGestureRecognizer *weakOther = other;
        other.enabled = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ weakOther.enabled = YES; });
    }
    return YES;
}

- (void)bxs_handlePan:(UIPanGestureRecognizer *)pan {
    UIGestureRecognizerState state = pan.state;
    if (state != UIGestureRecognizerStateChanged && state != UIGestureRecognizerStateEnded) return;
    if (objc_getAssociatedObject(pan, &kBXSConsumedKey)) return;

    CGPoint t = [pan translationInView:pan.view];
    CGPoint v = [pan velocityInView:pan.view];
    BOOL horizontal = fabs(t.y) <= fabs(t.x) * 1.35 + 8.0;
    BOOL enough = state == UIGestureRecognizerStateChanged
        ? (t.x >= 22.0)
        : (t.x >= 20.0 && (t.x >= 38.0 || v.x >= 160.0));
    if (!horizontal || !enough) return;

    objc_setAssociatedObject(pan, &kBXSConsumedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UINavigationController *nav = BXSNavigationAtPoint(pan.view, [pan locationInView:pan.view]);
    if (nav.viewControllers.count < 2) return;
    UIGestureRecognizer *stock = nav.interactivePopGestureRecognizer;
    if (stock.state == UIGestureRecognizerStateBegan ||
        stock.state == UIGestureRecognizerStateChanged) return;

    CATransition *fade = [CATransition animation];
    fade.type = kCATransitionFade;
    fade.duration = 0.08;
    fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [nav.view.layer addAnimation:fade forKey:@"bxSileoPackageBack"];
    [nav popViewControllerAnimated:NO];
}

@end

static void BXSInstallOnWindow(UIWindow *window) {
    if (!window || objc_getAssociatedObject(window, &kBXSInstalledKey)) return;
    BXSileoPackageBackDelegate *delegate = [BXSileoPackageBackDelegate shared];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:delegate action:@selector(bxs_handlePan:)];
    pan.delegate = delegate;
    pan.cancelsTouchesInView = YES;
    pan.delaysTouchesBegan = NO;
    pan.delaysTouchesEnded = NO;
    [window addGestureRecognizer:pan];
    objc_setAssociatedObject(window, &kBXSInstalledKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void BXSInstall(void) {
    BXSHookOriginalDelegate();
    for (UIWindow *window in [UIApplication sharedApplication].windows)
        BXSInstallOnWindow(window);
}

__attribute__((constructor)) static void BXSInit(void) {
    if (!BXSIsSileo()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        BXSInstall();
        [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            BXSInstall();
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ BXSInstall(); });
    });
}
