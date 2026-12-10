# 直接调用 Xcode 的 clang 构建（不需要 Theos，也不链接 libsubstrate）。
# 在 macOS 上执行：make
#
# 产物：build/0aaa90hz.dylib（arm64 + arm64e，已用 ldid 做 ad-hoc 签名）

SDK      ?= $(shell xcrun --sdk iphoneos --show-sdk-path)
CC       ?= xcrun --sdk iphoneos clang
DYLIB    := build/0aaa90hz.dylib

all: $(DYLIB)

$(DYLIB): Tweak.m
	@mkdir -p build
	$(CC) \
		-arch arm64 -arch arm64e \
		-miphoneos-version-min=15.0 \
		-isysroot "$(SDK)" \
		-dynamiclib -fobjc-arc -O2 \
		-Wl,-undefined,dynamic_lookup \
		-Wl,-install_name,@loader_path/0aaa90hz.dylib \
		-framework Foundation -framework CoreFoundation \
		-framework UIKit -framework QuartzCore \
		-o $@ Tweak.m
	ldid -S $@

clean:
	rm -rf build

.PHONY: all clean
