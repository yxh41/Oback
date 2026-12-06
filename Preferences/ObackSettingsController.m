//
//  ObackSettingsController.m
//  Oback 设置页主控制器 —— 由 Root.plist 描述所有开关/滑块/文本框，
//  域统一为 com.zlhkf.oback（与 ObackPreferences.m 的 initWithSuiteName 一致）。
//
//  滑块样式（仿截图）：每行右侧显示当前数值+单位（小字、靠上），
//  用户拖动滑块时即时跟手更新。
//

#import "ObackSettingsController.h"
#import <UIKit/UIKit.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import "ObackPrefsBridge.h"   // 重置时同步清空全局 plist（绕过 roothide per-app NSUserDefaults 容器化）

// ⚠️ roothide 的 PSListController.h 未公开声明 setPreferenceValue:forSpecifier:，
// 但 PreferenceLoader 运行时确实实现该方法；补前向声明让 [super setPreferenceValue:...]
// 通过 -Werror 编译。否则 25c47cf 会因 "no visible @interface declares the selector" 编译失败、不出 .deb。
@interface PSListController (ObackSetPrefForward)
- (void)setPreferenceValue:(id)value forSpecifier:(PSSpecifier *)specifier;
@end

// PSSpecifier 头未声明 setProperty:forKey:，补声明以直接调用（避免 performSelector 泄漏警告 -Werror 编译失败）
@interface PSSpecifier (ObackSetProp)
- (void)setProperty:(id)property forKey:(NSString *)key;
@end

// [R9] PSListController 的 cachedCellForSpecifier: 未在公开头声明，补前向声明以便拿到**屏幕上那个 cell**
// 直接改文字（PSButtonCell 只在创建时读一次 label，只改 specifier 属性屏幕不会重绘）。
@interface PSListController (ObackCachedCellForward)
- (UITableViewCell *)cachedCellForSpecifier:(PSSpecifier *)specifier;
- (void)reloadSpecifier:(PSSpecifier *)specifier animated:(BOOL)animated;
@end

// 方案B（弹窗/sheet 下拉返回）专属设置项——关掉「弹窗返回增强设置」开关时整体隐藏，
// 避免用户在日常用方案A（原生 nav pop）时误调这些"调了无变化"的滑块。
@interface ObackSettingsController ()
@property (nonatomic, strong) NSMutableArray *allSpecifiers;   // 完整 specifier 列表（过滤前），供按开关显隐方案B 项
// [R9] 直写按钮（接管即独占 / 调试日志）标题同步：见实现处注释
- (NSString *)_obButtonTitleForAction:(NSString *)action;
- (BOOL)_obSetCellTitle:(UITableViewCell *)cell text:(NSString *)text;
- (void)_obApplyButtonTitleToSpecifier:(PSSpecifier *)spec;
- (void)_obRefreshToggleButtonForAction:(NSString *)action;
- (void)_obEnsureValueLabelForCell:(UITableViewCell *)cell spec:(PSSpecifier *)spec;
@end

// ── 每个滑块 key 对应的单位后缀 ──────────────────────────────
static NSDictionary *_obSliderUnits(void) {
    static NSDictionary *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{
            @"triggerWidth":    @" pt",
            @"duration":        @" s",
            @"commitRatio":     @"",
            @"commitVelocity":  @"",
        };
    });
    return d;
}

@implementation ObackSettingsController {
    NSMutableDictionary<NSString *, UILabel *> *_valueLabels; // key → 右侧数值标签
}

#pragma mark - 跨 App 写入桥（roothide 容器隔离修复，与黑名单 adcaf5f 同思路）

// roothide 下 PreferenceLoader 的标准 cell 写入经 NSUserDefaults(suiteName:) 会落到「设置」App 自身容器副本，
// 而 tweak 注入其它 App 时读的是全局文件（见 ObackPreferences._mergedPrefs 优先读全局文件）。
// 故每个标准开关/滑块的变更都额外镜像写一份到全局文件，确保「设置」与「tweak」命中同一物理文件。
// 否则如「调试日志」开关会看似能拨动、tweak 却永远读不到（恒为默认 NO → 不写日志）。
- (void)setPreferenceValue:(id)value forSpecifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value forSpecifier:specifier];
    NSString *key = [specifier propertyForKey:@"key"];
    if (key) oback_setGlobalPref(key, value);
}

