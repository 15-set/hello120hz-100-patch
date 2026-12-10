# 直接调用 Xcode 的 clang 构建（不需要 Theos，也不链接 libsubstrate）。
# 在 macOS 上执行：make
#
# 产物：build/0aaa100hz.dylib（arm64 + arm64e，已做 ad-hoc 签名）

SDK   := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC    := xcrun --sdk iphoneos clang
IOS   := 15.0
NAME  := 0aaa100hz
DYLIB := build/$(NAME).dylib

CFLAGS := -isysroot "$(SDK)" -dynamiclib -fobjc-arc -O2 \
          -Wl,-undefined,dynamic_lookup \
          -Wl,-install_name,@loader_path/$(NAME).dylib \
          -framework Foundation -framework CoreFoundation \
          -framework UIKit -framework QuartzCore

all: $(DYLIB)

build/$(NAME)-arm64.dylib: Tweak.m
	@mkdir -p build
	$(CC) -target arm64-apple-ios$(IOS) $(CFLAGS) -o $@ Tweak.m

build/$(NAME)-arm64e.dylib: Tweak.m
	@mkdir -p build
	$(CC) -target arm64e-apple-ios$(IOS) $(CFLAGS) -o $@ Tweak.m

$(DYLIB): build/$(NAME)-arm64.dylib build/$(NAME)-arm64e.dylib
	lipo -create $^ -output $@
	@# 优先用 ldid；没有就用 macOS 自带 codesign 做 ad-hoc 签名
	@if command -v ldid >/dev/null 2>&1; then ldid -S $@; else codesign -f -s - $@; fi

clean:
	rm -rf build

.PHONY: all clean
