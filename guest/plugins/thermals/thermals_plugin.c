/* thermals_plugin.c — 环境/电机/控制器温度传感器插件（默认值来自热管理配置）
 * 配置：/etc/ae5i-sim/thermals.conf
 *   ambient_c, motor_base_c, controller_base_c, motor_rise_c, controller_rise_c
 * 输出：sensor.ambient_c / sensor.motor_c / sensor.controller_c
 */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static double g_ambient, g_motor_base, g_controller_base, g_motor_rise, g_controller_rise;
static double g_motor, g_controller;

static void *thermals_thread(void *unused) {
    (void)unused;
    for (;;) {
        double power = fabs(g_host->signal_get("ctrl.power_w", 0.0));
        double load = power / 12000.0;
        if (load < 0.0) load = 0.0;
        if (load > 1.5) load = 1.5;
        double motor_target = g_motor_base + g_ambient * 0.15 + g_motor_rise * load;
        double ctrl_target = g_controller_base + g_ambient * 0.1 + g_controller_rise * load;
        g_motor += (motor_target - g_motor) * 0.03;
        g_controller += (ctrl_target - g_controller) * 0.03;
        g_host->signal_set("sensor.ambient_c", g_ambient);
        g_host->signal_set("sensor.motor_c", g_motor);
        g_host->signal_set("sensor.controller_c", g_controller);
        usleep(200000);
    }
    return NULL;
}

static int thermals_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_ambient = sim_cfg(host, "thermals", "ambient_c", 26.0);
    g_motor_base = sim_cfg(host, "thermals", "motor_base_c", 38.0);
    g_controller_base = sim_cfg(host, "thermals", "controller_base_c", 33.0);
    g_motor_rise = sim_cfg(host, "thermals", "motor_rise_c", 42.0);
    g_controller_rise = sim_cfg(host, "thermals", "controller_rise_c", 24.0);
    g_motor = g_motor_base;
    g_controller = g_controller_base;
    host->signal_set("sensor.ambient_c", g_ambient);
    host->signal_set("sensor.motor_c", g_motor);
    host->signal_set("sensor.controller_c", g_controller);
    return 0;
}

static int thermals_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, thermals_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_thermals_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "thermals",
    .version = "2.0.0",
    .description = "Ambient / motor / controller temperature sensors (configurable defaults)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = thermals_init,
    .devices = NULL,
    .device_count = 0,
    .start = thermals_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_thermals_plugin)
