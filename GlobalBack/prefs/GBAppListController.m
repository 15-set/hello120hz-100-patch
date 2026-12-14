//
//  GBAppListController.m
//  GlobalBackPrefs
//
//  应用黑名单：列出已安装的 App，开关打开 = 在该 App 内停用全局返回。
//  改动直接写进 com.ps.globalback 域并广播，已运行的 App 立即重新读取，无需 respring。
//

#import "GBAppListController.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const kGBPrefsDomain = @"com.ps.globalback";
static NSString *const kGBPrefsChangedNotification = @"com.ps.globalback/prefsChanged";
static NSString *const kGBDisabledAppsKey = @"DisabledApps";

/// 这些进程根本没被注入，列出来只会让人以为黑名单失效。
static BOOL GBIsNeverInjectedIdentifier(NSString *identifier) {
    return [identifier isEqualToString:@"com.apple.springboard"] ||
           [identifier isEqualToString:@"com.apple.Preferences"] ||
           [identifier isEqualToString:@"com.apple.Brigbys"];
}

typedef NS_ENUM(NSInteger, GBAppSection) {
    GBAppSectionThirdParty = 0,
    GBAppSectionSystem = 1
};

#pragma mark - 枚举已安装 App

/// 从 .app 目录读出展示用的名字和 bundle id。
static NSDictionary *GBDescribeApp(NSString *appPath) {
    if (![appPath hasSuffix:@".app"]) {
        return nil;
    }

    NSString *infoPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:[NSDictionary class]]) {
        return nil;
    }

    NSString *identifier = info[@"CFBundleIdentifier"];
    if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) {
        return nil;
    }

    // 优先用本地化名称；NSBundle 会按系统语言挑 .lproj。
    NSString *name = nil;
    NSBundle *bundle = [NSBundle bundleWithPath:appPath];
    name = bundle.localizedInfoDictionary[@"CFBundleDisplayName"];
    if (name.length == 0) {
        name = bundle.localizedInfoDictionary[@"CFBundleName"];
    }
    if (name.length == 0) {
        name = info[@"CFBundleDisplayName"];
    }
    if (name.length == 0) {
        name = info[@"CFBundleName"];
    }
    if (name.length == 0) {
        name = [[appPath lastPathComponent] stringByDeletingPathExtension];
    }

    return @{ @"name": name, @"identifier": identifier };
}

/// 扫一个目录下的 *.app（App Store / TrollStore 的容器目录是 UUID/*.app 两级）。
static void GBScanDirectory(NSString *root, BOOL isTwoLevel, NSMutableArray<NSDictionary *> *out,
                            NSMutableSet<NSString *> *seen) {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSString *> *entries = [fileManager contentsOfDirectoryAtPath:root error:NULL];

    for (NSString *entry in entries) {
        if ([entry hasPrefix:@"."]) {
            continue;
        }

        NSString *path = [root stringByAppendingPathComponent:entry];
        BOOL isDirectory = NO;
        if (![fileManager fileExistsAtPath:path isDirectory:&isDirectory] || !isDirectory) {
            continue;
        }

        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        if ([entry hasSuffix:@".app"]) {
            [candidates addObject:path];
        } else if (isTwoLevel) {
            NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:path error:NULL];
            for (NSString *child in children) {
                if ([child hasSuffix:@".app"]) {
                    [candidates addObject:[path stringByAppendingPathComponent:child]];
                }
            }
        }

        for (NSString *appPath in candidates) {
            NSDictionary *described = GBDescribeApp(appPath);
            NSString *identifier = described[@"identifier"];
            if (!described || identifier.length == 0 || [seen containsObject:identifier]) {
                continue;
            }
            // 桌面本体不出现在黑名单里：它根本没被注入，列出来只会误导。
            if ([identifier isEqualToString:@"com.apple.springboard"]) {
                continue;
            }
            [seen addObject:identifier];
            [out addObject:described];
        }
    }
}

