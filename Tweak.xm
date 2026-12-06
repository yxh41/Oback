#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import "ObackManager.h"
#import "ObackTransition.h"
#import "ObackPreferences.h"

// 转发器丢弃消息（重入 / 无人响应）时显式清零 NSInvocation 返回值，
// 避免调用方读到未初始化的返回缓冲区（标量、结构体返回值尤其明显）。
static void _obZeroInvocationReturn(NSInvocation *inv) {
    NSUInteger len = [[inv methodSignature] methodReturnLength];
    if (len == 0) return;
    NSMutableData *zero = [NSMutableData dataWithLength:len];
    [inv setReturnValue:[zero mutableBytes]];
}

static void *kNavDelegateKey = &kNavDelegateKey;
extern void *kPanKey;   // 定义于 ObackManager.m：window 上挂载的 Oback 全屏 pan 手势

#pragma mark - 冲突插件检测（仅诊断，不阻断）
// 已知与 Oback 可能共存的 tweak（AppTool）。2026-07-25 起解除退避（仅诊断）；
// 真机中 AppTool 共存曾疑似令 QQ 注入期秒杀，但用户实测其他 app 在 Oback+AppTool 共存下均正常，
// 判定 QQ 闪退为其他问题，故维持「不阻断」：检测到 AppTool 仅打日志，Oback 仍照常注入
// （setDelegate 包装 + 启动手势管理器 + 挂边缘 pan），两插件共存均生效。
// 检测在运行时（App 启动后所有 dylib 已加载）惰性解析一次并缓存，避免 %ctor 阶段顺序问题导致漏检。
static BOOL _obackBackOffResolved = NO;

static BOOL oback_shouldBackOff(void) {
    // 2026-08-14 起：仅做运行时检测并打印诊断日志，不再据此退避——
    // 用户实测其他 app 在 Oback+AppTool 共存下均正常，判定 QQ 闪退为其他问题，两插件均保持生效。
    if (_obackBackOffResolved) return NO;
    _obackBackOffResolved = YES;
    NSArray<NSString *> *incompatible = @[ @"AppTool" ];
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *img = _dyld_get_image_name(i);
        if (!img) continue;
        NSString *name = [NSString stringWithUTF8String:img];
        if (!name) continue;
        for (NSString *n in incompatible) {
            if ([[name lastPathComponent] hasPrefix:n]) { OBLog(@"oback: 检测到 %@ 共存（仅诊断，Oback 仍生效）", n); return NO; }
        }
    }
    OBLog(@"oback backoff resolved = 0 (无冲突插件)");
    return NO;
}

#pragma mark - UINavigationController delegate 转发器

// 包一层 delegate：保留 App 原有 delegate，同时注入我们的 pop 动画/交互
@interface ObackNavDelegate : NSObject <UINavigationControllerDelegate> {
    BOOL _obReentering;   // 重入守卫：转发期间置位，打断 App delegate ↔ 代理 互递归
    id   _obOriginalWeak; // [batch1] 原 delegate 的零化弱引用存储（objc_storeWeak/objc_loadWeak，MRC 可用）
}
// [batch1] 原为 assign：App 的 delegate 释放后（UIKit 原生是 weak 会自动置 nil）这里留下悬垂指针，
// 之后的 willShow/didShow 等转发 → respondsToSelector/forwardInvocation 向已释放对象发消息 → EXC_BAD_ACCESS。
// 现改为 objc_storeWeak 零化弱引用（手写访问器，见 @implementation）。
@property (nonatomic, assign) id<UINavigationControllerDelegate> original;
@property (nonatomic, assign) UINavigationController *nav;
@end

@implementation ObackNavDelegate

// [batch1] 零化弱引用访问器（MRC 下用 runtime 的 objc_storeWeak / objc_loadWeak 实现 weak 语义）
- (id<UINavigationControllerDelegate>)original { return objc_loadWeak(&_obOriginalWeak); }
- (void)setOriginal:(id<UINavigationControllerDelegate>)o { objc_storeWeak(&_obOriginalWeak, o); }
- (void)dealloc { objc_storeWeak(&_obOriginalWeak, nil); [super dealloc]; }

