/* 主机单测：init.rc 解析器（service 选项 / 默认 class / property 通配 / 溢出告警 / laterc 语法） */
#include "init/init_rc.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *SAMPLE =
    "import /definitely/not/exist.rc\n"
    "service foo /bin/foo --arg\n"
    "    setenv FOO_ENV 1\n"
    "    disabled\n"
    "    oneshot\n"
    "service bar /bin/bar\n"
    "    class core\n"
    "    user root\n"
    "    socket bar_sock stream 0666\n"
    "service baz /bin/baz\n"
    "    critical\n"
    "    setenv PATH_HELLO \"a;b c\"\n"
    "service qux /bin/qux\n"
    "    user system\n"
    "on early-boot\n"
    "    start foo\n"
    "    setprop x.y 1\n"
    "    exec /bin/echo ${x.y}\n"
    "on property:test.trigger=1\n"
    "    start bar\n"
    "on property:test.any=*\n"
    "    setprop matched yes\n"
    "on property:init.svc.bar=running\n"
    "    setprop bar.up 1\n";

static void test_sample(void) {
    static rc_config_t cfg;
    rc_init_config(&cfg);
    assert(rc_parse_text(&cfg, SAMPLE, "sample", 0) == 0);
    assert(cfg.nservices == 4);
    assert(cfg.missing_imports == 1);
    assert(strcmp(cfg.first_missing_import, "/definitely/not/exist.rc") == 0);

    rc_service_t *foo = rc_find_service(&cfg, "foo");
    assert(foo && foo->argc == 2 && strcmp(foo->argv[0], "/bin/foo") == 0 && strcmp(foo->argv[1], "--arg") == 0);
    assert(strcmp(foo->cls, "default") == 0); /* 未写 class → Android 默认 default */
    assert(foo->disabled == 1 && foo->oneshot == 1);
    assert(foo->nenvs == 1 && strcmp(foo->envs[0].key, "FOO_ENV") == 0 && strcmp(foo->envs[0].val, "1") == 0);

    rc_service_t *bar = rc_find_service(&cfg, "bar");
    assert(bar && strcmp(bar->cls, "core") == 0);
    assert(strcmp(bar->user, "root") == 0);
    assert(bar->unsupported_opts == 1); /* user root 等价于模拟器默认 root 不告警；socket 记为未仿真 */
    assert(strcmp(bar->first_unsupported, "socket") == 0);

    rc_service_t *qux = rc_find_service(&cfg, "qux");
    assert(qux && qux->unsupported_opts == 1 && strcmp(qux->first_unsupported, "user") == 0);
    assert(strcmp(qux->cls, "default") == 0);

    rc_service_t *baz = rc_find_service(&cfg, "baz");
    assert(baz && baz->critical == 1 && strcmp(baz->cls, "default") == 0);
    assert(baz->nenvs == 1 && strcmp(baz->envs[0].val, "a;b c") == 0);

    /* 动作 */
    assert(cfg.nactions == 4);
    int found_early = 0, found_trig = 0, found_any = 0, found_svc = 0;
    for (int i = 0; i < cfg.nactions; ++i) {
        rc_action_t *a = &cfg.actions[i];
        if (a->kind == RC_ACT_TRIGGER && strcmp(a->name, "early-boot") == 0) {
            found_early = 1;
            assert(a->ncmds == 3);
            assert(strcmp(a->cmds[0].verb, "start") == 0 && strcmp(a->cmds[0].args[0], "foo") == 0);
            assert(strcmp(a->cmds[1].verb, "setprop") == 0 && strcmp(a->cmds[1].args[1], "1") == 0);
            assert(strcmp(a->cmds[2].verb, "exec") == 0 && strcmp(a->cmds[2].args[1], "${x.y}") == 0);
        }
        if (a->kind == RC_ACT_PROPERTY && strcmp(a->name, "test.trigger") == 0) {
            found_trig = 1;
            assert(rc_action_matches_property(a, "test.trigger", "1") == 1);
            assert(rc_action_matches_property(a, "test.trigger", "2") == 0);
            assert(rc_action_matches_property(a, "other", "1") == 0);
        }
        if (a->kind == RC_ACT_PROPERTY && strcmp(a->name, "test.any") == 0) {
            found_any = 1;
            assert(strcmp(a->prop_val, "*") == 0);
            assert(rc_action_matches_property(a, "test.any", "whatever") == 1);
        }
        if (a->kind == RC_ACT_PROPERTY && strcmp(a->name, "init.svc.bar") == 0) {
            found_svc = 1;
            assert(rc_action_matches_property(a, "init.svc.bar", "running") == 1);
            assert(rc_action_matches_property(a, "init.svc.bar", "stopped") == 0);
        }
    }
    assert(found_early && found_trig && found_any && found_svc);
    assert(cfg.overflow == 0);
}

