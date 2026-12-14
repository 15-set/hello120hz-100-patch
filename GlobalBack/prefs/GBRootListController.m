//
//  GBRootListController.m
//  GlobalBackPrefs
//
//  设置首页：
//  - 总开关、动画速度、触发灵敏度保存在 com.ps.globalback
//  - 任何一项改动都会发送 Darwin 通知，让所有已注入的 App 立即重新读取设置
//

#import "GBRootListController.h"
#import "GBAppListController.h"

static NSString *const kGBPrefsDomain = @"com.ps.globalback";
static NSString *const kGBPrefsChangedNotification = @"com.ps.globalback/prefsChanged";

@implementation GBRootListController

/// CepheiPrefs 用这个方法决定从 bundle 里的哪个 plist 读取 specifier。
/// 没有 CepheiPrefs 时也不会被调用，下面的 viewDidLoad 里还有一层兜底。
+ (NSString *)hb_specifierPlist {
    return @"Root";
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"全局返回";

    // 兜底：如果 PreferenceLoader / CepheiPrefs 没有自动装载 Root.plist，这里手动装载。
    if ([[self specifiers] count] == 0) {
        [self setSpecifiers:[self loadSpecifiersFromPlistName:@"Root" target:self]];
    }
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
