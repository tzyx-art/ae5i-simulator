/* switches_plugin.c — 车把开关/档位/灯光输入插件（物理开关 → 命名信号）
 * 输入：{state_dir}/controls（Host 串口控制通道写入）
 * 输出：switch.* 信号，供 controller/abs_tcs/cfcp 等消费。
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;

static void *switches_thread(void *unused) {
    (void)unused;
    for (;;) {
        int gear = sim_control_int(g_host, "gear", 0);
        int drive_mode = sim_control_int(g_host, "drive_mode", 1);
        int auto_hold = sim_control_int(g_host, "auto_hold", 0);
        int big_light = sim_control_int(g_host, "big_light", 1);
        int pos_light = sim_control_int(g_host, "pos_light", 1);
        int high_beam = sim_control_int(g_host, "high_beam", 0);
        int turn_left = sim_control_int(g_host, "turn_left", 0);
        int turn_right = sim_control_int(g_host, "turn_right", 0);
        int hazard = sim_control_int(g_host, "hazard", 0);
        int ready = sim_control_int(g_host, "ready", 2);
        int auto_lamp = sim_control_int(g_host, "auto_lamp", 1);
        int cruise = sim_control_int(g_host, "cruise", 0);
        if (gear < 0) gear = 0;
        if (gear > 5) gear = 5;
        if (drive_mode < 0) drive_mode = 0;
        if (drive_mode > 2) drive_mode = 2;
        g_host->signal_set("switch.gear", (double)gear);
        g_host->signal_set("switch.drive_mode", (double)drive_mode);
        g_host->signal_set("switch.auto_hold", (double)(auto_hold ? 1 : 0));
        g_host->signal_set("switch.big_light", (double)(big_light ? 1 : 0));
        g_host->signal_set("switch.pos_light", (double)(pos_light ? 1 : 0));
        g_host->signal_set("switch.high_beam", (double)(high_beam ? 1 : 0));
        g_host->signal_set("switch.turn_left", (double)(turn_left ? 1 : 0));
        g_host->signal_set("switch.turn_right", (double)(turn_right ? 1 : 0));
        g_host->signal_set("switch.hazard", (double)(hazard ? 1 : 0));
        g_host->signal_set("switch.ready", (double)ready);
        g_host->signal_set("switch.auto_lamp", (double)auto_lamp);
        g_host->signal_set("switch.cruise", (double)(cruise ? 1 : 0));
        usleep(50000);
    }
    return NULL;
}

static int switches_init(const ae5i_sim_host_t *host) {
    g_host = host;
    return 0;
}

static int switches_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, switches_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_switches_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "switches",
    .version = "2.0.0",
    .description = "Handlebar switches / gear / lights input (controls -> switch.* signals)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = switches_init,
    .devices = NULL,
    .device_count = 0,
    .start = switches_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_switches_plugin)
