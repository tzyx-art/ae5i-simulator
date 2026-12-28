/* iphone_notify_plugin.c — 个性化固件触发器范例（通知/来电/挂断）
 * 对应 manifest.json 中的按钮；Host 点击按钮 → 串口 TRIGGER → core 调 on_trigger。
 * 这里演示通用触发接口：真实固件接入通知/CarPlay 时，可在此把事件翻译成
 * 固件私有接口（Binder/AIDL/本地服务/socket/文件信号等），不需要改 Host。
 * 输出信号：phone.notify_count / phone.call_active / phone.last_event
 *   1=通知 2=来电 0=清除/挂断
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static int g_notify_count;
static int g_call_active;
static int g_last_event;

static void append_event_log(const char *trigger, const char *arg) {
    char path[360];
    snprintf(path, sizeof path, "%s/phone_events.log", g_host->state_dir);
    long fd = syscall(SYS_openat, AT_FDCWD, path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    char line[512];
    int n = snprintf(line, sizeof line, "%llu %s %s\n",
                     (unsigned long long)(sim_mono_ms() + 1), trigger ? trigger : "", arg ? arg : "");
    if (n > 0) syscall(SYS_write, (int)fd, line, (size_t)n);
    syscall(SYS_close, (int)fd);
}

static int iphone_notify_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_notify_count = 0;
    g_call_active = 0;
    g_last_event = 0;
    host->signal_set("phone.notify_count", 0.0);
    host->signal_set("phone.call_active", 0.0);
    host->signal_set("phone.last_event", 0.0);
    return 0;
}

static int iphone_notify_on_trigger(const char *trigger, const char *arg) {
    if (!trigger) return -1;
    if (strcmp(trigger, "notify") == 0) {
        g_notify_count++;
        g_last_event = 1;
        sim_log(g_host, "iphone_notify", "notification #%d: %s", g_notify_count, arg ? arg : "(empty)");
    } else if (strcmp(trigger, "call") == 0) {
        g_call_active = 1;
        g_last_event = 2;
        sim_log(g_host, "iphone_notify", "incoming call: %s", arg ? arg : "(unknown)");
    } else if (strcmp(trigger, "hangup") == 0 || strcmp(trigger, "clear") == 0) {
        g_call_active = 0;
        g_last_event = 0;
        sim_log(g_host, "iphone_notify", "call cleared / notification dismissed");
    } else {
        sim_log(g_host, "iphone_notify", "unknown trigger '%s'", trigger);
        return -2;
    }
    append_event_log(trigger, arg ? arg : "");
    g_host->signal_set("phone.notify_count", (double)g_notify_count);
    g_host->signal_set("phone.call_active", (double)g_call_active);
    g_host->signal_set("phone.last_event", (double)g_last_event);
    return 0;
}

static const char *const g_triggers[] = { "notify", "call", "hangup" };

static const ae5i_sim_plugin_t g_iphone_notify_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "iphone_notify",
    .version = "1.0.0",
    .description = "Personalized firmware trigger example: iPhone notification / incoming call events",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = iphone_notify_init,
    .devices = NULL,
    .device_count = 0,
    .start = NULL,
    .shutdown = NULL,
    .triggers = g_triggers,
    .trigger_count = sizeof(g_triggers) / sizeof(g_triggers[0]),
    .on_trigger = iphone_notify_on_trigger,
};
AE5I_SIM_PLUGIN_DEFINE(g_iphone_notify_plugin)
