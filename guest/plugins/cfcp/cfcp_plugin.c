/* cfcp_plugin.c — /dev/cfmoto_cfcp 原厂驱动行为模拟插件（ABI v2）
 *
 * 定位：MCU/CFCP 协议桥，只负责把各硬件插件发布的命名信号打包成仪表读取的帧。
 * 不再内置油门动力学/电池/温度/ABS/TPMS 模型：
 *   switches  → switch.*
 *   hall      → hall.*
 *   controller→ ctrl.*
 *   battery   → battery.*
 *   thermals  → sensor.*
 *   abs_tcs   → chassis.*
 *   tpms      → tpms.*（保留在信号表供 VCU 页面/未来固件接口使用）
 *
 * 模式由 AE5_CFCP_SIM 控制：0=关闭，1=忠实复现二次 open 毒 fd + oops，2=兼容交互。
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
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "ae5i_sim_plugin.h"
#include "sim_common.h"
#include "cfcp_state.h"

#define CFCP_DEV "/dev/cfmoto_cfcp"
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
#define PROP_CRUISE_SHOCK 0x21709603u
#define PROP_FAULT_LIST   0x21709602u
#define PROP_POP_UP       0x21709605u

typedef struct {
    int poison;
    int netlink;
    int counted;
} cfcp_ctx_t;

static const ae5i_sim_host_t *g_host;
static char g_log_path[320] = "/tmp/sp/log/cfcp-driver-sim.log";
static int g_open_seq;
static int g_active_opens;
static unsigned char g_stream[8192];
static size_t g_stream_len, g_stream_off;
static uint64_t g_last_build_ms;
static unsigned g_read_calls, g_read_ok, g_tx_calls, g_nl_reads, g_nl_frames;
/* Stateful setItem1..4,6 with realistic non-zero defaults so vehicle_signals.c any_nonzero() accepts them. */
static unsigned char g_set_item1[8]  = { 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
static unsigned char g_set_item2[8]  = { 0x00, 0x01, 0x02, 0x40, 0x00, 0x00, 0x00, 0x00 };
static unsigned char g_set_item3[10] = { 0x01, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00 };
static unsigned char g_set_item4[8]  = { 0x50, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00 };
static unsigned char g_set_item6[8]  = { 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
/* Bumped on any host SET_ITEM write; netlink RX rebuilds the stream immediately so a stale
 * pre-write report is not delivered after the MCU accepted a new setting. */
static volatile unsigned g_set_gen;

static uint64_t mono_ms(void) { return sim_mono_ms(); }

static void raw_append(const char *path, const char *s, size_t n) {
    long fd = syscall(SYS_openat, AT_FDCWD, path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        syscall(SYS_write, (int)fd, s, (size_t)n);
        syscall(SYS_close, (int)fd);
    }
}

static void cfcp_log(const char *fmt, ...) {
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

static double sig(const char *name, double fb) {
    return g_host ? g_host->signal_get(name, fb) : fb;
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
static int iround(double v) { return (int)(v >= 0 ? v + 0.5 : v - 0.5); }

static void build_stream(void) {
    g_stream_len = 0;
    g_stream_off = 0;

    uint64_t now = mono_ms();
    static int s_prev_turn_any = 0;
    static uint64_t s_turn_on_ms = 0;

    int gear = clamp(iround(sig("switch.gear", 0.0)), 0, 5);
    int drive_mode = clamp(iround(sig("switch.drive_mode", 1.0)), 0, 3);
    int auto_hold = sig("switch.auto_hold", 0.0) > 0.5;
    int big_light = sig("switch.big_light", 1.0) > 0.5;
    int pos_light = sig("switch.pos_light", 1.0) > 0.5;
    int high_beam = sig("switch.high_beam", 0.0) > 0.5;
    int turn_left = sig("switch.turn_left", 0.0) > 0.5;
    int turn_right = sig("switch.turn_right", 0.0) > 0.5;
    int hazard = sig("switch.hazard", 0.0) > 0.5;
    int ready = clamp(iround(sig("switch.ready", 2.0)), 0, 3);
    int auto_lamp = clamp(iround(sig("switch.auto_lamp", 1.0)), 0, 3);

    int speed_kph = clamp(iround(sig("ctrl.speed_kph", 0.0)), 0, 500);
    int charging = sig("switch.charging", 0.0) > 0.5;
    int power_w = (charging && gear == 0)
                      ? iround(sig("battery.power_w", -450.0))
                      : iround(sig("ctrl.power_w", 0.0));
    int range_km = clamp(iround(sig("battery.range_km", 128.0)), 0, 9999);
    int bms_pct = clamp(iround(sig("battery.soc_pct", 76.0)), 0, 100);
    int battery_pct = bms_pct;
    int motor_temp_c = clamp(iround(sig("sensor.motor_c", 41.0)), 0, 150);
    int battery_temp_c = clamp(iround(sig("battery.temp_c", 32.0)), 0, 65535);
    int voltage_x10 = clamp(iround(sig("battery.voltage_v", 72.0) * 10.0), 0, 65535);
    int current_x10 = clamp(iround(sig("battery.current_a", 0.0) * 10.0), 0, 65535);

    int cruise = sig("ctrl.cruise_active", 0.0) > 0.5;
    int cruise_speed = clamp(iround(sig("ctrl.cruise_speed_kph", 0.0)), 0, 500);
    int abs_off = sig("chassis.abs_off", 0.0) > 0.5;
    int abs_fault = (sig("chassis.abs_fault", 0.0) > 0.5) || (sig("switch.abs_fault", 0.0) > 0.5);
    int tcs = sig("chassis.tcs_enabled", 1.0) > 0.5;
    int low_temp_warn = sig("sensor.low_temp_warn", 0.0) > 0.5;
    int bsd_left = clamp(iround(sig("radar.bsd_left", 0.0)), 0, 2);
    int bsd_right = clamp(iround(sig("radar.bsd_right", 0.0)), 0, 2);
    int bsd_status = clamp(iround(sig("radar.bsd_status", 1.0)), 0, 3);
    int fcw = clamp(iround(sig("radar.fcw", 0.0)), 0, 3);
    int rcw = clamp(iround(sig("radar.rcw", 0.0)), 0, 3);

    int turn_any = (hazard || turn_left || turn_right) ? 1 : 0;
    if (turn_any && !s_prev_turn_any) {
        s_turn_on_ms = now;
    }
    s_prev_turn_any = turn_any;
    int phase_on = turn_any ? ((((now - s_turn_on_ms) / 350u) & 1u) == 0) : 0;
    int tl = hazard ? phase_on : (turn_left ? phase_on : 0);
    int tr = hazard ? phase_on : (turn_right ? phase_on : 0);

    unsigned char lamp[16] = {0};
    lamp[0] = abs_off ? 1 : 0;
    lamp[1] = abs_fault ? 1 : 0;
    lamp[3] = tcs ? 1 : 0;
    lamp[4] = (unsigned char)((ready & 3) << 6);
    /* lamp[5] bit7:6 = LAMP_CruiseControl（官方 indicator_lamp 表） */
    lamp[5] = (unsigned char)((cruise ? 1 : 0) << 6);
    lamp[6] = (unsigned char)((auto_lamp & 3) << 6);
    /* lamp[8] bits5-4 = charging_lamp（官方 indicator_lamp 表） */
    lamp[8] = (unsigned char)((charging ? 1 : 0) << 4);
    lamp[11] = (unsigned char)(((tl & 3) << 6) | ((tr & 3) << 4) |
                               ((big_light & 3) << 2) | (pos_light & 3));
    lamp[12] = (unsigned char)(high_beam & 3);
    lamp[14] = (unsigned char)((low_temp_warn & 3) << 4);
    append_frame(PROP_INDICATOR_LAMP, lamp, sizeof lamp);

    unsigned char pop[7] = {0};
    pop[2] = (unsigned char)((bsd_status & 3) << 2);
    pop[3] = (unsigned char)(cruise ? 1 : 0); /* SHOW_ACC_DEST_SPEED */
    pop[4] = (unsigned char)(((bsd_left & 3) << 2) | (bsd_right & 3));
    pop[5] = (unsigned char)(((fcw & 3) << 6) | ((rcw & 3) << 4));
    append_frame(PROP_PILOTLIGHT_POP, pop, sizeof pop);

    int speed_x10 = clamp(speed_kph * 10, 0, 5000);
    /* GD32 high-16-bit raw wheel sample: (speed_x10 >= 250) ? (speed_x10 + 1) : 0 */
    uint32_t hi = (speed_x10 >= 250) ? (uint32_t)(speed_x10 + 1) : 0u;
    uint32_t speed_word = ((hi & 0xFFFFu) << 16) | ((uint32_t)speed_x10 & 0xFFFFu);
    int pwr_raw = power_w * 10 + 300000;
    unsigned char info1[20] = {0};
    wr32(info1 + 0, speed_word);
    wr32(info1 + 4, (uint32_t)pwr_raw);
    wr32(info1 + 12, 0);
    wr32(info1 + 16, 0);
    append_frame(PROP_VEHICLE_INFO1, info1, sizeof info1);

    unsigned char info2[24] = {0};
    wr32(info2 + 0, 0);
    int raw_gear;
    if (gear == 0) raw_gear = 1;       /* P */
    else if (gear == 5) raw_gear = 2;  /* R */
    else raw_gear = 3;                 /* D: official drive UI */
    info2[4] = (unsigned char)(raw_gear & 0xff);
    info2[5] = (unsigned char)(auto_hold & 0xff);
    wr32(info2 + 8, (uint32_t)range_km);
    wr32(info2 + 12, 126u);
    append_frame(PROP_VEHICLE_INFO2, info2, sizeof info2);

    /* Official drive_mode enum: 0 ECO, 1 SPORT, 2 STREET, 3 ASSIST.
       Host gearOrder: 4 ASSIST, 1 ECO, 2 STREET, 3 SPORT. */
    int dm;
    switch (gear) {
    case 1: dm = 0; break;
    case 2: dm = 2; break;
    case 3: dm = 1; break;
    case 4: dm = 3; break;
    default: dm = drive_mode; break;
    }
    unsigned char info3[20] = {0};
    info3[0] = (unsigned char)dm;
    info3[1] = (unsigned char)dm;
    info3[2] = (unsigned char)bms_pct;
    info3[3] = (unsigned char)motor_temp_c;
    wr16(info3 + 9, (unsigned)battery_temp_c);
    wr16(info3 + 11, (unsigned)voltage_x10);
    wr16(info3 + 13, (unsigned)current_x10);
    append_frame(PROP_VEHICLE_INFO3, info3, sizeof info3);

    unsigned char batt[16] = {0};
    batt[2] = (unsigned char)clamp(battery_pct, 0, 100);
    append_frame(PROP_POWER_BATTERY, batt, sizeof batt);

    int odo_m = iround(sig("vehicle.odo_m", 2609000.0));
    int trip_m = iround(sig("vehicle.trip_m", 100.0));
    int trip_h = iround(sig("vehicle.trip_h", 0.0));
    int trip_min = iround(sig("vehicle.trip_min", 25.0));
    unsigned char odo[24] = {0};
    wr32(odo + 0, (uint32_t)(odo_m < 0 ? 0 : odo_m));
    append_frame(PROP_TRIP_ODO, odo, sizeof odo);

    unsigned char trip[24] = {0};
    wr32(trip + 0, (uint32_t)(trip_m < 0 ? 0 : trip_m));
    wr32(trip + 16, (uint32_t)trip_h);
    wr32(trip + 20, (uint32_t)trip_min);
    append_frame(PROP_TRIP_1, trip, sizeof trip);

    /* cruise_shock_level 0x21709603：payload[0..1] = 定速目标车速 (u16, km/h, 大端) */
    unsigned char cruise_p[8] = {0};
    unsigned cs = (unsigned)(cruise ? cruise_speed : 0);
    cruise_p[0] = (unsigned char)((cs >> 8) & 0xff);
    cruise_p[1] = (unsigned char)(cs & 0xff);
    append_frame(PROP_CRUISE_SHOCK, cruise_p, sizeof cruise_p);

    /* 转向灯/双闪是 350ms 半周期相位，必须被 50ms UI 轮询稳定采到。16 帧顺序流里
     * indicator_lamp 每周期只出现一次（3ms/帧≈48ms，QEMU 下更慢会到 ~70ms，造成
     * 250/450ms 级采样抖动）。周期中点再补发一帧同快照 indicator_lamp，使指示帧
     * 更新间隔减半，UI 50ms 采样基本落在 300-400ms 量化格内。 */
    append_frame(PROP_INDICATOR_LAMP, lamp, sizeof lamp);

    append_frame(PROP_SET_ITEM1, g_set_item1, sizeof g_set_item1);
    append_frame(PROP_SET_ITEM2, g_set_item2, sizeof g_set_item2);
    append_frame(PROP_SET_ITEM3, g_set_item3, sizeof g_set_item3);
    append_frame(PROP_SET_ITEM4, g_set_item4, sizeof g_set_item4);
    append_frame(PROP_SET_ITEM6, g_set_item6, sizeof g_set_item6);

    /* 故障注入帧：0x21709602 fault_list (12B) & 0x21709605 pop_up (8B) */
    unsigned char fl[12] = {0};
    if (sig("fault.mcu_uv", 0.0) > 0.5)   fl[0] |= (1u << 2);
    if (sig("fault.throttle", 0.0) > 0.5) fl[1] |= (1u << 5);
    if (sig("fault.bms_ot", 0.0) > 0.5)   fl[7] |= (1u << 6);
    append_frame(PROP_FAULT_LIST, fl, sizeof fl);

    unsigned char pu[8] = {0};
    if (sig("fault.sidestand", 0.0) > 0.5) pu[0] |= (1u << 1);
    if (sig("fault.seat", 0.0) > 0.5)      pu[1] |= (1u << 4);
    if (sig("fault.tcs", 0.0) > 0.5)       pu[3] |= (1u << 4);
    append_frame(PROP_POP_UP, pu, sizeof pu);

    g_last_build_ms = now;
}

/* ---------------- AE5i Sim Plugin ABI ---------------- */

static int cfcp_plugin_open(void **ctx_out, const char *path, int flags, mode_t mode) {
    (void)flags; (void)mode;
    if (sim_mode() == 0) return -ENOENT;
    if (path && strncmp(path, "@netlink:", 9) == 0) {
        cfcp_ctx_t *nctx = (cfcp_ctx_t *)calloc(1, sizeof *nctx);
        if (!nctx) return -ENOMEM;
        nctx->netlink = 1;
        nctx->counted = 0;
        *ctx_out = nctx;
        cfcp_log("netlink RX socket open path=%s (tid=%ld)", path, (long)syscall(SYS_gettid));
        return 0;
    }
    int seq = __sync_add_and_fetch(&g_open_seq, 1);
    int refs = cfcp_open_ref(&g_active_opens);
    int compat = sim_mode() == 2;
    int poison = cfcp_open_should_poison(refs, compat);
    if (refs > 1 && compat) {
        cfcp_log("open #%d -> COMPAT primary (mode=2, active=%d, no poisoning, interactive test)", seq, refs);
    }
    if (poison) {
        int delay_ms = 600;
        const char *ds = g_host ? g_host->getenv("AE5_CFCP_OOPS_DELAY_MS") : getenv("AE5_CFCP_OOPS_DELAY_MS");
        if (ds) delay_ms = atoi(ds);
        if (delay_ms < 0) delay_ms = 0;
        cfcp_log("open #%d -> POISON fd: delaying %d ms before returning (allow first frame, active=%d)",
                 seq, delay_ms, refs);
        if (delay_ms > 0) usleep((useconds_t)delay_ms * 1000u);
    }
    cfcp_ctx_t *ctx = (cfcp_ctx_t *)calloc(1, sizeof *ctx);
    if (!ctx) {
        (void)cfcp_close_unref(&g_active_opens);
        return -ENOMEM;
    }
    ctx->poison = poison;
    ctx->counted = 1;
    *ctx_out = ctx;
    /* Keep the exact "open #N -> POISON" marker consumed by boot_regression. */
    cfcp_log("open #%d -> %s (tid=%ld, active=%d)", seq, poison ? "POISON(private_data=NULL)" : "primary",
            (long)syscall(SYS_gettid), refs);
    return 0;
}

static ssize_t cfcp_plugin_read(void *vctx, void *buf, size_t count) {
    cfcp_ctx_t *ctx = (cfcp_ctx_t *)vctx;
    if (!ctx) { errno = EBADF; return -1; }
    unsigned rc = __sync_add_and_fetch(&g_read_calls, 1);
    if (ctx->poison) { errno = EAGAIN; return -1; }
    if (ctx->netlink) {
        /* Blocking netlink RX: pace frames like real kernel delivery so rxMsg
           does not spin at 100% CPU on the single-core guest.
         *
         * 16 帧流原来 15ms/帧 = ~240ms 才轮到一次 indicator_lamp，转向灯
         * 350ms 半周期被混叠采样成不规则闪烁（看起来频率不对）。改为 3ms/帧
         * (~51ms/cycle，且中途补发一帧 indicator_lamp) 且最多 20ms 重建快照；QT 侧 50ms poll 即可稳定看到 350ms
         * 半周期，不再把模拟器采样问题当成固件问题。 */
        struct timespec ts = {0, 3 * 1000 * 1000};
        nanosleep(&ts, NULL);
        static uint64_t s_nl_last_build_ms;
        static unsigned s_nl_seen_gen;
        uint64_t now = mono_ms();
        unsigned gen = __sync_add_and_fetch(&g_set_gen, 0);
        if (g_stream_len == 0 || now - s_nl_last_build_ms >= 20 || gen != s_nl_seen_gen) {
            build_stream();
            s_nl_last_build_ms = now;
            s_nl_seen_gen = gen;
        }
        /* Return one complete CFCP frame per read (kernel netlink datagram semantics). */
        unsigned nframes = 0, scan = 0;
        while (scan + 4 <= g_stream_len) {
            unsigned fl = (unsigned)g_stream[scan] | ((unsigned)g_stream[scan + 1] << 8);
            if (fl < FRAME_HDR || scan + fl > g_stream_len) break;
            nframes++; scan += fl;
        }
        if (nframes == 0) { errno = EAGAIN; return -1; }
        unsigned sel = g_nl_frames % nframes;
        unsigned off = 0, idx = 0;
        while (idx < sel) {
            unsigned fl = (unsigned)g_stream[off] | ((unsigned)g_stream[off + 1] << 8);
            off += fl; idx++;
        }
        unsigned flen = (unsigned)g_stream[off] | ((unsigned)g_stream[off + 1] << 8);
        if (flen < FRAME_HDR || off + flen > g_stream_len) { errno = EAGAIN; return -1; }
        size_t n = flen < count ? (size_t)flen : count;
        if (n < flen) { errno = EMSGSIZE; return -1; }
        memcpy(buf, g_stream + off, n);
        g_nl_frames++;
        g_nl_reads++;
        if (g_nl_reads <= 3) {
            unsigned prop = (unsigned)g_stream[off+16] | ((unsigned)g_stream[off+17]<<8) |
                            ((unsigned)g_stream[off+18]<<16) | ((unsigned)g_stream[off+19]<<24);
            cfcp_log("netlink read #%u -> %zu bytes prop=0x%x (frame %u/%u)", g_nl_reads, n, prop, sel + 1, nframes);
        }
        return (ssize_t)n;
    }
    if (g_stream_off >= g_stream_len) {
        uint64_t now = mono_ms();
        if (g_stream_len > 0 && now - g_last_build_ms < 80) {
            errno = EAGAIN;
            if (rc <= 5 || rc % 100 == 0) cfcp_log("read #%u count=%zu -> EAGAIN (throttle)", rc, count);
            return -1;
        }
        build_stream();
    }
    size_t avail = g_stream_len - g_stream_off;
    if (avail == 0) { errno = EAGAIN; return -1; }
    size_t n = count < avail ? count : avail;
    memcpy(buf, g_stream + g_stream_off, n);
    g_stream_off += n;
    unsigned okc = __sync_add_and_fetch(&g_read_ok, 1);
    if (rc <= 5 || rc % 100 == 0) cfcp_log("read #%u count=%zu -> %zu (ok=%u)", rc, count, n, okc);
    return (ssize_t)n;
}
static ssize_t cfcp_plugin_write(void *vctx, const void *buf, size_t count) {
    (void)vctx; (void)buf;
    return (ssize_t)count;
}

static void poison_oops(int fd, unsigned long req) {
    (void)fd;
    cfcp_log("ioctl req=0x%lx on POISON fd -> rcar-taurus-cfcp.ko NULL private_data, "
            "strb at offset 0x9 => simulated kernel oops (SIGSEGV)", req);
    signal(SIGSEGV, SIG_DFL);
    raise(SIGSEGV);
    syscall(SYS_exit_group, 139);
    for (;;) pause();
}

static uint8_t cfcp_checksum(const unsigned char *buf, size_t len) {
    uint8_t sum = 0;
    for (size_t i = 0; i < len; ++i) sum = (uint8_t)(sum + buf[i]);
    return (uint8_t)(~sum);
}

static void cfcp_record_set_item(unsigned prop, const unsigned char *pl, unsigned blen) {
    int touched = 0;
    if (prop == PROP_SET_ITEM1 && blen <= sizeof g_set_item1) { memcpy(g_set_item1, pl, blen); touched = 1; }
    else if (prop == PROP_SET_ITEM2 && blen <= sizeof g_set_item2) {
        memcpy(g_set_item2, pl, blen);
        touched = 1;
        if (blen >= 2 && g_host) {
            g_host->signal_set("cfcp.tcs_cmd", (double)(g_set_item2[1] ? 1 : 0));
        }
    }
    else if (prop == PROP_SET_ITEM3 && blen <= sizeof g_set_item3) { memcpy(g_set_item3, pl, blen); touched = 1; }
    else if (prop == PROP_SET_ITEM4 && blen <= sizeof g_set_item4) { memcpy(g_set_item4, pl, blen); touched = 1; }
    else if (prop == PROP_SET_ITEM6 && blen <= sizeof g_set_item6) { memcpy(g_set_item6, pl, blen); touched = 1; }
    if (touched) __sync_add_and_fetch(&g_set_gen, 1);
}

/* 通过 pipe 写入验证用户指针前 n 字节可读：成功即说明 copy_from_user 能成功；EFAULT 对应
 * 内核 copy_from_user 失败。不直接解引用坏指针，避免模拟器进程被 SIGSEGV 误杀。 */
static int cfcp_user_readable(const void *arg, size_t n) {
    if (!arg || n == 0) return 0;
    int p[2];
    if (pipe(p) != 0) return 0;
    ssize_t w = write(p[1], arg, n); /* 0x208 字节 << 管道容量，不会阻塞 */
    close(p[0]);
    close(p[1]);
    return w == (ssize_t)n;
}

static int cfcp_handle_tx(cfcp_ctx_t *ctx, unsigned long request, void *arg) {
    unsigned tc = __sync_add_and_fetch(&g_tx_calls, 1);
    const unsigned char *fp = (const unsigned char *)arg;
    /* 原厂驱动 TX(0x4512/0x4522/0x4532) 走 copy_from_user：空指针、野指针、或缓冲区不足 0x44
     * 字节跨入未映射页都会返回 -EFAULT，而不是内核 oops。这里用 pipe 写入校验用户缓冲可读，
     * 不可读时不访问，避免插件所在的 Launcher/探针进程 SIGSEGV。 */
    if (!cfcp_user_readable(fp, FRAME_HDR)) {
        cfcp_log("ioctl %s TX(0x%lx) arg=%p unreadable -> EFAULT", ctx->poison ? "poison" : "primary", request, arg);
        errno = EFAULT;
        return -1;
    }
    unsigned prop = (unsigned)fp[16] | ((unsigned)fp[17] << 8) | ((unsigned)fp[18] << 16) | ((unsigned)fp[19] << 24);
    unsigned blen = (unsigned)fp[48] | ((unsigned)fp[49] << 8) | ((unsigned)fp[50] << 16) | ((unsigned)fp[51] << 24);
    if (blen > 1024) {
        cfcp_log("ioctl %s TX(0x%lx) illegal payload blen=%u (ignored, not copied)", ctx->poison ? "poison" : "primary", request, blen);
    } else if (blen > 0) {
        /* 载荷同样来自用户态：不可读（未映射/截断）→ 原厂 copy_from_user 失败返回 -EFAULT */
        if (!cfcp_user_readable(fp + FRAME_HDR, blen)) {
            cfcp_log("ioctl %s TX(0x%lx) payload arg=%p blen=%u unreadable -> EFAULT",
                     ctx->poison ? "poison" : "primary", request, (const void *)(fp + FRAME_HDR), blen);
            errno = EFAULT;
            return -1;
        }
        cfcp_record_set_item(prop, fp + FRAME_HDR, blen);
    }
    cfcp_log("ioctl %s TX(0x%lx) #%u arg=%p prop=0x%x blen=%u", ctx->poison ? "poison" : "primary",
            request, tc, arg, prop, blen);
    return 0;
}

static int cfcp_plugin_ioctl(void *vctx, unsigned long request, void *arg) {
    cfcp_ctx_t *ctx = (cfcp_ctx_t *)vctx;
    if (!ctx) { errno = EBADF; return -1; }
    switch (cfcp_classify_ioctl(request)) {
    /* Real rcar-taurus-cfcp.ko (0x10028.c): ioctl(0x4544) does NOT dereference private_data,
     * so it succeeds even on a poison/secondary fd (critical for zlink-rescue). */
    case CFCP_IOCTL_CLASS_UPGRADE: {
        const unsigned char *fp = (const unsigned char *)arg;
        /* 原厂驱动先用 copy_from_user 读帧：NULL/野指针/不可读 → -EFAULT（不能直接解引用，
         * 否则插件所在进程会吃 SIGSEGV，而不是像驱动那样返回错误）。帧头/帧尾/校验和共访问前 20 字节。 */
        if (!cfcp_user_readable(fp, 20)) {
            cfcp_log("ioctl UPGRADE(0x4544) arg=%p unreadable -> EFAULT", arg);
            errno = EFAULT;
            return -1;
        }
        if (fp[0] != 0xfe || fp[1] != 0x5a || fp[2] != 0xaa || fp[3] != 0xa5 ||
            fp[17] != 0xa5 || fp[18] != 0x55 || fp[19] != 0x5a) {
            cfcp_log("ioctl UPGRADE(0x4544) bad frame markers");
            errno = EINVAL;
            return -1;
        }
        uint8_t want = cfcp_checksum(fp + 4, 12);
        if (fp[16] != want) {
            cfcp_log("ioctl UPGRADE(0x4544) bad checksum got=0x%02x want=0x%02x", fp[16], want);
            errno = EINVAL;
            return -1;
        }
        if (g_host) g_host->signal_set("ota.upgrade_triggered", 1.0);
        {
            long tfd = syscall(SYS_openat, AT_FDCWD, "/tmp/sp/ota.trigger.tmp",
                               O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (tfd >= 0) {
                static const char msg[] = "GEMINI_PACK.BIN\n";
                (void)syscall(SYS_write, (int)tfd, msg, sizeof(msg) - 1);
                (void)syscall(SYS_close, (int)tfd);
                (void)rename("/tmp/sp/ota.trigger.tmp", "/tmp/sp/ota.trigger");
            }
        }
        cfcp_log("ioctl UPGRADE(0x4544) ok (poison=%d) -> ota.upgrade_triggered=1 + ota.trigger", ctx->poison);
        return 0;
    }
    case CFCP_IOCTL_CLASS_START:
        if (ctx->poison) {
            cfcp_log("ioctl poison req=0x%lx", request);
            poison_oops(-1, request);
        }
        cfcp_log("ioctl primary START(0x4545) ok");
        return 0;
    case CFCP_IOCTL_CLASS_START_COPY: {
        /* 0x4566（rcar-taurus-cfcp.ko 0x2a..0x92）：先 copy_from_user(0x208)；失败 -EFAULT 且
         * 不触碰 private_data；成功后与 0x4545 共用 private_data(+9)=1 分支，毒 fd 同样 oops。 */
        if (!cfcp_user_readable(arg, 0x208)) {
            cfcp_log("ioctl %s 0x%lx copy_from_user(0x208) failed -> EFAULT",
                     ctx->poison ? "poison" : "primary", request);
            errno = EFAULT;
            return -1;
        }
        if (ctx->poison) {
            cfcp_log("ioctl poison req=0x%lx (0x4566 copy ok)", request);
            poison_oops(-1, request);
        }
        cfcp_log("ioctl primary 0x4566 copy ok -> private_data+9=1");
        return 0;
    }
    case CFCP_IOCTL_CLASS_TX:
        /* TX path in the real driver only touches the user header/payload and signal globals,
         * not file->private_data; it is therefore allowed on a poison fd too. */
        return cfcp_handle_tx(ctx, request, arg);
    default:
        /* Real driver falls through to the invalid-cmd printk path and returns 0. */
        cfcp_log("ioctl %s invalid cmd(0x%lx) -> 0 (real driver invalid-cmd path)",
                 ctx->poison ? "poison" : "primary", request);
        return 0;
    }
}

static int cfcp_plugin_close(void *vctx) {
    cfcp_ctx_t *ctx = (cfcp_ctx_t *)vctx;
    if (!ctx) return 0;
    if (ctx->counted) {
        int left = cfcp_close_unref(&g_active_opens);
        cfcp_log("close (poison=%d) active=%d", ctx->poison, left);
    }
    free(ctx);
    return 0;
}

static int cfcp_plugin_init(const ae5i_sim_host_t *host) {
    g_host = host;
    if (g_host) {
        g_host->signal_set("cfcp.tcs_cmd", (double)(g_set_item2[1] ? 1 : 0));
    }
    if (host && host->state_dir) {
        snprintf(g_log_path, sizeof g_log_path, "%s/cfcp-driver-sim.log", host->log_dir ? host->log_dir : "/tmp/sp/log");
    }
    cfcp_log("loaded pid=%ld mode=%d (signal-driven MCU/CFCP bridge)", (long)getpid(), sim_mode());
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
    {
        /* Official libapis CfcpControl uses AF_NETLINK/SOCK_DGRAM proto 22 for RX frames. */
        .path = "@netlink:22",
        .priority = 101,
        .open = cfcp_plugin_open,
        .read = cfcp_plugin_read,
        .write = cfcp_plugin_write,
        .ioctl = cfcp_plugin_ioctl,
        .close = cfcp_plugin_close,
    },
};

static const ae5i_sim_plugin_t g_cfcp_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "cfcp",
    .version = "2.0.0",
    .description = "CFCP device protocol bridge: packs plugin signal registry into vehicle frames; oops mode reproduces qt-ui crash",
    .kind = AE5I_SIM_PLUGIN_DEVICE,
    .priority = 100,
    .init = cfcp_plugin_init,
    .devices = g_cfcp_devices,
    .device_count = sizeof(g_cfcp_devices) / sizeof(g_cfcp_devices[0]),
    .start = NULL,
    .shutdown = NULL,
};

AE5I_SIM_PLUGIN_DEFINE(g_cfcp_plugin)
