/* ae5i_sim_core.c — LD_PRELOAD 插件宿主核心
 *
 * 启动时扫描 AE5I_SIM_PLUGIN_DIR（默认 /usr/local/lib/ae5i-sim/plugins），
 * dlopen 所有 *.so，读取 ae5i_sim_plugin_v1 描述符并注册：
 *   - DEVICE 插件：拦截 open/read/write/ioctl/close，按设备路径转发。
 *   - SERVICE 插件：调用 init() 后统一 start()。
 *
 * 可通过 AE5I_SIM_DISABLE=id1,id2 禁用指定插件，方便排查问题。
 * 边界：这是用户态行为模拟框架，不是 Linux 内核驱动。
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "ae5i_sim_plugin.h"

#define MAX_PLUGINS 32
#define MAX_DEVICES 64
#define MAX_FDS 256
#define LOG_PATH "/tmp/sp/log/ae5i-sim-core.log"

typedef struct {
    void *handle;
    const ae5i_sim_plugin_t *desc;
    int started;
} loaded_plugin_t;

typedef struct {
    const ae5i_device_ops_t *ops;
    const char *plugin_id;
    int plugin_priority;
} device_entry_t;

typedef struct {
    int fd;
    const ae5i_device_ops_t *ops;
    void *ctx;
    const char *plugin_id;
} fd_entry_t;

static loaded_plugin_t g_plugins[MAX_PLUGINS];
static int g_nplugins;
static device_entry_t g_devices[MAX_DEVICES];
static int g_ndevices;
static fd_entry_t g_fds[MAX_FDS];
static int g_nfds;
static int g_initialized;
static int g_initializing = 1;
static char g_state_dir[256] = "/tmp/sp";
static char g_log_dir[320] = "/tmp/sp/log";
static char g_plugin_dir[256] = "/usr/local/lib/ae5i-sim/plugins";
static ae5i_sim_host_t g_host;

/* ---- v2: 进程内命名信号注册表 ---- */
#define MAX_SIGNALS 192
typedef struct {
    char name[72];
    double value;
} sim_signal_t;
static sim_signal_t g_signals[MAX_SIGNALS];
static size_t g_nsignals;
static pthread_mutex_t g_signal_lock = PTHREAD_MUTEX_INITIALIZER;

static void core_signal_set(const char *name, double value) {
    if (!name || !*name) return;
    pthread_mutex_lock(&g_signal_lock);
    for (size_t i = 0; i < g_nsignals; ++i) {
        if (strcmp(g_signals[i].name, name) == 0) {
            g_signals[i].value = value;
            pthread_mutex_unlock(&g_signal_lock);
            return;
        }
    }
    if (g_nsignals < MAX_SIGNALS) {
        snprintf(g_signals[g_nsignals].name, sizeof g_signals[g_nsignals].name, "%s", name);
        g_signals[g_nsignals].value = value;
        g_nsignals++;
    }
    pthread_mutex_unlock(&g_signal_lock);
}

static double core_signal_get(const char *name, double fallback) {
    if (!name) return fallback;
    double v = fallback;
    pthread_mutex_lock(&g_signal_lock);
    for (size_t i = 0; i < g_nsignals; ++i) {
        if (strcmp(g_signals[i].name, name) == 0) { v = g_signals[i].value; break; }
    }
    pthread_mutex_unlock(&g_signal_lock);
    return v;
}

static int core_signal_has(const char *name) {
    if (!name) return 0;
    int found = 0;
    pthread_mutex_lock(&g_signal_lock);
    for (size_t i = 0; i < g_nsignals; ++i) {
        if (strcmp(g_signals[i].name, name) == 0) { found = 1; break; }
    }
    pthread_mutex_unlock(&g_signal_lock);
    return found;
}

static size_t core_signal_count(void) {
    pthread_mutex_lock(&g_signal_lock);
    size_t n = g_nsignals;
    pthread_mutex_unlock(&g_signal_lock);
    return n;
}

