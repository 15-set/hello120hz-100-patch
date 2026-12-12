# 直接 clang 构建 0.4.20 三合一整合协调补丁。
SDK   := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC    := xcrun --sdk iphoneos clang
IOS   := 15.0
NAME  := 0aaa100hz
DYLIB := build/$(NAME).dylib
SRC   := BXIntegratedFix.m
STUBS := stubs

CFLAGS := -isysroot "$(SDK)" -dynamiclib -fobjc-arc -fblocks -O2 \
          -x objective-c++ -std=c++17 -I$(STUBS) \
          -Wl,-undefined,dynamic_lookup \
          -Wl,-install_name,@loader_path/$(NAME).dylib \
          -framework Foundation -framework CoreFoundation -framework UIKit -framework QuartzCore

all: $(DYLIB)

build/$(NAME)-arm64.dylib: $(SRC) $(wildcard $(STUBS)/Preferences/*.h)
	@mkdir -p build
	$(CC) -target arm64-apple-ios$(IOS) $(CFLAGS) -o $@ $(SRC)

build/$(NAME)-arm64e.dylib: $(SRC) $(wildcard $(STUBS)/Preferences/*.h)
	@mkdir -p build
	$(CC) -target arm64e-apple-ios$(IOS) $(CFLAGS) -o $@ $(SRC)

$(DYLIB): build/$(NAME)-arm64.dylib build/$(NAME)-arm64e.dylib
	file $^
	lipo -info build/$(NAME)-arm64.dylib
	lipo -info build/$(NAME)-arm64e.dylib
	lipo -create $^ -output $@
	@if command -v ldid >/dev/null 2>&1; then ldid -S $@; else codesign -f -s - $@; fi

clean:
	rm -rf build

.PHONY: all clean
