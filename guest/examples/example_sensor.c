/* example_sensor.c — 设备插件模板
 *
 * 演示如何把一个新的虚拟设备接入 AE5i Simulator：
 *   - 设备路径：/dev/ae5i_example_sensor
 *   - write：写入十进制整数，更新“传感器”读数（模拟 MCU 收到设定值）
 *   - read：读出当前读数（ASCII + 换行）
 *   - ioctl(0x100)：返回当前读数到 *(int*)arg
 *
 * 复制本文件到 guest/plugins/<name>/<name>.c，更改 id / path / 协议，
 * 放进 guest/Makefile 的 guest 目标；运行时核心会自动扫描并加载。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ae5i_sim_plugin.h"

typedef struct {
    int value;
    int cursor;
    char line[32];
} example_ctx_t;

static int ex_open(void **ctx_out, const char *path, int flags, mode_t mode) {
    (void)path; (void)flags; (void)mode;
    example_ctx_t *ctx = (example_ctx_t *)calloc(1, sizeof *ctx);
    if (!ctx) return -ENOMEM;
    ctx->value = 42;
    snprintf(ctx->line, sizeof ctx->line, "%d\n", ctx->value);
    *ctx_out = ctx;
    return 0;
}

static ssize_t ex_read(void *vctx, void *buf, size_t count) {
    example_ctx_t *ctx = (example_ctx_t *)vctx;
    size_t len = strlen(ctx->line);
    if (ctx->cursor >= (int)len) { ctx->cursor = 0; errno = EAGAIN; return -1; }
    size_t n = count < (size_t)(len - (size_t)ctx->cursor) ? count : (size_t)(len - (size_t)ctx->cursor);
    memcpy(buf, ctx->line + ctx->cursor, n);
    ctx->cursor += (int)n;
    return (ssize_t)n;
}

static ssize_t ex_write(void *vctx, const void *buf, size_t count) {
    example_ctx_t *ctx = (example_ctx_t *)vctx;
    char tmp[32];
    size_t n = count < sizeof tmp - 1 ? count : sizeof tmp - 1;
    memcpy(tmp, buf, n);
    tmp[n] = 0;
    ctx->value = atoi(tmp);
    snprintf(ctx->line, sizeof ctx->line, "%d\n", ctx->value);
    ctx->cursor = 0;
    return (ssize_t)count;
}

static int ex_ioctl(void *vctx, unsigned long request, void *arg) {
    example_ctx_t *ctx = (example_ctx_t *)vctx;
    if (request == 0x100 && arg) {
        *(int *)arg = ctx->value;
        return 0;
    }
    errno = ENOTTY;
    return -1;
}

static int ex_close(void *vctx) {
    free(vctx);
    return 0;
}

static const ae5i_device_ops_t g_example_devices[] = {
    {
        .path = "/dev/ae5i_example_sensor",
        .priority = 10,
        .open = ex_open,
        .read = ex_read,
        .write = ex_write,
        .ioctl = ex_ioctl,
        .close = ex_close,
    },
};

static const ae5i_sim_plugin_v1_t g_example_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "example-sensor",
    .version = "1.0.0",
    .description = "Template device plugin: /dev/ae5i_example_sensor",
    .kind = AE5I_SIM_PLUGIN_DEVICE,
    .priority = 10,
    .init = NULL,
    .devices = g_example_devices,
    .device_count = 1,
    .start = NULL,
    .shutdown = NULL,
};

AE5I_SIM_PLUGIN_DEFINE(g_example_plugin)
