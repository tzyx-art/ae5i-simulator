#define _GNU_SOURCE
#include "prop_service.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

static void plog(const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof(buf) - 1) n = (int)sizeof(buf) - 1;
    if (write(2, "[qinit] prop: ", 14) < 0) {}
    if (write(2, buf, (size_t)n) < 0) {}
    if (n == 0 || buf[n - 1] != '\n') {
        if (write(2, "\n", 1) < 0) {}
    }
}

/* 递归创建文件所在目录（mkdir -p 的父目录部分）。 */
static void mkdir_parents_of(const char *path) {
    char tmp[384];
    snprintf(tmp, sizeof tmp, "%s", path);
    char *slash = strrchr(tmp, '/');
    if (!slash || slash == tmp) return;
    *slash = '\0';
    for (char *p = tmp + 1; *p; ++p) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

/* Android 属性名：长度 1..63，字符集 [A-Za-z0-9_.-@]，不能以 '.' 开头/结尾，不能有连续 '.'。 */
static int valid_name(const char *name) {
    if (!name) return 0;
    size_t n = strlen(name);
    if (n == 0 || n >= PROP_NAME_MAX) return 0;
    if (name[0] == '.' || name[n - 1] == '.') return 0;
    int prev_dot = 0;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = (unsigned char)name[i];
        if (isalnum(c) || c == '_' || c == '-' || c == '@') {
            prev_dot = 0;
        } else if (c == '.') {
            if (prev_dot) return 0;
            prev_dot = 1;
        } else {
            return 0;
        }
    }
    return 1;
}

static int valid_value(const char *value) {
    if (!value) return 0;
    size_t n = strlen(value);
    if (n >= PROP_VALUE_MAX) return 0;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = (unsigned char)value[i];
        if (c < 0x20 || c == 0x7f) return 0; /* 控制字符会破坏属性文件与终端日志 */
    }
    return 1;
}

static int reject(prop_service_t *ps, const char *name, const char *why) {
    ps->rejects++;
    snprintf(ps->last_reject, sizeof ps->last_reject, "%s (%s)", name ? name : "?", why);
    plog("reject setprop %s: %s", name ? name : "?", why);
    return -1;
}

typedef struct {
    FILE *f;
    int wrote;
} persist_ctx_t;

static int persist_cb(const char *name, const char *value, void *ud) {
    persist_ctx_t *ctx = (persist_ctx_t *)ud;
    if (strncmp(name, "persist.", 8) != 0) return 0;
    if (fprintf(ctx->f, "%s=%s\n", name, value) > 0) ctx->wrote++;
    return 0;
}

/* 把当前所有 persist.* 原子写回磁盘（tmp + fsync + rename）。 */
static void persist_save(prop_service_t *ps) {
    if (!ps->persist_path[0]) return;
    mkdir_parents_of(ps->persist_path);
    char tmp[300];
    snprintf(tmp, sizeof tmp, "%s.tmp", ps->persist_path);
    FILE *f = fopen(tmp, "we");
    if (!f) {
        plog("persist save: open %s failed: %s", tmp, strerror(errno));
        return;
    }
    persist_ctx_t ctx = { f, 0 };
    prop_area_foreach(&ps->area, persist_cb, &ctx);
    fflush(f);
    (void)fsync(fileno(f));
    fclose(f);
    if (rename(tmp, ps->persist_path) != 0) {
        plog("persist save: rename %s failed: %s", ps->persist_path, strerror(errno));
        unlink(tmp);
    }
}