static const char *core_signal_name(size_t index) {
    const char *n = NULL;
    pthread_mutex_lock(&g_signal_lock);
    if (index < g_nsignals) n = g_signals[index].name;
    pthread_mutex_unlock(&g_signal_lock);
    return n;
}

static double core_signal_value(size_t index) {
    double v = 0.0;
    pthread_mutex_lock(&g_signal_lock);
    if (index < g_nsignals) v = g_signals[index].value;
    pthread_mutex_unlock(&g_signal_lock);
    return v;
}

/* ---- v2: 插件配置读取（raw syscall，避免触发自身 LD_PRELOAD 拦截） ---- */
static int config_lookup_file(const char *path, const char *key, double *out) {
    long fd = syscall(SYS_openat, AT_FDCWD, path, O_RDONLY, 0);
    if (fd < 0) return 0;
    char buf[2048];
    long n = syscall(SYS_read, (int)fd, buf, sizeof buf - 1);
    syscall(SYS_close, (int)fd);
    if (n <= 0) return 0;
    buf[n] = 0;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\r\n", &save); line; line = strtok_r(NULL, "\r\n", &save)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || !*p) continue;
        char *eq = strchr(p, '=');
        if (!eq) continue;
        *eq = 0;
        char *k = p;
        char *end = eq;
        while (end > k && (end[-1] == ' ' || end[-1] == '\t')) *--end = 0;
        if (strcmp(k, key) != 0) continue;
        char *v = eq + 1;
        while (*v == ' ' || *v == '\t') v++;
        char *ve = v + strlen(v);
        while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t')) *--ve = 0;
        *out = atof(v);
        return 1;
    }
    return 0;
}

static double core_config_get_double(const char *plugin_id, const char *key, double fallback) {
    if (!plugin_id || !*plugin_id || !key || !*key) return fallback;
    char path[512];
    double v = fallback;
    snprintf(path, sizeof path, "%s/config/%s.conf", g_state_dir, plugin_id);
    if (config_lookup_file(path, key, &v)) return v;
    snprintf(path, sizeof path, "/etc/ae5i-sim/%s.conf", plugin_id);
    if (config_lookup_file(path, key, &v)) return v;
    return fallback;
}

static int (*real_open_fn)(const char *, int, ...);
static int (*real_open64_fn)(const char *, int, ...);
static int (*real_openat_fn)(int, const char *, int, ...);
static int (*real_openat64_fn)(int, const char *, int, ...);
static ssize_t (*real_read_fn)(int, void *, size_t);
static ssize_t (*real_write_fn)(int, const void *, size_t);
static int (*real_ioctl_fn)(int, unsigned long, ...);
static int (*real_close_fn)(int);
static int (*real_socket_fn)(int, int, int);
static int (*real_bind_fn)(int, const struct sockaddr *, socklen_t);
static int (*real_setsockopt_fn)(int, int, int, const void *, socklen_t);

static const char *host_getenv(const char *name) {
    return getenv(name);
}

static uint64_t core_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static void raw_append(const char *path, const char *s, size_t n) {
    long fd = syscall(SYS_openat, AT_FDCWD, path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        syscall(SYS_write, (int)fd, s, (size_t)n);
        syscall(SYS_close, (int)fd);
    }
}

