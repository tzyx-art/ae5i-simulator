/* hall_plugin.c — 油门霍尔转把 / 刹车开关传感器插件
 * 把 Host 的物理输入（throttle/brake 0..100%）转换成霍尔电压与百分比信号。
 * 输出：hall.throttle_pct、hall.throttle_v、hall.brake_pct、hall.brake_switch
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static double g_hall_v_min, g_hall_v_max;

static void *hall_thread(void *unused) {
    (void)unused;
    for (;;) {
        int thr = sim_control_int(g_host, "throttle", 0);
        int brk = sim_control_int(g_host, "brake", 0);
        if (thr < 0) thr = 0;
        if (thr > 100) thr = 100;
        if (brk < 0) brk = 0;
        if (brk > 100) brk = 100;
        double pct = (double)thr;
        double voltage = g_hall_v_min + (g_hall_v_max - g_hall_v_min) * pct / 100.0;
        g_host->signal_set("hall.throttle_pct", pct);
        g_host->signal_set("hall.throttle_v", voltage);
        g_host->signal_set("hall.brake_pct", (double)brk);
        g_host->signal_set("hall.brake_switch", brk > 0 ? 1.0 : 0.0);
        usleep(50000);
    }
    return NULL;
}

static int hall_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_hall_v_min = sim_cfg(host, "hall", "v_min", 0.8);
    g_hall_v_max = sim_cfg(host, "hall", "v_max", 4.2);
    host->signal_set("hall.throttle_pct", 0.0);
    host->signal_set("hall.throttle_v", g_hall_v_min);
    host->signal_set("hall.brake_pct", 0.0);
    return 0;
}

static int hall_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, hall_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_hall_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "hall",
    .version = "2.0.0",
    .description = "Throttle hall sensor + brake switch (physical input -> hall.* signals)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = hall_init,
    .devices = NULL,
    .device_count = 0,
    .start = hall_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_hall_plugin)
