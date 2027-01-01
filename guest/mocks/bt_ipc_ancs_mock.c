/*
 * bt_ipc_ancs_mock.c —— 模拟器专用的 libbt-ipc ANCS 最小假栈（libbt-ipc-ancs-mock.so）
 *
 * 目的：让固件真实守护进程 zancsd（/usr/local/bin/zancsd）在模拟器里走完整的
 * 「ANCS 订阅回调 → 解析 → 写 zlink-notify.log → Qt 皮肤 toast」链路，而不是由插件直接
 * 写通知文件绕过 zancsd。
 *
 * 导出符号与回调协议照原厂 libbt-ipc.so 反汇编：
 *   - BleGattMgr_regGattCallback(void *reg)：reg 首字段是回调函数指针（库只读 [r0]）
 *   - BleGattMgr_AncsStart(void) / BleGattMgr_AncsStop(void)：返回 0 成功
 *   - BleGattMgr_AncsDisconnect(const void *addr)：返回 0
 *   - 回调形状 cb(const BTAddr_t *addr, int event, const void *data)：
 *       event  9 register_ancs    data = int*       (gattId)
 *       event 10 unregister_ancs  data = int*
 *       event 11 connected_ancs   data = char* 地址串
 *       event 12 disconnected_ancs data = NULL
 *       event 13 ancs_dataind     data = ancs_ind_data_t*（布局见下）
 *   - ancs_ind_data_t 布局来自 gatt_command_callback_ancs_dataind 反汇编（0x188ec）：
 *       +0x000 u16 field0 / +0x002 app_id[0x7d] / +0x07f title[0x100]
 *       +0x17f body[0x400] / +0x57f extra[0x14]，总长 0x594
 *
 * 注入通道（guest 内跨进程共享的 /tmp，插件与 mock 都用这一个文件）：
 *   /tmp/ae5i-ancs.events，每行一条事件（\n 结尾；字段内 tab/换行用空格替换）：
 *     connect                     → cb(&addr, 11, "AA:BB:CC:DD:EE:FF")
 *     disconnect                  → cb(&addr, 12, NULL)
 *     notify\t<app_id>\t<title>\t<body> → 填 ancs_ind_data_t → cb(&addr, 13, &d)
 *   AncsStart 成功后才起线程监听，且线程启动时先 lseek 到文件末尾：
 *   只处理「订阅开始之后」新追加的行，不会把旧通知重放一遍。
 *
 * 注意：本库只覆盖 zancsd 需要的 ANCS 子集；其它原厂进程（bluetooth_server 等）仍加载
 * 真正的 /usr/local/lib/libbt-ipc.so，不被替换。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define EVENTS_FILE "/tmp/ae5i-ancs.events"
#define MOCK_LOG "/tmp/sp/log/zancsd-mock.log"

/* 与固件 src/ancs/zancsd.c 的 ancs_ind_data_t 完全一致（偏移见文件头注释） */
typedef struct {
    uint16_t field0;
    char app_id[0x7d];
    char title[0x100];
    char body[0x400];
    char extra[0x14];
} ancs_ind_data_t;
_Static_assert(sizeof(ancs_ind_data_t) == 0x594, "ancs_ind_data_t size != 0x594");
_Static_assert(offsetof(ancs_ind_data_t, app_id) == 0x02, "app_id offset != 0x02");
_Static_assert(offsetof(ancs_ind_data_t, title) == 0x7f, "title offset != 0x7f");
_Static_assert(offsetof(ancs_ind_data_t, body) == 0x17f, "body offset != 0x17f");
_Static_assert(offsetof(ancs_ind_data_t, extra) == 0x57f, "extra offset != 0x57f");