static void test_overflow(void) {
    static rc_config_t cfg;
    rc_init_config(&cfg);
    /* 超出 RC_MAX_SERVICES / RC_MAX_ACTIONS 时必须记录告警而不是静默丢弃 */
    char *buf = malloc(200000);
    assert(buf);
    size_t off = 0;
    for (int i = 0; i < RC_MAX_SERVICES + 10; ++i) {
        off += (size_t)snprintf(buf + off, 200000 - off, "service s%d /bin/true\n", i);
        off += (size_t)snprintf(buf + off, 200000 - off, "on trig%d\n    start s%d\n", i, i);
    }
    assert(rc_parse_text(&cfg, buf, "overflow", 0) == 0);
    assert(cfg.nservices == RC_MAX_SERVICES);
    assert(cfg.nactions == RC_MAX_ACTIONS);
    assert(cfg.overflow > 0);
    assert(cfg.first_overflow[0] != '\0');
    free(buf);
}

static void test_laterc(void) {
    static rc_config_t cfg;
    rc_init_config(&cfg);
    const char *laterc =
        "on sdk_laterc\n"
        "    export SP_CONFIG_MODEL_GEMINI_PROJECT_CODE AE5I\n"
        "    export SP_CONFIG_MODEL_CUSTOMER_VERSION SW.1.01.15\n";
    /* sdkinfo.rc 是标准 rc 语法：on sdk_laterc 下的 export 命令应由同一解析器接收 */
    assert(rc_parse_text(&cfg, laterc, "sdkinfo.rc", 0) == 0);
    assert(cfg.nactions == 1 && cfg.actions[0].kind == RC_ACT_TRIGGER);
    assert(strcmp(cfg.actions[0].name, "sdk_laterc") == 0);
    assert(cfg.actions[0].ncmds == 2);
    assert(strcmp(cfg.actions[0].cmds[0].verb, "export") == 0);
    assert(strcmp(cfg.actions[0].cmds[0].args[0], "SP_CONFIG_MODEL_GEMINI_PROJECT_CODE") == 0);
    assert(strcmp(cfg.actions[0].cmds[0].args[1], "AE5I") == 0);
    assert(rc_load_file(&cfg, "/definitely/not/exist.rc", 0) == -1);
}

/* 回归：init.gui.rc(16 export) + init.environ.rc(9 export) + LATERC 等 25+ 条 export 不能把表打满。
 * 之前 exports 复用 RC_MAX_ENVS*2=24 槽位，导致 early-boot 的 export LATERC 被丢、laterc 全不加载。 */
static void test_exports_capacity(void) {
    static rc_config_t cfg;
    rc_init_config(&cfg);
    char k[32];
    for (int i = 0; i < 25; ++i) {
        snprintf(k, sizeof k, "EXP_%02d", i);
        assert(rc_set_export(&cfg, k, "v") == 0);
    }
    assert(rc_set_export(&cfg, "LATERC", "/usr/local/sdkinfo.rc") == 0);
    assert(strcmp(rc_get_export(&cfg, "LATERC"), "/usr/local/sdkinfo.rc") == 0);
    /* 已存在 key 的更新不计新槽位 */
    assert(rc_set_export(&cfg, "LATERC", "/application/appinfo.rc") == 0);
    assert(strcmp(rc_get_export(&cfg, "LATERC"), "/application/appinfo.rc") == 0);
    for (int i = 25; i < 127; ++i) {
        snprintf(k, sizeof k, "EXP_%03d", i);
        assert(rc_set_export(&cfg, k, "v") == 0);
    }
    assert(rc_set_export(&cfg, "OVERFLOW_KEY", "v") == -1);
    assert(cfg.overflow > 0 && cfg.first_overflow[0] != '\0');

    /* 真实形态：on early-boot 里 export LATERC 后 trigger sdk_laterc */
    static rc_config_t cfg2;
    rc_init_config(&cfg2);
    const char *text = "on early-boot\n    export LATERC /usr/local/sdkinfo.rc\n    trigger sdk_laterc\n";
    assert(rc_parse_text(&cfg2, text, "init.rc", 0) == 0);
    assert(rc_set_export(&cfg2, "LATERC", "/usr/local/sdkinfo.rc") == 0);
    assert(strcmp(rc_get_export(&cfg2, "LATERC"), "/usr/local/sdkinfo.rc") == 0);
}

