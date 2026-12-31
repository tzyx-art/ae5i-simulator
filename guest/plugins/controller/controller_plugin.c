/* controller_plugin.c — 电机控制器（VCU 动力域）行为模型插件
 * 消费：hall.throttle_pct / hall.brake_pct / switch.gear / switch.drive_mode
 * 输出：ctrl.speed_kph / ctrl.power_w / ctrl.rpm / ctrl.dc_current_a /
 *       ctrl.phase_current_a / ctrl.torque_nm / ctrl.max_speed_kph / ctrl.max_power_w
 *       ctrl.max_speed_limit_kph / ctrl.max_rpm / ctrl.max_phase_current_a /
 *       ctrl.max_dc_current_a / ctrl.working_voltage_v
 * 说明：按 AE5i Pro 公开参数做物理近似（不是原厂标定）：
 *   整车 72V / 1100W 额定 / 1700W 峰值 / 47 km/h / 轮毂电机 540rpm@45km/h
 *   （rpm_per_kph=12）；电池端功率 =（滚阻 + 风阻 + 加速惯量）/ 传动效率 + 附件功耗。
 *   25 km/h 平地匀速约 0.4 kW；47 km/h 约 1.5 kW，避免旧版“油门百分比 × 档位最大功率”
 *   造成的 25 km/h 显示 1.8 kW 失真。
 * 参数实时来自 /tmp/sp/config/controller.conf（Host「控制器」页可改）：
 *   max_speed_kph / max_rpm / max_phase_current_a / max_dc_current_a / working_voltage_v
 *   以及可选物理参数：vehicle_mass_kg / crr / cda / drivetrain_eff / accessory_power_w
 */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static double g_speed, g_power;
static double g_wheel_rpm_per_kph; /* 轮毂直驱：45 km/h ≈ 540 rpm → 12 rpm/(km/h) */
static double g_nominal_voltage;
/* 定速巡航状态机：物理开关 switch.cruise=1 请求保持，捕获当前车速为目标；
 * 刹车/换挡/驻车/倒车自动解除；转把拧起时临时接管，松回转把后恢复巡航目标。 */
static int g_cruise_active;
static double g_cruise_speed;

/* 可实时修改的控制器参数 */
typedef struct {
    double max_speed_kph;      /* S 档最高车速 */
    double max_rpm;            /* 电机最高转速 */
    double max_phase_current_a;/* 相电流上限 */
    double max_dc_current_a;   /* 母线电流上限 */
    double working_voltage_v;  /* 工作电压 */
    double vehicle_mass_kg;    /* 人+车总质量（AE5i Pro 整备约 120kg + 75kg） */
    double crr;                /* 滚动阻力系数 */
    double cda;                /* 迎风面积 × 风阻系数 m^2 */
    double drivetrain_eff;     /* 电机+控制器效率 */
    double accessory_power_w;  /* 灯光/仪表/控制器静态功耗 */
} ctrl_cfg_t;

#define TORQUE_PER_PHASE_NM 2.8  /* 轮毂电机等效轮端扭矩系数，确保默认 23A 相电流起步加速自然（0→40km/h ~7s） */
static ctrl_cfg_t g_cfg;

