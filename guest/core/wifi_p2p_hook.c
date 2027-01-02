/*
 * wifi_p2p_hook.c — p2ptoolserver 服务的轻量 LD_PRELOAD 钩子（libae5i_sim_wifi_p2p.so）
 *
 * 背景（原厂 cfmoto_P2p_server 反汇编，_analysis/sdk_SW/bin/cfmoto_P2p_server）：
 *   - 启动后注册 SPWifiP2pEventListener，然后卡在
 *     "Waiting for the peer phone to initiate a P2P connection request..." 的 sleep 循环，
 *     等手机通过 Wi-Fi P2P 连上来；收到 P2P 事件 8（CONNECT_SUCCESS）后把全局
 *     c_PeerP2PDevAddr / connected 置位，主线程才 pthread_create 去 socket/bind/listen 10086。
 *   - 事件回调是 libspwifi_manager 的 SPWifiEventListenerImpl::onWifiP2pEvent(detail)
 *     遍历已注册的 SPWifiP2pEventListener 转发过来的；对应原厂 handler
 *     (0x13e30) 读取的 WifiP2pEventDetail 字段（arm32）：
 *       +0x00 std::string ifName
 *       +0x18 std::string peerMacAddr
 *       +0x30 int        eventId（8=CONNECT_SUCCESS，9/10=断开类）
 *       +0x34 PeerInfo*  → +0x00 std::string deviceName，+0x18 std::string deviceAddr
 *   - 模拟器里没有真实 Wi-Fi P2P 对端，本库把「模拟手机连接」变成可能：
 *     仅当本进程是 cfmoto_P2p_server 时起一个轮询线程，读 /tmp/sp/wifi-p2p.event
 *     （guest 插件 wifi_p2p 的触发器写入 "connect <seq>" / "disconnect <seq>"），
 *     把事件按上面的结构直接送进 SPWifiEventListenerImpl::onWifiP2pEvent。
 *
 * 不影响自定义固件（zlink 固件）：
 *   - 只修改 qinit 给 p2ptoolserver 服务的 LD_PRELOAD，不改任何符号/端口/网络配置；
 *   - 只在收到 connect 事件时才调用 listener；且调用前先看 /proc/net/tcp —— 若 10086 已在监听
 *     （自定义固件 v2 p2p server 直接 listen，不等待 P2P），直接跳过，什么都不做；
 *   - 进程没有 libspwifi_manager 符号（非该服务/被裁剪）时什么都不做。
 *
 * std::string 采用 libstdc++ C++11 32-bit 布局（SSO 15 字节）：{char *ptr; size_t len; union{char buf[16];
 * size_t cap;}}，短串 ptr 指 buf，长串 ptr 指向堆 + cap=len+1。这里只构造、不析构（进程生命周期内有效）。
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define EVENTS_FILE "/tmp/sp/wifi-p2p.event"
#define HOOK_LOG "/tmp/sp/log/wifi-p2p-sim.log"
#define P2P_SERVER_NAME "cfmoto_P2p_server"
#define PORT_10086_HEX "2766"

/* ---- libstdc++ std::string (C++11, 32-bit) 布局 ---- */
typedef struct {
    char *ptr;
    uint32_t len;
    union {
        char buf[16];
        uint32_t cap;
    } u;
} fstr;
_Static_assert(sizeof(fstr) == 24, "fstr must match 32-bit libstdc++ std::string size");

static void fstr_set(fstr *s, const char *v) {
    size_t n = strlen(v);
    if (n <= 15) {
        memcpy(s->u.buf, v, n + 1);
        s->len = (uint32_t)n;
        s->ptr = s->u.buf;
    } else {
        char *p = malloc(n + 1);
        if (!p) { s->len = 0; s->ptr = s->u.buf; s->u.buf[0] = 0; return; }
        memcpy(p, v, n + 1);
        s->len = (uint32_t)n;
        s->ptr = p;
        s->u.cap = (uint32_t)(n + 1);
    }
}

/* 反汇编推断的 network::WifiP2pEventDetail 字段（只读字段，不含其它成员） */
typedef struct {
    fstr ifname;  /* +0x00 */
    fstr mac;     /* +0x18 */
    int event;    /* +0x30 */
    void *peer;   /* +0x34 → PeerInfo* */
} fwd_detail;
typedef struct {
    fstr name; /* +0x00 */
    fstr addr; /* +0x18 */
} fwd_peer;
_Static_assert(offsetof(fwd_detail, mac) == 0x18, "detail mac offset");
_Static_assert(offsetof(fwd_detail, event) == 0x30, "detail event offset");
_Static_assert(offsetof(fwd_detail, peer) == 0x34, "detail peer offset");
_Static_assert(offsetof(fwd_peer, addr) == 0x18, "peer addr offset");

