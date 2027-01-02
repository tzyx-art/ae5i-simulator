/* bt_ipc_ble_mock.c — 模拟器专用假蓝牙栈（libbt-ipc-ble-mock.so）
 *
 * 只服务 zlink-ble-ota（固件里的 BLE 救援刷机桥，dlopen 候选优先本库）：
 *   - 导出原厂 libbt-ipc.so 的 BLE GATT Server API 同名符号（BleInit /
 *     BleGattMgr_regGattCallback / regGattUuid / addPrimaryService /
 *     addCharacService / addDescripService / addAllService / SetEventMask /
 *     WriteData 等），签名与常量取自 zlink-os/src/rescue/zlink_ble_ota.c 顶部注释；
 *   - 不替换真正的 libbt-ipc.so：bluetooth_server / zancsd 等照旧走真库。
 *
 * 模拟“iPhone 中央设备”的可控事件文件（guest 内 /tmp/sp/ble-ota.in，逐行）：
 *   connect                      → 回调 event 2（已连接）
 *   disconnect                   → 回调 event 3
 *   mtu <n>                      → 回调 event 14（u16 MTU）
 *   write <hex bytes>            → 回调 event 5（ble_data_ind_t：data+len 指向解码后的字节）
 * 每行处理完追加到 /tmp/sp/ble-ota.in.done 便于测试确认消费进度。
 *
 * GATT 通知出口（WriteData）：把载荷 hex 追加为 /tmp/sp/ble-ota.tx 的一行
 * （"<hex>\n"），模拟 iPhone 侧收到的 TX notify 字节流；测试脚本按行拼接即得字节流。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define EVENTS_FILE "/tmp/sp/ble-ota.in"
#define DONE_FILE   "/tmp/sp/ble-ota.in.done"
#define TX_FILE     "/tmp/sp/ble-ota.tx"
#define MOCK_LOG    "/tmp/sp/log/bt-ipc-ble-mock.log"

typedef void (*ble_cb_t)(const uint8_t addr[6], int event, const void *data);
typedef struct { ble_cb_t cb; void *user; } ble_cb_reg_t;

/* zlink_ble_ota.c 同款 event 5 数据结构布局（ARM32：24 字节） */
typedef struct {
    uint32_t field0;
    uint32_t field1;
    uint16_t field2;
    uint16_t pad0;
    uint32_t field3;
    uint16_t len;
    uint16_t pad1;
    const uint8_t *data;
} mock_data_ind_t;

static pthread_mutex_t g_lk = PTHREAD_MUTEX_INITIALIZER;
static ble_cb_t g_cb;
static int g_thread_started;
static uint32_t g_gatt_id = 0x100;
static const uint8_t g_peer[6] = { 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x01 };

static void mlog(const char *fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    int fd = open(MOCK_LOG, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        char line[600];
        int n = snprintf(line, sizeof line, "%s\n", msg);
        if (n > 0) { ssize_t w = write(fd, line, (size_t)n < sizeof line ? (size_t)n : sizeof line - 1); (void)w; }
        close(fd);
    }
}

static void append_done(const char *line) {
    int fd = open(DONE_FILE, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        ssize_t w = write(fd, line, strlen(line));
        (void)w;
        w = write(fd, "\n", 1);
        (void)w;
        close(fd);
    }
}

static void emit_event(int event, const void *data) {
    ble_cb_t cb;
    pthread_mutex_lock(&g_lk);
    cb = g_cb;
    pthread_mutex_unlock(&g_lk);
    if (cb) cb(g_peer, event, data);
}

/* 解析 hex 串（可含空格分隔？这里约定连续 hex，偶数位） */
static int parse_hex(const char *s, uint8_t **out, size_t *out_len) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\r' || s[n - 1] == '\n' || s[n - 1] == ' ')) n--;
    if (n == 0 || (n & 1)) return -1;
    size_t blen = n / 2;
    if (blen > 1024) blen = 1024;
    uint8_t *buf = (uint8_t *)malloc(blen ? blen : 1);
    if (!buf) return -1;
    for (size_t i = 0; i < blen; ++i) {
        unsigned v = 0;
        for (int k = 0; k < 2; ++k) {
            char c = s[i * 2 + k];
            unsigned d;
            if (c >= '0' && c <= '9') d = (unsigned)(c - '0');
            else if (c >= 'a' && c <= 'f') d = (unsigned)(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') d = (unsigned)(c - 'A' + 10);
            else { free(buf); return -1; }
            v = (v << 4) | d;
        }
        buf[i] = (uint8_t)v;
    }
    *out = buf;
    *out_len = blen;
    return 0;
}