static void ctrl_cfg_load(void) {
    g_cfg.max_speed_kph = sim_cfg(g_host, "controller", "max_speed_kph", 47.0);
    g_cfg.max_rpm = sim_cfg(g_host, "controller", "max_rpm", 600.0);
    g_cfg.max_phase_current_a = sim_cfg(g_host, "controller", "max_phase_current_a", 23.0);
    g_cfg.max_dc_current_a = sim_cfg(g_host, "controller", "max_dc_current_a", 35.0);
    g_cfg.working_voltage_v = sim_cfg(g_host, "controller", "working_voltage_v", 72.0);
    g_cfg.vehicle_mass_kg = sim_cfg(g_host, "controller", "vehicle_mass_kg", 195.0);
    g_cfg.crr = sim_cfg(g_host, "controller", "crr", 0.015);
    g_cfg.cda = sim_cfg(g_host, "controller", "cda", 0.65);
    g_cfg.drivetrain_eff = sim_cfg(g_host, "controller", "drivetrain_eff", 0.85);
    g_cfg.accessory_power_w = sim_cfg(g_host, "controller", "accessory_power_w", 15.0);
    if (g_cfg.max_speed_kph < 5.0) g_cfg.max_speed_kph = 5.0;
    if (g_cfg.max_speed_kph > 300.0) g_cfg.max_speed_kph = 300.0;
    if (g_cfg.max_rpm < 100.0) g_cfg.max_rpm = 100.0;
    if (g_cfg.max_rpm > 2000.0) g_cfg.max_rpm = 2000.0;
    if (g_cfg.max_phase_current_a < 5.0) g_cfg.max_phase_current_a = 5.0;
    if (g_cfg.max_phase_current_a > 1000.0) g_cfg.max_phase_current_a = 1000.0;
    if (g_cfg.max_dc_current_a < 5.0) g_cfg.max_dc_current_a = 5.0;
    if (g_cfg.max_dc_current_a > 1000.0) g_cfg.max_dc_current_a = 1000.0;
    if (g_cfg.working_voltage_v < 12.0) g_cfg.working_voltage_v = 12.0;
    if (g_cfg.vehicle_mass_kg < 40.0) g_cfg.vehicle_mass_kg = 40.0;
    if (g_cfg.vehicle_mass_kg > 500.0) g_cfg.vehicle_mass_kg = 500.0;
    if (g_cfg.crr < 0.004) g_cfg.crr = 0.004;
    if (g_cfg.crr > 0.08) g_cfg.crr = 0.08;
    if (g_cfg.cda < 0.25) g_cfg.cda = 0.25;
    if (g_cfg.cda > 2.0) g_cfg.cda = 2.0;
    if (g_cfg.drivetrain_eff < 0.3) g_cfg.drivetrain_eff = 0.3;
    if (g_cfg.drivetrain_eff > 1.0) g_cfg.drivetrain_eff = 1.0;
    if (g_cfg.accessory_power_w < 0.0) g_cfg.accessory_power_w = 0.0;
}

static double effective_sport_speed(void) {
    double by_rpm = g_cfg.max_rpm / (g_wheel_rpm_per_kph > 1.0 ? g_wheel_rpm_per_kph : 80.0);
    return g_cfg.max_speed_kph < by_rpm ? g_cfg.max_speed_kph : by_rpm;
}

static double gear_max_speed(int gear) {
    double sport = effective_sport_speed(); /* AE5i Pro 默认 47 km/h */
    switch (gear) {
    case 4: return fmin(12.0, sport); /* A 助力推行 */
    case 1: return fmin(30.0, sport); /* E 经济 */
    case 2: return fmin(40.0, sport); /* D 街道 */
    case 3: return sport;             /* S 运动 */
    case 5: return fmin(7.0, sport);  /* R 倒车 */
    default: return 0.0;              /* P 驻车 */
    }
}

