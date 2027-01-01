#define _GNU_SOURCE
#include "init_rc.h"

#include <ctype.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void rc_init_config(rc_config_t *cfg) {
    memset(cfg, 0, sizeof(*cfg));
    for (int i = 0; i < RC_MAX_SERVICES; ++i) {
        cfg->services[i].pid = -1;
    }
}

void rc_config_free(rc_config_t *cfg) {
    if (!cfg) return;
    for (int i = 0; i < cfg->nactions && i < RC_MAX_ACTIONS; ++i) {
        free(cfg->actions[i].cmds);
        cfg->actions[i].cmds = NULL;
    }
    memset(cfg, 0, sizeof(*cfg));
    for (int i = 0; i < RC_MAX_SERVICES; ++i) cfg->services[i].pid = -1;
}

static void note_overflow(rc_config_t *cfg, const char *what, const char *detail);

/* 给 action 追加一条命令：容量不足时按 8→16→…→RC_MAX_CMDS 倍增（realloc 失败按溢出告警）。 */
static rc_cmd_t *action_append_cmd(rc_config_t *cfg, rc_action_t *a) {
    if (a->ncmds >= RC_MAX_CMDS) {
        note_overflow(cfg, "cmd", a->name);
        return NULL;
    }
    if (a->ncmds >= a->cap) {
        int ncap = a->cap > 0 ? a->cap * 2 : 8;
        if (ncap > RC_MAX_CMDS) ncap = RC_MAX_CMDS;
        rc_cmd_t *nb = realloc(a->cmds, (size_t)ncap * sizeof(*nb));
        if (!nb) {
            note_overflow(cfg, "cmd(alloc)", a->name);
            return NULL;
        }
        a->cmds = nb;
        a->cap = ncap;
    }
    rc_cmd_t *cmd = &a->cmds[a->ncmds++];
    cmd->verb[0] = '\0';
    cmd->argc = 0;
    return cmd;
}

/* 有界拷贝（刻意截断到 cap-1 并保证 NUL）。
 * 这些字段（服务名、import 路径、日志摘要等）的容量本来就小于源 token 缓冲，截断是有意行为；
 * 用显式拷贝替代 snprintf("%s")，让编译器不再为每次刻意截断报 -Wformat-truncation。 */
static void rc_copy(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t len = strlen(src);
    if (len >= cap) len = cap - 1;
    memcpy(dst, src, len);
    dst[len] = '\0';
}

static void note_overflow(rc_config_t *cfg, const char *what, const char *detail) {
    cfg->overflow++;
    if (cfg->first_overflow[0] == '\0') {
        /* 只用于启动告警摘要：限制两段长度，避免无界 %s 截断 */
        snprintf(cfg->first_overflow, sizeof cfg->first_overflow, "%.40s %.100s", what, detail ? detail : "");
    }
}

static int tokenize_line(const char *line, char out[][256], int max_toks) {
    int n = 0;
    const char *p = line;
    while (*p && n < max_toks) {
        while (*p && isspace((unsigned char)*p)) p++;
        if (!*p || *p == '#') break;
        char *dst = out[n];
        int len = 0;
        if (*p == '"' || *p == '\'') {
            char q = *p++;
            while (*p && *p != q && len < 255) {
                if (*p == '\\' && q == '"' && p[1]) {
                    p++;
                }
                dst[len++] = *p++;
            }
            if (*p == q) p++;
        } else {
            while (*p && !isspace((unsigned char)*p) && len < 255) {
                if (*p == '\\' && p[1]) {
                    p++;
                }
                dst[len++] = *p++;
            }
        }
        dst[len] = '\0';
        n++;
    }
    return n;
}