static void handle_line(char *line) {
    size_t L = strlen(line);
    while (L > 0 && (line[L - 1] == '\n' || line[L - 1] == '\r')) line[--L] = 0;
    if (L == 0) return;
    if (strcmp(line, "connect") == 0) {
        uint32_t d[4] = { 1, 0, 0, 0 };
        mlog("mock: connect -> ev 2");
        emit_event(2, d);
    } else if (strcmp(line, "disconnect") == 0) {
        mlog("mock: disconnect -> ev 3");
        emit_event(3, NULL);
    } else if (strncmp(line, "mtu ", 4) == 0) {
        uint16_t mtu = (uint16_t)atoi(line + 4);
        mlog("mock: mtu %u -> ev 14", (unsigned)mtu);
        emit_event(14, &mtu);
    } else if (strncmp(line, "write ", 6) == 0) {
        uint8_t *buf = NULL;
        size_t blen = 0;
        if (parse_hex(line + 6, &buf, &blen) != 0) {
            mlog("mock: bad hex write line");
        } else {
            mock_data_ind_t d;
            memset(&d, 0, sizeof d);
            d.field0 = 1; d.field1 = 2; d.field2 = 3; d.field3 = 0;
            d.len = (uint16_t)blen;
            d.data = buf;
            emit_event(5, &d);
            free(buf);
        }
    } else {
        mlog("mock: unknown line '%.40s'", line);
    }
    append_done(line);
}

/* 后台线程：轮询事件文件（追加行），每 25ms 看一次 */
static void *poll_thread(void *arg) {
    (void)arg;
    int fd = -1;
    char carry[4096];
    size_t carry_len = 0;
    while (1) {
        if (fd < 0) {
            fd = open(EVENTS_FILE, O_RDONLY | O_CLOEXEC);
            if (fd < 0) {
                struct timespec ts = { 0, 25 * 1000 * 1000 };
                nanosleep(&ts, NULL);
                continue;
            }
            /* 新开文件从当前位置（文件创建后追加的内容）开始读；初始偏移 0 可处理
             * 测试在 mock 线程启动前就写好的 connect 行。 */
            carry_len = 0;
        }
        char buf[2048];
        ssize_t n = read(fd, buf, sizeof buf);
        if (n > 0) {
            if (carry_len + (size_t)n > sizeof carry) carry_len = 0;
            memcpy(carry + carry_len, buf, (size_t)n);
            carry_len += (size_t)n;
            size_t start = 0;
            for (size_t i = 0; i < carry_len; ++i) {
                if (carry[i] == '\n') {
                    char line[4096];
                    size_t len = i - start;
                    if (len >= sizeof line) len = sizeof line - 1;
                    memcpy(line, carry + start, len);
                    line[len] = 0;
                    handle_line(line);
                    start = i + 1;
                }
            }
            if (start > 0) {
                memmove(carry, carry + start, carry_len - start);
                carry_len -= start;
            }
        } else {
            struct timespec ts = { 0, 25 * 1000 * 1000 };
            nanosleep(&ts, NULL);
        }
    }
    return NULL;
}

static void ensure_thread(void) {
    pthread_mutex_lock(&g_lk);
    if (!g_thread_started) {
        g_thread_started = 1;
        pthread_t th;
        if (pthread_create(&th, NULL, poll_thread, NULL) == 0) pthread_detach(th);
    }
    pthread_mutex_unlock(&g_lk);
}

/* ---------------- 导出：libbt-ipc 同名 BLE GATT Server API ---------------- */
int BleInit(void) { mlog("mock: BleInit"); return 0; }
int BleDeinit(void) { return 0; }
int BleSetParam(const void *p) { (void)p; return 0; }
int BleStartAdv(const char *p, int len) { (void)p; (void)len; return 0; }
int BleStopAdv(void) { return 0; }
int BleGetAdvPower(const char *p) { (void)p; return 0; }