static const char *g_log_path = HOOK_LOG;
static long long g_last_seq = 0;
/* 事件文件增量读取状态：只读新增字节（不从头重读），半行留在 carry 里等下次补齐。
 * 以前每次 open+read 只读文件头 2KB，文件超过 ~2KB 后新事件永远读不到（静默失效）。 */
static long g_ev_off = 0;
static char g_ev_carry[1024];
static size_t g_ev_carry_len = 0;
static int g_thread_started = 0;
/* 1=已注入过模拟 CONNECT_SUCCESS 事件：此时原厂 p2p server 会紧接着调 p2pConnect 请求连接对端；
 * 模拟器里没有真实 Wi-Fi 服务（networkmanager 的 supplicant 起不来），真实调用会返回失败并让
 * 原厂 server 直接退出（实测 exit code 0），因此在该窗口内把 client 的 p2pConnect 拦成成功（返回 0）。
 * 自定义固件 / 正常未注入时该标志为 0，p2pConnect 仍走真实实现，不受影响。 */
static volatile int g_sim_connect_ok = 0;
static void hlog(const char *fmt, ...);

/* 拦截 network::WifiManager::p2pConnect（libwifi_client 导出的虚函数，来自
 * SPWifiManagerImpl::p2pConnect 的 vtable 调用）。签名 (this, const std::string&, const std::string&) -> int。
 * 只在 g_sim_connect_ok=1 的模拟窗口内返回 0；否则转发给 RTLD_NEXT 的真实实现。 */
typedef int (*wm_p2p_connect_fn)(void *self, const void *s1, const void *s2);
int wifi_sim_p2pConnect(void *self, const void *s1, const void *s2)
    __asm__("_ZN7network11WifiManager10p2pConnectERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEES8_");
int wifi_sim_p2pConnect(void *self, const void *s1, const void *s2) {
    if (g_sim_connect_ok) {
        hlog("p2pConnect interposed -> 0 (simulated P2P connect accepted)");
        return 0;
    }
    static wm_p2p_connect_fn real_fn = NULL;
    if (!real_fn) {
        real_fn = (wm_p2p_connect_fn)dlsym(RTLD_NEXT,
            "_ZN7network11WifiManager10p2pConnectERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEES8_");
    }
    if (!real_fn) return -1;
    return real_fn(self, s1, s2);
}

static void hlog(const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    long fd = syscall(SYS_openat, AT_FDCWD, g_log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    char line[600];
    int n = snprintf(line, sizeof line, "[%02d:%02d:%02d] %s\n", tm.tm_hour, tm.tm_min, tm.tm_sec, buf);
    if (n > 0) (void)syscall(SYS_write, (int)fd, line, (size_t)n);
    (void)syscall(SYS_close, (int)fd);
}

/* 当前进程是否为 cfmoto_P2p_server（/proc/self/cmdline 里找程序名）。 */
static int is_p2p_server_process(void) {
    int fd = open("/proc/self/cmdline", O_RDONLY);
    if (fd < 0) return 0;
    char buf[256];
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = 0;
    /* argv[0] 是 NUL 结尾的路径，如 "/usr/local/bin/cfmoto_P2p_server" */
    return strstr(buf, P2P_SERVER_NAME) != NULL;
}

/* /proc/net/tcp 里 10086 (0x2766) 是否已经在 LISTEN（状态 0A）。 */
static int port_10086_listening(void) {
    int fd = open("/proc/net/tcp", O_RDONLY);
    if (fd < 0) return 0;
    char buf[4096];
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = 0;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char *colon = strstr(line, ":" PORT_10086_HEX " ");
        if (!colon) continue;
        /* 该行 local_address 的端口是 2766；再看第 4 列（st）是否为 0A */
        int sl = 0;
        char st[8] = {0};
        if (sscanf(line, " %d %*s %*s %7s", &sl, st) == 2 && strcmp(st, "0A") == 0) return 1;
    }
    return 0;
}

/* 取 libspwifi_manager 的单例与事件分发入口（不接管，只调用导出的 listener 分发）。 */
typedef void (*self_fn_t)(void *out_sp);
typedef int (*on_event_fn_t)(void *self, const void *detail);

