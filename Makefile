# 直接用 Xcode 的 clang 构建（不依赖 Theos / libsubstrate）。
# 产物：build/0aaa100hz.dylib（arm64 + arm64e，已做 ad-hoc 签名）

SDK   := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC    := xcrun --sdk iphoneos clang
IOS   := 15.0
NAME  := 0aaa100hz
DYLIB := build/$(NAME).dylib
SRC   := Tweak.xm BXAppListHook.xm
STUBS := stubs
BUNDLE := build/Bottom-xPrefs
PFILES := prefs/BottomxPrefs.m

CFLAGS := -isysroot "$(SDK)" -dynamiclib -fobjc-arc -fblocks -O2 \
          -x objective-c++ -std=c++17 -I$(STUBS) \
          -Wl,-undefined,dynamic_lookup \
          -Wl,-install_name,@loader_path/$(NAME).dylib \
          -framework Foundation -framework CoreFoundation \
          -framework UIKit -framework QuartzCore

all: $(DYLIB) $(BUNDLE)

build/Bottom-xPrefs-arm64: $(PFILES) $(wildcard $(STUBS)/Preferences/*.h)
	@mkdir -p build
	$(CC) -target arm64-apple-ios$(IOS) -isysroot "$(SDK)" -bundle -fobjc-arc -fblocks \
	      -O2 -I$(STUBS) -Wl,-undefined,dynamic_lookup \
	      -framework Foundation -framework UIKit -o $@ $(PFILES)

build/Bottom-xPrefs-arm64e: $(PFILES) $(wildcard $(STUBS)/Preferences/*.h)
	@mkdir -p build
	$(CC) -target arm64e-apple-ios$(IOS) -isysroot "$(SDK)" -bundle -fobjc-arc -fblocks \
	      -O2 -I$(STUBS) -Wl,-undefined,dynamic_lookup \
	      -framework Foundation -framework UIKit -o $@ $(PFILES)

$(BUNDLE): build/Bottom-xPrefs-arm64 build/Bottom-xPrefs-arm64e
	lipo -create $^ -output $@
	@if command -v ldid >/dev/null 2>&1; then ldid -S $@; else codesign -f -s - $@; fi

build/$(NAME)-arm64.dylib: $(SRC) $(wildcard $(STUBS)/Preferences/*.h)
	@mkdir -p build
	$(CC) -target arm64-apple-ios$(IOS) $(CFLAGS) -o $@ $(SRC)

build/$(NAME)-arm64e.dylib: $(SRC) $(wildcard $(STUBS)/Preferences/*.h)
	@mkdir -p build
	$(CC) -target arm64e-apple-ios$(IOS) $(CFLAGS) -o $@ $(SRC)

$(DYLIB): build/$(NAME)-arm64.dylib build/$(NAME)-arm64e.dylib
	lipo -create $^ -output $@
	@if command -v ldid >/dev/null 2>&1; then ldid -S $@; else codesign -f -s - $@; fi

clean:
	rm -rf build

.PHONY: all clean
