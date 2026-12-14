//
//  GBCompat.h
//  GlobalBackPrefs
//
//  最小化的 Preferences 声明。
//
//  正常情况下 iOS SDK 里带 Preferences 的私有头文件（或 .tbd），直接用系统的；
//  构建环境缺头文件时用下面的声明顶上。两者 ABI 一致，运行时都是同一个类，
//  链接阶段由 -framework Preferences 提供符号。
//
//  本面板刻意不依赖 CepheiPrefs：少一个第三方运行时依赖，就少一种
//  「面板载入失败 / 缺框架」的可能。
//

#ifndef GB_COMPAT_H
#define GB_COMPAT_H

#import <UIKit/UIKit.h>

#if __has_include(<Preferences/PSListController.h>)
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#else

@interface PSSpecifier : NSObject
@property (nonatomic, readonly) NSMutableDictionary *properties;
@property (nonatomic, readonly) id identifier;
@end

@interface PSListController : UIViewController {
    NSMutableArray *_specifiers;
}
- (NSMutableArray *)specifiers;
- (void)setSpecifiers:(NSMutableArray *)specifiers;
- (void)reloadSpecifiers;
- (NSMutableArray *)loadSpecifiersFromPlistName:(NSString *)name target:(PSListController *)target;
- (id)readPreferenceValue:(PSSpecifier *)specifier;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
@end

#endif

#endif /* GB_COMPAT_H */
