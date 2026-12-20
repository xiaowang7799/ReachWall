DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include AxsReachWallBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsReachWall
AxsReachWall_FILES = $(wildcard Hooks/*.xm Sources/*.m)
AxsReachWall_CFLAGS = -fobjc-arc -I./Headers -I./Sources
AxsReachWall_FRAMEWORKS = UIKit Foundation CoreFoundation AVFoundation
AxsReachWall_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += AxsReachWallPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk


