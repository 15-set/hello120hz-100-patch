# GlobalBack — 全局左滑返回（iOS 15.3.1 Rootless）
#
# 用法（在 macOS / Linux + Theos 环境）：
#   make clean && make package THEOS_PACKAGE_SCHEME=rootless
#
# 说明：
#   - 本 Makefile 已默认使用 rootless 打包方案（安装到 /var/jb）。
#   - 必须同时出 arm64 与 arm64e：rootless iOS 15 的 Preferences 进程是 arm64e，
#     只带 arm64 切片会让面板报 "have 'arm64', need 'arm64e'" 而加载失败；
#     App Store 下载的 App 也普遍是 arm64e，缺切片会导致手势根本不注入。
#     这里对每个 target 显式声明 ARCHS，并在打包前硬校验切片，缺 arm64e 直接失败。
#   - 设置面板不再依赖 CepheiPrefs：只链接系统私有框架 Preferences，
#     少一个运行时依赖就少一种「面板载入失败」的可能。

export THEOS_PACKAGE_SCHEME = rootless

TARGET := iphone:clang:latest:15.0
ARCHS := arm64 arm64e
INSTALL_TARGET_PROCESSES := Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := GlobalBack
GlobalBack_FILES := Tweak.xm
GlobalBack_CFLAGS := -fobjc-arc
GlobalBack_FRAMEWORKS := UIKit QuartzCore
GlobalBack_ARCHS := arm64 arm64e
include $(THEOS)/makefiles/tweak.mk

BUNDLE_NAME := GlobalBackPrefs
GlobalBackPrefs_FILES := prefs/GBRootListController.m prefs/GBAppListController.m
GlobalBackPrefs_CFLAGS := -fobjc-arc -Iprefs
GlobalBackPrefs_FRAMEWORKS := UIKit
GlobalBackPrefs_EXTRA_FRAMEWORKS := Preferences
# iOS SDK 的私有框架搜索路径里没有 Preferences 的 stub（theos 下的 SDK 会报
# "ld: framework 'Preferences' not found"），所以自带一个只声明所需 ObjC 类符号的
# .tbd，install-name 指向真机上的 /System/Library/PrivateFrameworks 路径。
GlobalBackPrefs_LDFLAGS := -F$(THEOS_PROJECT_DIR)/prefs/stubs
GlobalBackPrefs_INSTALL_PATH := /Library/PreferenceBundles
GlobalBackPrefs_RESOURCE_DIRS := prefs/Resources
GlobalBackPrefs_ARCHS := arm64 arm64e
include $(THEOS)/makefiles/bundle.mk

before-package::
	@set -euo pipefail; \
	for BIN in .theos/obj/debug/GlobalBack.dylib .theos/obj/debug/GlobalBackPrefs.bundle/GlobalBackPrefs \
	           .theos/obj/GlobalBack.dylib .theos/obj/GlobalBackPrefs.bundle/GlobalBackPrefs; do \
	  [ -f "$$BIN" ] || continue; \
	  INFO=$$(lipo -info "$$BIN"); echo "$$INFO"; \
	  case "$$INFO" in *arm64e*) ;; *) echo "!! $$BIN 缺 arm64e 切片"; exit 1;; esac; \
	done

after-install::
	install.exec "killall -9 Preferences 2>/dev/null || true"
