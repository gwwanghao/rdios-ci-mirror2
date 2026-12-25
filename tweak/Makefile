ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
INSTALL_TARGET_PROCESSES = SpringBoard
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MotoNotifyBridge
MotoNotifyBridge_FILES = Tweak.xm
MotoNotifyBridge_CFLAGS = -fobjc-arc
MotoNotifyBridge_FRAMEWORKS = Foundation CoreFoundation CallKit UIKit CoreLocation CoreImage CoreVideo CoreMedia Metal QuartzCore IOKit

include $(THEOS_MAKE_PATH)/tweak.mk
