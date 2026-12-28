/* keyinject_plugin.c — OEM QKey 注入服务插件（SERVICE）
 *
 * 读取 {AE5I_SIM_STATE_DIR}/ae5.key 的单行命令 "seq key mode hold"：
 *   0=单击(40ms 或 hold) 1=按下 2=抬起 3=连发 5=双击
 * 通过 Qt QPA 层 QWindowSystemInterface::handleKeyEvent 注入 OEM QKey。
 * 这是常驻服务插件：init() 记录路径，start() 启动轮询线程。
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#include "ae5i_sim_plugin.h"

static const ae5i_sim_host_t *g_host;
static char g_key_cmd[320] = "/tmp/sp/ae5.key";
static char g_key_log[320] = "/tmp/sp/log/keyinject.log";
static unsigned g_last_seq;

static long mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static void key_log(const char *fmt, ...) {
    char b[384];
    int n = snprintf(b, sizeof b, "[keyinject] ");
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(b + n, sizeof b - (size_t)n, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    n += m;
    if (n >= (int)sizeof b - 2) n = (int)sizeof b - 2;
    b[n++] = '\n';
    long fd = syscall(SYS_openat, AT_FDCWD, g_key_log, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        syscall(SYS_write, (int)fd, b, (size_t)n);
        syscall(SYS_close, (int)fd);
    }
}

static void sleep_ms(int ms) {
    if (ms <= 0) return;
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    syscall(SYS_nanosleep, &ts, 0);
}

static void key_inject(int key, int mode, int hold_ms) {
    typedef void (*qs_ctor_t)(void *);
    typedef void (*kq_ctor_t)(void *, int, int, int, void *, bool, unsigned short);
    typedef bool (*send_t)(void *, void *);
    typedef void *(*getter_t)(void);
    typedef void *(*winhandle_t)(void *);
    typedef bool (*qpa_key_t)(void *, int, int, int, void *, bool, unsigned short);

    static qs_ctor_t qs_ctor;
    static kq_ctor_t kq_ctor;
    static send_t send;
    static getter_t focus_widget, active_window;
    static winhandle_t window_handle;
    static qpa_key_t qpa_key;
    static int syms_logged;

    if (!syms_logged) {
        syms_logged = 1;
        qs_ctor = (qs_ctor_t)dlsym(RTLD_DEFAULT, "_ZN7QStringC1Ev");
        kq_ctor = (kq_ctor_t)dlsym(RTLD_DEFAULT,
            "_ZN9QKeyEventC1EN6QEvent4TypeEi6QFlagsIN2Qt16KeyboardModifierEERK7QStringbt");
        send = (send_t)dlsym(RTLD_DEFAULT, "_ZN16QCoreApplication9sendEventEP7QObjectP6QEventE");
        focus_widget = (getter_t)dlsym(RTLD_DEFAULT, "_ZN12QApplication11focusWidgetEv");
        active_window = (getter_t)dlsym(RTLD_DEFAULT, "_ZN12QApplication12activeWindowEv");
        window_handle = (winhandle_t)dlsym(RTLD_DEFAULT, "_ZNK7QWidget12windowHandleEv");
        qpa_key = (qpa_key_t)dlsym(RTLD_DEFAULT,
            "_ZN22QWindowSystemInterface14handleKeyEventEP7QWindowN6QEvent4TypeEi6QFlagsIN2Qt16KeyboardModifierEERK7QStringbt");
        key_log("symbols qs=%p kq=%p send=%p fw=%p aw=%p wh=%p qpa=%p",
                (void *)qs_ctor, (void *)kq_ctor, (void *)send, (void *)focus_widget,
                (void *)active_window, (void *)window_handle, (void *)qpa_key);
    }

    unsigned char qs[16];
    memset(qs, 0, sizeof qs);
    if (qs_ctor) qs_ctor(qs);

    int kd = 6, ku = 7; /* QEvent::KeyPress / KeyRelease */
    int click_ms = hold_ms > 0 ? hold_ms : 40;

    if (qpa_key && window_handle && active_window) {
        void *w = active_window();
        void *qw = w ? window_handle(w) : 0;
        if (!qw && focus_widget) {
            void *fw = focus_widget();
            if (fw) qw = window_handle(fw);
        }
        if (qw) {
            if (hold_ms == -1 || mode == 1) {
                qpa_key(qw, kd, key, 0, qs, false, 1);
                key_log("key 0x%x down -> QWindow %p", key, qw);
                return;
            }
            if (hold_ms == -2 || mode == 2) {
                qpa_key(qw, ku, key, 0, qs, false, 1);
                key_log("key 0x%x up -> QWindow %p", key, qw);
                return;
            }
            if (mode == 3) {
                qpa_key(qw, kd, key, 0, qs, true, 2);
                key_log("key 0x%x repeat -> QWindow %p", key, qw);
                return;
            }
            if (mode == 5) {
                qpa_key(qw, kd, key, 0, qs, false, 1);
                sleep_ms(40);
                qpa_key(qw, ku, key, 0, qs, false, 1);
                sleep_ms(60);
                qpa_key(qw, kd, key, 0, qs, false, 1);
                sleep_ms(40);
                qpa_key(qw, ku, key, 0, qs, false, 1);
                key_log("key 0x%x double-click -> QWindow %p", key, qw);
                return;
            }
            qpa_key(qw, kd, key, 0, qs, false, 1);
            sleep_ms(click_ms);
            qpa_key(qw, ku, key, 0, qs, false, 1);
            key_log("key 0x%x click %dms -> QWindow %p", key, click_ms, qw);
            return;
        }
    }

    if (!kq_ctor || !send) {
        key_log("key 0x%x: no Qt symbols", key);
        return;
    }
    void *target = focus_widget ? focus_widget() : 0;
    if (!target && active_window) target = active_window();
    if (!target) {
        key_log("key 0x%x: no target", key);
        return;
    }
    unsigned char ev[160];
    memset(ev, 0, sizeof ev);
    kq_ctor(ev, kd, key, 0, qs, false, 1);
    send(target, ev);
    memset(ev, 0, sizeof ev);
    kq_ctor(ev, ku, key, 0, qs, false, 1);
    send(target, ev);
    key_log("key 0x%x -> sendEvent target %p", key, target);
}


