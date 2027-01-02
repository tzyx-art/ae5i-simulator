/*
 * ota_hook.c — 非 Launcher 进程（zlink-flash-trigger、cfmoto_P2p_server、setprop 等）的
 * 轻量级 LD_PRELOAD 挂钩，用于完全仿真模式捕捉真实 OTA 刷写触发。
 *
 * 行为：
 *  1) 拦截 open/open64/openat 打开 "/dev/cfmoto_cfcp"，返回 /dev/null fd 并记录。
 *  2) 拦截 ioctl(fd, 0x4544, frame)：校验帧头 FE 5A AA A5、帧尾 A5 55 5A 与
 *     校验和 ~sum(frame[4..15])，校验通过后原子写入 /tmp/sp/ota.trigger 通知 Host 虚拟 Bootloader。
 *     只有真正通过校验的 ioctl(0x4544) 才会触发——不再监听
 *     __system_property_set("persist.sys.upgrade","yes") 提前触发：否则
 *     setprop 子进程一执行就把虚拟 Bootloader 切包重启，zlink-flash-trigger /
 *     cfmoto_P2p_server 的 sleep(3) + fc 帧头 / 校验和 / open 失败全部被掩盖。
 *     （Launcher 内走 CFCP 插件的 0x4544 触发不受影响；非 Launcher 路径靠本钩子。）
 *
 * 禁止使用 fstat，保持 ARMv7 glibc <= 2.30 兼容。
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>

#define CFCP_DEV "/dev/cfmoto_cfcp"
#define IOCTL_CFCP_UPGRADE 0x4544UL
#define OTA_TRIGGER_PATH "/tmp/sp/ota.trigger"
#define OTA_TRIGGER_TMP  "/tmp/sp/ota.trigger.tmp"
#define PACK_PATH        "/media/flash/userdata/GEMINI_PACK.BIN"

/* 可能同时存在多个 /dev/cfmoto_cfcp fd（例如嵌套 open 或忘了 close）；用固定表跟踪，
 * 避免单全局 fd 被后一次 open 覆盖导致前一个 fd 的 ioctl 被转发给真实内核而失败。 */
#define MAX_CFCP_FDS 8
static int g_cfcp_fds[MAX_CFCP_FDS] = { -1, -1, -1, -1, -1, -1, -1, -1 };
static int g_cfcp_fd_rr = 0;

static int is_cfcp_fd(int fd) {
    for (int i = 0; i < MAX_CFCP_FDS; ++i) {
        if (g_cfcp_fds[i] == fd) return 1;
    }
    return 0;
}

static void remember_cfcp_fd(int fd) {
    if (fd < 0) return;
    for (int i = 0; i < MAX_CFCP_FDS; ++i) {
        if (g_cfcp_fds[i] == fd) return;
    }
    for (int i = 0; i < MAX_CFCP_FDS; ++i) {
        if (g_cfcp_fds[i] < 0) { g_cfcp_fds[i] = fd; return; }
    }
    g_cfcp_fds[g_cfcp_fd_rr++ % MAX_CFCP_FDS] = fd;
}

static void forget_cfcp_fd(int fd) {
    for (int i = 0; i < MAX_CFCP_FDS; ++i) {
        if (g_cfcp_fds[i] == fd) g_cfcp_fds[i] = -1;
    }
}

static void hook_log(const char *msg) {
    long cfd = syscall(SYS_openat, AT_FDCWD, "/dev/console", O_WRONLY | O_NOCTTY, 0);
    if (cfd >= 0) {
        syscall(SYS_write, (int)cfd, msg, strlen(msg));
        syscall(SYS_close, (int)cfd);
    }
}

