/* controller_plugin.c — 电机控制器（VCU 动力域）行为模型插件
 * 消费：hall.throttle_pct / hall.brake_pct / switch.gear / switch.drive_mode
 * 输出：ctrl.speed_kph / ctrl.power_w / ctrl.rpm / ctrl.dc_current_a /
 *       ctrl.phase_current_a / ctrl.torque_nm / ctrl.max_speed_kph / ctrl.max_power_w
 * 说明：这是用户态近似动力学，不是原厂控制器标定参数；仅用于调试/演示。
 */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static double g_speed, g_power;
static double g_wheel_rpm_per_kph; /* 约 72.7 rpm/(km/h) 对应 12 寸轮 + 减速比 */
static double g_nominal_voltage;

static double gear_max_speed(int gear) {
    switch (gear) {
    case 4: return 12.0;  /* A 助力推行 */
    case 1: return 30.0;  /* E 经济 */
    case 2: return 55.0;  /* D 街道 */
    case 3: return 95.0;  /* S 运动 */
    case 5: return 7.0;   /* R 倒车 */
    default: return 0.0;  /* P 驻车 */
    }
}
static double gear_max_power(int gear) {
    switch (gear) {
    case 4: return 600.0;
    case 1: return 2500.0;
    case 2: return 5000.0;
    case 3: return 12000.0;
    case 5: return 500.0;
    default: return 0.0;
    }
}

static void *controller_thread(void *unused) {
    (void)unused;
    uint64_t last = sim_mono_ms();
    for (;;) {
        usleep(50000);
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
        double max_power = gear_max_power(gear);
        int eff_thr = (brk > 0) ? 0 : thr;
        double target_speed = max_speed * (double)eff_thr / 100.0;
        double eff = (double)eff_thr / 100.0;
        if (eff < 0.04) eff = 0.0; /* 转把死区 */
        double target_power = max_power * eff;
        if (target_speed <= 0.05) target_power = 0.0;
        /* 回油门/滑行时给一点回收功率负值，模拟控制器能量回收 */
        if (g_speed > 1.0 && eff_thr == 0) {
            target_power = -200.0 * (g_speed / (max_speed > 1.0 ? max_speed : 1.0));
        }

        double accel_rate = (target_speed >= g_speed) ? 1.8 : (brk > 0 ? 3.0 : 0.9);
        if (max_speed < 1.0) accel_rate = 3.5;
        double step = dt * accel_rate;
        if (step > 1.0) step = 1.0;
        g_speed += (target_speed - g_speed) * step;
        if (g_speed < 0.0) g_speed = 0.0;
        double pstep = dt * 4.0;
        if (pstep > 1.0) pstep = 1.0;
        g_power += (target_power - g_power) * pstep;

        if (g_speed < 0.4) g_speed = 0.0;
        if (fabs(g_speed) < 0.4) g_power = 0.0;

        double voltage = g_host->signal_get("battery.voltage_v", g_nominal_voltage);
        if (voltage < 30.0) voltage = g_nominal_voltage;
        double dc_current = g_power / voltage;
        double rpm = fabs(g_speed) * g_wheel_rpm_per_kph;
        double omega = rpm * 2.0 * 3.141592653589793 / 60.0;
        double torque = (omega > 1.0) ? (g_power / omega) : 0.0;
        double phase_current = (torque >= 0 ? torque : -torque) * 2.2;

        g_host->signal_set("ctrl.gear", (double)gear);
        g_host->signal_set("ctrl.drive_mode", (double)drive_mode);
        g_host->signal_set("ctrl.speed_kph", g_speed);
        g_host->signal_set("ctrl.power_w", g_power);
        g_host->signal_set("ctrl.max_speed_kph", max_speed);
        g_host->signal_set("ctrl.max_power_w", max_power);
        g_host->signal_set("ctrl.dc_current_a", dc_current);
        g_host->signal_set("ctrl.phase_current_a", phase_current);
        g_host->signal_set("ctrl.rpm", rpm);
        g_host->signal_set("ctrl.torque_nm", torque);
    }
    return NULL;
}

static int controller_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_speed = 0.0;
    g_power = 0.0;
    g_wheel_rpm_per_kph = sim_cfg(host, "controller", "rpm_per_kph", 80.0);
    g_nominal_voltage = sim_cfg(host, "controller", "nominal_voltage", 72.0);
    host->signal_set("ctrl.speed_kph", 0.0);
    host->signal_set("ctrl.power_w", 0.0);
    host->signal_set("ctrl.gear", 0.0);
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
    .version = "2.0.0",
    .description = "Motor controller / VCU dynamics (hall + gear -> ctrl.* signals)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = controller_init,
    .devices = NULL,
    .device_count = 0,
    .start = controller_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_controller_plugin)