typedef void (*zancs_gatt_cb_t)(const void *addr, int event, const void *data);

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static zancs_gatt_cb_t g_cb = NULL;
static pthread_t g_thread;
static volatile int g_running = 0;
static int g_started = 0;
/* 伪 BTAddr：内容无意义，只保证 addr 非空且地址稳定（原厂回调里 r0 指向栈上的 BTAddr_t） */
static uint8_t g_fake_addr[6] = { 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
static const char g_addr_str[] = "AA:BB:CC:DD:EE:FF";

static void mock_log(const char *fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    FILE *f = fopen(MOCK_LOG, "a");
    if (!f) return; /* 日志目录不存在时静默，不影响链路 */
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    fprintf(f, "[%02d:%02d:%02d] %s\n", tm.tm_hour, tm.tm_min, tm.tm_sec, msg);
    fclose(f);
}

static void deliver(int event, const void *data) {
    zancs_gatt_cb_t cb;
    pthread_mutex_lock(&g_lock);
    cb = g_cb;
    pthread_mutex_unlock(&g_lock);
    if (cb) cb(g_fake_addr, event, data);
    mock_log("deliver event=%d", event);
}

/* 从 tab 分隔行里取下一个字段（原地 NUL 结束）；没有字段返回 NULL。 */
static char *next_field(char **cursor) {
    char *s = *cursor;
    if (!s) return NULL;
    char *tab = strchr(s, '\t');
    if (tab) {
        *tab = '\0';
        *cursor = tab + 1;
    } else {
        *cursor = NULL;
    }
    return s;
}

static void process_line(char *line) {
    char *cr = strpbrk(line, "\r\n");
    if (cr) *cr = '\0';
    if (line[0] == '\0') return;
    if (strcmp(line, "connect") == 0) {
        deliver(11, g_addr_str);
        return;
    }
    if (strcmp(line, "disconnect") == 0) {
        deliver(12, NULL);
        return;
    }
    if (strncmp(line, "notify", 6) == 0 && (line[6] == '\t' || line[6] == '\0')) {
        char *cursor = line + 7; /* 跳过 "notify\t"（无 tab 时指向结尾 NUL，三个字段都为空） */
        if (line[6] == '\0') cursor = line + 6;
        char *app = next_field(&cursor);
        char *title = next_field(&cursor);
        char *body = next_field(&cursor);
        ancs_ind_data_t d;
        memset(&d, 0, sizeof d);
        d.field0 = 0;
        if (app) snprintf(d.app_id, sizeof d.app_id, "%s", app);
        if (title) snprintf(d.title, sizeof d.title, "%s", title);
        if (body) snprintf(d.body, sizeof d.body, "%s", body);
        deliver(13, &d);
        return;
    }
    mock_log("unknown line ignored: %.60s", line);
}

static void *poll_thread(void *arg) {
    (void)arg;
    char buf[2048];
    char partial[1024];
    size_t plen = 0;
    int fd = -1;
    /* 订阅开始时事件文件若已存在：只处理之后新追加的行（不重放旧通知）；
     * 若事件文件还不存在（正常开机即此情形）：首次创建后从头读，避免丢掉第一条。 */
    int existed_at_start = (access(EVENTS_FILE, F_OK) == 0);
    int first_open = 1;
    while (g_running) {
        if (fd < 0) {
            fd = open(EVENTS_FILE, O_RDONLY);
            if (fd < 0) {
                struct timespec ts = { 0, 50 * 1000 * 1000 };
                nanosleep(&ts, NULL);
                continue;
            }
            if (first_open && existed_at_start) {
                if (lseek(fd, 0, SEEK_END) < 0) {
                    close(fd);
                    fd = -1;
                    continue;
                }
            }
            first_open = 0;
            mock_log("watching %s", EVENTS_FILE);
        }
        ssize_t n = read(fd, buf, sizeof buf);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            fd = -1;
            continue;
        }
        if (n == 0) {
            /* 普通文件读到 EOF：等待下一次追加（同 fd 后续 read 会读到新数据） */
            struct timespec ts = { 0, 50 * 1000 * 1000 };
            nanosleep(&ts, NULL);
            continue;
        }
        for (ssize_t i = 0; i < n; ++i) {
            char c = buf[i];
            if (c == '\n') {
                partial[plen] = '\0';
                process_line(partial);
                plen = 0;
            } else if (plen + 1 < sizeof partial) {
                partial[plen++] = c;
            }
        }
    }
    if (fd >= 0) close(fd);
    return NULL;
}

void BleGattMgr_regGattCallback(void *reg) {
    zancs_gatt_cb_t cb = reg ? *(zancs_gatt_cb_t *)reg : NULL; /* 与真库一致：只取首字段 */
    pthread_mutex_lock(&g_lock);
    g_cb = cb;
    pthread_mutex_unlock(&g_lock);
    mock_log("regGattCallback cb=%p", (void *)cb);
}

int BleGattMgr_AncsStart(void) {
    pthread_mutex_lock(&g_lock);
    if (!g_started) {
        g_running = 1;
        if (pthread_create(&g_thread, NULL, poll_thread, NULL) != 0) {
            g_running = 0;
            pthread_mutex_unlock(&g_lock);
            mock_log("pthread_create failed");
            return -1;
        }
        g_started = 1;
    }
    pthread_mutex_unlock(&g_lock);
    mock_log("AncsStart ok");
    /* 真栈在订阅建立后先上报 register_ancs(9) 再 connected_ancs(11)；这里同步补上，
     * 让 zancsd 日志与真机流程形状一致（回调在调用线程里执行，此时 g_cb 已注册）。 */
    int gatt_id = 1;
    deliver(9, &gatt_id);
    deliver(11, g_addr_str);
    return 0;
}

int BleGattMgr_AncsStop(void) {
    pthread_t th;
    int started;
    pthread_mutex_lock(&g_lock);
    started = g_started;
    g_running = 0;
    th = g_thread;
    g_started = 0;
    pthread_mutex_unlock(&g_lock);
    if (started) pthread_join(th, NULL);
    mock_log("AncsStop ok");
    return 0;
}

int BleGattMgr_AncsDisconnect(const void *addr) {
    (void)addr;
    deliver(12, NULL);
    mock_log("AncsDisconnect");
    return 0;
}
