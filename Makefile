# Oback — 跟手边缘手势返回（roothide / iOS 16.4.1）
# 直接用 roothide 官方 theos 分支（roothide/theos）构建：
#   make package FINALPACKAGE=1
# roothide/theos 内置 roothide package scheme，make package 直接产出
# iphoneos-arm64e 的 roothide .deb（路径即 /var/jb 布局），无需 RootHidePatcher/patch.sh。
# 注意：必须用 roothide/theos，标准 theos/theos 没有 roothide scheme。

TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME := roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := Oback
Oback_FILES := Tweak.xm \
                  ObackManager.m \
                  ObackTransition.m \
                  ObackPreferences.m

Oback_FRAMEWORKS := UIKit
Oback_PRIVATE_FRAMEWORKS :=
Oback_LIBRARIES :=
Oback_CFLAGS := -DOBACK_DIAG=1   # [P6] 开启诊断日志编译（移除即整体剔除 [diag-*] 诊断日志，出极简包）

include $(THEOS_MAKE_PATH)/tweak.mk

# 偏好设置子工程（编译型 bundle，随 tweak 一起打进 roothide .deb）
SUBPROJECTS = Preferences
include $(THEOS_MAKE_PATH)/aggregate.mk

# [batch3] 安装后只重启「设置」（刷新偏好面板），不再 killall -9 backboardd（等同注销重启，打断正在用的所有 App）。
# tweak 只注入 App 进程：新启动的 App 自动生效，已在运行的 App 上滑杀掉重开即可。
after-install::
	install.exec "killall -9 Preferences" 2>/dev/null || true
