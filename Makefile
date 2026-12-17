TARGET = iphone:clang:15.6:15.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = ConfluxProUnlock

ConfluxProUnlock_FILES = ConfluxProUnlock.m
ConfluxProUnlock_CFLAGS = -fobjc-arc -O2 -Wall -Wno-unused-function -Wno-deprecated-declarations -Wno-unused-variable
ConfluxProUnlock_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/library.mk