static void core_log(const char *tag, const char *fmt, ...) {
    char b[768];
    int n = snprintf(b, sizeof b, "[ae5i-sim:%s] ", tag ? tag : "core");
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(b + (size_t)n, sizeof b - (size_t)n, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    n += m;
    if (n >= (int)sizeof b - 2) n = (int)sizeof b - 2;
    b[n++] = '\n';
    raw_append(LOG_PATH, b, (size_t)n);
    long cfd = syscall(SYS_openat, AT_FDCWD, "/dev/console", O_WRONLY | O_NOCTTY, 0);
    if (cfd >= 0) {
        syscall(SYS_write, (int)cfd, b, (size_t)n);
        syscall(SYS_close, (int)cfd);
    }
}

static void host_log(const char *tag, const char *fmt, ...) {
    char b[768];
    int n = snprintf(b, sizeof b, "[%s] ", tag ? tag : "plugin");
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(b + (size_t)n, sizeof b - (size_t)n, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    n += m;
    if (n >= (int)sizeof b - 2) n = (int)sizeof b - 2;
    b[n++] = '\n';
    char path[384];
    snprintf(path, sizeof path, "%s/ae5i-sim.log", g_log_dir);
    raw_append(path, b, (size_t)n);
    long cfd = syscall(SYS_openat, AT_FDCWD, "/dev/console", O_WRONLY | O_NOCTTY, 0);
    if (cfd >= 0) {
        syscall(SYS_write, (int)cfd, b, (size_t)n);
        syscall(SYS_close, (int)cfd);
    }
}

static void resolve_real_symbols(void) {
    if (!real_open_fn) real_open_fn = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open");
    if (!real_open64_fn) real_open64_fn = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open64");
    if (!real_openat_fn) real_openat_fn = (int (*)(int, const char *, int, ...))dlsym(RTLD_NEXT, "openat");
    if (!real_openat64_fn) real_openat64_fn = (int (*)(int, const char *, int, ...))dlsym(RTLD_NEXT, "openat64");
    if (!real_read_fn) real_read_fn = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
    if (!real_write_fn) real_write_fn = (ssize_t (*)(int, const void *, size_t))dlsym(RTLD_NEXT, "write");
    if (!real_ioctl_fn) real_ioctl_fn = (int (*)(int, unsigned long, ...))dlsym(RTLD_NEXT, "ioctl");
    if (!real_close_fn) real_close_fn = (int (*)(int))dlsym(RTLD_NEXT, "close");
    if (!real_socket_fn) real_socket_fn = (int (*)(int, int, int))dlsym(RTLD_NEXT, "socket");
    if (!real_bind_fn) real_bind_fn = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_NEXT, "bind");
    if (!real_setsockopt_fn) real_setsockopt_fn = (int (*)(int, int, int, const void *, socklen_t))dlsym(RTLD_NEXT, "setsockopt");
}

static int path_matches(const char *pattern, const char *path) {
    if (!pattern || !path) return 0;
    size_t pl = strlen(pattern);
    if (pl > 0 && pattern[pl - 1] == '*') return strncmp(pattern, path, pl - 1) == 0;
    return strcmp(pattern, path) == 0;
}

/* 逗号分隔的插件 id 列表里是否含 id（AE5I_SIM_DISABLE / AE5I_SIM_ONLY 共用）。 */
static int plugin_list_has(const char *list, const char *id) {
    if (!list || !*list || !id) return 0;
    size_t idl = strlen(id);
    const char *p = list;
    while (*p) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        if (len == idl && strncmp(p, id, idl) == 0) return 1;
        if (!comma) break;
        p = comma + 1;
    }
    return 0;
}

static int plugin_disabled(const char *id) {
    return plugin_list_has(getenv("AE5I_SIM_DISABLE"), id);
}

/* AE5I_SIM_ONLY=id1,id2 白名单：只加载列出的插件（诊断/回归探针用，避免无关插件副作用）。 */
static int plugin_not_allowed(const char *id) {
    const char *only = getenv("AE5I_SIM_ONLY");
    if (!only || !*only) return 0;
    return !plugin_list_has(only, id);
}

static void register_plugin_from_handle(void *h, const char *file) {
    if (g_nplugins >= MAX_PLUGINS) {
        core_log("core", "plugin limit reached, skipping %s", file);
        return;
    }
    typedef const ae5i_sim_plugin_t *(*plugin_entry_fn)(void);
    plugin_entry_fn entry = (plugin_entry_fn)dlsym(h, AE5I_SIM_PLUGIN_ENTRY_SYMBOL);
    if (!entry) {
        core_log("core", "%s: missing %s", file, AE5I_SIM_PLUGIN_ENTRY_SYMBOL);
        return;
    }
    const ae5i_sim_plugin_t *desc = entry();
    if (!desc) {
        core_log("core", "%s: %s returned NULL", file, AE5I_SIM_PLUGIN_ENTRY_SYMBOL);
        return;
    }
    if (desc->abi_version != AE5I_SIM_PLUGIN_ABI_VERSION) {
        core_log("core", "%s: ABI %u != %u", file, desc->abi_version, AE5I_SIM_PLUGIN_ABI_VERSION);
        return;
    }
    if (!desc->id || plugin_disabled(desc->id)) {
        core_log("core", "%s: disabled by AE5I_SIM_DISABLE", file);
        return;
    }
    if (plugin_not_allowed(desc->id)) {
        core_log("core", "%s: skipped (AE5I_SIM_ONLY)", file);
        return;
    }
    loaded_plugin_t *lp = &g_plugins[g_nplugins++];
    lp->handle = h;
    lp->desc = desc;
    lp->started = 0;
}