static void *key_thread(void *arg) {
    (void)arg;
    key_log("thread started cmd=%s", g_key_cmd);
    for (;;) {
        sleep_ms(30);
        long fd = syscall(SYS_openat, AT_FDCWD, g_key_cmd, O_RDONLY, 0);
        if (fd < 0) continue;
        char b[128];
        long n = syscall(SYS_read, (int)fd, b, sizeof b - 1);
        syscall(SYS_close, (int)fd);
        if (n <= 0) continue;
        b[n] = 0;
        unsigned seq = 0;
        int key = 0, mode = 0, hold = 0;
        int nf = sscanf(b, "%u %d %d %d", &seq, &key, &mode, &hold);
        if (nf >= 2 && seq != g_last_seq && key > 0) {
            g_last_seq = seq;
            key_log("inject seq=%u key=0x%x mode=%d hold=%d t=%ld",
                    seq, key, mode, hold, mono_ms());
            key_inject(key, mode, hold);
        }
    }
    return NULL;
}

static int keyinject_plugin_init(const ae5i_sim_host_t *host) {
    g_host = host;
    if (host && host->state_dir) {
        snprintf(g_key_cmd, sizeof g_key_cmd, "%s/ae5.key", host->state_dir);
        snprintf(g_key_log, sizeof g_key_log, "%s/keyinject.log", host->log_dir ? host->log_dir : "/tmp/sp/log");
    }
    return 0;
}

static int keyinject_plugin_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, key_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_v1_t g_keyinject_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "keyinject",
    .version = "1.0.0",
    .description = "OEM QKey injection service via Qt QPA handleKeyEvent",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 50,
    .init = keyinject_plugin_init,
    .devices = NULL,
    .device_count = 0,
    .start = keyinject_plugin_start,
    .shutdown = NULL,
};

AE5I_SIM_PLUGIN_DEFINE(g_keyinject_plugin)
