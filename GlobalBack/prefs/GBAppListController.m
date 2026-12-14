//
//  GBAppListController.m
//  GlobalBackPrefs
//
//  应用黑名单：列出已安装的普通 App（App Store / TrollStore / 越狱 App），
//  开关打开 = 在该 App 内停用全局返回。改动立即写入偏好并广播，无需 respring。
//

#import "GBAppListController.h"
#import <objc/runtime.h>

static NSString *const kGBPrefsDomain = @"com.ps.globalback";
static NSString *const kGBPrefsChangedNotification = @"com.ps.globalback/prefsChanged";
static NSString *const kGBDisabledAppsKey = @"DisabledApps";

#pragma mark - 枚举已安装 App

/// 读取 /var/jb/Applications、/var/containers/Bundle/Application 下的 App。
/// 不扫 /Applications，避免把系统 App 列出来（系统 App 本来就不注入）。
static NSArray<NSDictionary *> *GBEnumerateInstalledApps(void) {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seenIdentifiers = [NSMutableSet set];

    NSArray<NSString *> *roots = @[
        @"/var/jb/Applications",
        @"/var/containers/Bundle/Application"
    ];

    void (^addApp)(NSString *) = ^(NSString *appPath) {
        if (![appPath hasSuffix:@".app"]) {
            return;
        }

        NSString *infoPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
        if (![info isKindOfClass:[NSDictionary class]]) {
            return;
        }

        NSString *identifier = info[@"CFBundleIdentifier"];
        if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) {
            return;
        }
        // 系统 App 不注入，列出来只会造成误解。
        if ([identifier hasPrefix:@"com.apple."]) {
            return;
        }
        if ([seenIdentifiers containsObject:identifier]) {
            return;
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

        [seenIdentifiers addObject:identifier];
        [result addObject:@{
            @"name": name,
            @"identifier": identifier
        }];
    };

    for (NSString *root in roots) {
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

            if ([entry hasSuffix:@".app"]) {
                addApp(path);
                continue;
            }

            // App Store / TrollStore 的容器目录（UUID），里面才是 .app
            NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:path error:NULL];
            for (NSString *child in children) {
                if ([child hasSuffix:@".app"]) {
                    addApp([path stringByAppendingPathComponent:child]);
                }
            }
        }
    }

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];

    return result;
}

#pragma mark - 控制器

@interface GBAppListController ()
@property (nonatomic, copy) NSArray<NSDictionary *> *apps;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@end

@implementation GBAppListController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.tableView.rowHeight = 56.0;

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.tableView.backgroundView = self.spinner;
    [self.spinner startAnimating];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSDictionary *> *apps = GBEnumerateInstalledApps();
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) {
                return;
            }
            self.apps = apps;
            [self.spinner stopAnimating];
            self.tableView.backgroundView = nil;
            [self.tableView reloadData];
        });
    });
}

#pragma mark UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.apps.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"已安装应用（%lu）", (unsigned long)self.apps.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"打开开关 = 在该 App 内停用全局返回。修改立即生效，无需注销或重启。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const cellIdentifier = @"GBAppCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellIdentifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellIdentifier];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UISwitch *toggle = [[UISwitch alloc] init];
        [toggle addTarget:self action:@selector(toggleApp:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    }

    NSDictionary *app = self.apps[indexPath.row];
    cell.textLabel.text = app[@"name"];
    cell.detailTextLabel.text = app[@"identifier"];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

    UISwitch *toggle = (UISwitch *)cell.accessoryView;
    toggle.tag = indexPath.row;
    toggle.on = [self gb_isAppDisabled:app[@"identifier"]];

    return cell;
}

#pragma mark - 读写偏好

- (NSUserDefaults *)gb_defaults {
    return [[NSUserDefaults alloc] initWithSuiteName:kGBPrefsDomain];
}

- (BOOL)gb_isAppDisabled:(NSString *)identifier {
    NSArray *disabled = [[self gb_defaults] arrayForKey:kGBDisabledAppsKey];
    return [disabled containsObject:identifier];
}

- (void)toggleApp:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.apps.count) {
        return;
    }

    NSString *identifier = self.apps[sender.tag][@"identifier"];
    NSUserDefaults *defaults = [self gb_defaults];
    NSMutableArray<NSString *> *disabled = [[defaults arrayForKey:kGBDisabledAppsKey] mutableCopy];
    if (!disabled) {
        disabled = [NSMutableArray array];
    }

    if (sender.isOn) {
        if (![disabled containsObject:identifier]) {
            [disabled addObject:identifier];
        }
    } else {
        [disabled removeObject:identifier];
    }

    [defaults setObject:disabled forKey:kGBDisabledAppsKey];
    [defaults synchronize];

    // 广播给所有进程，已经运行的 App 会立刻重新读取设置。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kGBPrefsChangedNotification,
                                         NULL,
                                         NULL,
                                         true);
}

@end