- (id<UIViewControllerAnimatedTransitioning>)navigationController:(UINavigationController *)nav
                                  animationControllerForOperation:(UINavigationControllerOperation)operation
                                               fromViewController:(UIViewController *)from
                                                 toViewController:(UIViewController *)to {
    BOOL interacting = [ObackManager shared].interacting;
    OBLog(@"nav-anim query (op=%ld interacting=%d)", (long)operation, interacting);
    // [R7 诊断] 非 Oback 驱动的 pop（op=2 且 interacting=0）→ 抓出当时已不在 Possible 的手势 = 真正发起 pop 的凶手。
    // 用途：验证方案A 打击面是否命中真凶（RightDragPan）；若日志仍冒出别的类名 = 漏网的第二凶手。
    if (operation == UINavigationControllerOperationPop && !interacting) {
        [[ObackManager shared] _obDiagLogPopFirerForNav:nav];
    }
    // [R8] push 时对账「独占常驻压制」：新页面（QQ 逐页新建 RightDragPan）的对手手势是 push 时/后才挂上的；
    // 旧实现对账只在启动链接与边缘懒补链(2s 节流)时跑 ⇒ 用户 push 后立刻滑回（日志9 仅隔 1s）时该实例还没被收编，
    // 非交互瞬返仍可能出现 1 次。这里 push 转场开始即对账，并在 0.35s 后补扫一次（抓懒建的实例）。
    if (operation == UINavigationControllerOperationPush) {
        [[ObackManager shared] _obReconcileExclusivePersistentSuppressForNav:nav];
    }
    // 仅在我们手势驱动返回时接管 pop 动画；普通返回按钮走 App 原生转场（避免破坏/黑屏）
    if (operation == UINavigationControllerOperationPop && interacting) {
        // 方案 A：返回 nil → 系统原生交互 pop（toView 由 UIKit 原生处理，
        // 根除自定义转场 reparent toView 进 containerView 导致的空白 / 导航栏损坏 / scrollView 错位）。
        // 系统默认转场由 _UINavigationInteractiveTransition 驱动，ObackManager 已用
        // handleNavigationTransition: 把 window pan 喂给它做 scrub。
        OBLog(@"nav-anim -> nil (方案A: 系统原生 pop)");
        return nil;
    }
    id ret = nil;
    // [prefs-boundary1] 重入短路收窄到「转发给 self.original」这一段：上方 R7 诊断 / R8 push 对账 /
    // 方案A 接管判断是 Oback 自己的逻辑，重入时也必须执行；否则 QQ 逐页新建的 RightDragPan
    // 会漏一次收编，中间非交互瞬返偶发回归（guard-hardening1 把整个方法短路是过度收窄）。
    if (!_obReentering && self.original && [self.original respondsToSelector:_cmd]) {
        _obReentering = YES;
        @try {
            ret = [self.original navigationController:nav animationControllerForOperation:operation
                                fromViewController:from toViewController:to];
        } @finally {
            _obReentering = NO;
        }
    }
    OBLog(@"nav-anim -> %@ (original/nil path)", ret ? NSStringFromClass([ret class]) : @"nil");
    return ret;
}

- (id<UIViewControllerInteractiveTransitioning>)navigationController:(UINavigationController *)nav
                         interactionControllerForAnimationController:(id<UIViewControllerAnimatedTransitioning>)animator {
    BOOL interacting = [ObackManager shared].interacting;
    OBLog(@"nav-intc query (animator=%@ interacting=%d)", NSStringFromClass([animator class]), interacting);
    // [方案B] 左缘 nav pop 走系统原生交互转场(方案A)，交互控制器由系统 _UINavigationInteractiveTransition 提供；
    // 不再返回自定义 ObackInteractiveTransition。仅透传 App 原有 delegate。
    if (!_obReentering && self.original && [self.original respondsToSelector:_cmd]) {
        id r = nil;
        _obReentering = YES;
        @try {
            r = [self.original navigationController:nav interactionControllerForAnimationController:animator];
        } @finally {
            _obReentering = NO;
        }
        return r;
    }
    return nil;
}