// 兜底镜像：每次打开设置页，把各开关/滑块的当前值从「设置」App 自身容器(suite)同步到
// 跨 App 共享全局文件。roothide 下标准 cell 的写入经 NSUserDefaults(suiteName:) 落「设置」App
// 容器副本，tweak 注入其它 App 读的是全局文件（ObackPreferences._mergedPrefs 优先全局）；
// 若 PreferenceLoader 不回调 setPreferenceValue:（部分 roothide 版本），仅靠本兜底即可让
// 「设置」与「tweak」命中同一物理文件，避免「开关拨了但 tweak 读不到（恒为默认 NO → 不写日志）」。
// 配合 setPreferenceValue: 的实时镜像，覆盖「回调被调用」与「不被调用」两种情形。
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!_specifiers) [self specifiers];
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"com.zlhkf.oback"];   // ARC bundle：不用 autorelease（会编译失败）
    NSDictionary *gAll = oback_globalPrefs();   // [prefs-boundary1] 三候选合并真值，供下方迁移守卫使用
    for (PSSpecifier *spec in _specifiers) {
        NSString *key = [spec propertyForKey:@"key"];
        if (!key) continue;
        // [R9] 直写按钮两键以全局文件为真值，不走 suite 镜像（见下方专用分支）
        if ([key isEqualToString:@"exclusivePop"] || [key isEqualToString:@"debugLog"]) continue;
        // [prefs-boundary1] 只迁移、不复写：三候选全局文件里已有真值的 key 一律不动，
        // 防止 suite 陈旧值把用户通过直写按钮 / App 名单页设好的值反向覆盖。
        id val = [d objectForKey:key];
        if (val && ![gAll objectForKey:key]) oback_setGlobalPref(key, val);
    }
    // [R9] 两个「直写按钮」键以**全局文件**为唯一真值：禁止用 suite 旧值回写覆盖。
    // 旧实现会对所有 key 一律 suite → 全局镜像，若 suite 里残留历史值（PSSwitchCell 时代），
    // 打开设置页就会把刚开启的功能改回关闭。这里对这两键单独走「只迁移、不复写」。
    NSDictionary *_dg = oback_globalPrefs();   // [prefs-boundary1] 三候选合并，避免单看 ③ 误判「全局无真值」
    NSUserDefaults *_suite = [[NSUserDefaults alloc] initWithSuiteName:@"com.zlhkf.oback"];
    // [prefs-boundary1] 仅当三候选全局偏好「完全为空」（全新安装 / 刚重置）时才做一次性迁移；
    // 只要已有任意键，就绝不让 suite 旧值参与，堵死「开关刚开就被回写关掉」。
    if (_dg.count == 0) {
        for (NSString *bk in @[@"exclusivePop", @"debugLog"]) {
            id _sv = [_suite objectForKey:bk];
            if (_sv) oback_setGlobalPref(bk, _sv);
        }
    }
    // [R9] 同步两个直写按钮标题：specifier + 可见 cell 一起改。
    // viewWillAppear 时 cell 可能尚未创建，未建的那部分由 willDisplayCell: 在显示时补齐（双保险）。
    for (PSSpecifier *spec in _specifiers) {
        if ([self _obButtonTitleForAction:[spec propertyForKey:@"action"]])
            [self _obApplyButtonTitleToSpecifier:spec];
    }

    // [标签修复 A] resume 已显示的滑块 cell 不会重走 willDisplayCell:，右侧数值标签会丢；
    // 这里遍历「已加载」cell 补齐/刷新（首进页 cell 尚未加载时 cachedCellForSpecifier: 返回 nil，
    // 由 willDisplayCell: 兜底，互不冲突）。
    // ⚠️ 铁律（勿改回）：本环境（roothide / iOS 16.4.1）PSListController【未实现】-tableView。
    // 实证：2026-11-12 设置 App 崩溃 SIGABRT，doesNotRecognizeSelector，栈帧
    //   ObackSettings+0x4664 = [self tableView]（0x4660 bl tableView 桩）← -[UIViewController __viewWillAppear:]。
    // 故禁止用 self.tableView / .visibleCells / indexPathForCell:；改用**已验证安全**的
    // cachedCellForSpecifier:（上方按钮标题同步即用它，崩溃前已正常执行）。
    // 注：[super respondsToSelector:] 挡不住此坑（receiver 仍是 self，从子类查起恒 YES）。
    // 再用 respondsToSelector: 兜底：即便某环境连 cachedCellForSpecifier: 都没有，也只会「不刷新标签」，绝不闪退。
    if ([self respondsToSelector:@selector(cachedCellForSpecifier:)]) {
        for (PSSpecifier *spec in _specifiers) {
            UITableViewCell *cell = [self cachedCellForSpecifier:spec];
            if (!cell) continue;
            [self _obEnsureValueLabelForCell:cell spec:spec];
        }
    }
}

