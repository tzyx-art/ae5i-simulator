/* telemetry_plugin.c — 把进程内命名信号导出为 {state_dir}/telemetry.env
 * 供 init 的 simctl 通过串口 ttyAMA2 推送给 Host 的 VCU/控制器界面和自测脚本。
 * 仅做快照导出，不参与控制闭环。
 */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;

static void write_snapshot(void) {
    char path[320], tmp[340];
    snprintf(path, sizeof path, "%s/telemetry.env", g_host->state_dir);
    snprintf(tmp, sizeof tmp, "%s/telemetry.env.tmp", g_host->state_dir);
    char buf[8192];
    size_t off = 0;
    size_t n = g_host->signal_count();
    for (size_t i = 0; i < n && off < sizeof(buf) - 64; ++i) {
        const char *name = g_host->signal_name(i);
        if (!name) continue;
        double v = g_host->signal_value(i);
        int m = snprintf(buf + off, sizeof(buf) - off, "%s=%.2f\n", name, v);
        if (m <= 0) break;
        off += (size_t)m;
    }
    long fd = syscall(SYS_openat, AT_FDCWD, tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    syscall(SYS_write, (int)fd, buf, off);
    syscall(SYS_fsync, (int)fd);
    syscall(SYS_close, (int)fd);
    syscall(SYS_renameat, AT_FDCWD, tmp, AT_FDCWD, path);
}

static void *telemetry_thread(void *unused) {
    (void)unused;
    for (;;) {
        write_snapshot();
        usleep(200000);
    }
    return NULL;
}

static int telemetry_init(const ae5i_sim_host_t *host) {
    g_host = host;
    return 0;
}

static int telemetry_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, telemetry_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_telemetry_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "telemetry",
    .version = "2.0.0",
    .description = "Snapshot signal registry to telemetry.env for Host VCU page / selftest",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = telemetry_init,
    .devices = NULL,
    .device_count = 0,
    .start = telemetry_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_telemetry_plugin)
