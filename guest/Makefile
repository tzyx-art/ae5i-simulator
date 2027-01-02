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
OTA_HOOK_SO := $(OUT)/usr/local/lib/libae5i_sim_ota_hook.so
# p2ptoolserver 专用：Wi-Fi P2P 事件注入钩子（只在 cfmoto_P2p_server 进程里生效）
WIFI_P2P_HOOK_SO := $(OUT)/usr/local/lib/libae5i_sim_wifi_p2p.so
PLUGIN_DIR := $(OUT)/usr/local/lib/ae5i-sim/plugins
INIT_BIN := $(OUT)/init
# CFCP 驱动语义诊断/回归探针（动态链接目标 glibc，测试时 LD_PRELOAD 核心库走 cfcp 插件）
PROBE_BIN := $(OUT)/usr/local/bin/cfcp_probe
# 模拟器专用 libbt-ipc ANCS 假栈：zancsd 在模拟器固件里优先 dlopen 它（真机无此文件用真库）
ANCS_MOCK_SO := $(OUT)/usr/local/lib/libbt-ipc-ancs-mock.so
BLE_MOCK_SO := $(OUT)/usr/local/lib/libbt-ipc-ble-mock.so

# 解耦的硬件域插件：每个 .so 独立模拟真实硬件/传感器/协议桥，可单独增删。
PLUGINS := cfcp switches hall controller battery thermals abs_tcs tpms telemetry iphone_notify keyinject wifi_p2p
PLUGIN_SOS := $(addprefix $(PLUGIN_DIR)/libae5i_sim_,$(addsuffix .so,$(PLUGINS)))
MANIFESTS := $(wildcard plugins/*/manifest.json)

.PHONY: all guest example clean manifests

all: guest

guest: $(INIT_BIN) $(CORE_SO) $(OTA_HOOK_SO) $(WIFI_P2P_HOOK_SO) $(PROBE_BIN) $(ANCS_MOCK_SO) $(BLE_MOCK_SO) $(PLUGIN_SOS) manifests

$(BUILD):
	mkdir -p $(BUILD)/obj

$(OUT)/usr/local/lib $(PLUGIN_DIR) $(OUT)/triggers $(OUT)/usr/local/bin:
	mkdir -p $@

$(BUILD)/obj/%.o: core/%.c include/ae5i_sim_plugin.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/obj/%_plugin.o: plugins/%/*_plugin.c include/ae5i_sim_plugin.h include/sim_common.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@
$(BUILD)/obj/cfcp_plugin.o: plugins/cfcp/cfcp_state.h

manifests: $(MANIFESTS) | $(OUT)/triggers
	@rm -f $(OUT)/triggers/*.json
	@for f in $(MANIFESTS); do id=$$(basename "$$(dirname "$$f")"); cp "$$f" "$(OUT)/triggers/$$id.json"; done

$(CORE_SO): $(BUILD)/obj/ae5i_sim_core.o | $(OUT)/usr/local/lib
	$(LD) -shared -z defs -s -soname libae5i_sim_core.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

$(OTA_HOOK_SO): $(BUILD)/obj/ota_hook.o | $(OUT)/usr/local/lib
	$(LD) -shared -z defs -s -soname libae5i_sim_ota_hook.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

# libae5i_sim_wifi_p2p.so：qinit 只 preload 给 p2ptoolserver 服务；库内部再按进程名
# （cfmoto_P2p_server）决定是否启动事件轮询，其它进程加载也无副作用。
$(BUILD)/obj/wifi_p2p_hook.o: core/wifi_p2p_hook.c | $(BUILD)
	$(CC) $(CFLAGS) -pthread -c $< -o $@

$(WIFI_P2P_HOOK_SO): $(BUILD)/obj/wifi_p2p_hook.o | $(OUT)/usr/local/lib
	$(LD) -shared -z defs -s -soname libae5i_sim_wifi_p2p.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

$(PLUGIN_DIR)/libae5i_sim_%.so: $(BUILD)/obj/%_plugin.o | $(PLUGIN_DIR)
	$(LD) -shared -z defs -s -soname libae5i_sim_$*.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

# -Werror=format-truncation：零告警后上闸，避免真实的截断 bug 被重新堆积的警告淹没
# （确属有意的截断要用显式精度/有界拷贝，不要靠关警告）。
INIT_CFLAGS := -O2 -Wall -Wextra -Werror=format-truncation -std=gnu11 -static
$(INIT_BIN): init/init.c init/init_rc.c init/init_rc.h init/prop_area.c init/prop_area.h init/prop_service.c init/prop_service.h | $(BUILD)
	mkdir -p $(dir $@)
	$(CC) $(INIT_CFLAGS) -o $@ init/init.c init/init_rc.c init/prop_area.c init/prop_service.c

# cfcp_probe：必须动态链接（LD_PRELOAD 只对动态可执行文件生效），且只依赖目标 rootfs 的
# glibc 2.30（不能链接交叉 gcc 自带的更新 glibc）。做法与插件一致：gcc 出 PIC 目标文件，
# ld 用目标 rootfs 的 libc.so.6/libgcc_s.so.1 + gcc 的 crt 启动对象直接链接。
$(BUILD)/obj/cfcp_probe.o: probes/cfcp_probe.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(PROBE_BIN): $(BUILD)/obj/cfcp_probe.o | $(OUT)/usr/local/bin
	$(LD) -dynamic-linker /lib/ld-linux-armhf.so.3 -o $@ \
	  $$($(CC) -print-file-name=crt1.o) $$($(CC) -print-file-name=crti.o) \
	  $$($(CC) -print-file-name=crtbegin.o) $< $$($(CC) -print-file-name=crtend.o) \
	  $$($(CC) -print-file-name=crtn.o) \
	  $(SYSROOT)/libc.so.6 $(SYSROOT)/libgcc_s.so.1

# 模板插件：不默认装进镜像，用于演示设备插件 ABI。
EXAMPLE_SO := $(BUILD)/example/libae5i_sim_example_sensor.so
example: $(EXAMPLE_SO)

# libbt-ipc ANCS 假栈：只导出 zancsd 需要的 regGattCallback/AncsStart/AncsStop/AncsDisconnect，
# 后台线程读 /tmp/ae5i-ancs.events 并按原厂回调签名分发（详见 mocks/bt_ipc_ancs_mock.c）。
$(BUILD)/obj/bt_ipc_ancs_mock.o: mocks/bt_ipc_ancs_mock.c | $(BUILD)
	$(CC) $(CFLAGS) -pthread -c $< -o $@

$(ANCS_MOCK_SO): $(BUILD)/obj/bt_ipc_ancs_mock.o | $(OUT)/usr/local/lib
	$(LD) -shared -z defs -s -soname libbt-ipc-ancs-mock.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

# libbt-ipc BLE GATT Server 假栈：只被 zlink-ble-ota（rescue 拉起的 BLE 救援刷机桥）dlopen，
# 导出 BleInit/regGattCallback/regGattUuid/addPrimaryService/addCharacService/addAllService/WriteData 等；
# 后台线程读 /tmp/sp/ble-ota.in 模拟 iPhone 的连接/写/MTU 事件，WriteData 追加到 /tmp/sp/ble-ota.tx。
$(BUILD)/obj/bt_ipc_ble_mock.o: mocks/bt_ipc_ble_mock.c | $(BUILD)
	$(CC) $(CFLAGS) -pthread -c $< -o $@

$(BLE_MOCK_SO): $(BUILD)/obj/bt_ipc_ble_mock.o | $(OUT)/usr/local/lib
	$(LD) -shared -z defs -s -soname libbt-ipc-ble-mock.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

$(BUILD)/obj/example_sensor.o: examples/example_sensor.c include/ae5i_sim_plugin.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(EXAMPLE_SO): $(BUILD)/obj/example_sensor.o
	mkdir -p $(dir $@)
	$(LD) -shared -z defs -s -soname libae5i_sim_example_sensor.so -o $@ \
	  $(CRTBEGIN) $< $(CRTEND) $(SYS_LIBS)

clean:
	rm -rf $(BUILD)
