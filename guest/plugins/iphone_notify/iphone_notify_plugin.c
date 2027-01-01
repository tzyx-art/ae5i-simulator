/* iphone_notify_plugin.c — iPhone 通知/来电注入（桥接到固件 Qt 皮肤的全局 toast）
 *
 * 固件侧约定（zlink-os src/ancs/zancsd.c + tools/zlink-ui/qt_skin.cpp）：
 *   - 通知文件 /media/flash/userdata/zlink/zlink-notify.log，每行 "<icon>\t<title>\t<body>\n"；
 *   - icon 资产名：notify_wechat（微信）/ notify_qq（QQ）/ notify_bell（其它）；
 *   - Qt 皮肤每秒增量轮询该文件，对所有界面弹全局 toast（最多 3 条堆叠，4.5s 消失）。
 *
 * 两条注入通道（按固件版本自动选择）：
 *   1) 固件带 zancsd（/usr/local/bin/zancsd 存在，新版本固件）：
 *      写 /tmp/ae5i-ancs.events 事件行 "notify\t<app_id>\t<title>\t<body>"，
 *      模拟器注入的 libbt-ipc-ancs-mock.so 把它变成 ANCS 回调 → zancsd 解析/映射/写
 *      zlink-notify.log → Qt toast，链路与真机一致（只有上游 iPhone/BLE 是模拟的）。
 *   2) 无 zancsd 的旧固件：沿用直写 zlink-notify.log 的老路径。
 * 同时保留 phone.* 信号与 {state_dir}/phone_events.log 供遥测与回归观察。
 *
 * 触发器（见 manifest.json）：
 *   notify  通知：arg 形如 "微信: 新消息"（按文本识别图标/App，冒号拆标题/正文；无冒号则标题=通知）
 *   call    来电：arg 为号码，铃铛图标 "来电" toast
 *   hangup  清除/挂断：文件协议没有“撤回 toast”能力，仅清 phone.call_active 并记录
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

#define NOTIFY_FILE "/media/flash/userdata/zlink/zlink-notify.log"
#define NOTIFY_DIR  "/media/flash/userdata/zlink"
#define ANCS_EVENTS_FILE "/tmp/ae5i-ancs.events" /* 与 mock 库 guest/mocks/bt_ipc_ancs_mock.c 约定 */
#define ZANCSD_BIN "/usr/local/bin/zancsd"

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

/* 行格式以 tab 分列：字段内的 tab/换行替换为空格，避免破坏一行的三列结构。 */
static void sanitize_field(char *s) {
    for (; *s; ++s) {
        if (*s == '\t' || *s == '\n' || *s == '\r') *s = ' ';
    }
}