#pragma mark - 行图标（SF Symbols 线性图标，透明底，随系统色调/深浅色）

// 只走 PSSpecifier 原生的 iconImage 属性，由 PSTableCell 自己显示：
// 不建自定义 cell、不碰 cellClassForSpecifier:、不碰 willDisplayCell:（遵守仓库铁律）。
// 统一画进 29×29 透明画布居中，保证各行文字左对齐；再转模板图，跟随 cell tintColor 着色。
// 滑块行与分组行不加图标。符号不存在时（老系统）直接跳过该行，不影响其它行。
static NSDictionary *_obIconMap(void) {
    static NSDictionary *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{
            @"leftEnabled":       @"arrow.left.to.line",
            @"rightEnabled":      @"arrow.right.to.line",
            @"hapticEnabled":     @"waveform",
            @"胶囊风格": @"capsule",
            @"whitelistMode":     @"checklist",
            @"白名单":   @"checkmark.circle",
            @"黑名单":   @"nosign",
            @"左缘排除": @"hand.raised",
            @"无动画修复": @"wand.and.stars",
            @"选择页面": @"rectangle.stack",
            @"toggleExclusivePop": @"lock",
            @"不独占的 App": @"lock.open",
            @"fallbackBack":      @"arrow.uturn.left",
            @"fallbackBackClose": @"xmark.circle",
            @"fallbackBackViewTree": @"viewfinder",
            @"fallbackBackWeb":   @"safari",
            @"不兜底的 App": @"minus.circle",
            @"toggleDebugLog":    @"ladybug",
            @"showDebugLog":      @"doc.text",
            @"dumpDiagnostics":   @"stethoscope",
            @"doubleReturnDiag":  @"arrow.left.arrow.right",
            @"diagBanner":        @"terminal",
            @"resetSettings":     @"arrow.counterclockwise",
        };
    });
    return d;
}

static UIImage *_obIconImage(NSString *symbol) {
    if (!symbol.length) return nil;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17
                                                                                      weight:UIImageSymbolWeightRegular];
    UIImage *sym = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    if (!sym) return nil;
    CGSize box = CGSizeMake(29, 29);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:box format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGSize s = sym.size;
        CGFloat k = MIN(1.0, MIN(22.0 / MAX(s.width, 1), 22.0 / MAX(s.height, 1)));
        CGSize d = CGSizeMake(s.width * k, s.height * k);
        [sym drawInRect:CGRectMake((box.width - d.width) / 2, (box.height - d.height) / 2, d.width, d.height)];
    }];
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static void _obApplyIcons(NSArray *specs) {
    NSDictionary *map = _obIconMap();
    for (PSSpecifier *spec in specs) {
        if (![spec isKindOfClass:[PSSpecifier class]]) continue;
        NSString *k = [spec propertyForKey:@"key"];
        NSString *a = [spec propertyForKey:@"action"];
        // 跳转行（PSLinkCell）没有 key/action，按 Root.plist 里的 label 匹配；改 label 时记得同步这里
        NSString *n = spec.name;
        NSString *sym = (k ? map[k] : nil) ?: (a ? map[a] : nil) ?: (n ? map[n] : nil);
        UIImage *img = _obIconImage(sym);
        if (img) [spec setProperty:img forKey:@"iconImage"];
    }
}

- (NSArray *)specifiers {
    if (!_allSpecifiers) {
        _allSpecifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        _obApplyIcons(_allSpecifiers);
    }
    // [方案B 清理] 已删除自定义转场及其专属设置；面板即最终列表，始终完整返回。
    _specifiers = _allSpecifiers;
    return _allSpecifiers;
}

#pragma mark - PSSliderCell delegate（端点文字）

