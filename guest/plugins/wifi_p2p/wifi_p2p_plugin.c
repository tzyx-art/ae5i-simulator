/* wifi_p2p_plugin.c — 模拟 Wi-Fi P2P 手机连接/断开的触发器插件
 *
 * 原厂 cfmoto_P2p_server 启动后会停在 "Waiting for the peer phone to initiate a P2P
 * connection request..."，等手机经 Wi-Fi P2P 连上来才监听 TCP 10086。
 * 模拟器里没有真实 Wi-Fi P2P 对端，本插件把触发器翻译成事件文件：
 *   /tmp/sp/wifi-p2p.event       每行 "<connect|disconnect> <seq>\n"
 * 由 p2ptoolserver 进程里的 libae5i_sim_wifi_p2p.so 轮询读取：
 * connect → 调用 SPWifiEventListenerImpl::onWifiP2pEvent(事件 8 = CONNECT_SUCCESS)
 * → 原厂 p2p server 继续执行 listen 10086。
 *
 * 只写这一个事件文件、不改网络/端口；自定义固件的 v2 p2p server 已直接监听 10086，
 * hook 检测到 10086 已监听会跳过，不受影响。
 *
 * 触发器（见 manifest.json）：
 *   connect     模拟手机经 Wi-Fi P2P 连接
 *   disconnect  模拟手机断开（事件 10）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

#define EVENTS_FILE "/tmp/sp/wifi-p2p.event"

static const ae5i_sim_host_t *g_host;
static int g_connect_count;
static int g_disconnect_count;

/* 追加一行事件（"<verb> <seq>\n"）到事件文件。
 * seq 用「进程内单调计数器」：初值取 sim_mono_ms()*1000，每次 +1。
 * 以前直接用毫秒时间戳，同一毫秒内连续 connect+disconnect 会得到相同 seq，被 hook 的
 * seq<=last_seq 丢掉第二个事件；乘 1000 后同毫秒也能给出不同序号，且跨进程重启仍单调。 */
static long long g_event_seq = 0;

static int append_event(const char *verb) {
    if (!g_host) return -1;
    char line[64];
    if (g_event_seq == 0) g_event_seq = (long long)sim_mono_ms() * 1000;
    long long seq = ++g_event_seq;
    int n = snprintf(line, sizeof line, "%s %lld\n", verb, seq);
    if (n <= 0) return -1;
    long fd = syscall(SYS_openat, AT_FDCWD, EVENTS_FILE, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        sim_log(g_host, "wifi_p2p", "open %s failed: errno=%d", EVENTS_FILE, (int)errno);
        return -1;
    }
    long w = syscall(SYS_write, (int)fd, line, (size_t)n);
    syscall(SYS_close, (int)fd);
    if (w != (long)n) {
        sim_log(g_host, "wifi_p2p", "write %s failed: errno=%d", EVENTS_FILE, (int)errno);
        return -1;
    }
    return 0;
}

static int wifi_p2p_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_connect_count = 0;
    g_disconnect_count = 0;
    return 0;
}

static int wifi_p2p_on_trigger(const char *trigger, const char *arg) {
    (void)arg;
    if (!trigger) return -1;
    if (strcmp(trigger, "connect") == 0) {
        g_connect_count++;
        int rc = append_event("connect");
        sim_log(g_host, "wifi_p2p", "p2p connect #%d -> %s (%s)",
                g_connect_count, EVENTS_FILE, rc == 0 ? "ok" : "FAIL");
        return rc == 0 ? 0 : -1;
    }
    if (strcmp(trigger, "disconnect") == 0) {
        g_disconnect_count++;
        int rc = append_event("disconnect");
        sim_log(g_host, "wifi_p2p", "p2p disconnect #%d -> %s (%s)",
                g_disconnect_count, EVENTS_FILE, rc == 0 ? "ok" : "FAIL");
        return rc == 0 ? 0 : -1;
    }
    sim_log(g_host, "wifi_p2p", "unknown trigger '%s'", trigger);
    return -2;
}

static const char *const g_triggers[] = { "connect", "disconnect" };

static const ae5i_sim_plugin_t g_wifi_p2p_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "wifi_p2p",
    .version = "1.0.0",
    .description = "Wi-Fi P2P phone connect/disconnect -> /tmp/sp/wifi-p2p.event (stock p2ptoolserver listens 10086)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = wifi_p2p_init,
    .devices = NULL,
    .device_count = 0,
    .start = NULL,
    .shutdown = NULL,
    .triggers = g_triggers,
    .trigger_count = sizeof(g_triggers) / sizeof(g_triggers[0]),
    .on_trigger = wifi_p2p_on_trigger,
};
AE5I_SIM_PLUGIN_DEFINE(g_wifi_p2p_plugin)
