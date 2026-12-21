DEBUG = 0
FINALPACKAGE = 1

# Roothide's roothidepatch rewrites LC_LOAD_DYLIB paths inside __TEXT. On a
# universal (fat) dylib this can invalidate the arm64e slice's code signature,
# making dyld refuse to dlopen the tweak and ElleKit silently skip it (no crash,
# no log, "as if not installed"). Build a thin arm64e binary for roothide.
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
ARCHS = arm64e
else
ARCHS = arm64 arm64e
endif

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


