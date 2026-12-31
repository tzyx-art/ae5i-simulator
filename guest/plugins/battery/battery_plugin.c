/* battery_plugin.c — 电池包 / BMS 传感器插件
 * 配置（/etc/ae5i-sim/battery.conf 或 /tmp/sp/config/battery.conf）：
 *   chemistry(0=LFP 1=NCM 2=铅酸), nominal_voltage, full_voltage, empty_voltage,
 *   soc_pct, range_km, capacity_ah, internal_resistance_ohm, base_temp_c, temp_rise_per_amp
 * 消费：ctrl.power_w（以及 ctrl.dc_current_a 作为回退）
 * 输出：battery.soc_pct / battery.voltage_v / battery.current_a / battery.power_w /
 *       battery.temp_c / battery.range_km / battery.chemistry / battery.capacity_ah /
 *       battery.nominal_voltage / battery.full_voltage / battery.empty_voltage
 * 参数可被 Host「电池」页热更新（轮询配置文件，无需重启固件）。
 */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <unistd.h>
#include "ae5i_sim_plugin.h"
#include "sim_common.h"

static const ae5i_sim_host_t *g_host;
static double g_soc, g_soc_init, g_range0;
static double g_full_v, g_empty_v, g_capacity_ah, g_r_ohm;
static double g_temp, g_base_temp, g_temp_rise;
static double g_last_current;
static double g_chemistry = 1.0, g_nominal_v = 72.0;
static double g_cfg_soc_seen, g_cfg_range_seen, g_cfg_cap_seen;

static void battery_reload(double *soc_new, double *range_new, double *cap_new) {
    double chemistry = sim_cfg(g_host, "battery", "chemistry", g_chemistry);
    double nominal = sim_cfg(g_host, "battery", "nominal_voltage", g_nominal_v);
    double full = sim_cfg(g_host, "battery", "full_voltage", g_full_v);
    double empty = sim_cfg(g_host, "battery", "empty_voltage", g_empty_v);
    double cap = sim_cfg(g_host, "battery", "capacity_ah", g_capacity_ah);
    double soc = sim_cfg(g_host, "battery", "soc_pct", g_soc);
    double range = sim_cfg(g_host, "battery", "range_km", g_range0);
    double r = sim_cfg(g_host, "battery", "internal_resistance_ohm", g_r_ohm);
    double base_temp = sim_cfg(g_host, "battery", "base_temp_c", g_base_temp);
    double rise = sim_cfg(g_host, "battery", "temp_rise_per_amp", g_temp_rise);
    if (chemistry < 0.0) chemistry = 0.0;
    if (chemistry > 2.0) chemistry = 2.0;
    if (nominal < 12.0) nominal = 12.0;
    if (full <= empty + 1.0) full = empty + 2.0;
    if (empty < 8.0) empty = 8.0;
    if (cap < 1.0) cap = 1.0;
    if (soc < 0.0) soc = 0.0;
    if (soc > 100.0) soc = 100.0;
    if (range < 1.0) range = 1.0;
    if (r < 0.005) r = 0.005;
    if (base_temp < -30.0) base_temp = -30.0;
    if (base_temp > 70.0) base_temp = 70.0;
    if (rise < 0.0) rise = 0.0;
    g_chemistry = chemistry;
    g_nominal_v = nominal;
    g_full_v = full;
    g_empty_v = empty;
    g_capacity_ah = cap;
    g_r_ohm = r;
    g_base_temp = base_temp;
    g_temp_rise = rise;
    *soc_new = soc;
    *range_new = range;
    *cap_new = cap;
}

