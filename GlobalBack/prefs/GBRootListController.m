//
//  GBRootListController.m
//  GlobalBackPrefs
//
//  设置首页：
//  - 总开关、生效范围、动画速度、触发灵敏度保存在 com.ps.globalback
//  - 任何一项改动都发送 Darwin 通知，让所有已注入的 App 立即重新读取设置
//  - 不继承 CepheiPrefs 的 HBRootListController，纯 PSListController 即可
//

#import "GBRootListController.h"
#import "GBAppListController.h"

static NSString *const kGBPrefsChangedNotification = @"com.ps.globalback/prefsChanged";

@implementation GBRootListController {
    NSArray *_gbSpecifiers;
}

/// 标准 PreferenceBundles 写法：首次需要时从 bundle 内的 Root.plist 装载 specifier。
/// 放在 -specifiers 里而不是 viewDidLoad 里兜底，避免表格已经建好才塞数据。
- (NSArray *)specifiers {
    if (!_gbSpecifiers) {
        _gbSpecifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _gbSpecifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"全局返回";
}

#pragma mark - 设置热更新

/// 把改动广播给所有进程（App 内注入的 dylib 会立刻重新读取）。
- (void)gb_postPrefsChangedNotification {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kGBPrefsChangedNotification,
                                         NULL,
                                         NULL,
                                         true);
}

/// Root.plist 里每个可改项都写了 PostNotification，由框架负责广播；
/// 这里再补一次，保证即使某类 cell 不触发框架广播，App 侧也会刷新。
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    [self gb_postPrefsChangedNotification];
}

#pragma mark - 黑名单入口

- (void)showAppList:(PSSpecifier *)specifier {
    GBAppListController *controller = [[GBAppListController alloc] initWithStyle:UITableViewStyleGrouped];
    controller.title = @"应用黑名单";
    [self.navigationController pushViewController:controller animated:YES];
}

@end