static NSArray<NSDictionary *> *GBSortedByName(NSMutableArray<NSDictionary *> *apps) {
    [apps sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return apps;
}

#pragma mark - LaunchServices 来源

/// 无参调用并返回对象；私有类一律按 respondsToSelector 探测，缺方法就返回 nil。
static id GBInvoke0(id target, NSString *selectorName) {
    if (!target) {
        return nil;
    }
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) {
        return nil;
    }
    return ((id (*)(id, SEL))objc_msgSend)(target, selector);
}

static NSString *GBInvokeString(id target, NSString *selectorName) {
    id value = GBInvoke0(target, selectorName);
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

/// 首选 LaunchServices：它不受 Preferences 沙盒能否读别人容器目录的影响，
/// 而且直接给出 applicationType，能准确区分第三方和系统自带。
static NSUInteger GBSplitAppsViaLaunchServices(NSMutableArray<NSDictionary *> *thirdParty,
                                              NSMutableArray<NSDictionary *> *system,
                                              NSMutableSet<NSString *> *seen) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = GBInvoke0((id)workspaceClass, @"defaultWorkspace");
    NSArray *proxies = GBInvoke0(workspace, @"allApplications");
    if (![proxies isKindOfClass:[NSArray class]]) {
        return 0;
    }

    for (id proxy in proxies) {
        NSString *identifier = GBInvokeString(proxy, @"bundleIdentifier");
        if (identifier.length == 0 || [seen containsObject:identifier] ||
            GBIsNeverInjectedIdentifier(identifier)) {
            continue;
        }

        NSString *name = nil;
        for (NSString *selectorName in @[ @"displayName", @"localizedName", @"itemName" ]) {
            name = GBInvokeString(proxy, selectorName);
            if (name.length > 0) {
                break;
            }
        }
        if (name.length == 0) {
            name = GBDescribeApp(GBInvokeString(proxy, @"path"))[@"name"];
        }
        if (name.length == 0) {
            name = identifier;
        }

        NSMutableArray<NSDictionary *> *bucket =
            [GBInvokeString(proxy, @"applicationType") isEqualToString:@"System"] ? system : thirdParty;
        [seen addObject:identifier];
        [bucket addObject:@{ @"name": name, @"identifier": identifier }];
    }

    return thirdParty.count + system.count;
}

/// 兜底：直接扫安装目录（LaunchServices 拿不到时用）。
static void GBSplitAppsViaDirectories(NSMutableArray<NSDictionary *> *thirdParty,
                                      NSMutableArray<NSDictionary *> *system,
                                      NSMutableSet<NSString *> *seen) {
    GBScanDirectory(@"/var/jb/Applications", NO, thirdParty, seen);
    GBScanDirectory(@"/var/containers/Bundle/Application", YES, thirdParty, seen);
    GBScanDirectory(@"/private/var/containers/Bundle/Application", YES, thirdParty, seen);
    GBScanDirectory(@"/Applications", NO, system, seen);
    GBScanDirectory(@"/System/Applications", NO, system, seen);

    for (NSMutableArray<NSDictionary *> *list in @[ thirdParty, system ]) {
        for (NSDictionary *app in [list copy]) {
            if (GBIsNeverInjectedIdentifier(app[@"identifier"])) {
                [list removeObject:app];
            }
        }
    }
}

static void GBSplitApps(NSArray<NSDictionary *> **thirdPartyOut, NSArray<NSDictionary *> **systemOut) {
    NSMutableArray<NSDictionary *> *thirdParty = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *system = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    if (GBSplitAppsViaLaunchServices(thirdParty, system, seen) == 0) {
        GBSplitAppsViaDirectories(thirdParty, system, seen);
    }

    *thirdPartyOut = GBSortedByName(thirdParty);
    *systemOut = GBSortedByName(system);
}

#pragma mark - 偏好读写

static NSArray *GBReadDisabledApps(void) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)kGBDisabledAppsKey,
                                                        (__bridge CFStringRef)kGBPrefsDomain);
    if (!value) {
        return @[];
    }

    NSArray *disabled = CFBridgingRelease(value);
    return [disabled isKindOfClass:[NSArray class]] ? disabled : @[];
}