static void scan_plugins(void) {
    DIR *dir = opendir(g_plugin_dir);
    if (!dir) {
        core_log("core", "plugin dir %s not found: %s", g_plugin_dir, strerror(errno));
        return;
    }
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        const char *n = de->d_name;
        size_t len = strlen(n);
        if (len < 4 || strcmp(n + len - 3, ".so") != 0) continue;
        char path[1024];
        snprintf(path, sizeof path, "%s/%s", g_plugin_dir, n);
        void *h = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
        if (!h) {
            core_log("core", "dlopen %s failed: %s", n, dlerror());
            continue;
        }
        register_plugin_from_handle(h, n);
    }
    closedir(dir);
}

static void build_device_table(void) {
    g_ndevices = 0;
    /* 先按插件优先级排序，再把设备表按相同顺序摊平。 */
    int n = g_nplugins;
    for (int i = 0; i < n; ++i) {
        for (int j = i + 1; j < n; ++j) {
            if (g_plugins[j].desc->priority > g_plugins[i].desc->priority) {
                loaded_plugin_t tmp = g_plugins[i];
                g_plugins[i] = g_plugins[j];
                g_plugins[j] = tmp;
            }
        }
    }
    for (int i = 0; i < g_nplugins; ++i) {
        const ae5i_sim_plugin_t *d = g_plugins[i].desc;
        if (d->kind != AE5I_SIM_PLUGIN_DEVICE) continue;
        for (size_t k = 0; k < d->device_count && g_ndevices < MAX_DEVICES; ++k) {
            g_devices[g_ndevices].ops = &d->devices[k];
            g_devices[g_ndevices].plugin_id = d->id;
            g_devices[g_ndevices].plugin_priority = d->priority;
            g_devices[g_ndevices].ops = &d->devices[k];
            g_ndevices++;
        }
    }
}

/* v2: 读取 {state_dir}/trigger 的 "seq plugin trigger arg..." 并分发到插件 on_trigger。
 * Host 通过串口控制通道写入该文件；插件自行决定如何把事件注入固件私有接口。 */
static void *trigger_dispatch_thread(void *unused) {
    (void)unused;
    char path[320];
    snprintf(path, sizeof path, "%s/trigger", g_state_dir);
    unsigned long last_seq = 0;
    for (;;) {
        usleep(50000);
        long fd = syscall(SYS_openat, AT_FDCWD, path, O_RDONLY, 0);
        if (fd < 0) continue;
        char buf[1024];
        long n = syscall(SYS_read, (int)fd, buf, sizeof buf - 1);
        syscall(SYS_close, (int)fd);
        if (n <= 0) continue;
        buf[n] = 0;
        char *nl = strchr(buf, '\n');
        if (nl) *nl = 0;
        char *p = buf;
        while (*p == ' ' || *p == '\t') p++;
        char *t1 = strsep(&p, " \t");
        char *t2 = strsep(&p, " \t");
        char *t3 = strsep(&p, " \t");
        if (!t1 || !t2 || !t3) continue;
        unsigned long seq = strtoul(t1, NULL, 10);
        if (seq == 0 || seq == last_seq) continue;
        last_seq = seq;
        while (*p == ' ' || *p == '\t') p++;
        char *arg = p;
        size_t al = strlen(arg);
        while (al > 0 && (arg[al-1] == ' ' || arg[al-1] == '\t' || arg[al-1] == '\r')) arg[--al] = 0;
        int dispatched = 0;
        for (int i = 0; i < g_nplugins; ++i) {
            const ae5i_sim_plugin_t *d = g_plugins[i].desc;
            if (d && strcmp(d->id, t2) == 0) {
                if (d->on_trigger) {
                    int rc = d->on_trigger(t3, arg);
                    core_log("trigger", "%s.%s arg='%s' rc=%d", t2, t3, arg, rc);
                    dispatched = 1;
                } else {
                    core_log("trigger", "%s has no on_trigger (trigger=%s)", t2, t3);
                    dispatched = 1;
                }
                break;
            }
        }
        if (!dispatched) core_log("trigger", "unknown plugin '%s' trigger='%s' arg='%s'", t2, t3, arg);
    }
    return NULL;
}