static void join_rest(const char *line, int skip_toks, char *out, size_t cap) {
    const char *p = line;
    for (int i = 0; i < skip_toks; ++i) {
        while (*p && isspace((unsigned char)*p)) p++;
        if (!*p || *p == '#') { out[0] = '\0'; return; }
        if (*p == '"' || *p == '\'') {
            char q = *p++;
            while (*p && *p != q) {
                if (*p == '\\' && q == '"' && p[1]) p++;
                p++;
            }
            if (*p == q) p++;
        } else {
            while (*p && !isspace((unsigned char)*p)) {
                if (*p == '\\' && p[1]) p++;
                p++;
            }
        }
    }
    while (*p && isspace((unsigned char)*p)) p++;
    size_t len = strlen(p);
    while (len > 0 && isspace((unsigned char)p[len - 1])) len--;
    if (len >= 2 && ((p[0] == '"' && p[len - 1] == '"') || (p[0] == '\'' && p[len - 1] == '\''))) {
        p++;
        len -= 2;
    }
    if (len >= cap) len = cap - 1;
    memcpy(out, p, len);
    out[len] = '\0';
}

rc_service_t *rc_find_service(rc_config_t *cfg, const char *name) {
    for (int i = 0; i < cfg->nservices; ++i) {
        if (strcmp(cfg->services[i].name, name) == 0) return &cfg->services[i];
    }
    return NULL;
}

const char *rc_get_prop(const rc_config_t *cfg, const char *key) {
    for (int i = 0; i < cfg->nprops; ++i) {
        if (strcmp(cfg->props[i].key, key) == 0) return cfg->props[i].val;
    }
    return NULL;
}

int rc_set_prop_val(rc_config_t *cfg, const char *key, const char *val) {
    if (!key || !*key) return -1;
    for (int i = 0; i < cfg->nprops; ++i) {
        if (strcmp(cfg->props[i].key, key) == 0) {
            if (strcmp(cfg->props[i].val, val) == 0) return 0;
            rc_copy(cfg->props[i].val, sizeof (cfg->props[i].val), val);
            return 1;
        }
    }
    if (cfg->nprops >= RC_MAX_PROPS) {
        note_overflow(cfg, "prop", key);
        return -1;
    }
    rc_copy(cfg->props[cfg->nprops].key, sizeof (cfg->props[0].key), key);
    rc_copy(cfg->props[cfg->nprops].val, sizeof (cfg->props[0].val), val);
    cfg->nprops++;
    return 1;
}

const char *rc_get_export(const rc_config_t *cfg, const char *key) {
    for (int i = 0; i < cfg->nexports; ++i) {
        if (strcmp(cfg->exports[i].key, key) == 0) return cfg->exports[i].val;
    }
    return NULL;
}

int rc_set_export(rc_config_t *cfg, const char *key, const char *val) {
    if (!cfg || !key || !*key || !val) return -1;
    for (int i = 0; i < cfg->nexports; ++i) {
        if (strcmp(cfg->exports[i].key, key) == 0) {
            rc_copy(cfg->exports[i].val, sizeof (cfg->exports[i].val), val);
            return 0;
        }
    }
    if (cfg->nexports >= RC_MAX_EXPORTS) {
        note_overflow(cfg, "export", key);
        return -1;
    }
    rc_copy(cfg->exports[cfg->nexports].key, sizeof (cfg->exports[0].key), key);
    rc_copy(cfg->exports[cfg->nexports].val, sizeof (cfg->exports[0].val), val);
    cfg->nexports++;
    return 0;
}

static rc_action_t *get_or_create_action(rc_config_t *cfg, rc_action_kind_t kind,
                                         const char *name, const char *prop_val) {
    for (int i = 0; i < cfg->nactions; ++i) {
        rc_action_t *a = &cfg->actions[i];
        if (a->kind == kind && strcmp(a->name, name) == 0 &&
            strcmp(a->prop_val, prop_val ? prop_val : "") == 0) {
            return a;
        }
    }
    if (cfg->nactions >= RC_MAX_ACTIONS) {
        note_overflow(cfg, "action", name);
        return NULL;
    }
    rc_action_t *a = &cfg->actions[cfg->nactions++];
    memset(a, 0, sizeof(*a));
    a->kind = kind;
    rc_copy(a->name, sizeof (a->name), name);
    rc_copy(a->prop_val, sizeof (a->prop_val), prop_val ? prop_val : "");
    a->cmds = NULL;
    a->ncmds = 0;
    a->cap = 0;
    a->fired = 0;
    return a;
}

