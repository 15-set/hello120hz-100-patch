# 全局返回 GlobalBack

iOS 15.3.1（Rootless，`/var/jb`）可用的整页右滑返回插件。

在屏幕任意位置**从左向右**滑动，就会返回上一级；返回动作调用的是
`UINavigationController -popViewControllerAnimated:`，也就是系统「返回上一级」走的同一条原生路径：
不维护导航栈、不模拟点击返回按钮、不使用私有转场 API。

- 一次手势只返回一级；已经在最顶层时手势直接失效，**不会**回桌面、不会触发别的操作。
- 纵向滚动列表不会被误判成返回。
- 系统左边缘的原生返回手势优先，插件不会和它抢。
- 滑杆、开关、分段控件、横向翻页容器不会被抢占。
- 动画速度、触发灵敏度可调；应用黑名单可勾选；系统 App 可单独开关，全部**即时生效，无需 respring**。

## v1.1.1 变更（设置面板打开后一片空白）

- 真因：`PSListController` 的表格数据源读的是它自己的 `NSMutableArray *_specifiers` ivar
  （见 `$THEOS/vendor/include/Preferences/PSListController.h`），旧代码把装载结果存进自定义的
  `_gbSpecifiers` 再 `return`，框架那份 ivar 始终是 nil → 导航栏正常、正文零行、不崩。
  现在 `-specifiers` 直接装载并写回 `_specifiers`，`viewDidLoad` 里再提前调用一次。
- `Root.plist` 保持越狱 PreferenceBundle 的 `items` + 小写 `cell`/`label`/`key`/`defaults`/`default`
  写法（Apple 自带的 `/System/Library/PreferenceBundles/*.bundle` 与 CirDock、Mousai 同格式），
  不是 App 内 Settings.bundle 的 `PreferenceSpecifiers` + `CellType`。本次新增：生效范围开关、
  动画速度、触发灵敏度，每项都带 `PostNotification`。
- 黑名单入口用 `PSButtonCell` + `action`：PSButtonCell 必定派发 action，也不会被框架当成
  detail 控制器自己 push，跳转目标仍是本插件 push 的 `GBAppListController`。
- `GBAppListController` 优先用 `LSApplicationWorkspace -allApplications` 枚举并按
  `applicationType` 分「已安装应用 / 系统 App」两组（Preferences 在沙盒里未必读得到别人的容器目录），
  目录扫描只作为拿不到 LaunchServices 时的兜底。

## v1.1.0 变更

- **二进制改为 arm64 + arm64e 双切片**。rootless iOS 15 的「设置」进程是 arm64e，
  原来的 arm64 单切片会让面板报
  `dlopen_preflight(...) => false (mach-o file, but is an incompatible architecture (have 'arm64', need 'arm64e'))`，
  表现就是「未能载入软件包"全局返回"」；App Store 下载的 App 也普遍是 arm64e，
  缺切片时手势在第三方 App 里同样不会注入。`Makefile` 的 `before-package` 和
  CI 都会硬校验切片，缺 arm64e 直接构建失败，不会再出单架构包。
- **设置面板不再依赖 CepheiPrefs**，改为纯 `PSListController` + `-framework Preferences`，
  少一个第三方运行时依赖。
- **默认覆盖系统自带 App**（Safari、邮件、备忘录…），新增「系统 App 也生效」开关；
  黑名单列表相应分成「已安装应用」和「系统 App」两组。
- **热更新链路加固**：App 侧改为直接按域名读 `cfprefsd`（不再依赖 NSUserDefaults 实例缓存），
  `Root.plist` 每个可改项补上 `PostNotification`，`GBAppListController` 改用
  `CFPreferencesSetAppValue` 写入。
- **动画调速影响面收窄**：缩放窗口内只改 0.20~0.60s 量级的时长（导航转场），
  不再连带把 App 自身的加载动画、弹层动画一起加减速。

## 目录结构

```
GlobalBack/
├── Tweak.xm                     # 插件本体（Logos）
├── GlobalBack.plist             # MobileSubstrate 过滤器：只注入加载了 UIKit 的进程
├── Makefile                     # Theos 构建脚本（默认 rootless，强制 arm64+arm64e）
├── control                      # Debian 包信息
├── layout/                      # 安装目录骨架（rootless 时自动包裹到 /var/jb）
│   └── Library/PreferenceLoader/Preferences/GlobalBack.plist
└── prefs/
    ├── GBCompat.h               # 最小化 Preferences 声明（SDK 缺头文件时兜底）
    ├── GBRootListController.h/.m # 设置首页（PSListController）
    ├── GBAppListController.h/.m  # 应用黑名单列表
    └── Resources/
        ├── Info.plist           # 设置 bundle 信息（NSPrincipalClass = GBRootListController）
        ├── Root.plist           # 设置页 specifier
        └── icon*.png            # Settings 里显示的图标
```

## 编译（Theos）

macOS 或 Linux 上安装 Theos 后：

```bash
cd GlobalBack
make clean
make package THEOS_PACKAGE_SCHEME=rootless
```

产物在 `packages/`。`Makefile` 里已经默认 `THEOS_PACKAGE_SCHEME=rootless`，
旧版 Theos 请显式传入上面的参数。打包前的 `before-package` 会用 `lipo -info`
校验 `GlobalBack.dylib` 与 `GlobalBackPrefs` 都含 arm64e，缺切片即失败。

运行时依赖只有：`mobilesubstrate`（或 ElleKit）、`preferenceloader`。
`Preferences.framework` 是系统私有框架，由 iOS SDK 自带的 `.tbd` 提供链接符号。

