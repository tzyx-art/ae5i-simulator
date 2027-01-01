#ifndef AE5I_SIM_INIT_RC_H
#define AE5I_SIM_INIT_RC_H

#include <sys/types.h>

#define RC_MAX_SERVICES   64
#define RC_MAX_ACTIONS    64
#define RC_MAX_CMDS       64
#define RC_MAX_ARGS       16
#define RC_MAX_ENVS       32
#define RC_MAX_PROPS      128
#define RC_MAX_IMPORTS    16

typedef struct {
    char key[128];
    char val[512];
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
    int started;
    int crash_count;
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
    char prop_val[128];
    rc_cmd_t cmds[RC_MAX_CMDS];
    int ncmds;
    int fired;
} rc_action_t;

typedef struct {
    rc_service_t services[RC_MAX_SERVICES];
    int nservices;
    rc_action_t actions[RC_MAX_ACTIONS];
    int nactions;
    rc_kv_t exports[RC_MAX_ENVS * 2];
    int nexports;
    rc_kv_t props[RC_MAX_PROPS];
    int nprops;
    char imports[RC_MAX_IMPORTS][128];
    int nimports;
    char hostname[64];
    int loaded;
} rc_config_t;

void rc_init_config(rc_config_t *cfg);
int rc_load_file(rc_config_t *cfg, const char *path, int depth);
int rc_parse_text(rc_config_t *cfg, const char *text, const char *source_name, int depth);
rc_service_t *rc_find_service(rc_config_t *cfg, const char *name);
const char *rc_get_prop(const rc_config_t *cfg, const char *key);
int rc_set_prop_val(rc_config_t *cfg, const char *key, const char *val);
const char *rc_get_export(const rc_config_t *cfg, const char *key);
void rc_set_export(rc_config_t *cfg, const char *key, const char *val);

#endif
