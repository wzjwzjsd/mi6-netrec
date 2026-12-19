# netrec-web — static aarch64 musl HTTP service for GUI v3
#
#   make TARGET=host      build/netrec-web-host      (gcc, host tests)
#   make TARGET=aarch64   build/netrec-web-aarch64   (clang + musl sysroot)

TARGET ?= host
SYSROOT ?= ../../../gui/vendor/sysroot-aarch64
AARCH64_GCCRT := $(SYSROOT)/usr/lib/gcc/aarch64-alpine-linux-musl/15.2.0

SRC := netrec-web.c api.c http.c json.c session.c ctl.c md5.c
OBJDIR := build/obj-$(TARGET)
OBJ := $(addprefix $(OBJDIR)/,$(SRC:.c=.o))
DEPS := $(OBJ:.o=.d)

COMMON_CFLAGS := -std=c11 -D_POSIX_C_SOURCE=200809L -D_DEFAULT_SOURCE \
                 -Wall -Wextra -O2 -g -pthread -MMD -MP

ifeq ($(TARGET),host)
  CC := gcc
  CFLAGS := $(COMMON_CFLAGS)
  LDFLAGS := -pthread
  BIN := build/netrec-web-host
else ifeq ($(TARGET),aarch64)
  CC := clang --target=aarch64-linux-musl
  CFLAGS := $(COMMON_CFLAGS) --sysroot=$(SYSROOT) -static \
            -B$(AARCH64_GCCRT) -L$(AARCH64_GCCRT)
  LDFLAGS := --sysroot=$(SYSROOT) -static -pthread -fuse-ld=lld \
             -B$(AARCH64_GCCRT) -L$(AARCH64_GCCRT)
  BIN := build/netrec-web-aarch64
else
  $(error TARGET must be host or aarch64)
endif

all: $(BIN)

$(BIN): $(OBJ)
	@mkdir -p $(dir $@)
	$(CC) $(OBJ) -o $@ $(LDFLAGS)
	@echo "built $@ ($$(stat -c%s $@) bytes)"

$(OBJDIR)/%.o: %.c
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

clean:
	rm -rf build

.PHONY: all clean
-include $(DEPS)
