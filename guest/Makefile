# AE5i Simulator guest-side build
#
# 目标固件是 ARMv7 hard-float、较旧 glibc；显式用 ld + 目标 rootfs 的 libc 链接，
# 不依赖交叉 gcc 自带的新版 glibc。
#
# 用法（容器或本机交叉工具链均可）：
#   make guest
#   make example
# 关键变量：
#   CROSS_COMPILE=arm-linux-gnueabihf-
#   SYSROOT=/path/to/target-rootfs   （需要 libc.so.6 / ld-linux-armhf.so.3 等）

CROSS_COMPILE ?= arm-linux-gnueabihf-
CC := $(CROSS_COMPILE)gcc-12
LD := $(CROSS_COMPILE)ld
SYSROOT ?= /work/work/ae5i_libs/rootfs
BUILD ?= ../build/guest
OUT ?= $(BUILD)/rootfs

CFLAGS ?= -Os -fPIC -Wall -Wextra -std=gnu11 -Iinclude
CRTBEGIN := $(shell $(CC) -print-file-name=crtbeginS.o)
CRTEND := $(shell $(CC) -print-file-name=crtendS.o)
SYS_LIBS := $(SYSROOT)/libdl.so.2 $(SYSROOT)/libpthread.so.0 $(SYSROOT)/libgcc_s.so.1 \
            $(SYSROOT)/libm.so.6 $(SYSROOT)/libc.so.6 $(SYSROOT)/ld-linux-armhf.so.3

CORE_SO := $(OUT)/usr/local/lib/libae5i_sim_core.so
PLUGIN_DIR := $(OUT)/usr/local/lib/ae5i-sim/plugins
CFCP_SO := $(PLUGIN_DIR)/libae5i_sim_cfcp.so
KEY_SO := $(PLUGIN_DIR)/libae5i_sim_keyinject.so
INIT_BIN := $(OUT)/init

.PHONY: all guest example clean

all: guest

guest: $(INIT_BIN) $(CORE_SO) $(CFCP_SO) $(KEY_SO)

$(BUILD):
	mkdir -p $(BUILD)/obj

$(OUT)/usr/local/lib $(PLUGIN_DIR):
	mkdir -p $@

$(BUILD)/obj/%.o: core/%.c include/ae5i_sim_plugin.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/obj/cfcp_plugin.o: plugins/cfcp/cfcp_plugin.c include/ae5i_sim_plugin.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/obj/keyinject_plugin.o: plugins/keyinject/keyinject_plugin.c include/ae5i_sim_plugin.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(CORE_SO): $(BUILD)/obj/ae5i_sim_core.o | $(OUT)/usr/local/lib
	$(LD) -shared -z defs -s -soname libae5i_sim_core.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

$(CFCP_SO): $(BUILD)/obj/cfcp_plugin.o | $(PLUGIN_DIR)
	$(LD) -shared -z defs -s -soname libae5i_sim_cfcp.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

$(KEY_SO): $(BUILD)/obj/keyinject_plugin.o | $(PLUGIN_DIR)
	$(LD) -shared -z defs -s -soname libae5i_sim_keyinject.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

$(INIT_BIN): init/init.c | $(BUILD)
	mkdir -p $(dir $@)
	$(CC) -O2 -static -o $@ $<

# 模板插件：不默认装进镜像，用于演示设备插件 ABI。
EXAMPLE_SO := $(BUILD)/example/libae5i_sim_example_sensor.so
example: $(EXAMPLE_SO)

$(BUILD)/obj/example_sensor.o: examples/example_sensor.c include/ae5i_sim_plugin.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(EXAMPLE_SO): $(BUILD)/obj/example_sensor.o
	mkdir -p $(dir $@)
	$(LD) -shared -z defs -s -soname libae5i_sim_example_sensor.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

clean:
	rm -rf $(BUILD)