static void core_run_init(void) {
    const char *sd = getenv("AE5I_SIM_STATE_DIR");
    if (sd && *sd) snprintf(g_state_dir, sizeof g_state_dir, "%s", sd);
    snprintf(g_log_dir, sizeof g_log_dir, "%s/log", g_state_dir);
    const char *pd = getenv("AE5I_SIM_PLUGIN_DIR");
    if (pd && *pd) snprintf(g_plugin_dir, sizeof g_plugin_dir, "%s", pd);

    memset(&g_host, 0, sizeof g_host);
    g_host.abi_version = AE5I_SIM_PLUGIN_ABI_VERSION;
    g_host.mono_ms = core_mono_ms;
    g_host.log = host_log;
    g_host.getenv = host_getenv;
    g_host.state_dir = g_state_dir;
    g_host.log_dir = g_log_dir;
    g_host.plugin_dir = g_plugin_dir;
    g_host.signal_set = core_signal_set;
    g_host.signal_get = core_signal_get;
    g_host.signal_has = core_signal_has;
    g_host.signal_count = core_signal_count;
    g_host.signal_name = core_signal_name;
    g_host.signal_value = core_signal_value;
    g_host.config_get_double = core_config_get_double;

    scan_plugins();

    for (int i = 0; i < g_nplugins; ++i) {
        const ae5i_sim_plugin_t *d = g_plugins[i].desc;
        if (d->init && d->init(&g_host) != 0) {
            core_log("core", "plugin %s init failed; disabling", d->id);
            g_plugins[i].desc = NULL;
        }
    }
    /* 压缩被禁用的插件并启动服务插件 */
    int w = 0;
    for (int i = 0; i < g_nplugins; ++i) {
        if (!g_plugins[i].desc) continue;
        if (w != i) g_plugins[w] = g_plugins[i];
        w++;
    }
    g_nplugins = w;
    build_device_table();
    for (int i = 0; i < g_nplugins; ++i) {
        const ae5i_sim_plugin_t *d = g_plugins[i].desc;
        if (d->kind == AE5I_SIM_PLUGIN_SERVICE && d->start) {
            int rc = d->start();
            core_log("core", "service %s start rc=%d", d->id, rc);
            g_plugins[i].started = (rc == 0);
        }
        core_log("core", "loaded plugin id=%s version=%s kind=%d priority=%d",
                 d->id, d->version ? d->version : "?", (int)d->kind, d->priority);
    }
    core_log("core", "ready: %d plugins, %d device rules", g_nplugins, g_ndevices);
    g_initialized = 1;
    g_initializing = 0;
    pthread_t tt;
    if (pthread_create(&tt, NULL, trigger_dispatch_thread, NULL) == 0)
        pthread_detach(tt);
}

__attribute__((constructor)) static void ae5i_sim_core_init(void) {
    g_initializing = 1;
    core_run_init();
}

static int is_real_open_needed(void) {
    return !g_initialized || g_initializing;
}

static int tracked_fd_index(int fd) {
    for (int i = 0; i < g_nfds; ++i)
        if (g_fds[i].fd == fd) return i;
    return -1;
}

