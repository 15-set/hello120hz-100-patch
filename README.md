# Hello 120Hz 90/100Hz 扩展（com.king.hz100）

给官方 **Hello 120Hz 3.3.3-6** 的「优选帧率」列表补充 **90Hz** 和 **100Hz** 两个档位。

- 选择 `90` → 屏幕刷新率上限压到 90Hz
- 选择 `100` → 屏幕刷新率上限压到 100Hz
- 选择其它档位（60 / 80 / 120…）→ 本扩展完全不干预，行为与原来一致
- **不修改、不替换原插件的任何文件**，可以单独安装 / 单独卸载
- 纯运行时 hook，不链接 `libsubstrate`，对 RootHide / arm64e 更友好

## 安装

1. 先确认已安装原插件 **Hello 120Hz 3.3.3-6**（设置里能看到它的面板）
2. 安装 `com.king.hz100_1.0.0_iphoneos-arm.deb`
3. 重启 SpringBoard（或重新打开「设置」）
4. 打开 设置 → Hello 120Hz → 优选帧率，列表里会多出 **90** 和 **100** 两档

卸载：直接卸载 `com.king.hz100` 即可，原插件不受影响。

## 生效范围

| 进程 | 作用 |
| --- | --- |
| Preferences | 在原有帧率列表中插入 90 / 100 档，选中后记录 `hzCap` |
| SpringBoard / backboardd / replayd | 把 `CALayer` / `UIView` / `CADisplayLink` 的 `preferredFrameRateRange` 上限钳到 `hzCap` |

档位只在本扩展的 `com.king.hz100` 设置域（`hzCap`）里保存，选 60 / 80 / 120 等其它档位时写入 0，表示不干预。

## 构建

需要 macOS + Xcode（含 iPhoneOS SDK）。签名优先用 `ldid`，没有则自动改用系统自带的 `codesign` 做 ad-hoc 签名。

```bash
make          # 产出 build/0aaa100hz.dylib（arm64 + arm64e）
python3 tools/package.py --dylib build/0aaa100hz.dylib \
    --out dist/com.king.hz100_1.0.0_iphoneos-arm.deb
```

也可以直接推到 GitHub，由 `.github/workflows/build.yml` 在 macOS runner 上编译打包，产物在 Actions 的 Artifacts 里下载。

## 目录

```
Tweak.m                                        全部逻辑
layout/Library/MobileSubstrate/DynamicLibraries/0aaa100hz.plist   注入过滤器
debian/{control,postinst,postrm}               deb 元数据与维护脚本
tools/package.py                               不依赖 dpkg-deb 的打包脚本
```

## 说明与已知限制

- 原插件面板的 UI 字符串是加密的，本扩展不依赖任何固定文案，而是通过「列表里同时存在 120 和 60/80」来识别帧率列表，识别范围限定在 Hello 120Hz 面板内。
- 选中 90 / 100 后，原插件保存的值也是 90 / 100；原插件不认识这两个值时会按未知值处理，实际上限由本扩展负责。
- 目前仅完成静态实现，尚未在真机上验证；如某个系统版本的列表结构不同，可在 `hz_is_rate_list` 的识别条件上调整。