static void record_service_env(rc_service_t *svc, const char *key, const char *val) {
    if (!key || !*key) return;
    for (int i = 0; i < svc->nenvs; ++i) {
        if (strcmp(svc->envs[i].key, key) == 0) {
            rc_copy(svc->envs[i].val, sizeof (svc->envs[i].val), val);
            return;
        }
    }
    if (svc->nenvs >= RC_MAX_ENVS) return;
    rc_copy(svc->envs[svc->nenvs].key, sizeof (svc->envs[0].key), key);
    rc_copy(svc->envs[svc->nenvs].val, sizeof (svc->envs[0].val), val);
    svc->nenvs++;
}

static void mark_unsupported(rc_service_t *svc, const char *opt) {
    if (!svc) return;
    svc->unsupported_opts++;
    if (svc->first_unsupported[0] == '\0') {
        rc_copy(svc->first_unsupported, sizeof svc->first_unsupported, opt);
    }
}

int rc_parse_text(rc_config_t *cfg, const char *text, const char *source_name, int depth) {
    (void)source_name;
    if (!cfg || !text || depth > 4) return -1;

    enum { SEC_NONE = 0, SEC_SERVICE = 1, SEC_ACTION = 2 } sec = SEC_NONE;
    rc_service_t *cur_svc = NULL;
    rc_action_t *cur_act = NULL;
    char pending_imports[RC_MAX_IMPORTS][128];
    int n_pending = 0;

    const char *p = text;
    char line[1024];
    while (*p) {
        size_t len = 0;
        while (*p && *p != '\n') {
            if (*p != '\r' && len < sizeof(line) - 1) line[len++] = *p;
            p++;
        }
        if (*p == '\n') p++;
        line[len] = '\0';

        char *s = line;
        while (*s && isspace((unsigned char)*s)) s++;
        if (!*s || *s == '#') continue;

        char toks[RC_MAX_ARGS][256];
        int nt = tokenize_line(s, toks, RC_MAX_ARGS);
        if (nt <= 0) continue;

        if (strcmp(toks[0], "import") == 0 && nt >= 2) {
            if (cfg->nimports < RC_MAX_IMPORTS) {
                rc_copy(cfg->imports[cfg->nimports++], sizeof (cfg->imports[0]), toks[1]);
            } else {
                note_overflow(cfg, "import", toks[1]);
            }
            if (n_pending < RC_MAX_IMPORTS) {
                rc_copy(pending_imports[n_pending++], sizeof (pending_imports[0]), toks[1]);
            }
            continue;
        }
        if (strcmp(toks[0], "service") == 0 && nt >= 3) {
            rc_service_t *existing = rc_find_service(cfg, toks[1]);
            if (existing) {
                cur_svc = existing;
                memset(cur_svc->argv, 0, sizeof(cur_svc->argv));
                cur_svc->argc = 0;
                cur_svc->nenvs = 0;
                cur_svc->cls[0] = '\0';
                cur_svc->disabled = 0;
                cur_svc->oneshot = 0;
                cur_svc->console = 0;
                cur_svc->critical = 0;
                cur_svc->user[0] = '\0';
                cur_svc->group[0] = '\0';
            } else if (cfg->nservices < RC_MAX_SERVICES) {
                cur_svc = &cfg->services[cfg->nservices++];
                memset(cur_svc, 0, sizeof(*cur_svc));
                cur_svc->pid = -1;
                rc_copy(cur_svc->name, sizeof (cur_svc->name), toks[1]);
                /* 用已截断到 63 字节的 service 名拼日志路径（前缀 + 名 + .log 必 < 128）。
                 * 手写有界拷贝：源与目标同属 cfg 结构体，snprintf 会被 -Wrestrict 判定可能重叠。 */
                {
                    static const char kprefix[] = "/tmp/sp/log/";
                    const size_t pn = sizeof kprefix - 1;
                    size_t sn = strlen(cur_svc->name);
                    const size_t maxsn = sizeof(cur_svc->logpath) - pn - 5;
                    if (sn > maxsn) sn = maxsn;
                    memcpy(cur_svc->logpath, kprefix, pn);
                    memcpy(cur_svc->logpath + pn, cur_svc->name, sn);
                    memcpy(cur_svc->logpath + pn + sn, ".log", 5);
                }
            } else {
                note_overflow(cfg, "service", toks[1]);
                cur_svc = NULL;
            }
            if (cur_svc) {
                /* Android init 对未写 class 的服务默认归入 "default" */
                snprintf(cur_svc->cls, sizeof(cur_svc->cls), "default");
                for (int i = 2; i < nt && cur_svc->argc < RC_MAX_ARGS - 1; ++i) {
                    rc_copy(cur_svc->argv[cur_svc->argc++], sizeof (cur_svc->argv[0]), toks[i]);
                }
            }
            sec = SEC_SERVICE;
            cur_act = NULL;
            continue;
        }
        if (strcmp(toks[0], "on") == 0 && nt >= 2) {
            const char *trig = toks[1];
            if (strncmp(trig, "property:", 9) == 0) {
                const char *spec = trig + 9;
                const char *eq = strchr(spec, '=');
                if (eq) {
                    char pname[128];
                    size_t plen = (size_t)(eq - spec);
                    if (plen >= sizeof(pname)) plen = sizeof(pname) - 1;
                    memcpy(pname, spec, plen);
                    pname[plen] = '\0';
                    cur_act = get_or_create_action(cfg, RC_ACT_PROPERTY, pname, eq + 1);
                } else {
                    cur_act = NULL;
                }
            } else {
                cur_act = get_or_create_action(cfg, RC_ACT_TRIGGER, trig, "");
            }
            sec = SEC_ACTION;
            cur_svc = NULL;
            continue;
        }

        if (sec == SEC_SERVICE && cur_svc) {
            if (strcmp(toks[0], "setenv") == 0 && nt >= 2) {
                char val[512];
                join_rest(s, 2, val, sizeof(val));
                record_service_env(cur_svc, toks[1], val);
            } else if (strcmp(toks[0], "class") == 0 && nt >= 2) {
                rc_copy(cur_svc->cls, sizeof (cur_svc->cls), toks[1]);
            } else if (strcmp(toks[0], "disabled") == 0) {
                cur_svc->disabled = 1;
            } else if (strcmp(toks[0], "oneshot") == 0) {
                cur_svc->oneshot = 1;
            } else if (strcmp(toks[0], "console") == 0) {
                cur_svc->console = 1;
            } else if (strcmp(toks[0], "critical") == 0) {
                cur_svc->critical = 1;
            } else if (strcmp(toks[0], "user") == 0 && nt >= 2) {
                rc_copy(cur_svc->user, sizeof (cur_svc->user), toks[1]);
                /* 模拟器所有服务本来就以 root 运行：user/group root 与原厂等价，不算未仿真 */
                if (strcmp(toks[1], "root") != 0) mark_unsupported(cur_svc, "user");
            } else if (strcmp(toks[0], "group") == 0 && nt >= 2) {
                rc_copy(cur_svc->group, sizeof (cur_svc->group), toks[1]);
                if (strcmp(toks[1], "root") != 0) mark_unsupported(cur_svc, "group");
            } else if (strcmp(toks[0], "socket") == 0 || strcmp(toks[0], "onrestart") == 0 ||
                       strcmp(toks[0], "seclabel") == 0 || strcmp(toks[0], "capabilities") == 0 ||
                       strcmp(toks[0], "writepid") == 0 || strcmp(toks[0], "priority") == 0 ||
                       strcmp(toks[0], "oom_score_adjust") == 0 || strcmp(toks[0], "loging") == 0 ||
                       strcmp(toks[0], "setrlimit") == 0 || strcmp(toks[0], "shutdown") == 0 ||
                       strcmp(toks[0], "reboot_on_failure") == 0) {
                mark_unsupported(cur_svc, toks[0]);
            } else {
                mark_unsupported(cur_svc, toks[0]);
            }
        } else if (sec == SEC_ACTION && cur_act) {
            rc_cmd_t *cmd = action_append_cmd(cfg, cur_act);
            if (cmd) {
                rc_copy(cmd->verb, sizeof (cmd->verb), toks[0]);
                for (int i = 1; i < nt && cmd->argc < RC_MAX_ARGS; ++i) {
                    rc_copy(cmd->args[cmd->argc++], sizeof (cmd->args[0]), toks[i]);
                }
            }
        } else if (sec == SEC_ACTION && !cur_act) {
            note_overflow(cfg, "action-cmd(no action)", toks[0]);
        }
    }

    for (int i = 0; i < n_pending; ++i) {
        if (rc_load_file(cfg, pending_imports[i], depth + 1) != 0) {
            cfg->missing_imports++;
            if (cfg->first_missing_import[0] == '\0') {
                rc_copy(cfg->first_missing_import, sizeof cfg->first_missing_import, pending_imports[i]);
            }
        }
    }
    cfg->loaded = 1;
    return 0;
}