static int dispatch_open(const char *pathname, int flags, mode_t mode, int dirfd, int use_at) {
    if (is_real_open_needed() || !pathname) {
        resolve_real_symbols();
        if (use_at) return real_openat_fn(dirfd, pathname, flags, mode);
        if (flags & (O_CREAT | O_TMPFILE)) return real_open_fn(pathname, flags, mode);
        return real_open_fn(pathname, flags);
    }
    for (int i = 0; i < g_ndevices; ++i) {
        ae5i_device_ops_t *ops = (ae5i_device_ops_t *)g_devices[i].ops;
        if (!path_matches(ops->path, pathname)) continue;
        void *ctx = NULL;
        int rc = ops->open ? ops->open(&ctx, pathname, flags, mode) : 0;
        if (rc < 0) {
            errno = -rc;
            return -1;
        }
        resolve_real_symbols();
        int fd = real_open_fn("/dev/null", O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            if (ops->close) ops->close(ctx);
            return -1;
        }
        if (g_nfds < MAX_FDS) {
            g_fds[g_nfds].fd = fd;
            g_fds[g_nfds].ops = ops;
            g_fds[g_nfds].ctx = ctx;
            g_fds[g_nfds].plugin_id = g_devices[i].plugin_id;
            g_nfds++;
        }
        return fd;
    }
    resolve_real_symbols();
    if (use_at) return real_openat_fn(dirfd, pathname, flags, mode);
    if (flags & (O_CREAT | O_TMPFILE)) return real_open_fn(pathname, flags, mode);
    return real_open_fn(pathname, flags);
}

int open(const char *pathname, int flags, ...) {
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    resolve_real_symbols();
    if (is_real_open_needed() || !real_open_fn) {
        if (flags & (O_CREAT | O_TMPFILE)) return real_open_fn(pathname, flags, mode);
        return real_open_fn(pathname, flags);
    }
    return dispatch_open(pathname, flags, mode, AT_FDCWD, 0);
}

int open64(const char *pathname, int flags, ...) {
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    resolve_real_symbols();
    if (is_real_open_needed() || !real_open64_fn) return open(pathname, flags, mode);
    if (!g_initialized) return (flags & (O_CREAT | O_TMPFILE)) ? real_open64_fn(pathname, flags, mode) : real_open64_fn(pathname, flags);
    for (int i = 0; i < g_ndevices; ++i) {
        ae5i_device_ops_t *ops = (ae5i_device_ops_t *)g_devices[i].ops;
        if (!path_matches(ops->path, pathname)) continue;
        void *ctx = NULL;
        int rc = ops->open ? ops->open(&ctx, pathname, flags, mode) : 0;
        if (rc < 0) { errno = -rc; return -1; }
        int fd = real_open_fn("/dev/null", O_RDWR | O_CLOEXEC);
        if (fd < 0) { if (ops->close) ops->close(ctx); return -1; }
        if (g_nfds < MAX_FDS) {
            g_fds[g_nfds].fd = fd; g_fds[g_nfds].ops = ops; g_fds[g_nfds].ctx = ctx;
            g_fds[g_nfds].plugin_id = g_devices[i].plugin_id; g_nfds++;
        }
        return fd;
    }
    return (flags & (O_CREAT | O_TMPFILE)) ? real_open64_fn(pathname, flags, mode) : real_open64_fn(pathname, flags);
}

int openat(int dirfd, const char *pathname, int flags, ...) {
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    resolve_real_symbols();
    if (is_real_open_needed() || !real_openat_fn)
        return (flags & (O_CREAT | O_TMPFILE)) ? real_openat_fn(dirfd, pathname, flags, mode) : real_openat_fn(dirfd, pathname, flags);
    return dispatch_open(pathname, flags, mode, dirfd, 1);
}

int openat64(int dirfd, const char *pathname, int flags, ...) {
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    resolve_real_symbols();
    if (is_real_open_needed() || !real_openat64_fn)
        return (flags & (O_CREAT | O_TMPFILE)) ? real_openat64_fn(dirfd, pathname, flags, mode) : real_openat64_fn(dirfd, pathname, flags);
    return dispatch_open(pathname, flags, mode, dirfd, 1);
}

