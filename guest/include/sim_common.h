/* sim_common.h — guest 插件通用小工具：读 controls 状态文件、毫秒时间、日志辅助。 */
#ifndef AE5I_SIM_COMMON_H
#define AE5I_SIM_COMMON_H
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

static inline uint64_t sim_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static inline long sim_file_read(const char *path, char *buf, size_t cap) {
    long fd = syscall(SYS_openat, AT_FDCWD, path, O_RDONLY, 0);
    if (fd < 0) return -1;
    long n = syscall(SYS_read, (int)fd, buf, (size_t)(cap - 1));
    syscall(SYS_close, (int)fd);
    if (n < 0) return -1;
    buf[n] = 0;
    return n;
}

static inline int sim_kv_get_int_path(const char *path, const char *key, int fallback) {
    char buf[2048];
    if (sim_file_read(path, buf, sizeof buf) <= 0) return fallback;
    char *save = NULL;
    for (char *tok = strtok_r(buf, " \t\r\n", &save); tok; tok = strtok_r(NULL, " \t\r\n", &save)) {
        char *eq = strchr(tok, '=');
        if (!eq) continue;
        *eq = 0;
        if (strcmp(tok, key) == 0) return atoi(eq + 1);
    }
    return fallback;
}

/* 读取 {state_dir}/controls 的 key=value（由 Host 通过串口控制通道写入）。 */
static inline int sim_control_int(const ae5i_sim_host_t *host, const char *key, int fallback) {
    char path[320];
    snprintf(path, sizeof path, "%s/controls", host && host->state_dir ? host->state_dir : "/tmp/sp");
    return sim_kv_get_int_path(path, key, fallback);
}

static inline void sim_log(const ae5i_sim_host_t *host, const char *tag, const char *fmt, ...) {
    if (!host || !host->log) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    host->log(tag, "%s", buf);
}

static inline double sim_cfg(const ae5i_sim_host_t *host, const char *plugin, const char *key, double fb) {
    if (host && host->config_get_double) return host->config_get_double(plugin, key, fb);
    return fb;
}

#endif
