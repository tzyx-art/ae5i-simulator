#ifndef AE5I_PROP_SERVICE_H
#define AE5I_PROP_SERVICE_H

/*
 * 原厂 init 的“属性服务”职责（/dev/socket/property_service）：
 *  - 建立 /dev/__properties__（格式见 prop_area.h，与固件 libcutils.so 完全一致）
 *  - 监听 /dev/socket/property_service，按固件 __system_property_set 的协议收 prop_msg(196 字节)
 *  - 维护属性语义：命名校验、ro.* 首次写入后不可改、persist.* 落盘、ctl.start/stop/restart 转控制回调
 *  - 每次生效的属性变化回调 on_changed，由 qinit 驱动 init.rc 的 on property: 动作
 *
 * 固件二进制里的 property_get/property_set 来自 spsdk 的 libcutils.so，它们直接 mmap
 * /dev/__properties__ 并连接本 socket，因此不再需要 LD_PRELOAD 的 fakeprop.so。
 */

#include "prop_area.h"
#include <poll.h>
#include <stddef.h>

#define PROP_SOCKET_PATH   "/dev/socket/property_service"
#define PROP_PERSIST_PATH  "/media/flash/userdata/property/persist.properties"

typedef int (*prop_ctl_fn)(void *ud, const char *action, const char *service);
typedef void (*prop_changed_fn)(void *ud, const char *name, const char *value);

/* 属性 socket 客户端槽：accept 后非阻塞读 196B prop_msg；半包/沉默客户端最多占一个槽
 * PROP_CLIENT_TIMEOUT_MS 毫秒就被丢弃，不会阻塞 init 主循环（原实现同步 read + 500ms 超时，
 * 慢速滴流可把主循环拖住几十秒）。
 * 槽位够启动阶段多进程同时 setprop；槽满时新连接留在 listen backlog（不 accept、不丢）。 */
#define PROP_MAX_CLIENTS       16
#define PROP_CLIENT_TIMEOUT_MS 500
typedef struct {
    int fd;                                /* -1 = 空闲槽 */
    unsigned char buf[sizeof(struct prop_msg)];
    size_t got;
    long long deadline_ms;                 /* 绝对截止时间（CLOCK_MONOTONIC 毫秒） */
} prop_client_t;

typedef struct prop_service {
    prop_area_t area;
    int listen_fd;
    prop_client_t clients[PROP_MAX_CLIENTS];
    char area_path[128];
    char socket_path[128];
    char persist_path[256];
    prop_ctl_fn ctl;
    prop_changed_fn changed;
    void *ud;
    int ready;
    unsigned long sets;         /* 成功写入次数 */
    unsigned long rejects;      /* 被策略/校验拒绝次数 */
    unsigned long ctls;         /* ctl.* 指令次数 */
    unsigned long sock_msgs;    /* 从 socket 收到的合法 prop_msg 数 */
    char last_reject[192];
} prop_service_t;

/* 初始化属性区与监听 socket；ctl/changed 均可为 NULL。成功返回 0。 */
int prop_service_init(prop_service_t *ps, const char *area_path, const char *socket_path,
                      uint32_t area_size, prop_ctl_fn ctl, prop_changed_fn changed, void *ud);
/* 加载 key=value 属性文件（/default.prop 等），不触发动作回调。返回加载条数。 */
int prop_service_load_file(prop_service_t *ps, const char *path);
/* 从持久化文件恢复 persist.*，不触发动作回调。返回恢复条数。 */
int prop_service_load_persist(prop_service_t *ps);
/* 设置属性（init.rc 的 setprop、ctor 以及 socket 请求都走这里）。
 * 返回 0 成功（或同值幂等），-1 非法/被拒，-2 属性区空间不足，-3 ro 只读。 */
int prop_service_set(prop_service_t *ps, const char *name, const char *value, int notify);
int prop_service_get(prop_service_t *ps, const char *name, char *out, size_t cap);
/* 非阻塞处理已接入的客户端与排队的 socket 请求（每轮最多 accept 32 个），返回完成的请求条数。
 * 只读当前可读数据，绝不阻塞等待客户端补齐 196 字节。 */
int prop_service_poll(prop_service_t *ps);
int prop_service_fd(const prop_service_t *ps);
/* 填充 pollfd：活跃客户端 fd 全部纳入（拆包/调度延迟时数据一到就能处理，不受主循环 100ms 节拍影响）；
 * listen fd 仅在存在空闲槽时纳入（槽满时让连接留在 backlog，避免 poll 空转）。
 * timeout_ms 输出建议 poll 超时：<=100ms，且不超过最近一个客户端的截止时间。返回填入的 fd 数。 */
int prop_service_pollfds(prop_service_t *ps, struct pollfd *fds, int max, int *timeout_ms);
int prop_service_foreach(prop_service_t *ps, int (*cb)(const char *name, const char *value, void *ud), void *ud);
void prop_service_close(prop_service_t *ps);

#endif
