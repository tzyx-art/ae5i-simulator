/* tpms_plugin.c — 胎压/胎温传感器插件（支持配置文件默认值与 Host controls 实时调节）
 * 配置：/etc/ae5i-sim/tpms.conf
 *   front_kpa=220, rear_kpa=230, front_temp_c=32, rear_temp_c=34, status=1
 * 输出：tpms.front_kpa / tpms.rear_kpa / tpms.front_c / tpms.rear_c / tpms.status
 * 同时写入 {state_dir}/tpms.state 供固件在无真实 BLE 胎压传感器硬件时读取。
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static double g_fkpa, g_rkpa, g_ftemp, g_rtemp, g_status;

static void write_state_file(int on, int fkpa, int fc, int rkpa, int rc) {
    char tmp[360], dst[360];
    const char *dir = (g_host && g_host->state_dir && g_host->state_dir[0])
                          ? g_host->state_dir
                          : "/tmp/sp";
    snprintf(tmp, sizeof tmp, "%s/.tpms.state.tmp", dir);
    snprintf(dst, sizeof dst, "%s/tpms.state", dir);
    FILE *fp = fopen(tmp, "w");
    if (!fp) return;
    fprintf(fp, "%d %d %d %d %d\n", on ? 1 : 0, fkpa, fc, rkpa, rc);
    fclose(fp);
    rename(tmp, dst);
}

static void publish(void) {
    int on = sim_control_int(g_host, "tpms_on", g_status > 0.5 ? 1 : 0) ? 1 : 0;
    double fkpa = (double)sim_control_int(g_host, "tpms_front_kpa", (int)g_fkpa);
    double rkpa = (double)sim_control_int(g_host, "tpms_rear_kpa", (int)g_rkpa);
    double ft = (double)sim_control_int(g_host, "tpms_front_c", (int)g_ftemp);
    double rt = (double)sim_control_int(g_host, "tpms_rear_c", (int)g_rtemp);
    if (fkpa < 0.0) fkpa = 0.0;
    if (fkpa > 999.0) fkpa = 999.0;
    if (rkpa < 0.0) rkpa = 0.0;
    if (rkpa > 999.0) rkpa = 999.0;
    g_host->signal_set("tpms.front_kpa", fkpa);
    g_host->signal_set("tpms.rear_kpa", rkpa);
    g_host->signal_set("tpms.front_c", ft);
    g_host->signal_set("tpms.rear_c", rt);
    g_host->signal_set("tpms.status", (double)on);
    write_state_file(on, (int)(fkpa + 0.5), (int)(ft + 0.5),
                     (int)(rkpa + 0.5), (int)(rt + 0.5));
}

static void *tpms_thread(void *unused) {
    (void)unused;
    for (;;) {
        publish();
        usleep(300000);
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
    .description = "Tire pressure / temperature sensors (conf defaults + live controls)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = tpms_init,
    .devices = NULL,
    .device_count = 0,
    .start = tpms_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_tpms_plugin)