static void write_ota_trigger(const char *name) {
    long fd = syscall(SYS_openat, AT_FDCWD, OTA_TRIGGER_TMP, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    char buf[128];
    int n = snprintf(buf, sizeof(buf), "%s\n", name);
    if (n > 0) (void)syscall(SYS_write, (int)fd, buf, (size_t)n);
    (void)syscall(SYS_close, (int)fd);
    (void)rename(OTA_TRIGGER_TMP, OTA_TRIGGER_PATH);
}

static uint8_t cfcp_checksum(const uint8_t *buf, size_t len) {
    uint8_t sum = 0;
    for (size_t i = 0; i < len; ++i) sum = (uint8_t)(sum + buf[i]);
    return (uint8_t)(~sum);
}

/* 用户指针可读性检查（pipe 写入，不直接解引用）：对应原厂 copy_from_user 失败返回 -EFAULT。
 * 0x208/0x44 等小长度远小于管道 4096 字节容量，不会阻塞；读端开着写失败不会触发 SIGPIPE。 */
static int user_readable(const void *arg, size_t n) {
    if (!arg || n == 0) return 0;
    int p[2];
    if (pipe(p) != 0) return 0;
    ssize_t w = write(p[1], arg, n);
    close(p[0]);
    close(p[1]);
    return w == (ssize_t)n;
}

static int is_cfcp_path(const char *path) {
    return path && strcmp(path, CFCP_DEV) == 0;
}

static int open_virtual_cfcp(void) {
    static int (*real_openat)(int, const char *, int, ...) = NULL;
    if (!real_openat) real_openat = dlsym(RTLD_NEXT, "openat");
    int fd = real_openat ? real_openat(AT_FDCWD, "/dev/null", O_RDWR | O_CLOEXEC, 0)
                         : (int)syscall(SYS_openat, AT_FDCWD, "/dev/null", O_RDWR | O_CLOEXEC, 0);
    if (fd >= 0) remember_cfcp_fd(fd);
    return fd;
}

int open(const char *pathname, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (is_cfcp_path(pathname)) return open_virtual_cfcp();
    static int (*real_open)(const char *, int, ...) = NULL;
    if (!real_open) real_open = dlsym(RTLD_NEXT, "open");
    if (!real_open) { errno = ENOSYS; return -1; }
    return (flags & O_CREAT) ? real_open(pathname, flags, mode) : real_open(pathname, flags);
}

int open64(const char *pathname, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (is_cfcp_path(pathname)) return open_virtual_cfcp();
    static int (*real_open64)(const char *, int, ...) = NULL;
    if (!real_open64) real_open64 = dlsym(RTLD_NEXT, "open64");
    if (!real_open64) { errno = ENOSYS; return -1; }
    return (flags & O_CREAT) ? real_open64(pathname, flags, mode) : real_open64(pathname, flags);
}

int openat(int dirfd, const char *pathname, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (is_cfcp_path(pathname)) return open_virtual_cfcp();
    static int (*real_openat)(int, const char *, int, ...) = NULL;
    if (!real_openat) real_openat = dlsym(RTLD_NEXT, "openat");
    if (!real_openat) { errno = ENOSYS; return -1; }
    return (flags & O_CREAT) ? real_openat(dirfd, pathname, flags, mode) : real_openat(dirfd, pathname, flags);
}

int close(int fd) {
    if (fd >= 0) forget_cfcp_fd(fd);
    static int (*real_close)(int) = NULL;
    if (!real_close) real_close = dlsym(RTLD_NEXT, "close");
    return real_close ? real_close(fd) : (int)syscall(SYS_close, fd);
}

int ioctl(int fd, unsigned long request, ...) {
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);

    if (fd >= 0 && is_cfcp_fd(fd)) {
        if (request == IOCTL_CFCP_UPGRADE) {
            const uint8_t *fp = (const uint8_t *)arg;
            /* 原厂驱动先 copy_from_user：NULL/野指针/不可读 → -EFAULT（不能直接解引用） */
            if (!user_readable(fp, 20)) {
                hook_log("[ota-hook] ioctl(0x4544) unreadable arg -> EFAULT\n");
                errno = EFAULT;
                return -1;
            }
            if (fp[0] != 0xfe || fp[1] != 0x5a || fp[2] != 0xaa || fp[3] != 0xa5 ||
                fp[17] != 0xa5 || fp[18] != 0x55 || fp[19] != 0x5a) {
                hook_log("[ota-hook] ioctl(0x4544) bad frame markers\n");
                errno = EINVAL;
                return -1;
            }
            uint8_t want = cfcp_checksum(fp + 4, 12);
            if (fp[16] != want) {
                hook_log("[ota-hook] ioctl(0x4544) bad checksum\n");
                errno = EINVAL;
                return -1;
            }
            hook_log("[ota-hook] ioctl(0x4544) valid -> writing /tmp/sp/ota.trigger\n");
            write_ota_trigger("GEMINI_PACK.BIN");
            return 0;
        }
        return 0;
    }

    static int (*real_ioctl)(int, unsigned long, void *) = NULL;
    if (!real_ioctl) real_ioctl = dlsym(RTLD_NEXT, "ioctl");
    if (!real_ioctl) { errno = ENOSYS; return -1; }
    return real_ioctl(fd, request, arg);
}