// 端点值保持简洁：>=1 整数，<1 两位小数
- (NSString *)slider:(id)slider titleForMinimumValue:(float)value {
    return [self _obFormatValue:value];
}
- (NSString *)slider:(id)slider titleForMaximumValue:(float)value {
    return [self _obFormatValue:value];
}

// 当前值也格式化一下（PSSliderCell 自身也可能显示）
- (NSString *)slider:(id)slider titleForCurrentValue:(float)value {
    return [self _obFormatValue:value];
}

#pragma mark - 右侧实时数值标签 + UISlider 监听

/*  布局示意：
 *
 *  ┌──────────────────────────────────────────┐
 *  │ 触发宽度 (pt)                   40 pt   │  ← label 行(小字,靠上)
 *  │  [───●──────────────────────────]        │  ← PSSliderCell 滑块
 *  └──────────────────────────────────────────┘
 *
 *  willDisplayCell: 里做两件事：
 *  1. 找到 PSSliderCell 内嵌的 UISlider，从 .value 读真值初始化标签
 *  2. 给 UISlider 加 UIControlEventValueChanged → _obSliderChanged: 跟手更新
 */

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    // ⚠️ 铁律（勿改回）：**绝不**调 [super tableView:willDisplayCell:forRowAtIndexPath:]。
    // 本环境（roothide / iOS 16.4.1）的 PSListController【未实现】该方法，调用即 doesNotRecognizeSelector 闪退。
    // 实证：2026-09-14 设置 App 崩溃日志 SIGABRT，栈帧为
    //   [UIResponder doesNotRecognizeSelector:] ← ___forwarding___ ← ObackSettings ←
    //   -[UITableView _notifyWillDisplayCell:forIndexPath:]
    // ⚠️ 且 [super respondsToSelector:@selector(...)] **挡不住这个坑**：给 super 发消息时 receiver 仍是 self，
    // NSObject 的 respondsToSelector: 从 receiver 的【实际类】（即本子类）开始查找，而本子类自己实现了该方法
    // → 恒返回 YES → 照样调父类不存在的实现 → 崩。判断父类是否实现须用
    //   [[self superclass] instancesRespondToSelector:@selector(...)]
    // （注意：tableView:didSelectRowAtIndexPath: 与之不同——PSListController 确实实现了它，黑白名单页长期稳定即实证。）
    PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
    if (!spec) return;

    // [R9] 两个「直写按钮」（接管即独占 / 调试日志）的文字必须**每次显示**都按全局文件真值重设。
    // 原因：PSButtonCell 的文字只在 cell 创建时读一次 specifier 的 label；之后仅
    // [spec setProperty:@"label"] **不会**重绘屏幕（本类又从不 reloadSpecifier）
    // ⇒ 出现「功能已开、按钮却一直显示：关」，用户无法从界面确认状态。
    // 这里直接用 cell.textLabel 落地（与 ObackAppListController 同一套已验证写法），
    // 并顺手把 specifier 的 label 对齐，供 reload/兜底路径复用。
    NSString *btnTitle = [self _obButtonTitleForAction:[spec propertyForKey:@"action"]];
    if (btnTitle) {
        [spec setProperty:btnTitle forKey:@"label"];
        [self _obSetCellTitle:cell text:btnTitle];
        return;   // 按钮行不参与滑块标签逻辑（且本方法绝不调 super）
    }

    NSString *key = [spec propertyForKey:@"key"];
    if (!_obSliderUnits()[key]) return;   // 非滑块行，跳过（不调 super）

    // [标签修复] 把「找 slider + 建/刷右侧数值标签 + 重定位」抽成公共方法，
    // willDisplayCell: 与 viewWillAppear: 都调用（resume 已显示的 cell 不会再走 willDisplayCell:，标签会丢）。
    [self _obEnsureValueLabelForCell:cell spec:spec];
}

// UISlider UIControlEventValueChanged 回调 —— 直接跟手更新标签
- (void)_obSliderChanged:(UISlider *)sender {
    NSString *key = objc_getAssociatedObject(sender, "ob_key");
    if (!key) return;
    UILabel *lbl = _valueLabels[key];
    if (!lbl) return;
    [self _obRefreshLabel:lbl key:key value:sender.value];
    // 拖动时数值长度可能变化（如 9→10、0.25→1），重新自适应宽度并右对齐，防裁切
    UIView *sup = lbl.superview;
    CGFloat w = sup ? sup.bounds.size.width : 0;
    if (w > 0) {
        [lbl sizeToFit];
        CGFloat lw = lbl.frame.size.width;
        lbl.frame = CGRectMake(w - lw - 16, 2, lw, 18);
    }
}

