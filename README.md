# Oback — 跟手边缘手势返回（roothide / iOS 16.4.1）

在 iOS 16.4.1 **roothide** 越狱环境下为所有 App 提供「边缘内滑返回」：
左缘、右缘内滑都能返回上一页，弹窗可从边缘滑动关闭，带胶囊指示与触感反馈，并有 PreferenceLoader 设置面板。

---

## 工程结构

```
Oback/
├── Makefile                      # roothide 打包配置（SUBPROJECTS = Preferences）
├── control                       # Debian 包信息（Version 由 CI sed 注入：0.1.<run_number>+<hash>）
├── Oback.plist                   # 注入过滤（com.apple.UIKit → 全部 App 进程；%ctor 内再排除系统进程 / 扩展）
├── Tweak.xm                      # hook：UINavigationController setDelegate / viewDidLoad / viewDidAppear / viewDidLayoutSubviews；nav delegate 转发器
├── ObackManager.h/.m             # 手势管理器：挂边缘 pan、仲裁、驱动 pop/dismiss、兜底返回、独占压制、日志与诊断
├── ObackTransition.h/.m          # 边缘枚举 / 参数对象 / 胶囊指示等公共定义
├── ObackPreferences.h/.m         # 偏好读取（三候选文件 + cfprefsd 合并；Darwin 通知驱动缓存失效）
├── layout/…/ObackSettings.plist  # PreferenceLoader 入口
└── Preferences/                  # 设置面板 bundle（ARC）
    ├── ObackSettingsController.*  # 主面板
    ├── ObackAppListController.*   # 白名单 / 黑名单 / 左缘排除等 App 选择页
    ├── ObackPrefsBridge.h         # 跨进程偏好读写桥（写入后广播 com.zlhkf.oback.prefsChanged）
    └── Resources/Root.plist
```

## 构建

push 到 `main` 由 GitHub Actions 自动出 roothide `.deb`（见 `.github/workflows/build.yml`）。
本地：roothide 版 Theos 下 `make clean package`，产物在 `packages/`。

## 工作方式（当前实现）

- **左缘返回**：nav.view 上挂边缘 pan，起滑时关掉系统原生 `interactivePopGestureRecognizer`，
  直接驱动系统原生交互转场（跟手、可取消），收尾交还 UIKit。用户关闭「左边缘返回」或该 App 在左缘排除名单时，
  不再关原生左滑，并还原此前由 Oback 关掉的原生手势。
- **右缘返回**：非交互 pop，松手达到阈值才 `popViewControllerAnimated:`。
- **弹窗关闭**：直接用 App 自己的 `dismissViewControllerAnimated:`，不再替换 `transitioningDelegate`；
  遵守 `isModalInPresentation`、`presentationControllerShouldDismiss:`，不关 `UIAlertController`。
- **不接管的情形**：转场进行中、`hidesBackButton` 且无左侧按钮的页面、文本选择手柄上的触摸、扩展进程。
- **兜底返回**：nav 不可 pop 时，左缘可触发左上角「返回 / 关闭」控件或网页后退（面板可关）。
- **偏好**：设置面板写入后广播 Darwin 通知，各 App 的偏好缓存立即失效；另在 App 回前台、以及最长 15 秒兜底时刷新。

## 安装后

新打开的 App 自动生效；已在运行的 App 上滑杀掉重开即可（不再重启 backboardd）。

## 硬规则（改代码前必读）

- 禁用全局 `presentViewController:` 劫持（必黑屏）。
- 设置面板禁用自定义 cell 类 / `cellClassForSpecifier:` / `PSApplicationCell` / `[super willDisplayCell:]` / `setAction:`。
- 私有类一律 `NSClassFromString`；交互控制器不得继承 `UIPercentDrivenInteractiveTransition`。
- tweak 是 MRC：不能写 `__weak`，需要弱引用用 `objc_storeWeak` / `NSHashTable weakObjects`。
- `triggerWidth` 勿 < 35；`whitelistMode` 默认 NO；`control` 版本号只由 CI `sed` 注入。
- `ObackManager.m` 为 CRLF 换行，编辑时保持。

## 参考仓库

- [LuckyPia/Flashback](https://github.com/LuckyPia/Flashback) — 第三方全局手势返回库（管理器/配置项思路）
- [forkingdog/FDFullscreenPopGesture](https://github.com/forkingdog/FDFullscreenPopGesture) — 全屏返回、破解系统边缘限制
- [banchichen/TZScrollViewPopGesture](https://github.com/banchichen/TZScrollViewPopGesture) — scrollView 与返回手势共存
- [AnthoPakPak/PanCake](https://github.com/AnthoPakPak/PanCake) — tweak 层全局 interactive dismiss
- 掘金《iOS 手势滑动返回总结》—「截图栈 + 视差」经典实现思路
- [roothide/Developer](https://github.com/RootHide/Developer) — roothide tweak 构建文档

## 免责声明

本工程仅用于学习与研究，请在自己拥有且已越狱的设备上使用。roothide 默认不注入 SpringBoard，
手势工作在 UIKit 层（App 内）生效。
