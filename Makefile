THEOS_PACKAGE_SCHEME = roothide
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = AppStore Facebook

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LiquidGlassFix

LiquidGlassFix_FILES = Tweak.x
LiquidGlassFix_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations
LiquidGlassFix_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
