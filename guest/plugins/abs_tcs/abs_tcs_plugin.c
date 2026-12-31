/* abs_tcs_plugin.c — ABS / TCS 底盘控制传感器/状态插件
 * 配置：/etc/ae5i-sim/abs_tcs.conf
 *   abs_present=1, abs_fault=0, tcs_enabled=1, tcs_off=0
 * 输出：chassis.abs_off / chassis.abs_fault / chassis.abs_active /
 *       chassis.tcs_enabled / chassis.tcs_off / chassis.tcs_active
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static int g_abs_present, g_abs_fault_cfg, g_tcs_enabled_cfg, g_tcs_off_cfg;

static void *abs_tcs_thread(void *unused) {
    (void)unused;
    for (;;) {
        double speed = g_host->signal_get("ctrl.speed_kph", 0.0);
        double brake = g_host->signal_get("hall.brake_pct", 0.0);
        double throttle = g_host->signal_get("hall.throttle_pct", 0.0);
        int abs_off = g_abs_present ? 0 : 1;
        int abs_fault = g_abs_fault_cfg ? 1 : 0;
        int abs_active = (!abs_off && !abs_fault && brake > 85.0 && speed > 8.0) ? 1 : 0;
        int tcs_off = g_tcs_off_cfg ? 1 : 0;
        int tcs_cmd = g_host->signal_get("cfcp.tcs_cmd", 1.0) > 0.5 ? 1 : 0;
        int tcs_enabled = (g_tcs_enabled_cfg && !tcs_off && tcs_cmd) ? 1 : 0;
        int tcs_active = (tcs_enabled && throttle > 85.0 && speed < 20.0) ? 1 : 0;
        g_host->signal_set("chassis.abs_off", (double)abs_off);
        g_host->signal_set("chassis.abs_fault", (double)abs_fault);
        g_host->signal_set("chassis.abs_active", (double)abs_active);
        g_host->signal_set("chassis.tcs_enabled", (double)tcs_enabled);
        g_host->signal_set("chassis.tcs_off", (double)tcs_off);
        g_host->signal_set("chassis.tcs_active", (double)tcs_active);
        usleep(100000);
    }
    return NULL;
}

static int abs_tcs_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_abs_present = sim_cfg(host, "abs_tcs", "abs_present", 1.0) > 0.5;
    g_abs_fault_cfg = sim_cfg(host, "abs_tcs", "abs_fault", 0.0) > 0.5;
    g_tcs_enabled_cfg = sim_cfg(host, "abs_tcs", "tcs_enabled", 1.0) > 0.5;
    g_tcs_off_cfg = sim_cfg(host, "abs_tcs", "tcs_off", 0.0) > 0.5;
    return 0;
}

static int abs_tcs_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, abs_tcs_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_abs_tcs_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "abs_tcs",
    .version = "2.0.0",
    .description = "ABS / TCS chassis sensors and status (configurable defaults)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = abs_tcs_init,
    .devices = NULL,
    .device_count = 0,
    .start = abs_tcs_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_abs_tcs_plugin)