static void GBWriteDisabledApps(NSArray<NSString *> *disabled) {
    CFPreferencesSetAppValue((__bridge CFStringRef)kGBDisabledAppsKey,
                             (__bridge CFPropertyListRef)disabled,
                             (__bridge CFStringRef)kGBPrefsDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kGBPrefsDomain);

    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kGBPrefsChangedNotification,
                                         NULL,
                                         NULL,
                                         true);
}

#pragma mark - 控制器

@interface GBAppListController ()
@property (nonatomic, copy) NSArray<NSDictionary *> *thirdPartyApps;
@property (nonatomic, copy) NSArray<NSDictionary *> *systemApps;
@property (nonatomic, strong) NSSet<NSString *> *disabledIdentifiers;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@end

@implementation GBAppListController

- (void)viewDidLoad {
    [super viewDidLoad];

    if (self.title.length == 0) {
        self.title = @"应用黑名单";
    }
    self.tableView.rowHeight = 56.0;
    self.disabledIdentifiers = [NSSet setWithArray:GBReadDisabledApps()];

    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.tableView.backgroundView = self.spinner;
    [self.spinner startAnimating];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSDictionary *> *thirdParty = nil;
        NSArray<NSDictionary *> *system = nil;
        GBSplitApps(&thirdParty, &system);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                return;
            }
            strongSelf.thirdPartyApps = thirdParty;
            strongSelf.systemApps = system;
            strongSelf.disabledIdentifiers = [NSSet setWithArray:GBReadDisabledApps()];
            [strongSelf.spinner stopAnimating];
            strongSelf.tableView.backgroundView = nil;
            [strongSelf.tableView reloadData];
        });
    });
}

- (NSArray<NSDictionary *> *)appsInSection:(NSInteger)section {
    return (section == GBAppSectionSystem) ? (self.systemApps ?: @[]) : (self.thirdPartyApps ?: @[]);
}

#pragma mark UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.systemApps.count > 0 ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self appsInSection:section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == GBAppSectionSystem) {
        return [NSString stringWithFormat:@"系统 App（%lu）", (unsigned long)self.systemApps.count];
    }
    return [NSString stringWithFormat:@"已安装应用（%lu）", (unsigned long)self.thirdPartyApps.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == GBAppSectionSystem) {
        return @"需要先打开「系统 App 也生效」，这里的黑名单才有意义。";
    }
    return @"打开开关 = 在该 App 内停用全局返回。修改立即生效，无需注销或重启。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const cellIdentifier = @"GBAppCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellIdentifier];
    UISwitch *toggle = nil;
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:cellIdentifier];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        toggle = [[UISwitch alloc] init];
        [toggle addTarget:self action:@selector(toggleApp:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    }

    NSDictionary *app = [self appsInSection:indexPath.section][indexPath.row];
    cell.textLabel.text = app[@"name"];
    cell.detailTextLabel.text = app[@"identifier"];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

    if (!toggle) {
        toggle = (UISwitch *)cell.accessoryView;
    }
    [toggle setOn:[self.disabledIdentifiers containsObject:app[@"identifier"]] animated:NO];

    return cell;
}

#pragma mark - 开关

- (void)toggleApp:(UISwitch *)sender {
    UITableViewCell *cell = nil;
    for (UIView *view = sender.superview; view; view = view.superview) {
        if ([view isKindOfClass:[UITableViewCell class]]) {
            cell = (UITableViewCell *)view;
            break;
        }
    }

    NSIndexPath *indexPath = cell ? [self.tableView indexPathForCell:cell] : nil;
    if (!indexPath) {
        return;
    }

    NSDictionary *app = [self appsInSection:indexPath.section][indexPath.row];
    NSString *identifier = app[@"identifier"];

    NSMutableArray<NSString *> *disabled = [[self.disabledIdentifiers allObjects] mutableCopy];
    if (sender.isOn) {
        if (![disabled containsObject:identifier]) {
            [disabled addObject:identifier];
        }
    } else {
        [disabled removeObject:identifier];
    }

    NSArray<NSString *> *snapshot = [disabled copy];
    self.disabledIdentifiers = [NSSet setWithArray:snapshot];
    GBWriteDisabledApps(snapshot);
}

@end