#pragma mark - 内部辅助

// 格式化：>=1 整数，<1 两位小数
- (NSString *)_obFormatValue:(float)v {
    return (v >= 1.0f)
        ? [NSString stringWithFormat:@"%.0f", v]
        : [NSString stringWithFormat:@"%.2f", v];
}

// 刷新标签文字：数值 + 单位
- (void)_obRefreshLabel:(UILabel *)lbl key:(NSString *)key value:(float)value {
    NSString *unit = _obSliderUnits()[key] ?: @"";
    NSString *num = [self _obFormatValue:value];
    lbl.text = [num stringByAppendingString:unit];
}

// [标签修复] 在指定 cell 内找到 PSSliderCell 的 UISlider，建立（或复用）右侧数值标签并刷新；
// 同时设 continuous=YES，确保拖动中持续触发 UIControlEventValueChanged → 标签跟手（否则只在松手更新）。
// 由 willDisplayCell:（首进/重进页）与 viewWillAppear:（resume 已显示 cell）共同调用，覆盖两种时机。
- (void)_obEnsureValueLabelForCell:(UITableViewCell *)cell spec:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"key"];
    if (!_obSliderUnits()[key]) return;

    // 在 PSSliderCell 内部找到 UISlider
    UISlider *slider = nil;
    for (UIView *sub in cell.contentView.subviews) {
        if ([sub isKindOfClass:[UISlider class]]) { slider = (UISlider *)sub; break; }
        for (UIView *deep in sub.subviews) {
            if ([deep isKindOfClass:[UISlider class]]) { slider = (UISlider *)deep; break; }
        }
        if (slider) break;
    }
    if (!slider) return;

    slider.continuous = YES;   // [标签修复 B] 跟手刷新关键

    // 创建/复用右侧数值标签
    UILabel *lbl = _valueLabels[key];
    if (!lbl || !lbl.superview || lbl.superview != cell.contentView) {
        if (lbl && lbl.superview && lbl.superview != cell.contentView) [lbl removeFromSuperview];
        lbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 60, 18)];
        lbl.textAlignment = NSTextAlignmentRight;
        lbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        if (@available(iOS 13.0, *)) {
            lbl.textColor = [UIColor secondaryLabelColor];
        } else {
            lbl.textColor = [UIColor darkGrayColor];
        }
        lbl.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [cell.contentView addSubview:lbl];
        if (!_valueLabels) _valueLabels = [NSMutableDictionary dictionary];
        _valueLabels[key] = lbl;
        [slider addTarget:self action:@selector(_obSliderChanged:) forControlEvents:UIControlEventValueChanged];
        objc_setAssociatedObject(slider, "ob_key", key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }

    [self _obRefreshLabel:lbl key:key value:slider.value];

    // 定位：右上角，垂直偏上；按文字自适应宽度防裁切
    CGFloat margin = 16;
    CGFloat w = cell.contentView.bounds.size.width;
    if (w > 0) {
        [lbl sizeToFit];
        CGFloat lw = lbl.frame.size.width;
        lbl.frame = CGRectMake(w - lw - margin, 2, lw, 18);
    }
}

#pragma mark - 重置设置

