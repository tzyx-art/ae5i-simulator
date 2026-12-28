/* cfcp_plugin.c — /dev/cfmoto_cfcp 原厂驱动行为模拟插件
 *
 * 迁移自 zlink-os/simulator/cfcp_driver_sim.c，改为 AE5i Sim Plugin ABI：
 *   - 设备路径：/dev/cfmoto_cfcp
 *   - 模式由 AE5_CFCP_SIM 控制：0=关闭，1=忠实复现二次 open 毒 fd + oops，2=兼容交互
 *   - 车辆状态输入默认 /tmp/sp/cfcp_state（AE5I_SIM_STATE_DIR 可改）
 *
 * 行为模型不是内核驱动，也不是实车控制器标定。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "ae5i_sim_plugin.h"

#define CFCP_DEV "/dev/cfmoto_cfcp"
#define IOCTL_CFCP_TX 0x4512
#define IOCTL_CFCP_START 0x4545
#define FRAME_HDR 0x44

#define PROP_VEHICLE_INFO1 0x21707402u
#define PROP_VEHICLE_INFO2 0x2170951du
#define PROP_VEHICLE_INFO3 0x2170952du
#define PROP_INDICATOR_LAMP 0x2170951eu
#define PROP_PILOTLIGHT_POP 0x21709610u
#define PROP_POWER_BATTERY 0x21709600u
#define PROP_TRIP_ODO 0x21707401u
#define PROP_TRIP_1 0x21700003u
#define PROP_SET_ITEM1 0x21709301u
#define PROP_SET_ITEM2 0x21709302u
#define PROP_SET_ITEM3 0x21709303u
#define PROP_SET_ITEM4 0x21707073u
#define PROP_SET_ITEM6 0x21709304u

typedef struct {
    int speed_kph;
    int power_w;
    int power_valid;
    int gear;
    int throttle;      /* 0..100%，-1=未启用油门模型（沿用静态 speed/power） */
    int brake;         /* 0..100%，仅影响油门模型减速 */
    int throttle_present;
    int auto_hold;
    int range_km;
    int drive_mode;
    int bms_pct;
    int battery_pct;
    int motor_temp_c;
    int battery_temp_c;
    int voltage_x10;
    int current_x10;
    int odo_m;
    int trip_m;
    int trip_h;
    int trip_min;
    int abs_off;
    int abs_fault;
    int tcs;
    int ready;
    int auto_lamp;
    int turn_left;
    int turn_right;
    int big_light;
    int pos_light;
    int high_beam;
    int low_temp_warn;
    int bsd_left;
    int bsd_right;
    int bsd_status;
    int fcw;
    int rcw;
    int hazard;
} sim_state_t;

typedef struct {
    int poison;
} cfcp_ctx_t;

static const ae5i_sim_host_t *g_host;
static char g_state_path[320] = "/tmp/sp/cfcp_state";
static char g_log_path[320] = "/tmp/sp/log/cfcp-driver-sim.log";
static int g_open_count;
static unsigned char g_stream[8192];
static size_t g_stream_len, g_stream_off;
static uint64_t g_last_build_ms;

static uint64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static void raw_append(const char *path, const char *s, size_t n) {
    long fd = syscall(SYS_openat, AT_FDCWD, path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        syscall(SYS_write, (int)fd, s, (size_t)n);
        syscall(SYS_close, (int)fd);
    }
}