// [防重入] 未显式实现的 delegate 消息统一经 forwardInvocation 转发到 self.original，转发期间置 _obReentering；
// 若 self.original 在执行中又回查/回调本代理（如抖音 delegate 从弱引用反问 nav.delegate），
// 重入的转发直接安全吞掉，彻底切断互递归（此前在 com.ss.iphone.ugc.Aweme 触发栈溢出 EXC_BAD_ACCESS）。
- (id)forwardingTargetForSelector:(SEL)sel {
    return nil;  // 全部交由 forwardInvocation 处理（带重入守卫）
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-method-access"
    sig = [super methodSignatureForSelector:sel];
#pragma clang diagnostic pop
    if (sig) return sig;
    return self.original ? [(id)self.original methodSignatureForSelector:sel] : nil;
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    SEL sel = invocation.selector;
    if (_obReentering) { _obZeroInvocationReturn(invocation); return; }  // 重入：清零返回值后安全丢弃，打断代理环
    if (self.original && [self.original respondsToSelector:sel]) {
        _obReentering = YES;
        @try {
            [invocation invokeWithTarget:self.original];
        } @finally {
            _obReentering = NO;
        }
    } else {
        _obZeroInvocationReturn(invocation);
    }
    // 注：「静默丢弃」仅指签名可得但无人响应；若 methodSignatureForSelector 取不到签名，
    //     runtime 仍会走 doesNotRecognizeSelector（与改造前 forwardingTarget 行为一致，非回归）。
}

- (BOOL)respondsToSelector:(SEL)sel {
    if (sel == @selector(navigationController:animationControllerForOperation:fromViewController:toViewController:) ||
        sel == @selector(navigationController:interactionControllerForAnimationController:))
        return YES;
    if (_obReentering) return NO;  // 重入：打断代理环
    return self.original ? [self.original respondsToSelector:sel] : [super respondsToSelector:sel];
}

@end

#pragma mark - UIViewController transitioning delegate 转发器

// ObackTransitioningDelegate 的 @interface 已移至 ObackTransition.h（Tweak.xm 与 ObackManager.m 共用）
@implementation ObackTransitioningDelegate

// [batch1] 同 ObackNavDelegate：original 改为零化弱引用，杜绝原 transitioningDelegate 释放后的悬垂转发
- (id<UIViewControllerTransitioningDelegate>)original { return objc_loadWeak(&_obOriginalWeak); }
- (void)setOriginal:(id<UIViewControllerTransitioningDelegate>)o { objc_storeWeak(&_obOriginalWeak, o); }
- (void)dealloc { objc_storeWeak(&_obOriginalWeak, nil); [super dealloc]; }

- (id<UIViewControllerAnimatedTransitioning>)animationControllerForDismissedController:(UIViewController *)dismissed {
    if (_obReentering) return nil;  // 重入：显式动画选择器也不进 self.original
    // [方案B] modal dismiss 交还系统/App 原生动画（不再创建自定义 ObackAnimator）；
    // 普通关闭按钮等系统 dismiss 亦走 App 原生动画。仅透传 App 原有 delegate（保留其自定义 modal 转场）。
    if (self.original && [self.original respondsToSelector:_cmd]) {
        id r = nil;
        _obReentering = YES;
        @try {
            r = [self.original animationControllerForDismissedController:dismissed];
        } @finally {
            _obReentering = NO;
        }
        return r;
    }
    return nil;
}

- (id<UIViewControllerInteractiveTransitioning>)interactionControllerForDismissal:(id<UIViewControllerAnimatedTransitioning>)animator {
    if (_obReentering) return nil;  // 重入：同上
    // [方案B] modal dismiss 退化为原生 dismiss（非交互，不可中途取消），不返回自定义交互控制器
    if (self.original && [self.original respondsToSelector:_cmd]) {
        id r = nil;
        _obReentering = YES;
        @try {
            r = [self.original interactionControllerForDismissal:animator];
        } @finally {
            _obReentering = NO;
        }
        return r;
    }
    return nil;
}

// [防重入] 同 ObackNavDelegate：未显式实现的消息经 forwardInvocation 转发，转发期间置 _obReentering，
// 打断 App delegate ↔ 代理 互递归（抖音等 App 实测触发）。
- (id)forwardingTargetForSelector:(SEL)sel {
    return nil;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-method-access"
    sig = [super methodSignatureForSelector:sel];
#pragma clang diagnostic pop
    if (sig) return sig;
    return self.original ? [(id)self.original methodSignatureForSelector:sel] : nil;
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    SEL sel = invocation.selector;
    if (_obReentering) { _obZeroInvocationReturn(invocation); return; }
    if (self.original && [self.original respondsToSelector:sel]) {
        _obReentering = YES;
        @try {
            [invocation invokeWithTarget:self.original];
        } @finally {
            _obReentering = NO;
        }
    } else {
        _obZeroInvocationReturn(invocation);
    }
}