// PSButtonCell 的 action 会打到本控制器（无参调用，安全）
- (void)resetSettings {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"恢复默认设置"
                         message:@"所有设置会恢复默认，白名单、黑名单和各项排除也会清空。确定吗？"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [self _obPerformReset];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 立即打印诊断

// PSButtonCell 的 action 会打到本控制器（无参调用，安全）。向所有已注入 Oback 的 App 广播一次诊断请求，
// 各 App 的 ObackManager 收到后把 [Oback-diag] 写入手机本地文件 /var/mobile/oback_diag.log（含前台/后台 App 真实 bid），
// 无需重启 App，也无需 Mac（诊断行由各 App 自己写文件，不在本面板内联打印，故改用跨进程写文件 + 手机上展示）。
// 注：2026-09-15 起「设置」App 本身也会注入 Oback（开关 settingsAppEnabled 控制，默认开），
// 但诊断仍走「各进程自己写文件」的老路子——统一输出源，避免同一次诊断出现两种写入格式。
- (void)dumpDiagnostics {
    // 先清空上次诊断文件，便于本次拿到干净快照
    NSString *path = @"/var/mobile/oback_diag.log";
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    // 广播：各 App 的 ObackManager 收到后把诊断行追加写入上述文件
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.zlhkf.oback.diagNow"),
                                         NULL, NULL, TRUE);
    // 等各 App 写完（~1s）再读文件并在手机上展示，完全不依赖 Mac。
    // 用 performSelector:afterDelay: 而非 dispatch_after —— 避免依赖 <dispatch/dispatch.h>
    // （theos 精简头文件子集不一定透传，DISPATCH_TIME_NOW/NSEC_PER_SEC 会成未声明标识符导致 -Werror 编译失败）。
    [self performSelector:@selector(_obShowDiagFile) withObject:nil afterDelay:1.0];
}

#pragma mark - [v11] 显示调试日志（App 内弹窗，绕开沙盒文件隔离）

// 广播 showLog 通知：后台的 Oback App 收到后注册「回到前台」监听，用户切回该 App 时自动弹出内存日志。
- (void)showDebugLog {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.zlhkf.oback.showLog"),
                                         NULL, NULL, TRUE);
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"调试日志"
                         message:@"已请求各 App 显示内存中的调试日志。请切回目标 App（如 QQ/TIM），它回到前台时会自动弹出日志窗口；长按文本框全选复制，发我即可定位文本选择等问题。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好"
                                          style:UIAlertActionStyleDefault
                                        handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - [R9] 直写按钮标题同步（治「功能已开、按钮仍显示：关」）

// 传 action 名 → 返回该按钮当前应显示的标题（读**全局文件真值**，即按钮直写的那个文件）；
// 非直写按钮返回 nil，调用方据此判断「这是不是按钮行」。
- (NSString *)_obButtonTitleForAction:(NSString *)action {
    if (!action) return nil;
    BOOL isExcl = [action isEqualToString:@"toggleExclusivePop"];
    BOOL isDbg  = [action isEqualToString:@"toggleDebugLog"];
    if (!isExcl && !isDbg) return nil;
    BOOL on = NO;
    id v = oback_globalPrefForKey(isExcl ? @"exclusivePop" : @"debugLog");
    if (v) on = [v boolValue];
    if (isExcl) return on ? @"手势独占：开" : @"手势独占：关";
    return on ? @"调试日志：开" : @"调试日志：关";
}

// 落地文字：优先 textLabel，找不到就扫 contentView 里的 UILabel（防某些版本 PSButtonCell 自带 label）。
// 返回 YES 表示确实改到了某个 label。
- (BOOL)_obSetCellTitle:(UITableViewCell *)cell text:(NSString *)text {
    if (!cell || !text) return NO;
    if (cell.textLabel) { cell.textLabel.text = text; return YES; }
    for (UIView *sub in cell.contentView.subviews) {
        if ([sub isKindOfClass:[UILabel class]]) { ((UILabel *)sub).text = text; return YES; }
    }
    return NO;
}

// 把标题同时落到 specifier 与**当前屏幕上**的 cell（点按后立即生效）。
- (void)_obApplyButtonTitleToSpecifier:(PSSpecifier *)spec {
    if (!spec) return;
    NSString *t = [self _obButtonTitleForAction:[spec propertyForKey:@"action"]];
    if (!t) return;
    [spec setProperty:t forKey:@"label"];
    BOOL painted = NO;
    if ([self respondsToSelector:@selector(cachedCellForSpecifier:)]) {
        UITableViewCell *c = [self cachedCellForSpecifier:spec];
        if (c) painted = [self _obSetCellTitle:c text:t];
    }
    // 拿不到可见 cell（未上屏 / 该版本无此 API）时退化为只刷这一行：会重走 willDisplayCell:，结果一致。
    if (!painted) [self reloadSpecifier:spec animated:NO];
}

// 按 action 名找到对应 specifier 并刷新它。
- (void)_obRefreshToggleButtonForAction:(NSString *)action {
    if (!action) return;
    for (PSSpecifier *spec in _specifiers) {
        if ([[spec propertyForKey:@"action"] isEqualToString:action]) {
            [self _obApplyButtonTitleToSpecifier:spec];
            return;
        }
    }
}