static void sim_log(const char *fmt, ...) {
    char b[512];
    int n = snprintf(b, sizeof b, "[cfcp-sim] ");
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(b + n, sizeof b - (size_t)n, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    n += m;
    if (n >= (int)sizeof b - 2) n = (int)sizeof b - 2;
    b[n++] = '\n';
    raw_append(g_log_path, b, (size_t)n);
    long cfd = syscall(SYS_openat, AT_FDCWD, "/dev/console", O_WRONLY | O_NOCTTY, 0);
    if (cfd >= 0) {
        syscall(SYS_write, (int)cfd, b, (size_t)n);
        syscall(SYS_close, (int)cfd);
    }
}

static int sim_mode(void) {
    const char *e = g_host ? g_host->getenv("AE5_CFCP_SIM") : getenv("AE5_CFCP_SIM");
    int m = e ? atoi(e) : 1;
    if (m < 0) m = 0;
    if (m > 2) m = 2;
    return m;
}

#define CFCP_STATE g_state_path
#define CFCP_LOG g_log_path

static void state_defaults(sim_state_t *s) {
    memset(s, 0, sizeof *s);
    s->speed_kph = 0;
    s->power_w = 0;
    s->power_valid = 1;
    s->gear = 0; /* 0=P 1=E 2=D 3=S 4=A 5=R */
    s->throttle = -1;
    s->brake = 0;
    s->throttle_present = 0;
    s->auto_hold = 0;
    s->range_km = 128;
    s->drive_mode = 1;
    s->bms_pct = 76;
    s->battery_pct = 76;
    s->motor_temp_c = 41;
    s->battery_temp_c = 32;
    s->voltage_x10 = 720;
    s->current_x10 = 50;
    s->odo_m = 2609000;
    s->trip_m = 100;
    s->trip_h = 0;
    s->trip_min = 25;
    s->tcs = 1;
    s->ready = 2;
    s->auto_lamp = 1;
    s->big_light = 1;
    s->pos_light = 1;
}

static void apply_state_token(sim_state_t *s, const char *key, int v) {
    if (!strcmp(key, "speed") || !strcmp(key, "speed_kph")) s->speed_kph = v;
    else if (!strcmp(key, "power") || !strcmp(key, "power_w")) s->power_w = v;
    else if (!strcmp(key, "gear")) s->gear = v;
    else if (!strcmp(key, "throttle")) {
        if (v < 0) v = 0;
        if (v > 100) v = 100;
        s->throttle = v;
        s->throttle_present = 1;
    } else if (!strcmp(key, "brake")) {
        if (v < 0) v = 0;
        if (v > 100) v = 100;
        s->brake = v;
    }
    else if (!strcmp(key, "drive_mode")) s->drive_mode = v;
    else if (!strcmp(key, "battery") || !strcmp(key, "battery_pct")) s->battery_pct = v;
    else if (!strcmp(key, "bms") || !strcmp(key, "bms_pct")) s->bms_pct = v;
    else if (!strcmp(key, "range") || !strcmp(key, "range_km")) s->range_km = v;
    else if (!strcmp(key, "voltage") || !strcmp(key, "voltage_x10")) s->voltage_x10 = v;
    else if (!strcmp(key, "current") || !strcmp(key, "current_x10")) s->current_x10 = v;
    else if (!strcmp(key, "motor_temp") || !strcmp(key, "motor_temp_c")) s->motor_temp_c = v;
    else if (!strcmp(key, "battery_temp") || !strcmp(key, "battery_temp_c")) s->battery_temp_c = v;
    else if (!strcmp(key, "odo") || !strcmp(key, "odo_m")) s->odo_m = v;
    else if (!strcmp(key, "trip") || !strcmp(key, "trip_m")) s->trip_m = v;
    else if (!strcmp(key, "trip_h")) s->trip_h = v;
    else if (!strcmp(key, "trip_min")) s->trip_min = v;
    else if (!strcmp(key, "auto_hold")) s->auto_hold = v;
    else if (!strcmp(key, "high_beam")) s->high_beam = v;
    else if (!strcmp(key, "big_light")) s->big_light = v;
    else if (!strcmp(key, "pos_light")) s->pos_light = v;
    else if (!strcmp(key, "turn_left")) s->turn_left = v;
    else if (!strcmp(key, "turn_right")) s->turn_right = v;
    else if (!strcmp(key, "hazard")) s->hazard = v;
    else if (!strcmp(key, "abs_off")) s->abs_off = v;
    else if (!strcmp(key, "abs_fault")) s->abs_fault = v;
    else if (!strcmp(key, "tcs")) s->tcs = v;
    else if (!strcmp(key, "ready")) s->ready = v;
    else if (!strcmp(key, "auto_lamp")) s->auto_lamp = v;
    else if (!strcmp(key, "low_temp_warn")) s->low_temp_warn = v;
    else if (!strcmp(key, "bsd_left")) s->bsd_left = v;
    else if (!strcmp(key, "bsd_right")) s->bsd_right = v;
    else if (!strcmp(key, "bsd_status")) s->bsd_status = v;
    else if (!strcmp(key, "fcw")) s->fcw = v;
    else if (!strcmp(key, "rcw")) s->rcw = v;
}

static void load_state(sim_state_t *s) {
    state_defaults(s);
    long fd = syscall(SYS_openat, AT_FDCWD, CFCP_STATE, O_RDONLY, 0);
    if (fd < 0) return;
    char buf[2048];
    long n = syscall(SYS_read, (int)fd, buf, sizeof buf - 1);
    syscall(SYS_close, (int)fd);
    if (n <= 0) return;
    buf[n] = 0;
    char *save = NULL;
    for (char *tok = strtok_r(buf, " \t\r\n", &save); tok; tok = strtok_r(NULL, " \t\r\n", &save)) {
        char *eq = strchr(tok, '=');
        if (!eq) continue;
        *eq = 0;
        apply_state_token(s, tok, atoi(eq + 1));
    }
}

static void wr16(unsigned char *p, unsigned v) {
    p[0] = (unsigned char)(v & 0xff);
    p[1] = (unsigned char)((v >> 8) & 0xff);
}
static void wr32(unsigned char *p, uint32_t v) {
    p[0] = (unsigned char)(v & 0xff);
    p[1] = (unsigned char)((v >> 8) & 0xff);
    p[2] = (unsigned char)((v >> 16) & 0xff);
    p[3] = (unsigned char)((v >> 24) & 0xff);
}

static void append_frame(const uint32_t prop, const unsigned char *payload, size_t len) {
    size_t total = FRAME_HDR + len;
    if (total > 2048 || g_stream_len + total > sizeof g_stream) return;
    unsigned char *h = g_stream + g_stream_len;
    memset(h, 0, FRAME_HDR);
    wr16(h + 0, (unsigned)total);
    wr16(h + 2, (unsigned)(total - 4));
    wr32(h + 16, prop);
    wr32(h + 48, (uint32_t)len);
    memcpy(h + FRAME_HDR, payload, len);
    g_stream_len += total;
}

static int clamp(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

/* ---- 油门转把（霍尔）→ 控制器加速 → MCU 读取 → CFCP 上报 的行为模型 ----
 * 输入：/tmp/sp/cfcp_state 的 throttle=0..100 与 gear（A/E/D/S/R）。
 * 控制器按档位限速/限功率做一阶加速积分，结果再经 CFCP VEHICLE_INFO1 帧
 * （speed/power）上报给仪表；仪表无需知道模型，只读 MCU 上报。
 * 这是用户态近似模型，不是实车控制器参数标定。
 */
static int g_dyn_init;
static float g_dyn_speed;
static float g_dyn_power;
static uint64_t g_dyn_last_ms;

static void apply_throttle_dynamics(sim_state_t *s, uint64_t now) {
    if (!s->throttle_present) { g_dyn_init = 0; return; }
    float max_speed = 0.0f, max_power = 0.0f;
    switch (s->gear) {
    case 4: max_speed = 12.0f;  max_power = 600.0f;   break; /* A 助力推行 */
    case 1: max_speed = 30.0f;  max_power = 2500.0f;  break; /* E 经济 */
    case 2: max_speed = 55.0f;  max_power = 5000.0f;  break; /* D 街道 */
    case 3: max_speed = 95.0f;  max_power = 12000.0f; break; /* S 运动 */
    case 5: max_speed = 7.0f;   max_power = 500.0f;   break; /* R 倒车 */
    default: max_speed = 0.0f;  max_power = 0.0f;     break;
    }
    if (!g_dyn_init) {
        g_dyn_init = 1;
        g_dyn_speed = (float)s->speed_kph;
        g_dyn_power = (float)s->power_w;
        g_dyn_last_ms = now;
        return;
    }
    double dt = (now > g_dyn_last_ms) ? (double)(now - g_dyn_last_ms) / 1000.0 : 0.0;
    if (dt > 0.5) dt = 0.5;
    g_dyn_last_ms = now;

    int thr = s->throttle;
    if (s->brake > 0) thr = 0;
    float target_speed = max_speed * (float)thr / 100.0f;
    float eff = (float)thr / 100.0f;
    if (eff < 0.04f) eff = 0.0f; /* 转把死区 */
    float target_power = max_power * eff;
    if (target_speed <= 0.05f) target_power = 0.0f;
    /* 回油门时给一点回收功率负值，模拟控制器能量回收 */
    if (g_dyn_speed > 1.0f && thr == 0) target_power = -200.0f * (g_dyn_speed / (max_speed > 1.0f ? max_speed : 1.0f));

    float accel_rate = (target_speed >= g_dyn_speed) ? 1.8f : (s->brake > 0 ? 3.0f : 0.9f);
    if (max_speed < 1.0f) accel_rate = 3.5f;
    float step = (float)(dt * accel_rate);
    if (step > 1.0f) step = 1.0f;
    g_dyn_speed += (target_speed - g_dyn_speed) * step;
    if (g_dyn_speed < 0.0f) g_dyn_speed = 0.0f;
    g_dyn_power += (target_power - g_dyn_power) * (float)(dt * 4.0 > 1.0 ? 1.0 : dt * 4.0);

    /* 低速阈值：低于 0.4km/h 归零，避免浮点尾巴 */
    int sp = (int)(g_dyn_speed + 0.5f);
    if (sp < 1) sp = 0;
    int pw = (int)g_dyn_power;
    s->speed_kph = sp;
    s->power_w = pw;
    s->power_valid = 1;
}

static void build_stream(void) {
    sim_state_t s;
    load_state(&s);
    g_stream_len = 0;
    g_stream_off = 0;

    uint64_t now = mono_ms();
    apply_throttle_dynamics(&s, now);
    int phase_on = ((now / 350u) & 1u) == 0;
    int tl = s.hazard ? phase_on : (s.turn_left ? phase_on : 0);
    int tr = s.hazard ? phase_on : (s.turn_right ? phase_on : 0);

    unsigned char lamp[16] = {0};
    lamp[0] = s.abs_off ? 1 : 0;
    lamp[1] = s.abs_fault ? 1 : 0;
    lamp[3] = s.tcs ? 1 : 0;
    lamp[4] = (unsigned char)((s.ready & 3) << 6);
    lamp[6] = (unsigned char)((s.auto_lamp & 3) << 6);
    lamp[11] = (unsigned char)(((tl & 3) << 6) | ((tr & 3) << 4) |
                               ((s.big_light & 3) << 2) | (s.pos_light & 3));
    lamp[12] = (unsigned char)(s.high_beam & 3);
    lamp[14] = (unsigned char)((s.low_temp_warn & 3) << 4);
    append_frame(PROP_INDICATOR_LAMP, lamp, sizeof lamp);

    unsigned char pop[7] = {0};
    pop[2] = (unsigned char)((s.bsd_status & 3) << 2);
    pop[4] = (unsigned char)(((s.bsd_left & 3) << 2) | (s.bsd_right & 3));
    pop[5] = (unsigned char)(((s.fcw & 3) << 6) | ((s.rcw & 3) << 4));
    append_frame(PROP_PILOTLIGHT_POP, pop, sizeof pop);

    int speed_x10 = clamp(s.speed_kph * 10, 0, 2999);
    uint32_t speed_word = (uint32_t)speed_x10;
    int pwr_raw = s.power_valid ? (s.power_w * 10 + 300000) : -1;
    unsigned char info1[20] = {0};
    wr32(info1 + 0, speed_word);
    wr32(info1 + 4, (uint32_t)pwr_raw);
    wr32(info1 + 12, 0);
    wr32(info1 + 16, 0);
    append_frame(PROP_VEHICLE_INFO1, info1, sizeof info1);

    unsigned char info2[24] = {0};
    wr32(info2 + 0, 0);
    int raw_gear = 0;
    if (s.gear == 0) raw_gear = 1;
    else if (s.gear == 5) raw_gear = 2;
    else if (s.gear >= 1 && s.gear <= 4) raw_gear = 0;
    else raw_gear = s.gear;
    info2[4] = (unsigned char)(raw_gear & 0xff);
    info2[5] = (unsigned char)(s.auto_hold & 0xff);
    wr32(info2 + 8, (uint32_t)(s.range_km < 0 ? 0 : s.range_km));
    wr32(info2 + 12, 126u);
    append_frame(PROP_VEHICLE_INFO2, info2, sizeof info2);

    int dm;
    if (s.gear >= 1 && s.gear <= 3) dm = s.gear - 1;
    else dm = clamp(s.drive_mode, 0, 2);
    unsigned char info3[20] = {0};
    info3[0] = (unsigned char)dm;
    info3[1] = (unsigned char)dm;
    info3[2] = (unsigned char)clamp(s.bms_pct, 0, 100);
    info3[3] = (unsigned char)clamp(s.motor_temp_c, 0, 150);
    wr16(info3 + 9, (unsigned)clamp(s.battery_temp_c, 0, 65535));
    wr16(info3 + 11, (unsigned)clamp(s.voltage_x10, 0, 65535));
    wr16(info3 + 13, (unsigned)clamp(s.current_x10, 0, 65535));
    append_frame(PROP_VEHICLE_INFO3, info3, sizeof info3);

    unsigned char batt[16] = {0};
    batt[2] = (unsigned char)clamp(s.battery_pct, 0, 100);
    append_frame(PROP_POWER_BATTERY, batt, sizeof batt);

    unsigned char odo[24] = {0};
    wr32(odo + 0, (uint32_t)(s.odo_m < 0 ? 0 : s.odo_m));
    append_frame(PROP_TRIP_ODO, odo, sizeof odo);

    unsigned char trip[24] = {0};
    wr32(trip + 0, (uint32_t)(s.trip_m < 0 ? 0 : s.trip_m));
    wr32(trip + 16, (uint32_t)s.trip_h);
    wr32(trip + 20, (uint32_t)s.trip_min);
    append_frame(PROP_TRIP_1, trip, sizeof trip);

    unsigned char z8[8] = {0};
    unsigned char z10[10] = {0};
    append_frame(PROP_SET_ITEM1, z8, sizeof z8);
    append_frame(PROP_SET_ITEM2, z8, sizeof z8);
    append_frame(PROP_SET_ITEM3, z10, sizeof z10);
    append_frame(PROP_SET_ITEM4, z8, sizeof z8);
    append_frame(PROP_SET_ITEM6, z8, sizeof z8);
    g_last_build_ms = now;
}


/* ---------------- AE5i Sim Plugin ABI ---------------- */

static int cfcp_plugin_open(void **ctx_out, const char *path, int flags, mode_t mode) {
    (void)path; (void)flags; (void)mode;
    if (sim_mode() == 0) return -ENOENT;
    int n = __sync_add_and_fetch(&g_open_count, 1);
    int compat = sim_mode() == 2;
    int poison = (n > 1 && !compat) ? 1 : 0;
    if (n > 1 && compat) {
        sim_log("open #%d -> COMPAT primary (mode=2, no poisoning, interactive test)", n);
    }
    if (poison) {
        /* 实机上读信号线程往往晚于主线程首帧才被调度到；在 open 返回前加入延迟，让首帧先画出来。 */
        int delay_ms = 600;
        const char *ds = g_host ? g_host->getenv("AE5_CFCP_OOPS_DELAY_MS") : getenv("AE5_CFCP_OOPS_DELAY_MS");
        if (ds) delay_ms = atoi(ds);
        if (delay_ms < 0) delay_ms = 0;
        sim_log("open #%d -> POISON fd: delaying %d ms before returning (allow first frame)", n, delay_ms);
        if (delay_ms > 0) usleep((useconds_t)delay_ms * 1000u);
    }
    cfcp_ctx_t *ctx = (cfcp_ctx_t *)calloc(1, sizeof *ctx);
    if (!ctx) return -ENOMEM;
    ctx->poison = poison;
    *ctx_out = ctx;
    sim_log("open #%d -> %s (tid=%ld)", n, poison ? "POISON(private_data=NULL)" : "primary",
            (long)syscall(SYS_gettid));
    return 0;
}

static ssize_t cfcp_plugin_read(void *vctx, void *buf, size_t count) {
    cfcp_ctx_t *ctx = (cfcp_ctx_t *)vctx;
    if (!ctx) { errno = EBADF; return -1; }
    if (ctx->poison) { errno = EAGAIN; return -1; }
    if (g_stream_off >= g_stream_len) {
        uint64_t now = mono_ms();
        if (g_stream_len > 0 && now - g_last_build_ms < 80) {
            errno = EAGAIN;
            return -1;
        }
        build_stream();
    }
    size_t avail = g_stream_len - g_stream_off;
    if (avail == 0) { errno = EAGAIN; return -1; }
    size_t n = count < avail ? count : avail;
    memcpy(buf, g_stream + g_stream_off, n);
    g_stream_off += n;
    return (ssize_t)n;
}

static ssize_t cfcp_plugin_write(void *vctx, const void *buf, size_t count) {
    (void)vctx; (void)buf;
    return (ssize_t)count;
}

static void poison_oops(int fd, unsigned long req) {
    (void)fd;
    sim_log("ioctl req=0x%lx on POISON fd -> rcar-taurus-cfcp.ko NULL private_data, "
            "strb at offset 0x9 => simulated kernel oops (SIGSEGV)", req);
    signal(SIGSEGV, SIG_DFL);
    raise(SIGSEGV);
    syscall(SYS_exit_group, 139);
    for (;;) pause();
}

static int cfcp_plugin_ioctl(void *vctx, unsigned long request, void *arg) {
    cfcp_ctx_t *ctx = (cfcp_ctx_t *)vctx;
    if (!ctx) { errno = EBADF; return -1; }
    if (ctx->poison) {
        sim_log("ioctl poison req=0x%lx", request);
        if (request == IOCTL_CFCP_START) poison_oops(-1, request);
        errno = ENOTTY;
        return -1;
    }
    if (request == IOCTL_CFCP_START) {
        sim_log("ioctl primary START(0x4545) ok");
        return 0;
    }
    if (request == IOCTL_CFCP_TX) {
        sim_log("ioctl primary TX(0x4512) arg=%p", arg);
        return 0;
    }
    return 0;
}

static int cfcp_plugin_close(void *vctx) {
    free(vctx);
    return 0;
}

static int cfcp_plugin_init(const ae5i_sim_host_t *host) {
    g_host = host;
    if (host && host->state_dir) {
        snprintf(g_state_path, sizeof g_state_path, "%s/cfcp_state", host->state_dir);
        snprintf(g_log_path, sizeof g_log_path, "%s/cfcp-driver-sim.log", host->log_dir ? host->log_dir : "/tmp/sp/log");
    }
    sim_log("loaded pid=%ld mode=%d state=%s", (long)getpid(), sim_mode(), g_state_path);
    return 0;
}

static const ae5i_device_ops_t g_cfcp_devices[] = {
    {
        .path = CFCP_DEV,
        .priority = 100,
        .open = cfcp_plugin_open,
        .read = cfcp_plugin_read,
        .write = cfcp_plugin_write,
        .ioctl = cfcp_plugin_ioctl,
        .close = cfcp_plugin_close,
    },
};

static const ae5i_sim_plugin_v1_t g_cfcp_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "cfcp",
    .version = "1.0.0",
    .description = "CFCP vehicle signals frame generator + kernel-oops reproduction mode",
    .kind = AE5I_SIM_PLUGIN_DEVICE,
    .priority = 100,
    .init = cfcp_plugin_init,
    .devices = g_cfcp_devices,
    .device_count = sizeof(g_cfcp_devices) / sizeof(g_cfcp_devices[0]),
    .start = NULL,
    .shutdown = NULL,
};

AE5I_SIM_PLUGIN_DEFINE(g_cfcp_plugin)
