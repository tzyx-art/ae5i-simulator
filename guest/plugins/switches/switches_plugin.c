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
        int charging = sim_control_int(g_host, "charging", 0);
        int bsd_left = sim_control_int(g_host, "bsd_left", 0);
        int bsd_right = sim_control_int(g_host, "bsd_right", 0);
        int bsd_status = sim_control_int(g_host, "bsd_status", 1);
        int fcw = sim_control_int(g_host, "fcw", 0);
        int rcw = sim_control_int(g_host, "rcw", 0);
        int low_temp_warn = sim_control_int(g_host, "low_temp_warn", 0);
        int abs_fault = sim_control_int(g_host, "abs_fault", 0);
        if (gear < 0) gear = 0;
        if (gear > 5) gear = 5;
        if (drive_mode < 0) drive_mode = 0;
        if (drive_mode > 3) drive_mode = 3;
        if (bsd_left < 0) bsd_left = 0;
        if (bsd_left > 2) bsd_left = 2;
        if (bsd_right < 0) bsd_right = 0;
        if (bsd_right > 2) bsd_right = 2;
        if (bsd_status < 0) bsd_status = 0;
        if (bsd_status > 3) bsd_status = 3;
        if (fcw < 0) fcw = 0;
        if (fcw > 3) fcw = 3;
        if (rcw < 0) rcw = 0;
        if (rcw > 3) rcw = 3;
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
        g_host->signal_set("switch.charging", (double)(charging ? 1 : 0));
        g_host->signal_set("radar.bsd_left", (double)bsd_left);
        g_host->signal_set("radar.bsd_right", (double)bsd_right);
        g_host->signal_set("radar.bsd_status", (double)bsd_status);
        g_host->signal_set("radar.fcw", (double)fcw);
        g_host->signal_set("radar.rcw", (double)rcw);
        g_host->signal_set("sensor.low_temp_warn", (double)(low_temp_warn ? 1 : 0));
        g_host->signal_set("switch.abs_fault", (double)(abs_fault ? 1 : 0));
        g_host->signal_set("fault.mcu_uv", (double)(sim_control_int(g_host, "fault_mcu_uv", 0) ? 1 : 0));
        g_host->signal_set("fault.throttle", (double)(sim_control_int(g_host, "fault_throttle", 0) ? 1 : 0));
        g_host->signal_set("fault.bms_ot", (double)(sim_control_int(g_host, "fault_bms_ot", 0) ? 1 : 0));
        g_host->signal_set("fault.sidestand", (double)(sim_control_int(g_host, "fault_sidestand", 0) ? 1 : 0));
        g_host->signal_set("fault.seat", (double)(sim_control_int(g_host, "fault_seat", 0) ? 1 : 0));
        g_host->signal_set("fault.tcs", (double)(sim_control_int(g_host, "fault_tcs", 0) ? 1 : 0));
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