static void *controller_thread(void *unused) {
    (void)unused;
    uint64_t last = sim_mono_ms();
    int tick = 0;
    for (;;) {
        usleep(50000);
        if ((tick++ % 5) == 0) ctrl_cfg_load();
        uint64_t now = sim_mono_ms();
        double dt = (double)(now - last) / 1000.0;
        last = now;
        if (dt <= 0.0) continue;
        if (dt > 0.5) dt = 0.5;

        int gear = (int)llround(g_host->signal_get("switch.gear", 0.0));
        int drive_mode = (int)llround(g_host->signal_get("switch.drive_mode", 1.0));
        int thr = (int)llround(g_host->signal_get("hall.throttle_pct", 0.0));
        int brk = (int)llround(g_host->signal_get("hall.brake_pct", 0.0));
        if (thr < 0) thr = 0;
        if (thr > 100) thr = 100;
        if (gear < 0) gear = 0;
        if (gear > 5) gear = 5;

        double max_speed = gear_max_speed(gear);
        /* 峰值功率由物理上限实时推导（不再写死档位功率）：
         *   min(母线电压 × 母线电流上限, 峰值相电流 × 额定扭矩系数 × 最高转速 / 效率)
         * 默认 72V/35A、23A 相电流、600rpm、效率 0.85 时恰为 ≈1700W（对应官方 1700W 峰值）。
         * 调大相电流/母线电流/转速/电压即可让改装控制器突破原厂 50km/h 转速与功率天花板。 */
        double torque_cap_sys = g_cfg.max_phase_current_a * TORQUE_PER_PHASE_NM;
        double omega_rpm_max = g_cfg.max_rpm * 2.0 * 3.141592653589793 / 60.0;
        double phase_power_cap_sys = torque_cap_sys * omega_rpm_max / g_cfg.drivetrain_eff;
        double dc_power_cap_sys = g_cfg.working_voltage_v * g_cfg.max_dc_current_a;
        double max_power = fmin(dc_power_cap_sys, phase_power_cap_sys);
        int cruise_req = g_host->signal_get("switch.cruise", 0.0) > 0.5;
        if (brk > 0 || gear == 0 || gear == 5) {
            g_cruise_active = 0;
        } else if (!cruise_req) {
            g_cruise_active = 0;
        } else if (!g_cruise_active) {
            /* 与实车一致：车速过低不能进入巡航，其余捕获当前车速作为目标。 */
            if (g_speed >= 8.0) {
                g_cruise_active = 1;
                g_cruise_speed = g_speed;
            }
        }
        if (g_cruise_active) {
            if (g_cruise_speed > max_speed) g_cruise_speed = max_speed;
            if (g_cruise_speed < 5.0) g_cruise_active = 0;
        }
        int eff_thr = (brk > 0) ? 0 : thr;
        double eff = (double)eff_thr / 100.0;
        if (eff < 0.04) eff = 0.0; /* 转把死区 */
        double target_speed;
        if (g_cruise_active && eff == 0.0) {
            /* 转把已回零：控制器按巡航目标车速输出功率。 */
            target_speed = g_cruise_speed;
            eff = max_speed > 1.0 ? target_speed / max_speed : 0.0;
            if (eff > 1.0) eff = 1.0;
        } else if (g_cruise_active) {
            /* 巡航中拧转把：转把目标临时接管（不超过当前档位最高速）。 */
            target_speed = max_speed * eff;
        } else {
            target_speed = max_speed * eff;
        }
        /* 母线电流上限：P_max = U_work * I_dc_max */
        double dc_power_cap = g_cfg.working_voltage_v * g_cfg.max_dc_current_a;
        /* 相电流上限：按当前转速换算可输出机械功率，再除以传动效率换算到电池端 */
        double est_rpm = fmax(fabs(g_speed) * g_wheel_rpm_per_kph, g_wheel_rpm_per_kph * 0.5);
        double est_omega = est_rpm * 2.0 * 3.141592653589793 / 60.0;
        double torque_cap = g_cfg.max_phase_current_a * TORQUE_PER_PHASE_NM;
        double phase_power_cap = torque_cap * est_omega / g_cfg.drivetrain_eff;
        double power_cap = fmin(dc_power_cap, phase_power_cap);

        /* 真实纵向动力学：
         *   母线电流 × 工作电压 → 决定电功率上限 P_dc_cap 与极速天花板（P_wheel_cap = F_drag(v) * v）；
         *   相电流上限 → 决定低速最大驱动扭矩/加速度 F_phase_cap。
         * 不再无视功率墙直接一阶插值逼近 max_speed_kph（例如 72V×58A 无法骑到几百 km/h）。 */
        double old_speed = g_speed;
        double v_old = g_speed / 3.6;
        double v_tgt = target_speed / 3.6;
        double m = g_cfg.vehicle_mass_kg > 30.0 ? g_cfg.vehicle_mass_kg : 195.0;
        double omega_per_ms = g_wheel_rpm_per_kph * 3.6 * 2.0 * 3.141592653589793 / 60.0;
        double f_roll = (v_old > 0.05) ? (m * 9.81 * g_cfg.crr) : 0.0;
        double f_aero = 0.5 * 1.2 * g_cfg.cda * v_old * v_old;
        double p_dc_avail = fmax(0.0, dc_power_cap - g_cfg.accessory_power_w);
        double p_wheel_cap = p_dc_avail * g_cfg.drivetrain_eff;
        double f_phase_cap = torque_cap * omega_per_ms;
        double f_dc_cap = (v_old > 0.5) ? (p_wheel_cap / v_old) : f_phase_cap;
        double f_drive_cap = fmin(f_phase_cap, f_dc_cap);
        double f_drive = 0.0;
        double f_brake = 0.0;

        if (brk > 0) {
            f_brake = m * (2.5 + 4.5 * ((double)brk / 100.0));
        } else if (max_speed < 1.0) {
            f_brake = m * 3.5;
        } else if (v_tgt > v_old + 0.05) {
            /* 比例需求驱动力：接近目标车速时平滑收力，但始终不超过相电流/母线功率物理上限 */
            double f_demand = m * fmin(6.0, (v_tgt - v_old) * 2.2) + f_roll + f_aero;
            f_drive = fmin(f_demand, f_drive_cap);
        } else if (g_cruise_active && v_old > 0.5) {
            /* 巡航稳速维持 */
            double f_hold = m * (v_tgt - v_old) * 2.0 + f_roll + f_aero;
            if (f_hold > 0.0) f_drive = fmin(f_hold, f_drive_cap);
        } else if (v_old > 0.5 && eff_thr == 0 && !g_cruise_active) {
            /* 收油滑行：轻微反拖动能回收 */
            f_brake = fmin(400.0, dc_power_cap) / fmax(v_old, 1.5);
            if (f_brake > 120.0) f_brake = 120.0;
        }

        double f_net = f_drive - f_roll - f_aero - f_brake;
        double accel_phys = f_net / m;
        double v_new = v_old + accel_phys * dt;
        if (v_new < 0.0) v_new = 0.0;
        if (max_speed < 1.0) v_new = 0.0;
        g_speed = v_new * 3.6;
        if (g_speed > max_speed) g_speed = max_speed;

        /* 电池端功率 = 驱动轮端机械功率 / η + 附件功耗（严格受 dc_power_cap 约束） */
        double v = g_speed / 3.6;
        double accel_ms2 = (dt > 0.0) ? ((g_speed - old_speed) / 3.6 / dt) : 0.0;
        (void)accel_ms2;
        double p_road_wheel = (m * 9.81 * g_cfg.crr + 0.5 * 1.2 * g_cfg.cda * v * v) * v;
        double p_road_batt = (v > 0.05) ? (p_road_wheel / g_cfg.drivetrain_eff + g_cfg.accessory_power_w) : 0.0;
        double target_power = 0.0;
        if (f_drive > 0.0 && v > 0.05) {
            target_power = (f_drive * v) / g_cfg.drivetrain_eff + g_cfg.accessory_power_w;
        } else if (g_speed > 1.0 && eff_thr == 0 && !g_cruise_active) {
            target_power = -fmin(180.0, 0.12 * p_road_batt);
        } else if (target_speed <= 0.05 && g_speed <= 0.4) {
            target_power = 0.0;
        }
        if (target_power > power_cap) target_power = power_cap;
        if (target_power < -fmin(400.0, dc_power_cap)) target_power = -fmin(400.0, dc_power_cap);

        double pstep = dt * 6.0;
        if (pstep > 1.0) pstep = 1.0;
        g_power += (target_power - g_power) * pstep;
        if (g_power > power_cap) g_power = power_cap;

        if (eff_thr == 0 && !g_cruise_active && g_speed < 0.4) g_speed = 0.0;
        if (fabs(g_speed) < 0.05 && f_drive <= 0.0) g_power = 0.0;

        double voltage = g_host->signal_get("battery.voltage_v", g_nominal_voltage);
        if (voltage < 30.0) voltage = g_cfg.working_voltage_v;
        double dc_current = g_power / voltage;
        double rpm = fabs(g_speed) * g_wheel_rpm_per_kph;
        double omega = rpm * 2.0 * 3.141592653589793 / 60.0;
        /* 近似轮端机械功率（扣除附件与损耗）换算扭矩/相电流；1A 相电流 ≈ 1 N·m */
        double mech_power = g_power > 0.0 ? (g_power - g_cfg.accessory_power_w) * g_cfg.drivetrain_eff : 0.0;
        if (mech_power < 0.0) mech_power = 0.0;
        double torque = (omega > 1.0) ? (mech_power / omega) : 0.0;
        if (torque > torque_cap) torque = torque_cap;
        double phase_current = (torque >= 0 ? torque : -torque) / TORQUE_PER_PHASE_NM;
        if (phase_current > g_cfg.max_phase_current_a) phase_current = g_cfg.max_phase_current_a;
        if (dc_current > g_cfg.max_dc_current_a) dc_current = g_cfg.max_dc_current_a;
        if (dc_current < -g_cfg.max_dc_current_a) dc_current = -g_cfg.max_dc_current_a;

        g_host->signal_set("ctrl.gear", (double)gear);
        g_host->signal_set("ctrl.drive_mode", (double)drive_mode);
        g_host->signal_set("ctrl.speed_kph", g_speed);
        g_host->signal_set("ctrl.power_w", g_power);
        g_host->signal_set("ctrl.max_speed_kph", max_speed);
        g_host->signal_set("ctrl.max_speed_limit_kph", effective_sport_speed());
        g_host->signal_set("ctrl.max_power_w", max_power);
        g_host->signal_set("ctrl.dc_current_a", dc_current);
        g_host->signal_set("ctrl.phase_current_a", phase_current);
        g_host->signal_set("ctrl.rpm", rpm);
        g_host->signal_set("ctrl.torque_nm", torque);
        g_host->signal_set("ctrl.max_rpm", g_cfg.max_rpm);
        g_host->signal_set("ctrl.max_phase_current_a", g_cfg.max_phase_current_a);
        g_host->signal_set("ctrl.max_dc_current_a", g_cfg.max_dc_current_a);
        g_host->signal_set("ctrl.working_voltage_v", g_cfg.working_voltage_v);
        g_host->signal_set("ctrl.max_speed_cfg", g_cfg.max_speed_kph);
        g_host->signal_set("ctrl.cruise_active", g_cruise_active ? 1.0 : 0.0);
        g_host->signal_set("ctrl.cruise_speed_kph", g_cruise_active ? g_cruise_speed : 0.0);
    }
    return NULL;
}