int rc_load_file(rc_config_t *cfg, const char *path, int depth) {
    if (!cfg || !path || depth > 4) return -1;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    size_t cap = 65536;
    char *buf = malloc(cap);
    if (!buf) { close(fd); return -1; }
    size_t used = 0;
    for (;;) {
        if (used + 4096 >= cap) {
            cap *= 2;
            char *nb = realloc(buf, cap);
            if (!nb) { free(buf); close(fd); return -1; }
            buf = nb;
        }
        ssize_t n = read(fd, buf + used, cap - used - 1);
        if (n <= 0) break;
        used += (size_t)n;
    }
    close(fd);
    buf[used] = '\0';
    int r = rc_parse_text(cfg, buf, path, depth);
    free(buf);
    return r;
}

int rc_action_matches_property(const rc_action_t *a, const char *name, const char *value) {
    if (!a || a->kind != RC_ACT_PROPERTY || !name) return 0;
    if (strcmp(a->name, name) != 0) return 0;
    if (strcmp(a->prop_val, "*") == 0) return 1;
    return value && strcmp(a->prop_val, value) == 0;
}

/* 启动阶段 trigger 表：顺序即标准 Android 启动链路。 */
static const char *const k_boot_phase_triggers[] = {
    "early-init", "init", "late-init", "early-boot", "boot", NULL
};

int rc_boot_phase_index(const char *name) {
    if (!name) return -1;
    for (int i = 0; k_boot_phase_triggers[i]; ++i) {
        if (strcmp(k_boot_phase_triggers[i], name) == 0) return i;
    }
    return -1;
}

int rc_boot_phase_claim(rc_config_t *cfg, const char *name) {
    int idx = rc_boot_phase_index(name);
    if (idx < 0) return 1; /* 非启动阶段：不设门 */
    if (idx >= RC_MAX_BOOT_PHASES) return 1;
    if (!cfg) return 1;
    if (cfg->boot_phase_fired[idx]) return 0;
    cfg->boot_phase_fired[idx] = 1;
    return 1;
}

int rc_boot_phase_fired(const rc_config_t *cfg, int idx) {
    if (!cfg || idx < 0 || idx >= RC_MAX_BOOT_PHASES) return 0;
    return cfg->boot_phase_fired[idx] ? 1 : 0;
}

void rc_mark_trigger_fired(rc_config_t *cfg, const char *name) {
    int idx = rc_boot_phase_index(name);
    if (!cfg || idx < 0 || idx >= RC_MAX_BOOT_PHASES) return;
    cfg->boot_phase_fired[idx] = 1;
}