- (BOOL)respondsToSelector:(SEL)sel {
    if (sel == @selector(animationControllerForDismissedController:) ||
        sel == @selector(interactionControllerForDismissal:))
        return YES;
    if (_obReentering) return NO;
    return self.original ? [self.original respondsToSelector:sel] : [super respondsToSelector:sel];
}

@end

#pragma mark - Hook

%group Oback

%hook UINavigationController

- (void)setDelegate:(id)delegate {
    // 冲突插件（AppTool 等）仅做运行时诊断打印，不阻断：Oback 始终照常包装 ObackNavDelegate。
    // 用户实测其他 app 在 Oback+AppTool 共存下均正常，故两插件均在 QQ 生效。
    if (![ObackPreferences isAllowed]) {
        %orig;
        return;
    }
    // 避免递归：已是我们自己的转发器时直接调用原方法（透传原参数）
    if ([delegate isKindOfClass:[ObackNavDelegate class]]) {
        %orig;
        return;
    }

    ObackNavDelegate *fd = objc_getAssociatedObject(self, kNavDelegateKey);
    if (!fd) {
        fd = [[ObackNavDelegate alloc] init];
        fd.nav = self;
        objc_setAssociatedObject(self, kNavDelegateKey, fd, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    fd.original = delegate;
    // 关闭系统自带左边缘返回（避免和我们手势同时驱动 handleNavigationTransition: 造成双返回）。
    // 不再对其设 requireGestureRecognizerToFail: —— 让步改由 ObackManager 的
    // gestureRecognizer:shouldRequireFailureOfGestureRecognizer: 单向处理（OUR delegate 决策，
    // 对手无法否决，且避免与系统手势互锁导致两边都不 begin）。微信等事后重开 enabled 时，
    // 我们的边缘 pan 会让步给它（单层原生返回），绝不会双触发。
    [[ObackManager shared] _obApplyNativePopPolicyForNav:self];   // [batch1] 统一策略：仅「允许+左缘开+未左缘排除」才关原生 ipg，否则还原我们关过的
    %orig(fd);
}

- (void)viewDidLoad {
    %orig;
    // App 未在初始化时设置 delegate 时，也确保我们的转发器就位
    if (!self.delegate) {
        [self setDelegate:nil];
    }
    // [2026-07-25 修复 朋友圈] 双 hook（viewDidLoad + viewDidAppear）确保微信 MMUINavigationController
    // 无论在哪一处调用 super 都能挂上边缘 pan（幂等，重复挂无效）；绕过自定义容器枚举遗漏。
    if (![ObackPreferences isAllowed] || oback_shouldBackOff()) return;
    [[ObackManager shared] _attachNavPanToNav:self win:self.view.window];
    [[ObackManager shared] _obApplyNativePopPolicyForNav:self];   // [batch1] 统一策略：仅「允许+左缘开+未左缘排除」才关原生 ipg，否则还原我们关过的
    OBLog(@"swizzle nav viewDidLoad: nav=%@ 已挂 oback 边缘 pan", NSStringFromClass([self class]));
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    // [2026-07-25 修复 朋友圈] swizzle UINavigationController 基类：任意子类（含微信 MMUINavigationController）
    // 一显示即自动挂边缘 pan 到 nav.view 并关掉系统原生 interactivePop——绕过自定义容器枚举遗漏
    // （朋友圈所在 nav 不在 win.rootViewController 标准 childViewControllers 链上，旧枚举永远漏挂 → 无返回）。
    // [batch1] 先执行原生返回策略再早退：App 运行中被加入黑名单 / 关掉左缘时，下次 nav 显示即还原原生左滑返回。
    [[ObackManager shared] _obApplyNativePopPolicyForNav:self];
    if (![ObackPreferences isAllowed] || oback_shouldBackOff()) return;
    [[ObackManager shared] _attachNavPanToNav:self win:self.view.window];
    // 全窗口链接：每 nav 显示跑一次（非每次手势），让原生 interactivePop / 插件边缘手势 /
    // 已存在的 scrollView 失败于我们的 pan（成对依赖持久）。晚到的 scrollView 由 shouldBegin 精准补链覆盖。
    UIWindow *lnkWin = self.view.window;
    if (lnkWin) [[ObackManager shared] _linkNavPopGesturesInWindow:lnkWin];
    OBLog(@"swizzle nav viewDidAppear: nav=%@ 已挂 oback 边缘 pan", NSStringFromClass([self class]));
}

- (void)viewDidLayoutSubviews {
    %orig;
    // [2026-07-25 加固] 第 3 挂载点：viewDidLoad 时 view.window 常为 nil 而早退，viewDidAppear 又
    // 可能被子类不调 super → 朋友圈等 nav 漏挂。viewDidLayoutSubviews 在 view 已布局、window 就绪后
    // 几乎必调，作为兜底挂载点（幂等：已挂过则 _attachNavPanToNav 直接 return）。此处只挂 pan +
    // 关原生 interactivePop，不做全窗口链接（layout 调用频次高，链接已在 viewDidAppear / windowBecameKey
    // 各跑一次，且晚到 scrollView 由 shouldBegin 精准补链）。
    if (![ObackPreferences isAllowed] || oback_shouldBackOff()) return;
    if (self.view.window) {
        [[ObackManager shared] _attachNavPanToNav:self win:self.view.window];
        [[ObackManager shared] _obApplyNativePopPolicyForNav:self];   // [batch1] 统一策略：仅「允许+左缘开+未左缘排除」才关原生 ipg，否则还原我们关过的
    }
}

%end

%end

%ctor {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    // [batch1] 无 bundle id（UIKit 守护进程等）与扩展进程（分享 / 键盘 / 小组件等 appex）一律不装 hook。
    // 旧逻辑只在 ObackManager.start 里跳过扩展，但 %init 已执行 ⇒ UINavigationController 的
    // viewDidLoad/viewDidAppear hook 仍会给扩展里的 nav 挂边缘 pan、关原生左滑。
    if (!bid.length) return;
    if ([[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSExtension"]) {
        NSLog(@"[Oback] %@ 是扩展进程，不注入", bid);
        return;
    }
    // 不注入任何 Apple 系统进程（SpringBoard/海报/Spotlight/各种 extension 等）。
    // 系统进程 bundle id 大小写不固定（如 SpringBoard 实为 com.apple.springboard），
    // 用前缀匹配最稳，避免误注入导致系统 UI 异常/黑屏。
    if ([bid hasPrefix:@"com.apple."]) {
        // 唯一例外：系统「设置」App（com.apple.Preferences）——用户要求在系统设置里也能用 Oback
        // 的跟手边缘返回（原生边缘返回在设置里手感与 Oback 不一致）。
        // 精确匹配、不做点前缀兜底：避免误放行设置进程的 extension。
        // 双重保险：此处 %ctor 决定是否装 hook，运行期 ObackPreferences.isAllowed 还会再据此键
        // 拦截一次（隐藏熔断键 settingsAppEnabled，默认开、面板无入口）。设置内一旦出现异常：
        // Filza 把该键置 0 → 约 2 秒内停止接管；杀掉设置 App 重开则彻底不装 hook。
        BOOL settingsOK = ([bid caseInsensitiveCompare:@"com.apple.Preferences"] == NSOrderedSame)
                          && [ObackPreferences settingsAppEnabled];
        if (!settingsOK) {
            NSLog(@"[Oback] %@ 是系统进程，不注入", bid);
            return;
        }
        NSLog(@"[Oback] 例外放行系统进程：%@（设置 App，settingsAppEnabled=YES）", bid);
    }
    // 包管理器：其「确认安装/Depiction」等页面用自定义 present 转场，
    // 我们的转场会把它渲染成黑屏（非崩溃、可上滑回桌面）。直接不注入。
    NSSet *pkgManagers = [NSSet setWithObjects:
        @"org.coolstar.Sileo",
        @"com.sileo.sileo",
        @"xyz.willy.Zebra",
        @"com.saurik.cydia",
        @"org.telesphoreos.installer",
        @"com.aboutsy.saily",
        nil];
    if ([pkgManagers containsObject:bid]) {
        NSLog(@"[Oback] %@ 是包管理器，不注入", bid);
        return;
    }
    NSLog(@"[Oback] 已注入 %@, 启动手势管理器", bid);
    %init(Oback);
    // 每个 App 启动完成后启动手势管理器
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note){
        // 冲突插件（AppTool 等）仅诊断打印，不阻断手势管理器启动；Oback 与 AppTool 共存均生效。
        [[ObackManager shared] start];
    }];
}
