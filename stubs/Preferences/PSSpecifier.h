/* 最小 Preferences 头文件桩（Xcode SDK 不包含 Preferences.framework）。
 * 只声明 BXAppListHook 用到的 API，运行时由 Preferences 进程里的真类实现。 */
#import <UIKit/UIKit.h>

typedef enum {
    PSGroupCell = 0,
    PSLinkCell = 1,
    PSLinkListCell = 2,
    PSListItemCell = 3,
    PSTitleValueCell = 4,
    PSSliderCell = 5,
    PSSwitchCell = 6,
    PSStaticTextCell = 7,
    PSSubtitleSwitchCell = 8,
    PSRadioGroupCell = 9,
    PSTextFieldCell = 10,
    PSButtonCell = 11
} PSCellType;

@interface PSSpecifier : NSObject
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                  target:(id)target
                                     set:(SEL)set
                                     get:(SEL)get
                                  detail:(Class)detail
                                    cell:(NSInteger)cell
                                    edit:(Class)edit;
+ (instancetype)groupSpecifierWithName:(NSString *)name;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
- (id)userInfo;
- (NSString *)name;
- (void)setName:(NSString *)name;
- (id)target;
- (SEL)getter;
- (SEL)setter;
@end

@interface PSListController : UIViewController
- (NSArray *)specifiers;
- (void)reloadSpecifiers;
- (id)readPreferenceValue:(PSSpecifier *)specifier;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
- (void)setTitle:(NSString *)title;
@end
