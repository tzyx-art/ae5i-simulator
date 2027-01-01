#ifndef AE5I_SIM_INIT_RC_H
#define AE5I_SIM_INIT_RC_H

#include <sys/types.h>

/*
 * 固件 /init.rc（Android init 风格 rc 语法）解析器与配置模型。
 * 支持：import / service（setenv class disabled oneshot console user group socket…）/ on（trigger 与 property 触发器）；
 *      动作命令原文保存，由 qinit 执行（start/class_start/stop/restart/class_stop/setprop/trigger/export/
 *      mkdir/exec/write/chmod/chown/symlink/copy/msleep 等）。
 * 未支持/溢出项会记录在 cfg 的告警字段中，由 qinit 启动时统一打日志，不静默丢弃。
 */

#define RC_MAX_SERVICES   64
#define RC_MAX_ACTIONS    64
#define RC_MAX_CMDS       96    /* 单个 action 的命令数上限（命令数组按需堆上增长，不再静态占 64×96） */
#define RC_MAX_ARGS       8
#define RC_MAX_ENVS       12
#define RC_MAX_PROPS      256
#define RC_MAX_EXPORTS    128   /* export 表独立容量：init.gui.rc(16)+init.environ.rc(9)+LATERC 等远超 24 */
#define RC_MAX_IMPORTS    16
#define RC_MAX_BOOT_PHASES 8

typedef struct {
    char key[96];
    char val[384];
} rc_kv_t;

typedef struct {
    char name[64];
    char argv[RC_MAX_ARGS][256];
    int argc;
    char cls[64];
    rc_kv_t envs[RC_MAX_ENVS];
    int nenvs;
    int disabled;
    int oneshot;
    int console;
    int critical;
    char user[32];            /* service user（模拟器统一 root，仅记录/告警） */
    char group[32];           /* service group */
    int started;
    int crash_count;          /* 近窗口内崩溃次数（供 crash-loop 保护） */
    int unsupported_opts;     /* 未实现的 service 选项个数（user/group/socket 之外的写时） */
    char first_unsupported[32];
    double first_crash_at;    /* 当前崩溃统计窗口起点 */
    double last_start_at;     /* 最近一次拉起时间 */
    double last_exit_at;
    int last_exit_signal;
    int last_exit_code;
    pid_t pid;
    double restart_at;
    char logpath[128];
} rc_service_t;

typedef enum {
    RC_ACT_TRIGGER = 0,
    RC_ACT_PROPERTY = 1
} rc_action_kind_t;

typedef struct {
    char verb[32];
    char args[RC_MAX_ARGS][256];
    int argc;
} rc_cmd_t;

typedef struct {
    rc_action_kind_t kind;
    char name[128];
    char prop_val[128];   /* 精确值，或 "*" 通配 */
    /* 命令数组按需堆上分配（8 起步、2 倍扩容，封顶 RC_MAX_CMDS）：之前内联 96 条让 g_rc 静态段
     * 白占 ~13MB（64×96×2KB），绝大部分 action 只有个位数命令。 */
    rc_cmd_t *cmds;
    int ncmds;
    int cap;
    int fired;
} rc_action_t;

typedef struct {
    rc_service_t services[RC_MAX_SERVICES];
    int nservices;
    rc_action_t actions[RC_MAX_ACTIONS];
    int nactions;
    rc_kv_t exports[RC_MAX_EXPORTS];
    int nexports;
    rc_kv_t props[RC_MAX_PROPS];
    int nprops;
    char imports[RC_MAX_IMPORTS][128];
    int nimports;
    char hostname[64];
    int loaded;
    /* 解析告警（qinit 启动时汇总打印） */
    int overflow;                    /* 超出容量而丢弃的条目数 */
    char first_overflow[160];
    int missing_imports;
    char first_missing_import[128];
    unsigned char boot_phase_fired[RC_MAX_BOOT_PHASES]; /* 启动阶段 trigger 已执行标记（见下） */
} rc_config_t;

/* 初始化/清零配置。cfg 必须是静态/已清零内存，或此前调用过 rc_config_free()。 */
void rc_init_config(rc_config_t *cfg);
/* 释放 action 命令数组并清零配置（主机单测/重载场景用；qinit 常驻进程内不调用）。 */
void rc_config_free(rc_config_t *cfg);
int rc_load_file(rc_config_t *cfg, const char *path, int depth);
int rc_parse_text(rc_config_t *cfg, const char *text, const char *source_name, int depth);
rc_service_t *rc_find_service(rc_config_t *cfg, const char *name);
const char *rc_get_prop(const rc_config_t *cfg, const char *key);
int rc_set_prop_val(rc_config_t *cfg, const char *key, const char *val);
const char *rc_get_export(const rc_config_t *cfg, const char *key);
int rc_set_export(rc_config_t *cfg, const char *key, const char *val); /* 0 成功；-1 容量满/非法 */

/* 判断 on property: 动作是否匹配本次属性变化（精确或 "*" 通配）。 */
int rc_action_matches_property(const rc_action_t *a, const char *name, const char *value);

/* 启动阶段 trigger（early-init/init/late-init/early-boot/boot）顺序辅助。
 * qinit 自动执行的启动序列用 rc_boot_phase_claim 避免与固件 late-init 内部已经触发的阶段
 * 重复执行（同一阶段命令不跑两遍）；固件运行期显式 `trigger` 不走 claim，仍按 Android 语义
 * 可重复触发。 */
int rc_boot_phase_index(const char *name);                    /* 启动阶段序号；非启动阶段返回 -1 */
int rc_boot_phase_claim(rc_config_t *cfg, const char *name);  /* 1 = 应由 qinit 序列执行；0 = 已执行过 */
int rc_boot_phase_fired(const rc_config_t *cfg, int idx);     /* idx 来自 rc_boot_phase_index */
void rc_mark_trigger_fired(rc_config_t *cfg, const char *name); /* 任意来源执行了 trigger 时登记 */

#endif