int prop_service_init(prop_service_t *ps, const char *area_path, const char *socket_path,
                      uint32_t area_size, prop_ctl_fn ctl, prop_changed_fn changed, void *ud) {
    if (!ps || !area_path || !socket_path) return -1;
    memset(ps, 0, sizeof *ps);
    ps->listen_fd = -1;
    ps->ctl = ctl;
    ps->changed = changed;
    ps->ud = ud;
    snprintf(ps->area_path, sizeof ps->area_path, "%s", area_path);
    snprintf(ps->socket_path, sizeof ps->socket_path, "%s", socket_path);
    snprintf(ps->persist_path, sizeof ps->persist_path, "%s", PROP_PERSIST_PATH);

    char err[192];
    if (prop_area_create(&ps->area, area_path, area_size, err, sizeof err) != 0) {
        plog("property area create failed: %s", err);
        return -1;
    }

    mkdir_parents_of(socket_path);
    unlink(socket_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        plog("property socket failed: %s", strerror(errno));
        prop_area_close(&ps->area);
        return -1;
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s", socket_path);
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        plog("property bind %s failed: %s", socket_path, strerror(errno));
        close(fd);
        prop_area_close(&ps->area);
        return -1;
    }
    (void)chmod(socket_path, 0666);
    if (listen(fd, 16) != 0) {
        plog("property listen failed: %s", strerror(errno));
        close(fd);
        prop_area_close(&ps->area);
        return -1;
    }
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    /* SOCK_CLOEXEC 已保证 fork/exec 的子进程不继承监听 fd */
    ps->listen_fd = fd;
    ps->ready = 1;
    plog("property service ready: area=%s (%u bytes) socket=%s", area_path, area_size, socket_path);
    return 0;
}

int prop_service_set(prop_service_t *ps, const char *name, const char *value, int notify) {
    if (!ps || !ps->ready) return -1;
    if (!name || !value) return reject(ps, name, "null");
    if (!valid_name(name)) return reject(ps, name, "invalid name");
    if (!valid_value(value)) return reject(ps, name, "invalid value");

    /* ctl.start / ctl.stop / ctl.restart：控制指令，不落属性 */
    if (strncmp(name, "ctl.", 4) == 0) {
        if (strcmp(name, "ctl.start") == 0 || strcmp(name, "ctl.stop") == 0 ||
            strcmp(name, "ctl.restart") == 0) {
            if (value[0] == '\0') return reject(ps, name, "empty service name");
            ps->ctls++;
            int r = ps->ctl ? ps->ctl(ps->ud, name + 4, value) : -1;
            if (r != 0) {
                snprintf(ps->last_reject, sizeof ps->last_reject, "ctl.%s %s failed", name + 4, value);
                plog("ctl.%s %s -> failed", name + 4, value);
                return -1;
            }
            return 0;
        }
        return reject(ps, name, "unknown ctl command");
    }

    char old[PROP_VALUE_MAX];
    int exists = (prop_area_get(&ps->area, name, old, sizeof old) == 0);

    /* ro.*：首次写入后不可改（同值幂等） */
    if (strncmp(name, "ro.", 3) == 0 && exists && old[0] != '\0') {
        if (strcmp(old, value) == 0) return 0;
        ps->rejects++;
        snprintf(ps->last_reject, sizeof ps->last_reject, "%s (ro property already set)", name);
        plog("reject setprop %s: ro property already set (old='%s' new='%s')", name, old, value);
        return -3;
    }

    if (exists && strcmp(old, value) == 0) return 0; /* 未变化：不写、不触发动作 */

    int r = prop_area_set(&ps->area, name, value);
    if (r != 0) {
        ps->rejects++;
        snprintf(ps->last_reject, sizeof ps->last_reject, "%s (property area full/invalid)", name);
        plog("setprop %s failed: %s", name, r == -2 ? "area full" : "invalid");
        return r;
    }
    ps->sets++;

    if (strncmp(name, "persist.", 8) == 0) persist_save(ps);

    if (notify && ps->changed) ps->changed(ps->ud, name, value);
    return 0;
}

int prop_service_get(prop_service_t *ps, const char *name, char *out, size_t cap) {
    if (!ps || !ps->ready || !name || !out || cap == 0) return -1;
    return prop_area_get(&ps->area, name, out, cap);
}