int BleGattMgr_regGattCallback(const void *slot) {
    ble_cb_t cb = NULL;
    if (slot) memcpy(&cb, slot, sizeof cb);
    pthread_mutex_lock(&g_lk);
    g_cb = cb;
    pthread_mutex_unlock(&g_lk);
    mlog("mock: regGattCallback cb=%p", (void *)cb);
    ensure_thread();
    return 0;
}

int BleGattMgr_regGattUuid(uint8_t type, const uint8_t *uuid, uint8_t len) {
    uint32_t gid;
    pthread_mutex_lock(&g_lk);
    gid = g_gatt_id++;
    pthread_mutex_unlock(&g_lk);
    mlog("mock: regGattUuid type=%u len=%u -> gattId=%u", (unsigned)type, (unsigned)len, gid);
    /* 回 event 0：{u32, u32 gattId, u32 uuidLen, const u8* uuid} */
    struct {
        uint32_t f0;
        uint32_t gatt_id;
        uint32_t uuid_len;
        const uint8_t *uuid;
    } reg;
    reg.f0 = 0;
    reg.gatt_id = gid;
    reg.uuid_len = (len >= 16) ? 16 : len;
    reg.uuid = uuid;
    emit_event(0, &reg);
    return 0;
}

int BleGattMgr_addPrimaryService(uint32_t gatt_id, const uint8_t *uuid, uint8_t len) {
    mlog("mock: addPrimaryService gattId=%u len=%u", gatt_id, (unsigned)len);
    (void)uuid;
    return 0;
}

int BleGattMgr_addCharacService(uint32_t gatt_id, const uint8_t *uuid, int props,
                                uint8_t uuid_len, const uint8_t *value, uint16_t value_len) {
    mlog("mock: addCharacService gattId=%u props=0x%x uuidLen=%u valueLen=%u",
         gatt_id, (unsigned)props, (unsigned)uuid_len, (unsigned)value_len);
    (void)uuid; (void)value;
    return 0;
}

int BleGattMgr_addDescripService(uint32_t gatt_id, const uint8_t *uuid, int props,
                                 uint8_t uuid_len, const uint8_t *value, uint16_t value_len) {
    mlog("mock: addDescripService gattId=%u props=0x%x uuidLen=%u valueLen=%u",
         gatt_id, (unsigned)props, (unsigned)uuid_len, (unsigned)value_len);
    (void)uuid; (void)value;
    return 0;
}

int BleGattMgr_addAllService(uint32_t gatt_id) {
    mlog("mock: addAllService gattId=%u", gatt_id);
    return 0;
}

int BleGattMgr_SetEventMask(uint32_t gatt_id, uint32_t mask) {
    mlog("mock: SetEventMask gattId=%u mask=0x%x", gatt_id, mask);
    return 0;
}

int BleGattMgr_WriteData(uint32_t gatt_id, uint16_t conn, int type, uint32_t arg,
                         const uint8_t *data, uint16_t len) {
    (void)gatt_id; (void)conn; (void)type; (void)arg;
    if (!data || len == 0) return 0;
    size_t n = (size_t)len < 512 ? (size_t)len : 512;
    char line[1100];
    static const char hexd[] = "0123456789abcdef";
    for (size_t i = 0; i < n; ++i) {
        line[i * 2] = hexd[data[i] >> 4];
        line[i * 2 + 1] = hexd[data[i] & 0xf];
    }
    line[n * 2] = '\n';
    line[n * 2 + 1] = 0;
    int fd = open(TX_FILE, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        ssize_t w = write(fd, line, n * 2 + 1);
        (void)w;
        close(fd);
    }
    return 0;
}

int BleGattMgr_getConnectionState(uint32_t gatt_id, const uint8_t *addr, int *state) {
    (void)gatt_id; (void)addr;
    if (state) *state = 0;
    return 0;
}

int BleGattMgr_SetAdvertiseData(uint32_t a, uint32_t b, uint8_t *c, uint8_t d, uint8_t *e, uint8_t f) {
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; return 0;
}
int BleGattMgr_SetAdvertiseParam(uint32_t a, uint16_t b, uint16_t c) { (void)a; (void)b; (void)c; return 0; }
int BleGattMgr_SetAdvertiseStart(uint32_t a, uint32_t b, uint8_t *c, uint8_t d, uint8_t *e, uint8_t f) {
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; return 0;
}
int BleGattMgr_SetAdvertiseStop(uint32_t a) { (void)a; return 0; }