/* action 命令数组按需堆增长（8 起步翻倍），多于 8 条/超 96 条封顶的行为与内存占用 */
static void test_action_cmd_growth(void) {
    static rc_config_t cfg;
    rc_init_config(&cfg);
    /* 63 条命令：跨越 8→16→32→64 扩容点 */
    char *buf = malloc(200000);
    assert(buf);
    size_t off = 0;
    off += (size_t)snprintf(buf + off, 200000 - off, "on big-trigger\n");
    for (int i = 0; i < 63; ++i) {
        off += (size_t)snprintf(buf + off, 200000 - off, "    setprop k%d v%d\n", i, i);
    }
    assert(rc_parse_text(&cfg, buf, "growth", 0) == 0);
    assert(cfg.nactions == 1);
    rc_action_t *a = &cfg.actions[0];
    assert(a->ncmds == 63 && a->cap == 64);
    for (int i = 0; i < 63; ++i) {
        char k[16], val[16];
        snprintf(k, sizeof k, "k%d", i);
        snprintf(val, sizeof val, "v%d", i);
        assert(strcmp(a->cmds[i].verb, "setprop") == 0);
        assert(strcmp(a->cmds[i].args[0], k) == 0);
        assert(strcmp(a->cmds[i].args[1], val) == 0);
    }
    /* 继续超过 RC_MAX_CMDS → 记录溢出而非越界 */
    off = 0;
    off += (size_t)snprintf(buf + off, 200000 - off, "on huge-trigger\n");
    for (int i = 0; i < RC_MAX_CMDS + 10; ++i) {
        off += (size_t)snprintf(buf + off, 200000 - off, "    setprop h%d 1\n", i);
    }
    assert(rc_parse_text(&cfg, buf, "growth2", 0) == 0);
    rc_action_t *h = NULL;
    for (int i = 0; i < cfg.nactions; ++i) {
        if (strcmp(cfg.actions[i].name, "huge-trigger") == 0) h = &cfg.actions[i];
    }
    assert(h && h->ncmds == RC_MAX_CMDS && h->cap == RC_MAX_CMDS);
    assert(cfg.overflow > 0);
    free(buf);
    rc_config_free(&cfg);
    /* 配置常驻静态段应远小于旧实现（旧 actions[64].cmds[96][2KB] ≈ 12.6MB） */
    rc_config_t *one = calloc(1, sizeof(*one));
    assert(one);
    printf("test_init_rc: sizeof(rc_config_t)=%zu bytes\n", sizeof(*one));
    assert(sizeof(*one) < 1200 * 1024);
    free(one);
}

/* 启动阶段 trigger 顺序：qinit 自动启动序列只在“该阶段尚未执行”时触发；
 * 固件 late-init 里已 trigger early-boot/boot 时外部序列跳过，不重复执行；
 * 非启动阶段与非 qinit 序列（运行期显式 trigger）不受此门限制。 */
static void test_boot_phase_gating(void) {
    static rc_config_t cfg;
    rc_init_config(&cfg);
    assert(rc_boot_phase_index("early-init") == 0);
    assert(rc_boot_phase_index("init") == 1);
    assert(rc_boot_phase_index("late-init") == 2);
    assert(rc_boot_phase_index("early-boot") == 3);
    assert(rc_boot_phase_index("boot") == 4);
    for (int i = 0; i < 5; ++i) assert(!rc_boot_phase_fired(&cfg, i));
    assert(rc_boot_phase_index("sdk-boot") == -1);

    /* qinit 序列: early-init, init, late-init 依次 claim 通过 */
    assert(rc_boot_phase_claim(&cfg, "early-init") == 1);
    assert(rc_boot_phase_claim(&cfg, "early-init") == 0); /* 重复调用被门住 */
    assert(rc_boot_phase_claim(&cfg, "init") == 1);
    assert(rc_boot_phase_claim(&cfg, "late-init") == 1);

    /* 固件 late-init 的命令链里 trigger early-boot 和 boot（计入已执行） */
    rc_mark_trigger_fired(&cfg, "early-boot");
    rc_mark_trigger_fired(&cfg, "boot");
    assert(rc_boot_phase_fired(&cfg, rc_boot_phase_index("early-boot")));
    assert(rc_boot_phase_fired(&cfg, rc_boot_phase_index("boot")));

    /* qinit 后续外部序列必须跳过（否则会重复执行命令） */
    assert(rc_boot_phase_claim(&cfg, "early-boot") == 0);
    assert(rc_boot_phase_claim(&cfg, "boot") == 0);

    /* 非启动阶段（如 sdk-boot）永远放行且可重复 */
    assert(rc_boot_phase_claim(&cfg, "sdk-boot") == 1);
    assert(rc_boot_phase_claim(&cfg, "sdk-boot") == 1);

    /* 另一路径：late-init 没有 trigger early-boot/boot 时，qinit 序列照常补触发 */
    static rc_config_t cfg2;
    rc_init_config(&cfg2);
    assert(rc_boot_phase_claim(&cfg2, "late-init") == 1);
    assert(rc_boot_phase_claim(&cfg2, "early-boot") == 1);
    assert(rc_boot_phase_claim(&cfg2, "boot") == 1);
    assert(rc_boot_phase_claim(&cfg2, "boot") == 0);
}

int main(void) {
    test_sample();
    test_overflow();
    test_laterc();
    test_exports_capacity();
    test_action_cmd_growth();
    test_boot_phase_gating();
    printf("test_init_rc: OK\n");
    return 0;
}