int prop_service_load_file(prop_service_t *ps, const char *path) {
    if (!ps || !ps->ready || !path) return -1;
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    char line[512];
    int count = 0;
    while (fgets(line, sizeof line, f)) {
        size_t len = strlen(line);
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r' || line[len - 1] == ' ' || line[len - 1] == '\t'))
            line[--len] = '\0';
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '\0' || *p == '#') continue;
        char *eq = strchr(p, '=');
        char *val = NULL;
        if (eq) {
            *eq = '\0';
            val = eq + 1;
        } else {
            char *sp = strpbrk(p, " \t");
            if (!sp) continue;
            *sp = '\0';
            val = sp + 1;
        }
        while (*val == ' ' || *val == '\t') val++;
        char *kend = p + strlen(p);
        while (kend > p && (kend[-1] == ' ' || kend[-1] == '\t')) *--kend = '\0';
        if (!*p) continue;
        if (prop_service_set(ps, p, val, 0) == 0) count++;
    }
    fclose(f);
    return count;
}

int prop_service_load_persist(prop_service_t *ps) {
    if (!ps || !ps->ready) return -1;
    FILE *f = fopen(ps->persist_path, "r");
    if (!f) return 0; /* 首次启动没有持久文件属正常 */
    char line[512];
    int count = 0;
    while (fgets(line, sizeof line, f)) {
        size_t len = strlen(line);
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = '\0';
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        if (strncmp(line, "persist.", 8) != 0) continue;
        if (prop_service_set(ps, line, eq + 1, 0) == 0) count++;
    }
    fclose(f);
    return count;
}

static int accept_cloexec(int lfd) {
#ifdef __linux__
    return accept4(lfd, NULL, NULL, SOCK_CLOEXEC);
#else
    int c = accept(lfd, NULL, NULL);
    if (c >= 0) fcntl(c, F_SETFD, FD_CLOEXEC);
    return c;
#endif
}

static void handle_client(prop_service_t *ps, int fd) {
    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 500000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);

    struct prop_msg msg;
    memset(&msg, 0, sizeof msg);
    size_t got = 0;
    char *dst = (char *)&msg;
    while (got < sizeof msg) {
        ssize_t n = read(fd, dst + got, sizeof msg - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    if (got == sizeof msg && msg.cmd == PROP_MSG_SETPROP) {
        msg.name[PROP_NAME_MAX - 1] = '\0';
        msg.value[PROP_VALUE_MAX - 1] = '\0';
        ps->sock_msgs++;
        int r = prop_service_set(ps, msg.name, msg.value, 1);
        if (r != 0 && r != -3 && r != -1) {
            /* 具体原因已在 set 内记录，这里只补 socket 维度 */
        }
    } else if (got > 0) {
        plog("bad prop_msg len=%zu cmd=%u", got, got >= 4 ? msg.cmd : 0);
    }
    /* 固件 __system_property_set 在 send 成功后 poll(250ms) 等待回包即认为成功；回 "ok" 让 poll 立刻返回 */
    const char ok[2] = { 'o', 'k' };
    if (write(fd, ok, 2) < 0) {}
    close(fd);
}

int prop_service_poll(prop_service_t *ps) {
    if (!ps || !ps->ready || ps->listen_fd < 0) return 0;
    int handled = 0;
    for (int i = 0; i < 32; ++i) {
        int cfd = accept_cloexec(ps->listen_fd);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        handle_client(ps, cfd);
        handled++;
    }
    return handled;
}

int prop_service_fd(const prop_service_t *ps) { return ps ? ps->listen_fd : -1; }

int prop_service_foreach(prop_service_t *ps, int (*cb)(const char *name, const char *value, void *ud), void *ud) {
    if (!ps || !ps->ready) return -1;
    return prop_area_foreach(&ps->area, cb, ud);
}

void prop_service_close(prop_service_t *ps) {
    if (!ps) return;
    if (ps->listen_fd >= 0) close(ps->listen_fd);
    if (ps->socket_path[0]) unlink(ps->socket_path);
    prop_area_close(&ps->area);
    memset(ps, 0, sizeof *ps);
    ps->listen_fd = -1;
}
