/* ae5i_sim_plugin.h — AE5i 高保真模拟器 guest 侧插件 ABI（v1）
 *
 * 设计目标：
 *  - 驱动模拟与核心解耦：每个驱动一个独立 .so，可增删、排序、替换。
 *  - 不修改/不重编原厂固件；通过 LD_PRELOAD 核心库拦截 libc 文件与设备调用。
 *  - 设备插件（DEVICE）声明自己匹配的设备路径并实现 open/read/write/ioctl/close。
 *  - 服务插件（SERVICE）实现 start()，用于按键注入、传感器推送等常驻线程。
 *
 * 兼容性：ABI 结构只允许在尾部追加字段；不兼容修改必须升 ABI 版本号。
 */
#ifndef AE5I_SIM_PLUGIN_H
#define AE5I_SIM_PLUGIN_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AE5I_SIM_PLUGIN_ABI_VERSION 1u

typedef enum {
    AE5I_SIM_PLUGIN_DEVICE = 1,  /* 虚拟设备：按 path 匹配 open/read/write/ioctl/close */
    AE5I_SIM_PLUGIN_SERVICE = 2  /* 后台服务：init + start，无设备路径 */
} ae5i_sim_plugin_kind_t;

typedef struct ae5i_sim_host {
    uint32_t abi_version;
    uint64_t (*mono_ms)(void);
    /* 统一日志：写入 {state_dir}/log/ae5i-sim.log 与 /dev/console */
    void (*log)(const char *tag, const char *fmt, ...);
    const char *(*getenv)(const char *name);
    const char *state_dir; /* 默认 /tmp/sp */
    const char *log_dir;   /* 默认 /tmp/sp/log */
    const char *plugin_dir;
} ae5i_sim_host_t;

typedef struct ae5i_device_ops {
    /* 精确路径（如 /dev/foo）或以星号结尾的前缀匹配（如 /dev/input/ 前缀） */
    const char *path;
    /* 优先级高的先匹配；同一路径只交给第一个匹配的插件 */
    int priority;

    /* 返回 0 成功，负 errno 表示打开失败并直接返回给调用方。 */
    int (*open)(void **ctx, const char *path, int flags, mode_t mode);
    ssize_t (*read)(void *ctx, void *buf, size_t count);
    ssize_t (*write)(void *ctx, const void *buf, size_t count);
    int (*ioctl)(void *ctx, unsigned long request, void *arg);
    int (*close)(void *ctx);
} ae5i_device_ops_t;

typedef struct ae5i_sim_plugin_v1 {
    uint32_t abi_version;
    const char *id;          /* 唯一短名，例如 "cfcp"、"keyinject" */
    const char *version;     /* 语义版本 */
    const char *description;
    ae5i_sim_plugin_kind_t kind;
    int priority;

    int (*init)(const ae5i_sim_host_t *host);
    const ae5i_device_ops_t *devices;
    size_t device_count;
    int (*start)(void);      /* SERVICE 插件线程/定时器入口；可为 NULL */
    void (*shutdown)(void);
} ae5i_sim_plugin_v1_t;

#define AE5I_SIM_PLUGIN_EXPORT __attribute__((visibility("default")))
#define AE5I_SIM_PLUGIN_ENTRY_SYMBOL "ae5i_sim_plugin_v1"
#define AE5I_SIM_PLUGIN_DEFINE(plugin) \
    AE5I_SIM_PLUGIN_EXPORT const ae5i_sim_plugin_v1_t *ae5i_sim_plugin_v1(void) { return &(plugin); }

#ifdef __cplusplus
}
#endif
#endif /* AE5I_SIM_PLUGIN_H */