static void *battery_thread(void *unused) {
    (void)unused;
    int tick = 0;
    for (;;) {
        usleep(50000);
        if ((tick++ % 10) == 0) {
            double soc_cfg, range_cfg, cap_cfg;
            battery_reload(&soc_cfg, &range_cfg, &cap_cfg);
            if (fabs(soc_cfg - g_cfg_soc_seen) > 0.05) {
                g_cfg_soc_seen = soc_cfg;
                g_soc = soc_cfg;
            }
            if (fabs(cap_cfg - g_cfg_cap_seen) > 0.001) {
                g_cfg_cap_seen = cap_cfg;
            }
            if (fabs(range_cfg - g_cfg_range_seen) > 0.05) {
                g_cfg_range_seen = range_cfg;
                g_range0 = range_cfg;
                g_soc_init = g_soc;
            }
        }
        double power = g_host->signal_get("ctrl.power_w", 0.0);
        double charging = g_host->signal_get("switch.charging", 0.0);
        double gear = g_host->signal_get("switch.gear", 0.0);
        if (charging > 0.5 && (int)(gear + 0.5) == 0) {
            power = -450.0;
        }
        double fallback_cur = g_host->signal_get("ctrl.dc_current_a", 0.0);
        double ocv = g_empty_v + (g_full_v - g_empty_v) * (g_soc / 100.0);
        double v = ocv - g_last_current * g_r_ohm;
        if (v < g_empty_v * 0.75) v = g_empty_v * 0.75;
        double current = (fabs(power) > 0.01) ? (power / v) : fallback_cur;
        v = ocv - current * g_r_ohm;
        if (v < g_empty_v * 0.75) v = g_empty_v * 0.75;
        if (v > g_full_v + 2.0) v = g_full_v + 2.0;
        g_last_current = current;

        /* 极慢的 SOC 积分：72V*30Ah = 2160Wh；50ms tick 下功率消耗很小 */
        double wh = power * (0.05 / 3600.0);
        double dsoc = wh / (fmax(g_full_v, 12.0) * g_capacity_ah) * 100.0;
        if (dsoc > 0.5) dsoc = 0.5;
        if (dsoc < -0.5) dsoc = -0.5;
        g_soc -= dsoc;
        if (g_soc < 0.0) g_soc = 0.0;
        if (g_soc > 100.0) g_soc = 100.0;

        double target_temp = g_base_temp + fabs(current) * g_temp_rise;
        if (target_temp > 75.0) target_temp = 75.0;
        g_temp += (target_temp - g_temp) * 0.02;

        double range = (g_soc_init > 0.1) ? g_range0 * g_soc / g_soc_init : 0.0;
        if (range < 0.0) range = 0.0;

        g_host->signal_set("battery.soc_pct", g_soc);
        g_host->signal_set("battery.voltage_v", v);
        g_host->signal_set("battery.current_a", current);
        g_host->signal_set("battery.power_w", power);
        g_host->signal_set("battery.temp_c", g_temp);
        g_host->signal_set("battery.range_km", range);
        g_host->signal_set("battery.chemistry", g_chemistry);
        g_host->signal_set("battery.capacity_ah", g_capacity_ah);
        g_host->signal_set("battery.nominal_voltage", g_nominal_v);
        g_host->signal_set("battery.full_voltage", g_full_v);
        g_host->signal_set("battery.empty_voltage", g_empty_v);
    }
    return NULL;
}

static int battery_init(const ae5i_sim_host_t *host) {
    g_host = host;
    g_chemistry = sim_cfg(host, "battery", "chemistry", 1.0);
    g_nominal_v = sim_cfg(host, "battery", "nominal_voltage", 72.0);
    g_full_v = sim_cfg(host, "battery", "full_voltage", 84.0);
    g_empty_v = sim_cfg(host, "battery", "empty_voltage", 63.0);
    g_soc = sim_cfg(host, "battery", "soc_pct", 76.0);
    if (g_soc < 0.0) g_soc = 0.0;
    if (g_soc > 100.0) g_soc = 100.0;
    g_cfg_soc_seen = g_soc;
    g_soc_init = g_soc;
    g_range0 = sim_cfg(host, "battery", "range_km", 128.0);
    g_cfg_range_seen = g_range0;
    g_capacity_ah = sim_cfg(host, "battery", "capacity_ah", 30.0);
    if (g_capacity_ah < 1.0) g_capacity_ah = 30.0;
    g_cfg_cap_seen = g_capacity_ah;
    g_r_ohm = sim_cfg(host, "battery", "internal_resistance_ohm", 0.08);
    g_base_temp = sim_cfg(host, "battery", "base_temp_c", 32.0);
    g_temp_rise = sim_cfg(host, "battery", "temp_rise_per_amp", 0.08);
    g_temp = g_base_temp;
    g_last_current = 0.0;
    double ocv = g_empty_v + (g_full_v - g_empty_v) * (g_soc / 100.0);
    host->signal_set("battery.soc_pct", g_soc);
    host->signal_set("battery.voltage_v", ocv);
    host->signal_set("battery.current_a", 0.0);
    host->signal_set("battery.range_km", g_range0);
    host->signal_set("battery.temp_c", g_temp);
    host->signal_set("battery.chemistry", g_chemistry);
    host->signal_set("battery.capacity_ah", g_capacity_ah);
    host->signal_set("battery.nominal_voltage", g_nominal_v);
    host->signal_set("battery.full_voltage", g_full_v);
    host->signal_set("battery.empty_voltage", g_empty_v);
    return 0;
}

static int battery_start(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, battery_thread, NULL) != 0) return -1;
    pthread_detach(t);
    return 0;
}

static const ae5i_sim_plugin_t g_battery_plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "battery",
    .version = "2.1.0",
    .description = "Battery pack / BMS sensor model (chemistry, voltage/current, SOC, temp, range, runtime params)",
    .kind = AE5I_SIM_PLUGIN_SERVICE,
    .priority = 100,
    .init = battery_init,
    .devices = NULL,
    .device_count = 0,
    .start = battery_start,
    .shutdown = NULL,
};
AE5I_SIM_PLUGIN_DEFINE(g_battery_plugin)