/* 追加一行到固件通知文件（与 zancsd emit 完全同格式）。返回 0 成功，-1 失败。 */
static int append_notify_line(const char *icon, const char *title, const char *body) {
    if (!g_host) return -1;
    long fd = syscall(SYS_openat, AT_FDCWD, NOTIFY_FILE, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        /* 目录可能尚未创建（首次开机用户还没进过通知）：尽力建一次再重试，与 zancsd 一致 */
        syscall(SYS_mkdirat, AT_FDCWD, NOTIFY_DIR, 0755);
        fd = syscall(SYS_openat, AT_FDCWD, NOTIFY_FILE, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    if (fd < 0) {
        sim_log(g_host, "iphone_notify", "write %s failed: errno=%d", NOTIFY_FILE, (int)errno);
        return -1;
    }
    char t[128], b[384], line[640];
    size_t tl = title ? strlen(title) : 0;
    if (tl >= sizeof t) tl = sizeof t - 1;
    if (tl) memcpy(t, title, tl);
    t[tl] = 0;
    size_t bl = body ? strlen(body) : 0;
    if (bl >= sizeof b) bl = sizeof b - 1;
    if (bl) memcpy(b, body, bl);
    b[bl] = 0;
    sanitize_field(t);
    sanitize_field(b);
    int n = snprintf(line, sizeof line, "%s\t%s\t%s\n", icon ? icon : "notify_bell", t, b);
    if (n <= 0) {
        syscall(SYS_close, (int)fd);
        return -1;
    }
    size_t len = (size_t)n;
    if (len >= sizeof line) len = sizeof line - 1;
    size_t off = 0;
    int rc = 0;
    while (off < len) {
        long w = syscall(SYS_write, (int)fd, line + off, len - off);
        if (w <= 0) { rc = -1; break; }
        off += (size_t)w;
    }
    syscall(SYS_close, (int)fd);
    if (rc != 0) {
        sim_log(g_host, "iphone_notify", "write %s failed after open: errno=%d", NOTIFY_FILE, (int)errno);
    }
    return rc;
}

/* 固件是否带 zancsd（新版本固件）：带则走 ANCS mock 通道，否则直写通知文件。 */
static int zancsd_present(void) {
    return access(ZANCSD_BIN, X_OK) == 0;
}

/* 按通知文本前缀映射 ANCS app_id（zancsd icon_for_app 按 app_id 选图标）；空串=铃铛。 */
static const char *app_id_for_text(const char *text) {
    if (!text) return "";
    if (strstr(text, "微信") || strstr(text, "wechat") || strstr(text, "WeChat") ||
        strstr(text, "com.tencent.xin")) return "com.tencent.xin";
    if (strstr(text, "QQ") || strstr(text, "qq") || strstr(text, "com.tencent.mqq")) return "com.tencent.mqq";
    return "";
}

/* 写一行 ANCS 事件到 /tmp/ae5i-ancs.events：mock 假栈轮询读取后按真实回调协议
 * （event 13 ancs_dataind，ancs_ind_data_t）交给 zancsd。整行一次 write 保证不撕裂。 */
static int append_ancs_event(const char *app_id, const char *title, const char *body) {
    if (!g_host) return -1;
    char t[128], b[384], line[640];
    size_t tl = title ? strlen(title) : 0;
    if (tl >= sizeof t) tl = sizeof t - 1;
    if (tl) memcpy(t, title, tl);
    t[tl] = 0;
    size_t bl = body ? strlen(body) : 0;
    if (bl >= sizeof b) bl = sizeof b - 1;
    if (bl) memcpy(b, body, bl);
    b[bl] = 0;
    sanitize_field(t);
    sanitize_field(b);
    int n = snprintf(line, sizeof line, "notify\t%s\t%s\t%s\n",
                     app_id ? app_id : "", t, b);
    if (n <= 0) return -1;
    size_t len = (size_t)n;
    if (len >= sizeof line) len = sizeof line - 1;
    long fd = syscall(SYS_openat, AT_FDCWD, ANCS_EVENTS_FILE,
                      O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        sim_log(g_host, "iphone_notify", "open %s failed: errno=%d",
                ANCS_EVENTS_FILE, (int)errno);
        return -1;
    }
    long w = syscall(SYS_write, (int)fd, line, len);
    syscall(SYS_close, (int)fd);
    if (w < 0 || (size_t)w != len) {
        sim_log(g_host, "iphone_notify", "write %s failed: errno=%d", ANCS_EVENTS_FILE, (int)errno);
        return -1;
    }
    return 0;
}

/* 按通知文本前缀猜图标（与 zancsd icon_for_app 的 app 映射对应：微信/QQ/其它铃铛）。 */
static const char *icon_for_text(const char *text) {
    if (!text) return "notify_bell";
    if (strstr(text, "微信") || strstr(text, "wechat") || strstr(text, "WeChat") ||
        strstr(text, "com.tencent.xin")) return "notify_wechat";
    if (strstr(text, "QQ") || strstr(text, "qq") || strstr(text, "com.tencent.mqq")) return "notify_qq";
    return "notify_bell";
}

/* "微信: 新消息" → title="微信", body="新消息"；无冒号则 title="通知", body=原文。 */
static void split_title_body(const char *arg, char *title, size_t tcap, char *body, size_t bcap) {
    const char *s = arg ? arg : "";
    const char *sep = strchr(s, ':');
    size_t sep_len = 1;
    if (!sep) {
        sep = strstr(s, "\xef\xbc\x9a"); /* UTF-8 全角冒号 '：'（char 常量放不下多字节） */
        sep_len = 3;
    }
    if (!sep) {
        size_t bl = strlen(s);
        if (bl >= bcap) bl = bcap - 1;
        memcpy(body, s, bl);
        body[bl] = 0;
        snprintf(title, tcap, "通知");
        return;
    }
    size_t tstart = 0, tend = (size_t)(sep - s);
    while (tstart < tend && (s[tstart] == ' ' || s[tstart] == '\t')) tstart++;
    while (tend > tstart && (s[tend - 1] == ' ' || s[tend - 1] == '\t')) tend--;
    size_t tc = tend - tstart;
    if (tc >= tcap) tc = tcap - 1;
    memcpy(title, s + tstart, tc);
    title[tc] = 0;

    const char *bp = sep + sep_len;
    while (*bp == ' ' || *bp == '\t') bp++;
    size_t bl = strlen(bp);
    if (bl >= bcap) bl = bcap - 1;
    memcpy(body, bp, bl);
    body[bl] = 0;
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
        char title[128], body[384];
        split_title_body(arg ? arg : "", title, sizeof title, body, sizeof body);
        int wr;
        if (zancsd_present()) {
            const char *app_id = app_id_for_text(arg ? arg : "");
            wr = append_ancs_event(app_id, title, body);
            sim_log(g_host, "iphone_notify", "notification #%d: %s (via=ancs-mock app_id=%s events=%s)",
                    g_notify_count, arg ? arg : "(empty)", app_id[0] ? app_id : "(bell)",
                    wr == 0 ? "ok" : "FAIL");
        } else {
            const char *icon = icon_for_text(arg ? arg : "");
            wr = append_notify_line(icon, title, body);
            sim_log(g_host, "iphone_notify", "notification #%d: %s (via=file icon=%s zlink-notify.log=%s)",
                    g_notify_count, arg ? arg : "(empty)", icon, wr == 0 ? "ok" : "FAIL");
        }
    } else if (strcmp(trigger, "call") == 0) {
        g_call_active = 1;
        g_last_event = 2;
        char body[384];
        size_t bl = arg ? strlen(arg) : 0;
        if (bl >= sizeof body) bl = sizeof body - 1;
        if (bl) memcpy(body, arg, bl);
        body[bl] = 0;
        const char *num = body[0] ? body : "未知号码";
        int wr;
        if (zancsd_present()) {
            wr = append_ancs_event("", "来电", num);
            sim_log(g_host, "iphone_notify", "incoming call: %s (via=ancs-mock events=%s)",
                    arg ? arg : "(unknown)", wr == 0 ? "ok" : "FAIL");
        } else {
            wr = append_notify_line("notify_bell", "来电", num);
            sim_log(g_host, "iphone_notify", "incoming call: %s (via=file zlink-notify.log=%s)",
                    arg ? arg : "(unknown)", wr == 0 ? "ok" : "FAIL");
        }
    } else if (strcmp(trigger, "hangup") == 0 || strcmp(trigger, "clear") == 0) {
        g_call_active = 0;
        g_last_event = 0;
        /* 通知文件协议只能“追加显示”，没有撤回已有 toast 的字段；这里仅清状态并记日志。 */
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
    .version = "1.1.0",
    .description = "iPhone notification/call trigger: appends to firmware zlink-notify.log (Qt skin toast)",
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