static int controller_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_speed = 0.0;
    g_power = 0.0;
    g_wheel_rpm_per_kph = sim_cfg(host, "controller", "rpm_per_kph", 12.0);
    g_nominal_voltage = sim_cfg(host, "controller", "nominal_voltage", 72.0);
    ctrl_cfg_load();
    host->signal_set("ctrl.speed_kph", 0.0);
    host->signal_set("ctrl.power_w", 0.0);
    host->signal_set("ctrl.gear", 0.0);
    host->signal_set("ctrl.max_speed_limit_kph", effective_sport_speed());
    host->signal_set("ctrl.max_rpm", g_cfg.max_rpm);
    host->signal_set("ctrl.max_phase_current_a", g_cfg.max_phase_current_a);
    host->signal_set("ctrl.max_dc_current_a", g_cfg.max_dc_current_a);
    host->signal_set("ctrl.working_voltage_v", g_cfg.working_voltage_v);
    host->signal_set("ctrl.max_speed_cfg", g_cfg.max_speed_kph);
    host->signal_set("ctrl.cruise_active", 0.0);
    host->signal_set("ctrl.cruise_speed_kph", 0.0);
    return 0;
}

static int controller_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, controller_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_controller_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "controller",
    .version = "2.1.0",
    .description = "Motor controller / VCU dynamics (hall + gear -> ctrl.* signals, runtime params)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = controller_init,
    .devices = NULL,
    .device_count = 0,
    .start = controller_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_controller_plugin)