include ../AxsReachWallBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsReachWallPrefs
AxsReachWallPrefs_FILES = $(wildcard *.m)
AxsReachWallPrefs_CFLAGS = -fobjc-arc -I../Sources
AxsReachWallPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation UniformTypeIdentifiers AVFoundation
AxsReachWallPrefs_PRIVATE_FRAMEWORKS = Preferences
AxsReachWallPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
