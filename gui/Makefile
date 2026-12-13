# Mi 6 (sagit) net-recovery GUI — build harness
#
#   make TARGET=host      gcc + SDL2 mock (interactive UI, screenshots)
#   make TARGET=aarch64   clang cross -> static musl binary (fbdev/evdev)
#
# Both targets compile LVGL 8.3 from vendor/lvgl plus the app sources under
# src/.  No system LVGL is needed.

TARGET ?= host
LVGL_DIR := vendor/lvgl
OUT      := build/$(TARGET)
BIN      := bin/netrec-gui-$(TARGET)
NPROC    := $(shell nproc 2>/dev/null || echo 4)

SYSROOT ?= vendor/sysroot-aarch64
AARCH64_GCCRT := $(SYSROOT)/usr/lib/gcc/aarch64-alpine-linux-musl/15.2.0

LVGL_SRC := $(shell find $(LVGL_DIR)/src -name '*.c')
FONT_SRC := $(wildcard src/font/*.c)
CORE_SRC := src/main.c src/ui.c src/frame.c src/platform.c \
            src/platform/platform_dummy.c \
            src/backend_util.c src/backend_common.c \
            src/backend_mock.c src/backend_shell.c

COMMON_CFLAGS := -Iinclude -I. -I$(LVGL_DIR) \
                 -DLV_CONF_INCLUDE_SIMPLE -DLV_LVGL_H_INCLUDE_SIMPLE \
                 -Wall -Wextra -MMD -MP

ifeq ($(TARGET),host)
  PLAT_SRC := src/platform/platform_sdl.c
  CC := gcc
  CFLAGS := $(COMMON_CFLAGS) -O2 -g \
            -DNETREC_PLATFORM_SDL -DNETREC_PLATFORM_DUMMY \
            $(shell pkg-config --cflags sdl2)
  LDFLAGS := $(shell pkg-config --libs sdl2) -lm
else ifeq ($(TARGET),aarch64)
  PLAT_SRC := src/platform/platform_fbdev.c
  CC := clang --target=aarch64-linux-musl
  CFLAGS := $(COMMON_CFLAGS) --sysroot=$(SYSROOT) -static -O2 \
            -DNETREC_PLATFORM_FBDEV -DNETREC_PLATFORM_DUMMY \
            -DNETREC_TARGET_DEVICE \
            -B$(AARCH64_GCCRT) -L$(AARCH64_GCCRT)
  LDFLAGS := --sysroot=$(SYSROOT) -static -fuse-ld=lld \
             -B$(AARCH64_GCCRT) -L$(AARCH64_GCCRT) -lm
else
  $(error TARGET must be host or aarch64)
endif

SRC := $(CORE_SRC) $(PLAT_SRC) $(FONT_SRC)
OBJ := $(addprefix $(OUT)/,$(SRC:.c=.o)) \
       $(addprefix $(OUT)/,$(LVGL_SRC:.c=.o))
DEPS := $(OBJ:.o=.d)

all: $(BIN)

$(BIN): $(OBJ)
	@mkdir -p $(dir $@)
	$(CC) $(OBJ) -o $@ $(LDFLAGS)
	@echo "built $@ ($$(stat -c%s $@) bytes)"

$(OUT)/%.o: %.c
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

clean:
	rm -rf build
	rm -f bin/netrec-gui-host bin/netrec-gui-aarch64

.PHONY: all clean
-include $(DEPS)