static int deliver_p2p_event(int event_id) {
    self_fn_t self_fn = (self_fn_t)dlsym(RTLD_DEFAULT,
        "_ZN9spnetwork23SPWifiEventListenerImpl4selfEv");
    on_event_fn_t on_event = (on_event_fn_t)dlsym(RTLD_DEFAULT,
        "_ZN9spnetwork23SPWifiEventListenerImpl14onWifiP2pEventERKN7network18WifiP2pEventDetailE");
    if (!self_fn || !on_event) {
        hlog("symbols missing (self=%p on_event=%p) — not a stock p2p server? skip",
             (void *)self_fn, (void *)on_event);
        return -1;
    }
    /* 自定义固件 v2 p2p server 直接 listen 10086、不等 P2P 事件：已监听就别打扰它 */
    if (event_id == 8 && port_10086_listening()) {
        hlog("port 10086 already listening -> skip P2P connect event");
        return 0;
    }
    /* SPWifiEventListenerImpl::self() 用隐藏 sret 指针返回 android::sp<>（4 字节指针） */
    void *sp_buf[4] = {0, 0, 0, 0};
    self_fn(sp_buf);
    void *inst = sp_buf[0];
    if (!inst) {
        hlog("SPWifiEventListenerImpl::self() returned NULL");
        return -1;
    }
    fwd_peer peer;
    memset(&peer, 0, sizeof peer);
    fstr_set(&peer.name, "iPhone");
    fstr_set(&peer.addr, "aa:bb:cc:dd:ee:ff");

    fwd_detail d;
    memset(&d, 0, sizeof d);
    fstr_set(&d.ifname, "p2p-wlan0-0");
    fstr_set(&d.mac, "aa:bb:cc:dd:ee:ff");
    d.event = event_id;
    d.peer = &peer;

    /* 收到模拟的 CONNECT_SUCCESS 后，原厂 server 会马上调用 p2pConnect 去连对端；
     * 模拟器没有真实 Wi-Fi 服务，这一步会被拦成成功（见 wifi_sim_p2pConnect）。 */
    if (event_id == 8) g_sim_connect_ok = 1;
    int rc = on_event(inst, &d);
    hlog("deliver event=%d rc=%d", event_id, rc);
    return rc;
}


/* 处理一行事件："<verb> <seq>"，只处理 seq > last_seq 的新行。 */
static void handle_event_line(char *line) {
    char verb[32];
    long long seq = 0;
    if (sscanf(line, "%31s %lld", verb, &seq) != 2 || seq <= 0) return;
    if (seq <= g_last_seq) return;
    g_last_seq = seq;
    if (strcmp(verb, "connect") == 0) {
        hlog("event connect seq=%lld", seq);
        /* 刚起服务时 listener 可能还没注册（onWifiP2pEvent 返回 -1）：短暂重试 */
        int rc = -1;
        for (int i = 0; i < 20 && rc < 0; ++i) {
            rc = deliver_p2p_event(8);
            if (rc < 0) usleep(200 * 1000);
        }
        hlog("connect delivered rc=%d", rc);
    } else if (strcmp(verb, "disconnect") == 0) {
        hlog("event disconnect seq=%lld", seq);
        deliver_p2p_event(10);
    } else {
        hlog("unknown verb '%s' seq=%lld ignored", verb, seq);
    }
}

/* 增量读事件文件：用 g_ev_off 记录已读到位置、g_ev_carry 保存不完整的半行。
 * 文件被重建/截断（大小 < 偏移）时回到文件头重新开始。 */
static void poll_events_once(void) {
    int fd = open(EVENTS_FILE, O_RDONLY);
    if (fd < 0) return;
    off_t sz = lseek(fd, 0, SEEK_END);
    if (sz < 0) { close(fd); return; }
    if ((long)sz < g_ev_off) { /* 文件被截断/重建：从头读 */
        g_ev_off = 0;
        g_ev_carry_len = 0;
    }
    if ((long)sz == g_ev_off) { close(fd); return; }
    if (lseek(fd, (off_t)g_ev_off, SEEK_SET) < 0) { close(fd); return; }
    char buf[1024];
    ssize_t n = read(fd, buf, sizeof buf);
    close(fd);
    if (n <= 0) return;
    g_ev_off += (long)n;
    if (g_ev_carry_len + (size_t)n > sizeof g_ev_carry) g_ev_carry_len = 0; /* 防御：异常超长行 */
    memcpy(g_ev_carry + g_ev_carry_len, buf, (size_t)n);
    g_ev_carry_len += (size_t)n;
    size_t start = 0;
    for (size_t i = 0; i < g_ev_carry_len; ++i) {
        if (g_ev_carry[i] == '\n') {
            char line[1024];
            size_t len = i - start;
            if (len >= sizeof line) len = sizeof line - 1;
            memcpy(line, g_ev_carry + start, len);
            line[len] = 0;
            handle_event_line(line);
            start = i + 1;
        }
    }
    if (start > 0) {
        memmove(g_ev_carry, g_ev_carry + start, g_ev_carry_len - start);
        g_ev_carry_len -= start;
    }
}

static void *wifi_p2p_thread(void *arg) {
    (void)arg;
    for (;;) {
        poll_events_once();
        usleep(100 * 1000);
    }
    return NULL;
}

__attribute__((constructor)) static void wifi_p2p_hook_init(void) {
    if (!is_p2p_server_process()) return;
    hlog("hook loaded in %s (pid=%d, events=%s)", P2P_SERVER_NAME, (int)getpid(), EVENTS_FILE);
    if (!g_thread_started) {
        g_thread_started = 1;
        pthread_t th;
        if (pthread_create(&th, NULL, wifi_p2p_thread, NULL) == 0) {
            pthread_detach(th);
        } else {
            hlog("pthread_create failed");
        }
    }
}