ssize_t read(int fd, void *buf, size_t count) {
    int idx = tracked_fd_index(fd);
    if (idx >= 0 && !is_real_open_needed()) {
        const ae5i_device_ops_t *ops = g_fds[idx].ops;
        if (ops && ops->read) return ops->read(g_fds[idx].ctx, buf, count);
    }
    resolve_real_symbols();
    return real_read_fn(fd, buf, count);
}

ssize_t write(int fd, const void *buf, size_t count) {
    int idx = tracked_fd_index(fd);
    if (idx >= 0 && !is_real_open_needed()) {
        const ae5i_device_ops_t *ops = g_fds[idx].ops;
        if (ops && ops->write) return ops->write(g_fds[idx].ctx, buf, count);
    }
    resolve_real_symbols();
    return real_write_fn(fd, buf, count);
}

int ioctl(int fd, unsigned long request, ...) {
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    int idx = tracked_fd_index(fd);
    if (idx >= 0 && !is_real_open_needed()) {
        const ae5i_device_ops_t *ops = g_fds[idx].ops;
        if (ops && ops->ioctl) return ops->ioctl(g_fds[idx].ctx, request, arg);
        errno = ENOTTY;
        return -1;
    }
    resolve_real_symbols();
    return real_ioctl_fn(fd, request, arg);
}

/* Official AE5i CFCP stack receives frames via AF_NETLINK protocol 22.
 * The stock QEMU kernel has no such kernel driver, so map that socket to the
 * CFCP plugin RX channel. */
int socket(int domain, int type, int protocol) {
    resolve_real_symbols();
    if (domain == AF_NETLINK && protocol == 22 && !is_real_open_needed() && g_initialized) {
        char vp[32];
        snprintf(vp, sizeof vp, "@netlink:%d", protocol);
        int fd = dispatch_open(vp, SOCK_DGRAM, 0, AT_FDCWD, 0);
        if (fd >= 0) core_log("netlink", "socket(AF_NETLINK,type=%d,proto=%d) -> virtual fd=%d", type, protocol, fd);
        return fd;
    }
    if (!real_socket_fn) errno = ENOSYS;
    return real_socket_fn ? real_socket_fn(domain, type, protocol) : -1;
}

int bind(int fd, const struct sockaddr *addr, socklen_t len) {
    if (tracked_fd_index(fd) >= 0 && !is_real_open_needed()) return 0;
    resolve_real_symbols();
    return real_bind_fn ? real_bind_fn(fd, addr, len) : -1;
}

int setsockopt(int fd, int level, int optname, const void *optval, socklen_t optlen) {
    if (tracked_fd_index(fd) >= 0 && !is_real_open_needed()) return 0;
    resolve_real_symbols();
    return real_setsockopt_fn ? real_setsockopt_fn(fd, level, optname, optval, optlen) : 0;
}

ssize_t recv(int fd, void *buf, size_t len, int flags) {
    (void)flags;
    int idx = tracked_fd_index(fd);
    if (idx >= 0 && !is_real_open_needed()) {
        const ae5i_device_ops_t *ops = g_fds[idx].ops;
        if (ops && ops->read) return ops->read(g_fds[idx].ctx, buf, len);
    }
    resolve_real_symbols();
    return real_read_fn ? real_read_fn(fd, buf, len) : -1;
}

ssize_t recvfrom(int fd, void *buf, size_t len, int flags, struct sockaddr *src, socklen_t *slen) {
    (void)flags; (void)src; (void)slen;
    return recv(fd, buf, len, 0);
}

int close(int fd) {
    int idx = tracked_fd_index(fd);
    if (idx >= 0 && !is_real_open_needed()) {
        const ae5i_device_ops_t *ops = g_fds[idx].ops;
        void *ctx = g_fds[idx].ctx;
        g_fds[idx] = g_fds[--g_nfds];
        if (ops && ops->close) ops->close(ctx);
    }
    resolve_real_symbols();
    return real_close_fn(fd);
}
