//
//  GBCompat.h
//  GlobalBackPrefs
//
//  最小化的 Preferences / CepheiPrefs 声明。
//
//  在正常的 Theos + 已安装 SDK 头文件的环境里，会优先使用系统提供的头文件；
//  当构建环境缺少这些私有头文件时，用下面的声明顶上。两者 ABI 一致，
//  运行时都是同一个类。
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

@interface PSListController : UIViewController
- (NSArray *)specifiers;
- (void)setSpecifiers:(NSArray *)specifiers;
- (void)reloadSpecifiers;
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (id)readPreferenceValue:(PSSpecifier *)specifier;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
@end

#endif

#if __has_include(<CepheiPrefs/HBRootListController.h>)
#import <CepheiPrefs/HBRootListController.h>
#else
/// CepheiPrefs 的根控制器，实际继承 HBListController : PSListController。
@interface HBRootListController : PSListController
@end
#endif

#endif /* GB_COMPAT_H */