CI：`.github/workflows/globalback.yml` 在 `macos-15-intel` 上装 ldid、拉 theos、
`make package`，再从产出的 deb 里解出两个二进制重新解析 Mach-O 切片，
产物上传为 artifact `globalback-deb`。

## 安装位置（rootless）

```
/var/jb/Library/MobileSubstrate/DynamicLibraries/GlobalBack.dylib
/var/jb/Library/MobileSubstrate/DynamicLibraries/GlobalBack.plist
/var/jb/Library/PreferenceBundles/GlobalBackPrefs.bundle/{GlobalBackPrefs,Info.plist,Root.plist,icon*.png}
/var/jb/Library/PreferenceLoader/Preferences/GlobalBack.plist
```

## 设置项

偏好域：`com.ps.globalback`；变更通知：Darwin 通知 `com.ps.globalback/prefsChanged`。

| 键 | 类型 | 默认 | 说明 |
| --- | --- | --- | --- |
| `Enabled` | BOOL | YES | 总开关 |
| `IncludeSystemApps` | BOOL | YES | 苹果自带 App 内是否也生效 |
| `AnimationSpeed` | float | 1.0 | 动画速度，范围 0.0 – 2.0 |
| `Sensitivity` | float | 1.0 | 触发灵敏度，范围 0.3 – 3.0 |
| `DisabledApps` | array | 空 | 黑名单 bundle id 列表 |

映射关系：

- **动画速度**：1.0 = 系统原生 0.35s；向左最低 0.0 ≈ 0.80s；向右 2.0 ≈ 0.06s（小于 0.09s 时直接无动画 pop）。
  只改变返回过渡的时长，不改变触发距离。
- **触发灵敏度**：需要滑动的距离 `clamp(72 × 灵敏度, 28, 240)` pt。
  0.3 时约 28pt（很容易触发），1.0 时 72pt（原生手感），3.0 时 216pt（轻轻一划不会触发）。
  快速轻扫另有一条速度判定：横向速度 ≥ 950 且位移 ≥ `max(60% × 阈值, 44pt)`。
- **应用黑名单**：开关打开 = 在该 App 内停用。列表读取
  `/var/jb/Applications`、`/var/containers/Bundle/Application`（第三方）与
  `/Applications`、`/System/Applications`（系统 App）；桌面与「设置」本体不列出。

每次手势开始时读取一次设置（0.5s 内存缓存）；设置页改动会立刻发 Darwin 通知，
所有已注入的进程收到后立即重新读取，所以开关、滑杆、黑名单都是热生效的。

## 实现要点

1. **原生返回**：`GBPerformNativePop()` 只调用 `popViewControllerAnimated:`。
   调速通过“在调用窗口内缩放 UIKit 动画时长”实现（钩 `UIView` 动画方法、
   `UIViewPropertyAnimator` 初始化方法、`CATransaction setAnimationDuration:`），
   不修改导航栈、不替换转场动画器；缩放只作用于 0.20~0.60s 的时长。
2. **手势对象唯一**：每个 `UINavigationController` 在 `viewDidLoad` 时挂一个
   `UIPanGestureRecognizer`，用关联对象保存；`viewDidAppear:` 兜底在 view 被替换后补挂。
   手势对象不会重复创建。
3. **放行条件**（`gestureRecognizerShouldBegin:`）：
   - 总开关关闭 / 系统 App 且「系统 App 也生效」关闭 / 当前 App 在黑名单
     / 栈里只有一层 / 正在转场 / 有模态页面 → 失败；
   - 触摸点在最左侧 22pt 且系统边缘返回手势可用 → 交给系统；
   - 方向必须是向右的横向手势（位移或速度占优），否则失败，把触摸让给滚动视图；
   - 命中 `UISlider` / `UISwitch` / `UISegmentedControl` → 失败；
   - 所在 `UIScrollView` 正在拖动 / 减速 / 跟踪，或横向容器已经滚过头部 → 失败。
4. **与滚动视图协作**：允许和 `UIScrollView` 的 pan 并行识别；一旦横向手势成立，
   临时禁用该滚动视图的 pan（结束时恢复），避免“边返回边滚动”。
5. **系统边缘手势优先**：对 `interactivePopGestureRecognizer` /
   `UIScreenEdgePanGestureRecognizer` 建立 “required to fail” 关系，不会双重返回。
6. **排除的页面**：`AVPlayerViewController`、`AVFullScreenViewController`、
   `UIAlertController`、`UIActivityViewController`、`UIDocumentPickerViewController`、
   `QLPreviewController`、`UIImagePickerController` 等。
7. **进程过滤**：`GlobalBack.plist` 只注入加载了 UIKit 的进程；`%ctor` 里再排除
   `com.apple.springboard`、`com.apple.Preferences`、`.appex` 扩展和没有
   `UIApplication` 的进程。系统 App 是否响应由 `IncludeSystemApps` 在每次手势判定时决定，
   改这个开关不需要重开 App。

## 已知限制

- 动画速度是通过缩放 UIKit 动画时长实现的近似值；极少数完全自定义转场的 App
  可能看不出速度变化（返回本身仍然工作）。
- 与其他“整页返回”类插件同时安装可能重复返回，请只保留一个。
- 桌面（SpringBoard）与「设置」本体始终不注入，这是有意设计。

## 预编译包

`GlobalBack_1.1.0_iphoneos-arm64.deb` 为 arm64 + arm64e 双切片、ad-hoc 签名，rootless 布局（`/var/jb`），
可直接用 Sileo / Zebra / dpkg 安装。安装后注销一次（或杀掉「设置」）再进「设置 → 全局返回」。
