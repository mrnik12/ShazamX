ARCHS = armv7
TARGET = iphone:clang:6.1:5.0
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LegacyShazamSmoke
LegacyShazamSmoke_FILES = Tweak.xm Previews.xm
LegacyShazamSmoke_FRAMEWORKS = Foundation UIKit CoreData AVFoundation CFNetwork AudioToolbox QuartzCore CoreGraphics ImageIO SystemConfiguration

include $(THEOS_MAKE_PATH)/tweak.mk