// [P9] 调试日志开关改为按钮直写：点按直接 oback_setGlobalPref 写全局文件，
// 不依赖 PreferenceLoader 的 setPreferenceValue: 回调（用户 roothide 下该回调不可靠，开关拨了 tweak 读不到）。
// 复用与黑名单相同的写路径（ObackAppListController 直写，已证明 tweak 可读到），确保 toggle 一定生效。
- (void)toggleDebugLog {
    BOOL cur = NO;
    id v = oback_globalPrefForKey(@"debugLog");
    if (v) cur = [v boolValue];
    BOOL next = !cur;
    oback_setGlobalPref(@"debugLog", @(next));
    // [R9] 刷新标题：只改 specifier 属性屏幕**不会**变（PSButtonCell 不重读 label），
    // 故同时把文字落到当前可见的 cell（治「已开却仍显示：关」）。
    [self _obRefreshToggleButtonForAction:@"toggleDebugLog"];
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"调试日志"
                         message:(next ? @"已开启。回 QQ 做几次手势，再用「显示调试日志」查看内存日志。" : @"已关闭。")
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// [R5] 接管即独占开关改为按钮直写：与调试日志同机制。roothide 下 PSSwitchCell 的
// setPreferenceValue: 回调不可靠，拨动后值只留在「设置」App 的 suite，全局文件不更新，
// 导致 tweak 注入其它 App 读到恒为默认 NO（即「开关拨了、日志却显示没开、瞬闪还在」）。
// 点按直接 oback_setGlobalPref 写全局文件，确保 toggle 一定落到 tweak 可读的位置。
- (void)toggleExclusivePop {
    BOOL cur = NO;
    id v = oback_globalPrefForKey(@"exclusivePop");
    if (v) cur = [v boolValue];
    BOOL next = !cur;
    oback_setGlobalPref(@"exclusivePop", @(next));
    // [R9] 同 toggleDebugLog：specifier 与可见 cell 一起刷
    [self _obRefreshToggleButtonForAction:@"toggleExclusivePop"];
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"手势独占"
                         message:(next ? @"已开启。回目标 App 做一次边缘滑动即可生效（瞬闪/抢手势应消失）。" : @"已关闭。")
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// 读本地诊断文件并在手机上以文本框展示（无 Mac 也能看）；空文件给排查提示
- (void)_obShowDiagFile {
    NSString *path = @"/var/mobile/oback_diag.log";
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!content.length) {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"诊断"
                             message:@"尚未收到任何 App 的诊断数据。请确认：\n① 已注入 Oback 的 App 正在运行（前台或后台）；\n② 这些 App 至少做过一次边缘手势（此时才会注册诊断观察者）。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    UIViewController *vc = [[UIViewController alloc] init];   // ARC bundle：禁止 autorelease（否则 -Werror 编译失败）
    vc.title = @"Oback 诊断（各 App）";
    UITextView *tv = [[UITextView alloc] initWithFrame:vc.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UIFont *tvFont = [UIFont fontWithName:@"Menlo" size:11];
    if (!tvFont) tvFont = [UIFont systemFontOfSize:11];
    tv.font = tvFont;
    tv.text = content;
    tv.editable = NO;
    [vc.view addSubview:tv];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                           target:self
                                                                           action:@selector(_obDismissDiag)];
    vc.navigationItem.rightBarButtonItem = done;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)_obDismissDiag {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// 真正执行重置：清空 com.zlhkf.oback 域 → 重建 specifiers → 表格回弹默认值
- (void)_obPerformReset {
    NSString *domain = @"com.zlhkf.oback";
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:domain];
    [d removePersistentDomainForName:domain];
    [d synchronize];
    // 同步清空全局文件（roothide 跨 App 共享来源）：否则 tweak 侧仍读得到旧黑名单/白名单
    oback_removeGlobalPrefs();

    // 丢掉缓存的右侧数值标签（reload 后 willDisplayCell: 会按新默认值重建）
    _valueLabels = [NSMutableDictionary dictionary];

    // 重建 specifiers 并刷新表格：所有开关/滑块回到 Root.plist 的 <default>
    [self reloadSpecifiers];
}

@end
