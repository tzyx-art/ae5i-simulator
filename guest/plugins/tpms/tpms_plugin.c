/* tpms_plugin.c — 胎压/胎温传感器插件（默认值在配置文件中修改，不用面板开关）
 * 配置：/etc/ae5i-sim/tpms.conf
 *   front_kpa=220, rear_kpa=230, front_temp_c=32, rear_temp_c=34, status=1
 * 输出：tpms.front_kpa / tpms.rear_kpa / tpms.front_c / tpms.rear_c / tpms.status
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static double g_fkpa, g_rkpa, g_ftemp, g_rtemp, g_status;

static void publish(void) {
    g_host->signal_set("tpms.front_kpa", g_fkpa);
    g_host->signal_set("tpms.rear_kpa", g_rkpa);
    g_host->signal_set("tpms.front_c", g_ftemp);
    g_host->signal_set("tpms.rear_c", g_rtemp);
    g_host->signal_set("tpms.status", g_status);
}

static void *tpms_thread(void *unused) {
    (void)unused;
    for (;;) {
        publish();
        usleep(500000);
    }
    return NULL;
}

static int tpms_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_fkpa = sim_cfg(host, "tpms", "front_kpa", 220.0);
    g_rkpa = sim_cfg(host, "tpms", "rear_kpa", 230.0);
    g_ftemp = sim_cfg(host, "tpms", "front_temp_c", 32.0);
    g_rtemp = sim_cfg(host, "tpms", "rear_temp_c", 34.0);
    g_status = sim_cfg(host, "tpms", "status", 1.0);
    publish();
    return 0;
}

static int tpms_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, tpms_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_tpms_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "tpms",
    .version = "2.0.0",
    .description = "Tire pressure / temperature sensors with configurable defaults (no panel toggle)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = tpms_init,
    .devices = NULL,
    .device_count = 0,
    .start = tpms_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_tpms_plugin)
