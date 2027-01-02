#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <dirent.h>
#include <ctype.h>
#include <fcntl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/reboot.h>
#include <signal.h>
#include <errno.h>
#include <sys/ioctl.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <sys/mman.h>
#include <linux/fb.h>
#include <termios.h>
#include <poll.h>

#include "init_rc.h"
#include "prop_service.h"

#define BINDERFS_MAX_NAME 255
struct binderfs_device {
    char name[BINDERFS_MAX_NAME + 1];
    unsigned int major;
    unsigned int minor;
};
#define BINDER_CTL_ADD _IOWR('b', 1, struct binderfs_device)
static void logmsg(const char *s);
static int wait_scale = 0; /* 默认不等待：车机式快速启动；可用 cmdline qwait_scale=100 复现旧行为 */
static int defer_services = 1; /* 默认把非首帧必需服务（as_server/device_server）延后到首帧后启动；qdefer=0 关闭 */
static int ui_mode = 0; /* 0=原厂 Launcher（默认，WS 预加载库宿主）, 1=zui 原型, 2=zui2 原型；cmdline qzui=0/1/2 */
/* cmdline qcfcpsim=0 关闭；=1 忠实复现原厂驱动二次 open 毒 fd+oops；=2 兼容模式（所有 open 都可用，便于验证按键/车辆数据链路） */
static int cfcp_sim = 1;
static int early_launcher = 1; /* cmdline qearly=0 时等开机动画结束再起 Launcher，贴近实机首帧时序 */
static uint32_t prop_area_size = PROP_AREA_DEFAULT_SIZE; /* 默认 0x5000 与原厂一致；cmdline qpropsize=<bytes> 可调试放大 */
static int enable_carplay = 0; /* cmdline qcarplay=1 时拉起 zcarplayd（AirPlay 接收端 + MFi 就绪） */
static int services_started = 0;
static char g_nvm_profile[64]; /* cmdline qnvm_profile=... 覆盖自动识别的平台 NVM profile */

/* 开机结束画面快照：用于 fbprobe 区分「静态 Logo/动画末帧」与 Launcher 真正绘出的首帧。 */
static unsigned char *g_boot_frame = NULL;
static size_t g_boot_frame_size = 0;
static unsigned long g_boot_frame_stride = 0;
static int g_boot_frame_bpp = 0;
static unsigned long g_boot_frame_w = 0, g_boot_frame_h = 0;

static void setup_binderfs(void) {
    mkdir("/dev/binderfs", 0755);
    if (mount("binder", "/dev/binderfs", "binder", 0, NULL) < 0) {
        char b[128];
        snprintf(b, sizeof b, "[qinit] mount binderfs failed: %s\n", strerror(errno));
        logmsg(b);
        return;
    }
    int ctl = open("/dev/binderfs/binder-control", O_RDWR);
    if (ctl < 0) { logmsg("[qinit] open binder-control failed\n"); return; }
    struct binderfs_device bd; memset(&bd, 0, sizeof bd);
    strcpy(bd.name, "binder");
    if (ioctl(ctl, BINDER_CTL_ADD, &bd) < 0) {
        char b[160];
        snprintf(b, sizeof b, "[qinit] BINDER_CTL_ADD failed: %s, try existing node\n", strerror(errno));
        logmsg(b);
    }
    close(ctl);
    struct stat st;
    if (stat("/dev/binderfs/binder", &st) == 0) {
        unlink("/dev/binder");
        symlink("/dev/binderfs/binder", "/dev/binder");
        logmsg("[qinit] /dev/binder -> /dev/binderfs/binder\n");
    } else {
        logmsg("[qinit] /dev/binderfs/binder stat failed\n");
    }
}

/* 把非负秒数/毫秒数格式化为 1 位小数文本（如 5076.3）。
 * 直接对 double 用 %.1f 会被 -Wformat-truncation 视为最多 312 字节（极端值），这里用整数运算定长，
 * 既保留日志格式（first_frame ms=5076.3）又避免无谓的缓冲区放大。 */
static void fmt_fixed1(char *dst, size_t cap, double v) {
    if (!dst || cap == 0) return;
    if (v < 0) v = 0;
    if (v > 1e9) v = 1e9; /* 钳制，tenths 不会溢出 long long */
    long long tenths = (long long)(v * 10.0 + 0.5);
    snprintf(dst, cap, "%lld.%lld", tenths / 10, tenths % 10);
}

static const char *base_env[] = {
    "PATH=/sbin:/usr/sbin:/bin:/usr/bin:/usr/local/bin:/usr/local/qt/bin:/application/bin",
    "HOME=/root",
    "LD_LIBRARY_PATH=/media/flash/nvm/lib:/lib:/usr/lib:/usr/local/lib:/usr/local/qt/lib:/system/lib:/system/qt/lib:/application/lib:/apps/lib:/application/lib/module/default:/application/lib/module",
    /* 平台环境：LD_PRELOAD 在 main 中按服务重建（fakeprop 已下线，属性由 qinit 的原生属性服务提供）。
     * SDK_LATE_START / SDK_STEP1_START / HOSTAPD_* 等固件专属 setenv 只来自固件 init.rc，
     * 不再放在通用 base_env（旧版 fallback 无 init.rc 时才临时注入，见 apply_legacy_firmware_env）。 */
    "QT_QPA_PLATFORM=linuxfb",
    "QT_QPA_PLATFORM_PLUGIN_PATH=/usr/local/qt/plugins",
    "QT_QPA_DFB_ENHANCE=2",
    "TSLIB_PLUGINDIR=/usr/local/lib/ts",
    "TSLIB_CONFFILE=/usr/local/etc/ts.conf",
    "TSLIB_FBDEVICE=/dev/fb0",
    "TSLIB_TSDEVICE=/dev/input/event1",
    "QT_QPA_FONTDIR=/application/fonts",
    "QT_QPA_EVDEV_KEYBOARD_PARAMETERS=/dev/input/event0:keymap=/application/keymap/keymap.data",
    "QT_QPA_GENERIC_PLUGINS=evdevkeyboard",
    "DFBARGS=pixelformat=ARGB,fbdev=/dev/fb0,no-cursor-updates,vsync-after,linux-input-devices=tslib,tslib-devices=/dev/input/event1,quiet,flip-wait,wm-fullscreen-updates,module-dir=/usr/local/lib/directfb-1.6-0-pure,no-sighandler,no-vt",
    "ALLOC_NO_PRINT=1",
    "DFB_CRASH_OUTPUT=/tmp/sp/log/dfb_crash.dump",
    "AUDIO_MAIN_STREAM_ID=1",
    "USE_NEW_MAIN_AUDIO_SOURCE_MANAGEMENT=1",
    "SHOW_GEMINI_TIMESTAMP=0",
    "LD_HWCAP_MASK=0x00000000",
    "AE5_CFCP_SIM=1",
    NULL
};

/* 仅当固件没有 init.rc（旧包/裁剪包）走 legacy 启动路径时，才补这些原本在 init.rc service 块里的变量 */
static const char *legacy_firmware_env[] = {
    "SDK_LATE_START=init.svc.bluetooth_server;init.svc.asserver;init.svc.vsserver",
    "SDK_STEP1_START=init.svc.servicemanager;init.svc.resourcemanager",
    "HOSTAPD_OPTIMIZE_CONFIG_ACCELERATE_AP_STA_CONNECTION=Y",
    "PEER_DEV_STORE_FILE=/media/flash/nvm/peer_devices.txt",
    NULL
};

static char *envp[128];
static char *launcher_envp[128];
static int nenv = 0;

/* 固件 /init.rc 解析结果：所有服务、setenv、LD_PRELOAD、on property 均严格以固件为准。 */
static rc_config_t g_rc;
static int g_rc_active = 0;
static pid_t g_launcher_pid = -1;
/* 平台边界预加载：只剩 ipcshim（binder/ipc 仿真）。fakeprop 已下线——属性走 qinit 原生属性服务 +
 * 固件自带 libcutils.so 读写 /dev/__properties__，与真机一致。 */
static const char *g_platform_preload = "/lib/ipcshim.so";

/* 原生属性服务（原厂 init 的职责：/dev/__properties__ + /dev/socket/property_service） */
static prop_service_t g_prop;
static int g_prop_ready = 0;

static void addenv(const char *s);
static void set_env_kv(char *arr[], int *count, int max_count, const char *key, const char *val) {
    if (!key || !*key || !val) return;
    size_t klen = strlen(key);
    for (int i = 0; i < *count; ++i) {
        if (strncmp(arr[i], key, klen) == 0 && arr[i][klen] == '=') {
            size_t vlen = strlen(val);
            char *ns = malloc(klen + 1 + vlen + 1);
            if (!ns) return;
            memcpy(ns, key, klen);
            ns[klen] = '=';
            memcpy(ns + klen + 1, val, vlen + 1);
            free(arr[i]);
            arr[i] = ns;
            return;
        }
    }
    if (*count >= max_count - 1) return;
    size_t vlen = strlen(val);
    char *ns = malloc(klen + 1 + vlen + 1);
    if (!ns) return;
    memcpy(ns, key, klen);
    ns[klen] = '=';
    memcpy(ns + klen + 1, val, vlen + 1);
    arr[(*count)++] = ns;
    arr[*count] = NULL;
}

static const char *get_env_kv(char *const arr[], int count, const char *key) {
    size_t klen = strlen(key);
    for (int i = 0; i < count; ++i) {
        if (strncmp(arr[i], key, klen) == 0 && arr[i][klen] == '=') return arr[i] + klen + 1;
    }
    return NULL;
}

static void addenv(const char *s) {
    const char *eq = strchr(s, '=');
    if (!eq) return;
    char key[128];
    size_t klen = (size_t)(eq - s);
    if (klen >= sizeof(key)) klen = sizeof(key) - 1;
    memcpy(key, s, klen);
    key[klen] = '\0';
    set_env_kv(envp, &nenv, 128, key, eq + 1);
}

/* 原厂 init 会 source /usr/local/sdkinfo.rc 与 /application/appinfo.rc，把
 * SP_CONFIG_MODEL_* 导出给所有固件进程。 */
static void load_laterc_file(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return;
    char buf[8192];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return;
    buf[n] = 0;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char *p = line;
        while (*p == ' ' || *p == '\t' || *p == '\r') p++;
        if (!*p || *p == '#' || strncmp(p, "on ", 3) == 0) continue;
        if (strncmp(p, "export ", 7) == 0) p += 7;
        char *key = p;
        char *val = strchr(p, ' ');
        if (!val) val = strchr(p, '\t');
        if (!val) continue;
        *val++ = 0;
        while (*val == ' ' || *val == '\t') val++;
        char *e = val + strlen(val);
        while (e > val && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r')) *--e = 0;
        if (*key && *val) {
            (void)rc_set_export(&g_rc, key, val);
            set_env_kv(envp, &nenv, 128, key, val);
        }
    }
}

static void build_service_env(const rc_service_t *svc, char *out[], int max_out) {
    int is_launcher = (svc && strcmp(svc->name, "Launcher") == 0);
    int has_ota_hook = (access("/usr/local/lib/libae5i_sim_ota_hook.so", R_OK) == 0);
    int n = 0;
    out[0] = NULL;
    /* 1. 基础全局环境（排除 LD_PRELOAD，下面按固件规则单独合并） */
    for (int i = 0; i < nenv; ++i) {
        if (strncmp(envp[i], "LD_PRELOAD=", 11) == 0) continue;
        if (n < max_out - 1) out[n++] = strdup(envp[i]);
    }
    out[n] = NULL;

    /* 2. 固件 service 块显式声明的 setenv（严禁猜测或补写不存在的环境变量/库） */
    char fw_preload[512];
    fw_preload[0] = '\0';
    if (svc) {
        for (int i = 0; i < svc->nenvs; ++i) {
            if (strcmp(svc->envs[i].key, "LD_PRELOAD") == 0) {
                snprintf(fw_preload, sizeof(fw_preload), "%s", svc->envs[i].val);
            } else {
                set_env_kv(out, &n, max_out, svc->envs[i].key, svc->envs[i].val);
            }
        }
    }

    /* 3. LD_PRELOAD：
     *    - Launcher：模拟器核心插件桥 + 固件自带 LD_PRELOAD + 平台 ipcshim
     *    - 其它服务：OTA hook（仅仿真宿主机捕捉触发） + 固件自带 LD_PRELOAD + 平台 ipcshim
     *    （属性 DID NOT 走 preload：固件自带 libcutils.so 直接读写 qinit 建立的 /dev/__properties__） */
    char preload[1024];
    preload[0] = '\0';
    if (is_launcher) {
        snprintf(preload, sizeof(preload), "/usr/local/lib/libae5i_sim_core.so%s%s %s",
                 fw_preload[0] ? " " : "", fw_preload, g_platform_preload);
    } else if (has_ota_hook) {
        snprintf(preload, sizeof(preload), "/usr/local/lib/libae5i_sim_ota_hook.so%s%s %s",
                 fw_preload[0] ? " " : "", fw_preload, g_platform_preload);
    } else {
        snprintf(preload, sizeof(preload), "%s%s%s",
                 fw_preload, fw_preload[0] ? " " : "", g_platform_preload);
    }
    /* 4. p2ptoolserver（原厂 10086 的提供者）：额外 preload Wi-Fi P2P 注入钩子。
     *    钩子只在进程是 cfmoto_P2p_server 时生效；并且 10086 已在监听（自定义固件 v2 p2p
     *    server 直接 listen）时跳过，不会影响自定义固件的 10086/刷机链路。 */
    if (!is_launcher && svc && strcmp(svc->name, "p2ptoolserver") == 0) {
        static const char kP2pHook[] = "/usr/local/lib/libae5i_sim_wifi_p2p.so";
        if (access(kP2pHook, R_OK) == 0) {
            size_t used = strlen(preload);
            size_t need = sizeof(kP2pHook) + (used ? 1 : 0);
            if (used + need <= sizeof(preload)) {
                if (used) preload[used++] = ' ';
                memcpy(preload + used, kP2pHook, sizeof(kP2pHook));
            }
        }
    }
    set_env_kv(out, &n, max_out, "LD_PRELOAD", preload);
}

static void free_env_list(char *arr[]) {
    for (int i = 0; arr[i]; ++i) {
        free(arr[i]);
        arr[i] = NULL;
    }
}

static void build_launcher_env(void) {
    /* 保留仅用于非 rc 回退路径；rc 生效时统一走 build_service_env(Launcher)。 */
    const rc_service_t *lsvc = g_rc_active ? rc_find_service(&g_rc, "Launcher") : NULL;
    free_env_list(launcher_envp);
    build_service_env(lsvc, launcher_envp, 128);
}

static void mkdir_parents(const char *path);

static void mount_persistent_userdata(void) {
    mkdir_parents("/tmp/sp/media/flash/userdata");
    if (mount("userdata", "/tmp/sp/media/flash/userdata", "9p", 0,
              "trans=virtio,version=9p2000.L,msize=262144") == 0) {
        logmsg("[qinit] mounted 9p userdata -> /tmp/sp/media/flash/userdata\n");
    } else {
        /* Empty-shell mode has no virtio-9p device attached; ignore silently except console note. */
        char b[160];
        snprintf(b, sizeof b, "[qinit] 9p userdata not mounted (%s); using tmpfs\n", strerror(errno));
        logmsg(b);
    }
}

static void run_net_cmd(char *const argv[]) {
    pid_t p = fork();
    if (p == 0) {
        int nfd = open("/dev/null", O_RDWR);
        if (nfd >= 0) { dup2(nfd, 0); dup2(nfd, 1); dup2(nfd, 2); if (nfd > 2) close(nfd); }
        execv(argv[0], argv);
        _exit(127);
    }
    if (p > 0) {
        int st = 0;
        waitpid(p, &st, 0);
    }
}

static const char *find_tool(const char *const candidates[]) {
    for (int i = 0; candidates[i]; ++i) {
        if (access(candidates[i], X_OK) == 0) return candidates[i];
    }
    return NULL;
}

static const char *find_sim_netif(void) {
    DIR *d = opendir("/sys/class/net");
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (de->d_name[0] == '.' || strcmp(de->d_name, "lo") == 0) continue;
            char path[320];
            snprintf(path, sizeof path, "/sys/class/net/%.200s/device/uevent", de->d_name);
            int fd = open(path, O_RDONLY);
            if (fd < 0) continue;
            char buf[512];
            ssize_t n = read(fd, buf, sizeof(buf) - 1);
            close(fd);
            if (n > 0) {
                buf[n] = 0;
                if (strstr(buf, "DRIVER=virtio_net")) {
                    static char ifname[64];
                    snprintf(ifname, sizeof ifname, "%.63s", de->d_name);
                    closedir(d);
                    return ifname;
                }
            }
        }
        closedir(d);
    }
    return "eth0";
}

static void setup_sim_network(void) {
    static const char *const ifc_paths[] = { "/sbin/ifconfig", "/bin/ifconfig", "/usr/sbin/ifconfig", NULL };
    static const char *const rt_paths[] = { "/sbin/route", "/bin/route", "/usr/sbin/route", NULL };
    const char *ifc = find_tool(ifc_paths);
    const char *rt = find_tool(rt_paths);
    const char *netif = find_sim_netif();
    if (ifc) {
        run_net_cmd((char *[]){ (char *)ifc, "lo", "127.0.0.1", "netmask", "255.0.0.0", "up", NULL });
        run_net_cmd((char *[]){ (char *)ifc, (char *)netif, "10.0.2.15", "netmask", "255.255.255.0", "up", NULL });
        char msg[128];
        snprintf(msg, sizeof msg, "[qinit] network configured via ifconfig (lo + %s 10.0.2.15)\n", netif);
        logmsg(msg);
    } else {
        logmsg("[qinit] ifconfig not found; skipping net bringup\n");
    }
    if (rt) {
        run_net_cmd((char *[]){ (char *)rt, "add", "default", "gw", "10.0.2.2", NULL });
    }
}

static void mkdir_parents(const char *path) {
    char tmp[256];
    snprintf(tmp, sizeof tmp, "%s", path);
    for (char *p = tmp + 1; *p; ++p) {
        if (*p == '/') {
            *p = 0;
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

static double mono_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void touch_file(const char *path) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) close(fd);
}

static void logmsg(const char *s) {
    char buf[512];
    snprintf(buf, sizeof buf, "[%9.3f] %s", mono_sec(), s);
    int fd = open("/dev/console", O_WRONLY);
    if (fd < 0) fd = 1;
    write(fd, buf, strlen(buf));
    if (fd > 2) close(fd);
}

static void dump_log_tail(const char *tag, const char *path, off_t max_bytes) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return;
    off_t sz = lseek(fd, 0, SEEK_END);
    if (sz <= 0) { close(fd); return; }
    off_t start = sz > max_bytes ? sz - max_bytes : 0;
    lseek(fd, start, SEEK_SET);
    char *buf = malloc((size_t)max_bytes + 2);
    if (!buf) { close(fd); return; }
    ssize_t n = read(fd, buf, (size_t)max_bytes);
    close(fd);
    if (n <= 0) { free(buf); return; }
    buf[n] = 0;
    char head[160];
    snprintf(head, sizeof head, "[qinit] %s tail (%ld bytes):\n", tag, (long)n);
    logmsg(head);
    logmsg(buf);
    logmsg("\n");
    free(buf);
}

static int write_text_file(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return -1;
    ssize_t len = (ssize_t)strlen(text);
    ssize_t n = write(fd, text, (size_t)len);
    close(fd);
    return n == len ? 0 : -1;
}

/* D-Bus / 原厂服务需要 machine-id；真实设备由首次启动脚本生成，模拟器在此补齐稳定值。 */
static void ensure_machine_id(void) {
    static const char *mid = "d0c5f0e0a5e54b6f9a1b2c3d4e5f6071\n";
    mkdir("/tmp/sp/var", 0755);
    mkdir("/tmp/sp/var/lib", 0755);
    mkdir("/tmp/sp/var/lib/dbus", 0755);
    if (access("/etc/machine-id", F_OK) != 0 && write_text_file("/etc/machine-id", mid) != 0) {
        logmsg("[qinit] write /etc/machine-id failed\n");
    }
    if (access("/tmp/sp/var/lib/dbus/machine-id", F_OK) != 0) {
        write_text_file("/tmp/sp/var/lib/dbus/machine-id", mid);
    }
    if (access("/etc/shells", F_OK) != 0) {
        write_text_file("/etc/shells", "/bin/sh\n/bin/ash\n/bin/bash\n");
    }
}

static void load_wait_scale(void) {
    char buf[1024];
    int fd = open("/proc/cmdline", O_RDONLY);
    if (fd < 0) return;
    int n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return;
    buf[n] = 0;
    char *p = strstr(buf, "qwait_scale=");
    if (p) {
        int v = atoi(p + 12);
        if (v < 0) v = 0;
        if (v > 100) v = 100;
        wait_scale = v;
    }
    defer_services = (wait_scale == 0) ? 1 : 0;
    p = strstr(buf, "qdefer=");
    if (p) {
        defer_services = atoi(p + 7) != 0;
    }
    p = strstr(buf, "qlauncher=");
    if (p && strncmp(p + 10, "orig", 4) == 0) {
        ui_mode = 0;
    }
    p = strstr(buf, "qzui=");
    if (p) {
        ui_mode = atoi(p + 5);
        if (ui_mode < 0 || ui_mode > 2) ui_mode = 1;
    }
    p = strstr(buf, "qcarplay=");
    if (p) enable_carplay = atoi(p + 9) != 0;
    p = strstr(buf, "qcfcpsim=");
    if (p) { cfcp_sim = atoi(p + 9); if (cfcp_sim < 0) cfcp_sim = 0; if (cfcp_sim > 2) cfcp_sim = 2; }
    p = strstr(buf, "qearly=");
    if (p) early_launcher = atoi(p + 7) != 0;
    p = strstr(buf, "qpropsize=");
    if (p) {
        long v = strtol(p + 10, NULL, 0);
        if (v >= 0x1000 && v <= (long)PROP_AREA_MAX_SIZE) prop_area_size = (uint32_t)v;
    }
    p = strstr(buf, "qnvm_profile=");
    if (p) {
        p += 13;
        size_t i = 0;
        while (p[i] && p[i] != ' ' && p[i] != '\n' && p[i] != '\r' && i < sizeof(g_nvm_profile) - 1) {
            g_nvm_profile[i] = p[i];
            i++;
        }
        g_nvm_profile[i] = '\0';
    }
}

static void qsleep(int ms) {
    int scaled = ms * wait_scale / 100;
    if (scaled > 0) usleep((useconds_t)scaled * 1000);
}

static pid_t run_bg(const char *name, const char *path, const char *logpath);
static void copyfile(const char *src, const char *dst);

static void rc_exec_trigger(const char *trigger_name);
static void rc_set_prop(const char *key, const char *val);
static pid_t rc_start_service(const char *name);
static int rc_stop_service(const char *name);
static int rc_restart_service(const char *name);
static void rc_class_start(const char *cls);
static void rc_class_stop(const char *cls);
static void rc_run_action_cmds(rc_action_t *act);
static void qinit_publish_service_state(const char *svc_name, const char *state);
static int on_ctl_request(void *ud, const char *action, const char *service);
static void on_property_changed(void *ud, const char *name, const char *value);

/* 同步等待（rc exec / msleep / wait）期间继续服务属性 socket：qinit 不能在被 rc action 阻塞时
 * 让固件 setprop 的 250ms 回包等待超时。这里只接收并完成属性请求，on_property_changed 仅入队，
 * 不调用 drain_prop_actions，等当前 action 返回后由最外层 trigger 统一执行属性动作，避免递归。 */
static void qinit_pump_props_ms(int ms) {
    if (ms <= 0) return;
    if (!g_prop_ready || prop_service_fd(&g_prop) < 0) {
        usleep((useconds_t)ms * 1000);
        return;
    }
    struct pollfd pfs[PROP_MAX_CLIENTS + 1];
    int timeout_ms = ms;
    int nf = prop_service_pollfds(&g_prop, pfs, PROP_MAX_CLIENTS + 1, &timeout_ms);
    if (timeout_ms > ms) timeout_ms = ms;
    if (timeout_ms < 1) timeout_ms = 1;
    if (nf > 0) (void)poll(pfs, (nfds_t)nf, timeout_ms);
    else usleep((useconds_t)timeout_ms * 1000);
    prop_service_poll(&g_prop);
}

static void qinit_pump_sleep_ms(long ms) {
    if (ms <= 0) return;
    double deadline = mono_sec() + (double)ms / 1000.0;
    for (;;) {
        double rem = deadline - mono_sec();
        if (rem <= 0) break;
        int chunk = (int)(rem * 1000.0 + 0.999);
        if (chunk > 20) chunk = 20;
        if (chunk < 1) chunk = 1;
        qinit_pump_props_ms(chunk);
    }
}

/* ---- 属性变化 → init.rc "on property:" 动作派发 ----
 * 外部进程 setprop（经 /dev/socket/property_service）与 init.rc 自己的 setprop 统一走属性服务；
 * 属性变化先入队再在最外层 drain，动作里的 setprop 只会继续入队，不会递归爆栈。 */
#define PROP_ACT_QUEUE_MAX 128
static int g_prop_act_queue[PROP_ACT_QUEUE_MAX];
static int g_prop_act_queue_n = 0;
static int g_prop_act_draining = 0;

static void enqueue_prop_actions(const char *name, const char *value) {
    for (int i = 0; i < g_rc.nactions; ++i) {
        if (!rc_action_matches_property(&g_rc.actions[i], name, value)) continue;
        if (g_prop_act_queue_n < PROP_ACT_QUEUE_MAX) {
            g_prop_act_queue[g_prop_act_queue_n++] = i;
        } else {
            logmsg("[qinit] prop action queue full, dropping triggered action\n");
        }
    }
}

static void drain_prop_actions(void) {
    if (g_prop_act_draining) return;
    g_prop_act_draining = 1;
    while (g_prop_act_queue_n > 0) {
        int idx = g_prop_act_queue[0];
        g_prop_act_queue_n--;
        memmove(&g_prop_act_queue[0], &g_prop_act_queue[1], (size_t)g_prop_act_queue_n * sizeof(int));
        if (idx >= 0 && idx < g_rc.nactions) rc_run_action_cmds(&g_rc.actions[idx]);
    }
    g_prop_act_draining = 0;
}

static int g_action_depth = 0; /* >0 表示正在执行某条 action 的命令（含 rc_start_service 触发的状态发布） */

/* 属性变化只入队；drain 统一发生在最外层驱动点：rc_exec_trigger 返回时、主循环处理完属性 socket 后。
 * 这样 action 里 setprop、rc_start_service 发布 init.svc.* 都不会在调用栈中途递归执行动作。 */
static void on_property_changed(void *ud, const char *name, const char *value) {
    (void)ud;
    enqueue_prop_actions(name, value);
}

/* 把服务状态发布到 init.svc.<name>（原厂 init 行为；固件 libappframework/libexesvc 依赖它判断服务是否在跑）。 */
static void qinit_publish_service_state(const char *svc_name, const char *state) {
    if (!g_rc_active || !g_prop_ready || !svc_name || !state) return;
    char pname[96];
    snprintf(pname, sizeof pname, "init.svc.%s", svc_name);
    int r = prop_service_set(&g_prop, pname, state, 1);
    if (r != 0) {
        char msg[200];
        snprintf(msg, sizeof msg, "[qinit] publish %s=%s failed (%d)\n", pname, state, r);
        logmsg(msg);
    }
}

/* ctl.start / ctl.stop / ctl.restart 的属性服务回调 */
static int on_ctl_request(void *ud, const char *action, const char *service) {
    (void)ud;
    if (!service || !*service) return -1;
    if (strcmp(action, "start") == 0) {
        return rc_start_service(service) > 0 ? 0 : -1;
    } else if (strcmp(action, "stop") == 0) {
        return rc_stop_service(service);
    } else if (strcmp(action, "restart") == 0) {
        (void)rc_stop_service(service);
        return rc_start_service(service) > 0 ? 0 : -1;
    }
    return -1;
}

/* 原厂 init 会拉起这些服务，但模拟器没有对应硬件/宿主接管：显式列出原因，不静默跳过。 */
static const char *sim_skip_service_reason(const char *name) {
    if (strcmp(name, "console") == 0) return "serial console is owned by host console log";
    if (strcmp(name, "watchdog_pet") == 0) return "no /dev/watchdog in QEMU (host watchdog not needed)";
    if (strcmp(name, "readbtchip") == 0) return "BT/WiFi chip probe (chipcheck) targets real hardware";
    return NULL;
}

/* exec 白名单式跳过：只匹配精确路径，避免将来别的固件脚本被 substring 误伤。 */
static const char *sim_skip_exec_reason(const rc_cmd_t *cmd) {
    for (int i = 0; i < cmd->argc; ++i) {
        if (strcmp(cmd->args[i], "/sbin/sys_setup.sh") == 0)
            return "/sbin/sys_setup.sh (zram/overlay/system-panic setup differs under QEMU)";
        if (strcmp(cmd->args[i], "/sbin/launcherAdj.sh") == 0)
            return "/sbin/launcherAdj.sh (process priority/oops tuning for real kernel, no-op in QEMU)";
    }
    return NULL;
}

static void rc_log_skip(const char *what, const char *detail) {
    char msg[512];
    snprintf(msg, sizeof msg, "[qinit] rc skip: %s %s\n", what, detail ? detail : "");
    logmsg(msg);
}

/* Android init 支持命令参数里的 ${prop} 展开；这里在动作执行时按当前属性值替换。 */
static void expand_props(const char *in, char *out, size_t cap) {
    size_t o = 0;
    const char *p = in;
    while (*p && o + 1 < cap) {
        if (p[0] == '$' && p[1] == '{') {
            const char *end = strchr(p + 2, '}');
            if (end) {
                char key[64];
                size_t klen = (size_t)(end - (p + 2));
                if (klen >= sizeof key) klen = sizeof key - 1;
                memcpy(key, p + 2, klen);
                key[klen] = '\0';
                char val[PROP_VALUE_MAX];
                val[0] = '\0';
                if (g_prop_ready) {
                    prop_service_get(&g_prop, key, val, sizeof val);
                } else {
                    const char *v = rc_get_prop(&g_rc, key);
                    if (v) snprintf(val, sizeof val, "%s", v);
                }
                size_t vl = strlen(val);
                if (o + vl >= cap - 1) vl = cap - 1 - o;
                memcpy(out + o, val, vl);
                o += vl;
                p = end + 1;
                continue;
            }
        }
        out[o++] = *p++;
    }
    out[o] = '\0';
}

/* 执行 rc 的 exec 命令并限时（原厂 init 是同步等 exec 子进程退出；模拟器加 5s 上限防止固件硬件工具卡死）。
 * 与原厂一致：按固件 init 的全局 envp（on init 的 export：PATH/LD_LIBRARY_PATH 等）执行，
 * bare command（如 `exec mdev -s`）靠 PATH 查找；child 环境去掉模拟器插桩的 LD_PRELOAD。 */
static int run_cmd_timeout(char *const argv[], int timeout_ms) {
    pid_t p = fork();
    if (p == 0) {
        int nfd = open("/dev/null", O_RDONLY);
        if (nfd >= 0) { dup2(nfd, 0); if (nfd > 0) close(nfd); }
        static char *child_env[160];
        int ce = 0;
        for (int i = 0; envp[i] && ce < 159; ++i) {
            if (strncmp(envp[i], "LD_PRELOAD=", 11) == 0) continue;
            child_env[ce++] = envp[i];
        }
        child_env[ce] = NULL;
        for (int i = 0; i < ce; ++i) {
            if (strncmp(child_env[i], "PATH=", 5) == 0) {
                setenv("PATH", child_env[i] + 5, 1);
                break;
            }
        }
        execvpe(argv[0], argv, child_env);
        dprintf(2, "[qinit] rc exec %s failed: %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    if (p < 0) return -1;
    double deadline = mono_sec() + (double)timeout_ms / 1000.0;
    for (;;) {
        int st = 0;
        pid_t r = waitpid(p, &st, WNOHANG);
        if (r == p) {
            if (WIFEXITED(st)) return WEXITSTATUS(st);
            if (WIFSIGNALED(st)) return -WTERMSIG(st);
            return -1;
        }
        double rem = deadline - mono_sec();
        if (rem <= 0) {
            kill(p, SIGKILL);
            waitpid(p, &st, 0);
            return -2;
        }
        int chunk = (int)(rem * 1000.0 + 0.999);
        if (chunk > 20) chunk = 20;
        if (chunk < 1) chunk = 1;
        qinit_pump_props_ms(chunk);
    }
}

/* write 命令只允许写模拟器自己的 /proc/sys、/sys、/tmp，避免固件脚本改坏 QEMU 宿主可见状态 */
static void rc_write_sysfs(const char *path, const char *data) {
    if (!(strncmp(path, "/proc/sys/", 10) == 0 || strncmp(path, "/sys/", 5) == 0 || strncmp(path, "/tmp/", 5) == 0)) {
        rc_log_skip("write(denied path)", path);
        return;
    }
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) {
        if (strcmp(path, "/proc/sys/kernel/hotplug") == 0 && errno == ENOENT) {
            rc_log_skip("write /proc/sys/kernel/hotplug (QEMU vexpress kernel has no uevent_helper)", "");
            return;
        }
        char msg[256];
        snprintf(msg, sizeof msg, "[qinit] rc write %s failed: %s\n", path, strerror(errno));
        logmsg(msg);
        return;
    }
    ssize_t w = write(fd, data, strlen(data));
    (void)w;
    close(fd);
}

static void rc_run_action_cmds(rc_action_t *act) {
    if (!act) return;
    g_action_depth++;
    for (int i = 0; i < act->ncmds; ++i) {
        rc_cmd_t *cmd = &act->cmds[i];
        /* 参数先做 ${prop} 展开（不改写原始 cmds，每次执行都按当前属性值重新展开） */
        char argbuf[RC_MAX_ARGS][256];
        char *xargs[RC_MAX_ARGS + 1];
        int xc = 0;
        for (int k = 0; k < cmd->argc && k < RC_MAX_ARGS; ++k) {
            expand_props(cmd->args[k], argbuf[k], sizeof argbuf[k]);
            xargs[xc++] = argbuf[k];
        }
        xargs[xc] = NULL;
        const char *v = cmd->verb;

        if (strcmp(v, "start") == 0 && xc >= 1) {
            const char *skip = sim_skip_service_reason(xargs[0]);
            if (skip) {
                char d[200];
                snprintf(d, sizeof d, "start %s (%s)", xargs[0], skip);
                rc_log_skip("service", d);
            } else {
                rc_start_service(xargs[0]);
            }
        } else if (strcmp(v, "stop") == 0 && xc >= 1) {
            rc_stop_service(xargs[0]);
        } else if (strcmp(v, "restart") == 0 && xc >= 1) {
            rc_restart_service(xargs[0]);
        } else if (strcmp(v, "class_start") == 0 && xc >= 1) {
            rc_class_start(xargs[0]);
        } else if (strcmp(v, "class_stop") == 0 && xc >= 1) {
            rc_class_stop(xargs[0]);
        } else if (strcmp(v, "setprop") == 0 && xc >= 2) {
            rc_set_prop(xargs[0], xargs[1]);
        } else if (strcmp(v, "trigger") == 0 && xc >= 1) {
            rc_exec_trigger(xargs[0]);
        } else if (strcmp(v, "export") == 0 && xc >= 2) {
            if (rc_set_export(&g_rc, xargs[0], xargs[1]) != 0) {
                char ew[224];
                snprintf(ew, sizeof ew, "[qinit] WARNING rc export overflow, dropped %s\n", xargs[0]);
                logmsg(ew);
            }
            if (strcmp(xargs[0], "LATERC") != 0) {
                /* 平台显示边界：真机走 Qt directfb；QEMU 只有 /dev/fb0 + linuxfb，故忽略
                 * init.gui.rc 里 QT_QPA_PLATFORM=directfb 的覆盖（启动日志 platform-adapt 会写明）；
                 * DFBARGS 追加 no-vt 同理。其余 export 原样生效。 */
                if (strcmp(xargs[0], "QT_QPA_PLATFORM") == 0) {
                    /* keep linuxfb */
                } else if (strcmp(xargs[0], "DFBARGS") == 0 && !strstr(xargs[1], "no-vt")) {
                    char dfb[640];
                    snprintf(dfb, sizeof(dfb), "%s,no-vt", xargs[1]);
                    set_env_kv(envp, &nenv, 128, "DFBARGS", dfb);
                } else {
                    set_env_kv(envp, &nenv, 128, xargs[0], xargs[1]);
                }
            }
        } else if (strcmp(v, "mkdir") == 0 && xc >= 1) {
            mkdir_parents(xargs[0]);
        } else if (strcmp(v, "exec") == 0 && xc >= 1) {
            const char *skip = sim_skip_exec_reason(cmd);
            if (skip) {
                rc_log_skip("exec", skip);
            } else {
                char *argv[RC_MAX_ARGS + 1];
                for (int k = 0; k < xc; ++k) argv[k] = xargs[k];
                argv[xc] = NULL;
                int rc = run_cmd_timeout(argv, 5000);
                if (rc != 0) {
                    char msg[320];
                    snprintf(msg, sizeof msg, "[qinit] rc exec %s -> %s (%d)\n", xargs[0],
                             rc == -2 ? "timeout" : "nonzero", rc);
                    logmsg(msg);
                }
            }
        } else if (strcmp(v, "write") == 0 && xc >= 2) {
            char data[512];
            size_t dl = 0;
            for (int k = 1; k < xc && dl + 2 < sizeof data; ++k) {
                if (k > 1) data[dl++] = ' ';
                size_t al = strlen(xargs[k]);
                if (dl + al >= sizeof data - 1) al = sizeof data - 1 - dl;
                memcpy(data + dl, xargs[k], al);
                dl += al;
            }
            data[dl] = '\0';
            rc_write_sysfs(xargs[0], data);
        } else if (strcmp(v, "chmod") == 0 && xc >= 2) {
            unsigned long mode = strtoul(xargs[0], NULL, 8);
            if (chmod(xargs[1], (mode_t)mode) != 0) rc_log_skip("chmod failed", xargs[1]);
        } else if (strcmp(v, "chown") == 0 && xc >= 3) {
            char *e1 = NULL, *e2 = NULL;
            long uid = strtol(xargs[0], &e1, 10);
            long gid = strtol(xargs[1], &e2, 10);
            if (e1 && *e1 == '\0' && e2 && *e2 == '\0') {
                if (chown(xargs[2], (uid_t)uid, (gid_t)gid) != 0) rc_log_skip("chown failed", xargs[2]);
            } else {
                rc_log_skip("chown(non-numeric names ignored)", xargs[2]);
            }
        } else if (strcmp(v, "symlink") == 0 && xc >= 2) {
            unlink(xargs[1]);
            if (symlink(xargs[0], xargs[1]) != 0) rc_log_skip("symlink failed", xargs[1]);
        } else if (strcmp(v, "copy") == 0 && xc >= 2) {
            copyfile(xargs[0], xargs[1]);
        } else if (strcmp(v, "msleep") == 0 && xc >= 1) {
            long ms = strtol(xargs[0], NULL, 10);
            if (ms > 0) {
                if (ms > 5000) ms = 5000;
                qinit_pump_sleep_ms(ms);
            }
        } else if (strcmp(v, "wait") == 0 && xc >= 1) {
            long timeout = xc >= 2 ? strtol(xargs[1], NULL, 10) : 1000;
            if (timeout > 5000) timeout = 5000;
            double deadline = mono_sec() + (double)timeout / 1000.0;
            while (access(xargs[0], F_OK) != 0 && mono_sec() < deadline) {
                double rem = deadline - mono_sec();
                int chunk = (int)(rem * 1000.0 + 0.999);
                if (chunk > 20) chunk = 20;
                if (chunk < 1) chunk = 1;
                qinit_pump_props_ms(chunk);
            }
            if (access(xargs[0], F_OK) != 0) rc_log_skip("wait timeout", xargs[0]);
        } else if (strcmp(v, "hostname") == 0 && xc >= 1) {
            int hf = open("/proc/sys/kernel/hostname", O_WRONLY | O_CLOEXEC);
            if (hf >= 0) {
                ssize_t w = write(hf, xargs[0], strlen(xargs[0]));
                (void)w;
                close(hf);
            }
        } else if (strcmp(v, "insmod") == 0 || strcmp(v, "mount") == 0 || strcmp(v, "ifup") == 0 ||
                   strcmp(v, "rm") == 0 || strcmp(v, "rmdir") == 0 || strcmp(v, "mknod") == 0 ||
                   strcmp(v, "chroot") == 0 || strcmp(v, "load_persist_props") == 0 ||
                   strcmp(v, "verity_load_state") == 0 || strcmp(v, "update_linker_config") == 0 ||
                   strcmp(v, "restorecon") == 0 || strcmp(v, "restorecon_recursive") == 0) {
            char detail[300];
            snprintf(detail, sizeof detail, "%s %s", v, xc > 0 ? xargs[0] : "");
            rc_log_skip("platform-cmd", detail);
        } else {
            char detail[200];
            snprintf(detail, sizeof detail, "%s (unsupported verb)", v);
            rc_log_skip("unknown", detail);
        }
    }
    g_action_depth--;
}

/* 任意来源（qinit 序列、固件动作里的 trigger、属性动作）执行 trigger 都走这里，可重复触发；
 * 仅在入口登记启动阶段已执行，供 qinit 自己的启动序列（rc_boot_trigger）判断是否需要跳过。 */
static void rc_exec_trigger(const char *trigger_name) {
    if (!trigger_name || !*trigger_name) return;
    rc_mark_trigger_fired(&g_rc, trigger_name);
    if (strcmp(trigger_name, "sdk_laterc") == 0 || strcmp(trigger_name, "app_laterc") == 0) {
        /* LATERC 文件本身是标准 rc 语法（on sdk_laterc / on app_laterc + export）；交给同一解析器，
         * 随后按 trigger 正常执行，不再用单独的行解析器。 */
        const char *laterc = rc_get_export(&g_rc, "LATERC");
        if (laterc && *laterc) {
            char msg[256];
            snprintf(msg, sizeof(msg), "[qinit] rc laterc: parse %s for trigger %s\n", laterc, trigger_name);
            logmsg(msg);
            if (rc_load_file(&g_rc, laterc, 0) != 0) {
                char em[256];
                snprintf(em, sizeof em, "[qinit] rc laterc: %s missing\n", laterc);
                logmsg(em);
            }
        }
    }
    char msg[160];
    snprintf(msg, sizeof(msg), "[qinit] rc trigger %s\n", trigger_name);
    logmsg(msg);
    int nact = g_rc.nactions; /* 快照：执行过程中新增的 action 留给后续 trigger */
    for (int i = 0; i < nact; ++i) {
        rc_action_t *a = &g_rc.actions[i];
        if (a->kind == RC_ACT_TRIGGER && strcmp(a->name, trigger_name) == 0) {
            rc_run_action_cmds(a);
        }
    }
    /* 最外层 trigger 返回前把本次（及级联）触发产生的 property 动作全部跑完 */
    if (g_action_depth == 0) drain_prop_actions();
    if (g_rc_active) {
        if (strcmp(trigger_name, "sdk_laterc") == 0) {
            const char *pc = get_env_kv(envp, nenv, "SP_CONFIG_MODEL_GEMINI_PROJECT_CODE");
            const char *cv = get_env_kv(envp, nenv, "SP_CONFIG_MODEL_CUSTOMER_VERSION");
            const char *bv = get_env_kv(envp, nenv, "SP_CONFIG_MODEL_SDK_PUBLISH_VERSION");
            char eb[224];
            snprintf(eb, sizeof eb, "[qinit] rc laterc: sdk_laterc applied PROJECT_CODE=%s CUSTOMER_VERSION=%s SDK=%s\n",
                     pc ? pc : "<unset>", cv ? cv : "<unset>", bv ? bv : "<unset>");
            logmsg(eb);
        } else if (strcmp(trigger_name, "app_laterc") == 0) {
            const char *pf = get_env_kv(envp, nenv, "SP_CONFIG_MODEL_PLATFORM_CFG");
            char eb[224];
            snprintf(eb, sizeof eb, "[qinit] rc laterc: app_laterc applied PLATFORM_CFG=%s\n", pf ? pf : "<unset>");
            logmsg(eb);
        }
    }
}

static void rc_set_prop(const char *key, const char *val) {
    if (!key || !*key || !val) return;
    char msg[256];
    snprintf(msg, sizeof(msg), "[qinit] rc setprop %s=%s\n", key, val);
    logmsg(msg);
    if (g_prop_ready) {
        /* 走属性服务：写 /dev/__properties__ 并通过回调触发 on property: 动作（含 ctl.* 指令） */
        int r = prop_service_set(&g_prop, key, val, 1);
        if (r != 0) {
            char em[256];
            snprintf(em, sizeof em, "[qinit] rc setprop %s rejected (%d): %s\n", key, r, g_prop.last_reject);
            logmsg(em);
        }
        return;
    }
    int changed = rc_set_prop_val(&g_rc, key, val);
    if (changed > 0) {
        enqueue_prop_actions(key, val);
        drain_prop_actions();
    }
}

static pid_t rc_start_service(const char *name) {
    rc_service_t *svc = rc_find_service(&g_rc, name);
    if (!svc) {
        char msg[160];
        snprintf(msg, sizeof(msg), "[qinit] rc start %s: not declared in init.rc\n", name);
        logmsg(msg);
        return -1;
    }
    if (svc->pid > 0) return svc->pid;
    if (svc->argc <= 0) return -1;
    if (access(svc->argv[0], X_OK) != 0) {
        char msg[512];
        snprintf(msg, sizeof(msg), "[qinit] rc start %s: missing %s\n", name, svc->argv[0]);
        logmsg(msg);
        return -1;
    }

    char *svc_env[160];
    memset(svc_env, 0, sizeof(svc_env));
    build_service_env(svc, svc_env, 160);

    if (strcmp(name, "Launcher") == 0) {
        int ncnt = 0;
        while (svc_env[ncnt]) ncnt++;
        const char *pl = get_env_kv(svc_env, ncnt, "LD_PRELOAD");
        const char *zui = get_env_kv(svc_env, ncnt, "ZLINK_UI_ACTIVE");
        char msg[512];
        snprintf(msg, sizeof(msg), "[qinit] rc Launcher env LD_PRELOAD='%s' ZLINK_UI_ACTIVE='%s'\n",
                 pl ? pl : "", zui ? zui : "<unset>");
        logmsg(msg);
    }

    char *argv[RC_MAX_ARGS + 1];
    int ac = 0;
    for (int i = 0; i < svc->argc && ac < RC_MAX_ARGS; ++i) argv[ac++] = svc->argv[i];
    argv[ac] = NULL;

    pid_t p = fork();
    if (p == 0) {
        if (strcmp(name, "Launcher") == 0) chdir("/application");
        int fd = open(svc->logpath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        int nfd = open("/dev/null", O_RDONLY);
        if (nfd >= 0) { dup2(nfd, 0); if (nfd > 0) close(nfd); }
        execve(argv[0], argv, svc_env);
        dprintf(2, "exec %s failed: %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    free_env_list(svc_env);
    svc->pid = p;
    svc->started = 1;
    svc->restart_at = 0.0;
    svc->last_start_at = mono_sec();
    if (strcmp(name, "Launcher") == 0) g_launcher_pid = p;

    char msg[256];
    snprintf(msg, sizeof(msg), "[qinit] started %s pid=%d\n", name, p);
    logmsg(msg);

    /* 原厂 init 在服务启动后把 init.svc.<name> 置为 running（固件用 getprop 等待服务就绪） */
    qinit_publish_service_state(name, "running");

    /* 核心服务之间稍作让步，确保 servicemanager 先注册好 Binder */
    if (strcmp(name, "servicemanager") == 0) usleep(150000);
    else if (strcmp(name, "resourcemanager") == 0 || strcmp(name, "pfc_server") == 0 || strcmp(name, "vs_server") == 0) usleep(50000);
    return p;
}

static int rc_stop_service(const char *name) {
    rc_service_t *svc = rc_find_service(&g_rc, name);
    if (!svc) {
        char msg[160];
        snprintf(msg, sizeof msg, "[qinit] rc stop %s: not declared in init.rc\n", name);
        logmsg(msg);
        return -1;
    }
    svc->restart_at = 0.0;
    svc->started = 0;
    if (svc->pid > 0) {
        pid_t p = svc->pid;
        kill(p, SIGKILL);
        int st = 0;
        waitpid(p, &st, 0);
        svc->pid = -1;
        if (strcmp(name, "Launcher") == 0) g_launcher_pid = -1;
        char msg[160];
        snprintf(msg, sizeof msg, "[qinit] stopped %s (pid=%d)\n", name, (int)p);
        logmsg(msg);
    }
    qinit_publish_service_state(name, "stopped");
    return 0;
}

static int rc_restart_service(const char *name) {
    rc_service_t *svc = rc_find_service(&g_rc, name);
    if (!svc) {
        char msg[160];
        snprintf(msg, sizeof msg, "[qinit] rc restart %s: not declared in init.rc\n", name);
        logmsg(msg);
        return -1;
    }
    (void)rc_stop_service(name);
    return rc_start_service(name) > 0 ? 0 : -1;
}

static void rc_class_start(const char *cls) {
    if (!cls || !*cls) return;
    for (int i = 0; i < g_rc.nservices; ++i) {
        rc_service_t *svc = &g_rc.services[i];
        if (svc->disabled) continue;
        if (strcmp(svc->cls, cls) != 0) continue;
        const char *skip = sim_skip_service_reason(svc->name);
        if (skip) {
            char d[200];
            snprintf(d, sizeof d, "class_start %s: %s (%s)", cls, svc->name, skip);
            rc_log_skip("service", d);
            continue;
        }
        rc_start_service(svc->name);
    }
}

static void rc_class_stop(const char *cls) {
    if (!cls || !*cls) return;
    for (int i = 0; i < g_rc.nservices; ++i) {
        rc_service_t *svc = &g_rc.services[i];
        if (strcmp(svc->cls, cls) == 0 && svc->pid > 0) rc_stop_service(svc->name);
    }
}

static void rc_reap_services(void) {
    double now = mono_sec();
    for (int i = 0; i < g_rc.nservices; ++i) {
        rc_service_t *svc = &g_rc.services[i];
        if (svc->pid > 0) {
            int st = 0;
            pid_t r = waitpid(svc->pid, &st, WNOHANG);
            if (r != svc->pid) continue;
            int sig = WIFSIGNALED(st) ? WTERMSIG(st) : 0;
            int code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
            char fb[192];
            snprintf(fb, sizeof fb, "[qinit] %s exited signal=%d code=%d\n", svc->name, sig, code);
            logmsg(fb);
            if (strcmp(svc->name, "Launcher") == 0) {
                dump_log_tail("launcher.log", svc->logpath, 1400);
                int mf = open("/tmp/sp/log/launcher-exit", O_WRONLY | O_CREAT | O_TRUNC, 0644);
                if (mf >= 0) {
                    char mb[128];
                    int ml = snprintf(mb, sizeof mb, "signal=%d code=%d\n", sig, code);
                    write(mf, mb, (size_t)ml);
                    close(mf);
                }
                g_launcher_pid = -1;
            }
            svc->pid = -1;
            svc->last_exit_at = now;
            svc->last_exit_signal = sig;
            svc->last_exit_code = code;
            qinit_publish_service_state(svc->name, "stopped");
            if (svc->oneshot) {
                svc->started = 0;
                continue;
            }
            if (!svc->started) continue; /* 被 stop 停掉的：不自动重启 */

            /* 原厂 init 式 crash-loop 保护：4 分钟内最多重启 4 次，之后置 disabled；退避 1/2/4/8s。
             * 不再对 Launcher 做“只许重启一次”的人为限制——毒固件的反复崩溃是真实行为，必须保留。 */
            if (svc->first_crash_at <= 0.0 || now - svc->first_crash_at > 240.0) {
                svc->first_crash_at = now;
                svc->crash_count = 0;
            }
            svc->crash_count++;
            if (svc->crash_count > 4) {
                svc->restart_at = 0.0;
                char cb[224];
                if (strcmp(svc->name, "Launcher") == 0) {
                    /* Host 用这个专属标记识别 Launcher crash loop（其它服务崩满不误报） */
                    snprintf(cb, sizeof cb, "[qinit] Launcher crash loop disabled after %d crashes in 4min\n",
                             svc->crash_count);
                } else {
                    snprintf(cb, sizeof cb, "[qinit] %s crash loop disabled after %d crashes in 4min\n",
                             svc->name, svc->crash_count);
                }
                logmsg(cb);
                continue;
            }
            double delay = 1.0;
            for (int k = 1; k < svc->crash_count && delay < 8.0; ++k) delay *= 2.0;
            svc->restart_at = now + delay;
            char rb[224];
            snprintf(rb, sizeof rb, "[qinit] %s restart in %ds (crash %d of 4)\n", svc->name, (int)(delay + 0.5), svc->crash_count);
            logmsg(rb);
        } else if (svc->restart_at > 0.0 && now >= svc->restart_at) {
            svc->restart_at = 0.0;
            rc_start_service(svc->name);
        }
    }
}

static void start_deferred_services(void) {
    /* 严禁无条件补拉 nwserver / bluetooth_server 等未在 init.rc 启动的服务 */
    if (g_rc_active) return;
    if (services_started) return;
    services_started = 1;
    char b[160], msbuf[32];
    fmt_fixed1(msbuf, sizeof msbuf, mono_sec() * 1000.0);
    snprintf(b, sizeof b, "[qinit] deferred_start ms=%s\n", msbuf);
    logmsg(b);
    nice(5);
    run_bg("as_server", "/usr/local/bin/as_server", "/tmp/sp/log/as_server.log");
    usleep(150000);
    run_bg("device_server", "/usr/local/bin/device_server", "/tmp/sp/log/device_server.log");
}

/* CarPlay 接收端：仅 qcarplay=1 时启用。
 *
 * zcarplayd 是 rt-carplay 的 AirPlay 接收宿主，带 MFi provider：iPhone 经 Wi-Fi
 * 送屏幕流（及真 CarPlay 会话的 /auth-setup MFiSAP 认证）到车机。参数多且含证书
 * 路径，execve 逐个传 cumbersome，统一走 /application/bin/start_carplayd.sh 包装。
 * 首帧之后、nice(5) 低优先级拉起，避免抢 UI 的 CPU。
 * 注意：AE5i 上真 CarPlay 自动激活仍需蓝牙引导段（发 0x4301），该段在 Linux
 * 上走不通（无标准 BT 栈）——本开关只让 AirPlay 接收段就绪，见接入计划文档。
 */
static void spawn_carplayd(void) {
    const char *script = "/application/bin/start_carplayd.sh";
    if (!enable_carplay) return;
    if (access(script, X_OK) != 0) {
        logmsg("[qinit] qcarplay=1 but start_carplayd.sh missing\n");
        return;
    }
    nice(5);
    run_bg("zcarplayd", script, "/tmp/sp/log/zcarplayd.log");
}

/* 采集 guest 当前所有 TCP LISTEN（state 0A）的本地端口，升序去重后写入
 * "22 10086 10950 18080" 这样的空格分隔串；无监听则写空串。
 * 数据源是内核 /proc/net/tcp + /proc/net/tcp6，不依赖任何固件进程：
 * 原厂 / v0.25 / v0.26、legacy 与 init.rc 模式都能如实反映端口监听状态。
 * 注：只统计 TCP LISTEN（用户所说的“监听端口”即 OTA/10086/18080/sshd 等 TCP 服务）；
 * UDP 只有 bind 没有 listen 语义，且大量进程会绑定临时 UDP 端口，列出来只会刷屏。 */
static void collect_listen_ports(char *out, size_t cap) {
    if (cap == 0) return;
    out[0] = 0;
    if (cap < 8) return;
    int ports[64];
    int n = 0;
    static const char *const files[2] = { "/proc/net/tcp", "/proc/net/tcp6" };
    for (int fi = 0; fi < 2; ++fi) {
        FILE *f = fopen(files[fi], "r");
        if (!f) continue;
        char line[256];
        int first = 1;
        while (fgets(line, sizeof line, f)) {
            if (first) { first = 0; continue; } /* 跳过表头 sl local_address ... */
            /* 行格式：sl local_address(HEXIP:HEXPORT) rem_address st ... */
            unsigned int lport = 0, st = 0;
            if (sscanf(line, " %*u: %*[0-9A-Fa-f]:%x %*[0-9A-Fa-f]:%*x %x",
                       &lport, &st) != 2) continue;
            if (st != 0x0A || lport == 0 || lport > 65535) continue;
            int dup = 0;
            for (int i = 0; i < n; ++i) {
                if (ports[i] == (int)lport) { dup = 1; break; }
            }
            if (!dup && n < (int)(sizeof ports / sizeof ports[0])) ports[n++] = (int)lport;
        }
        fclose(f);
    }
    /* 插入排序（端口数量很少） */
    for (int i = 1; i < n; ++i) {
        int v = ports[i], j = i - 1;
        while (j >= 0 && ports[j] > v) { ports[j + 1] = ports[j]; --j; }
        ports[j + 1] = v;
    }
    size_t used = 0;
    for (int i = 0; i < n; ++i) {
        int w = snprintf(out + used, cap - used, "%s%d", i ? " " : "", ports[i]);
        if (w < 0 || (size_t)w >= cap - used) { out[used] = 0; break; }
        used += (size_t)w;
    }
}

/* 串口控制通道（/dev/ttyAMA2 ↔ Host unix socket /tmp/ae5i-ser2.sock）
 * 完全替代旧的模拟器注入 SSH(dropbear) 方案；22 端口现在只由固件自身用户态 sshd 决定。
 * Host → guest（逐行）：
 *   CTRL throttle=.. brake=.. gear=.. ...   → 原子写入 /tmp/sp/controls（物理输入总线）
 *   KEY seq down|up code                    → 原子写入 /tmp/sp/ae5.key（按键注入）
 *   TRIGGER seq plugin trigger arg...       → 原子写入 /tmp/sp/trigger（插件触发器）
 *   PING                                    → PONG
 * guest → Host：
 *   READY
 *   TELEMETRY key=value key=value ...       → /tmp/sp/telemetry.env 内容变化时推送
 */
static void simctl_write_atomic(const char *path, const char *data) {
    char tmp[360];
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        size_t len = strlen(data);
        ssize_t w = write(fd, data, len);
        (void)w;
        close(fd);
        rename(tmp, path);
    }
}

static void simctl_send(int fd, const char *s, size_t len) {
    size_t off = 0;
    int tries = 0;
    while (off < len && tries < 20) {
        ssize_t n = write(fd, s + off, len - off);
        if (n > 0) { off += (size_t)n; continue; }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd;
            pfd.fd = fd; pfd.events = POLLOUT; pfd.revents = 0;
            if (poll(&pfd, 1, 20) <= 0) { tries++; continue; }
            continue;
        }
        break;
    }
}

static void simctl_handle_line(int fd, char *line) {
    if (strncmp(line, "CTRL ", 5) == 0) {
        const char *payload = line + 5;
        char buf[2048];
        snprintf(buf, sizeof buf, "%.2046s\n", payload); /* 超长控制行按缓冲区上限截断 */
        simctl_write_atomic("/tmp/sp/controls", buf);
    } else if (strncmp(line, "KEY ", 4) == 0) {
        const char *payload = line + 4;
        char buf[2048];
        snprintf(buf, sizeof buf, "%.2046s\n", payload);
        simctl_write_atomic("/tmp/sp/ae5.key", buf);
    } else if (strncmp(line, "TRIGGER ", 8) == 0) {
        const char *payload = line + 8;
        char buf[1024];
        snprintf(buf, sizeof buf, "%.1022s\n", payload);
        simctl_write_atomic("/tmp/sp/trigger", buf);
    } else if (strncmp(line, "CFG ", 4) == 0) {
        /* CFG <plugin> key=value key=value ... -> {state_dir}/config/<plugin>.conf
         * 运行时硬件插件参数（控制器限速/相电流/母线电流/工作电压、电池化学体系/电压/容量等）。
         * 插件轮询配置文件，不需要重启固件。 */
        char buf[2048];
        snprintf(buf, sizeof buf, "%.2047s", line + 4);
        char *plugin = buf;
        char *sp = strchr(plugin, ' ');
        if (sp) {
            *sp++ = 0;
            int ok = 1;
            for (const char *q = plugin; *q; q++) {
                if (!((*q >= 'a' && *q <= 'z') || (*q >= '0' && *q <= '9') || *q == '_')) { ok = 0; break; }
            }
            /* 插件名限长（配置文件名要拼进 /tmp/sp/config/<name>.conf，超长直接拒绝而不是截断成同名） */
            if (ok && strlen(plugin) > 64) ok = 0;
            if (ok && *plugin && *sp) {
                mkdir("/tmp/sp/config", 0755);
                char path[256], tmp[280];
                snprintf(path, sizeof path, "/tmp/sp/config/%.64s.conf", plugin);
                snprintf(tmp, sizeof tmp, "%s.tmp", path);
                int cf = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
                if (cf >= 0) {
                    char *save = NULL;
                    for (char *tok = strtok_r(sp, " \t\r\n", &save); tok; tok = strtok_r(NULL, " \t\r\n", &save)) {
                        if (strchr(tok, '=')) {
                            write(cf, tok, strlen(tok));
                            write(cf, "\n", 1);
                        }
                    }
                    close(cf);
                    rename(tmp, path);
                }
            }
        }
    } else if (strncmp(line, "FAULT ", 6) == 0) {
        const char *cmd = line + 6;
        char buf[128];
        snprintf(buf, sizeof buf, "%.126s\n", cmd);
        simctl_write_atomic("/tmp/sp/fault.cmd", buf);
        simctl_send(fd, "FAULT_OK\n", 9);
    } else if (strcmp(line, "PING") == 0) {
        simctl_send(fd, "PONG\n", 5);
    }
}

static void spawn_simctl(void) {
    pid_t p = fork();
    if (p != 0) return;
    setsid();
    int fd = open("/dev/ttyAMA2", O_RDWR | O_NOCTTY);
    if (fd < 0) _exit(1);
    struct termios tio;
    if (tcgetattr(fd, &tio) == 0) {
        cfmakeraw(&tio);
        tcsetattr(fd, TCSANOW, &tio);
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    simctl_send(fd, "READY\n", 6);

    char linebuf[4096];
    size_t linelen = 0;
    char last_tel[8192];
    size_t last_len = 0;
    last_tel[0] = 0;
    long last_tel_push_ms = 0;
    char last_ports[512];
    last_ports[0] = 0;
    int ports_known = 0; /* 首次扫描完（哪怕是空列表）必须上报一次，让 Host 区分“未知”与“无监听” */
    long last_ports_check_ms = 0;

    for (;;) {
        struct pollfd pfd;
        pfd.fd = fd; pfd.events = POLLIN; pfd.revents = 0;
        int pr = poll(&pfd, 1, 20);
        if (pr > 0 && (pfd.revents & (POLLIN | POLLHUP))) {
            /* 串口可能一次积压多行控制命令（例如连续拖动滑块后的合并下发），
             * 循环读到 EAGAIN 再处理遥测，避免 RX FIFO 溢出丢 CFG。 */
            char buf[4096];
            for (;;) {
                ssize_t n = read(fd, buf, sizeof buf);
                if (n <= 0) break;
                for (ssize_t i = 0; i < n; ++i) {
                    char c = buf[i];
                    if (c == '\r') continue;
                    if (c == '\n') {
                        linebuf[linelen] = 0;
                        if (linelen > 0) simctl_handle_line(fd, linebuf);
                        linelen = 0;
                    } else if (linelen < sizeof(linebuf) - 1) {
                        linebuf[linelen++] = c;
                    }
                }
                if (n < (ssize_t)sizeof(buf)) break;
            }
        }
        /* 每 ~100ms 检查 telemetry.env 快照；发生变化且距上次推送 >=400ms 才发给 Host。
         * ttyAMA2 为 115200 串口（约 11KB/s），全量信号约 1.3KB/条；不限速会积压、
         * 让遥测延迟数秒，并挤占 CTRL / KEY / TRIGGER 控制命令。 */
        struct timespec nowts;
        clock_gettime(CLOCK_MONOTONIC, &nowts);
        long nowms = nowts.tv_sec * 1000L + nowts.tv_nsec / 1000000L;
        if (nowms - last_tel_push_ms >= 400) {
            if (access("/tmp/sp/ota.trigger", R_OK) == 0) {
                int ofd = open("/tmp/sp/ota.trigger", O_RDONLY);
                char fname[128] = "GEMINI_PACK.BIN";
                if (ofd >= 0) {
                    ssize_t on = read(ofd, fname, sizeof(fname) - 1);
                    close(ofd);
                    if (on > 0) {
                        fname[on] = 0;
                        while (on > 0 && (fname[on - 1] == '\n' || fname[on - 1] == '\r' || fname[on - 1] == ' '))
                            fname[--on] = 0;
                    }
                    if (!fname[0]) strcpy(fname, "GEMINI_PACK.BIN");
                }
                unlink("/tmp/sp/ota.trigger");
                usleep(300000);
                sync();
                char ppath[256];
                snprintf(ppath, sizeof ppath, "/media/flash/userdata/%s", fname);
                int pfd = open(ppath, O_RDONLY);
                off_t psz = (pfd >= 0) ? lseek(pfd, 0, SEEK_END) : -1;
                if (pfd >= 0) close(pfd);
                if (psz >= 1048576) {
                    char msg[200], logb[220];
                    int mn = snprintf(msg, sizeof msg, "OTA_FLASH %.126s\n", fname);
                    snprintf(logb, sizeof logb, "[qinit] OTA_FLASH %.126s (%lld bytes)\n", fname, (long long)psz);
                    logmsg(logb);
                    if (mn > 0) simctl_send(fd, msg, (size_t)mn);
                } else {
                    char logb[280];
                    snprintf(logb, sizeof logb, "[qinit] OTA_FLASH ignored: %.220s missing/small (%lld)\n",
                             ppath, (long long)psz);
                    logmsg(logb);
                }
            }
            int tfd = open("/tmp/sp/telemetry.env", O_RDONLY);
            if (tfd >= 0) {
                char tel[8192];
                ssize_t tn = read(tfd, tel, sizeof(tel) - 1);
                close(tfd);
                if (tn > 0) {
                    tel[tn] = 0;
                    for (ssize_t i = 0; i < tn; ++i)
                        if (tel[i] == '\n' || tel[i] == '\r') tel[i] = ' ';
                    if (tn != (ssize_t)last_len || memcmp(tel, last_tel, (size_t)tn) != 0) {
                        memcpy(last_tel, tel, (size_t)tn);
                        last_len = (size_t)tn;
                        last_tel[tn] = 0;
                        char out[9000];
                        int on = snprintf(out, sizeof out, "TELEMETRY %s\n", tel);
                        if (on > 0) simctl_send(fd, out, (size_t)on);
                        last_tel_push_ms = nowms;
                    }
                }
            }
        }
        /* 每 ~500ms 抓一次 TCP LISTEN 端口；首次必发（含空列表），之后仅在集合变化时推送：
         *   PORTS 10086 10950 18080\n
         * Host 据此实时刷新状态栏的监听端口（10086 由原厂 p2ptoolserver 晚些拉起时也能同步出现）。
         * 走独立节流，不受上面遥测 400ms 节流影响；一行的串口开销可忽略。 */
        if (nowms - last_ports_check_ms >= 500) {
            last_ports_check_ms = nowms;
            char cur[256];
            collect_listen_ports(cur, sizeof cur);
            if (!ports_known || strcmp(cur, last_ports) != 0) {
                char out[300];
                int on;
                if (cur[0]) on = snprintf(out, sizeof out, "PORTS %s\n", cur);
                else on = snprintf(out, sizeof out, "PORTS\n");
                if (on > 0) simctl_send(fd, out, (size_t)on);
                snprintf(last_ports, sizeof last_ports, "%s", cur);
                ports_known = 1;
            }
        }
    }
    _exit(0);
}

/* zui 模式：UI 极轻量，先拉起 UI 再启动原厂后台服务，保留车辆/音频/投屏硬解等能力 */
static void start_all_services(void) {
    if (g_rc_active) return;
    if (services_started) return;
    services_started = 1;
    logmsg("[qinit] starting services (zui mode)\n");
    run_bg("servicemanager", "/usr/local/bin/servicemanager", "/tmp/sp/log/servicemanager.log");
    run_bg("resourcemanager", "/usr/local/bin/resourcemanager", "/tmp/sp/log/resourcemanager.log");
    run_bg("pfc_server", "/usr/local/bin/pfc_server", "/tmp/sp/log/pfc_server.log");
    run_bg("vs_server", "/usr/local/bin/vs_server", "/tmp/sp/log/vs_server.log");
    run_bg("as_server", "/usr/local/bin/as_server", "/tmp/sp/log/as_server.log");
    run_bg("device_server", "/usr/local/bin/device_server", "/tmp/sp/log/device_server.log");
}

/* 静态开机画面调色板：纯黑 / 深灰 / 浅灰 / 纯白（极简黑白 4 级灰阶） */
static const unsigned int bootlogo_pal[4] = {
    0x00000000u, 0x00555555u, 0x00AAAAAAu, 0x00FFFFFFu,
};

typedef struct {
    unsigned long w, h, stride;
    int fmt; /* 1 = ZLG1 4 色 2bpp；2 = ZLG2 RGB565 */
    unsigned char *buf;
} BootLogo;

static unsigned short rgb565(unsigned int c) {
    unsigned int r = (c >> 16) & 0xff, g = (c >> 8) & 0xff, b = c & 0xff;
    return (unsigned short)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
}

static int load_bootlogo(BootLogo *l) {
    memset(l, 0, sizeof *l);
    int fd = open("/tmp/sp/bootlogo.bin", O_RDONLY);
    if (fd < 0) return -1;
    unsigned char hdr[16];
    if (read(fd, hdr, 16) != 16) { close(fd); return -1; }
    if (memcmp(hdr, "ZLG1", 4) == 0) l->fmt = 1;
    else if (memcmp(hdr, "ZLG2", 4) == 0) l->fmt = 2;
    else { close(fd); return -1; }
    l->w = hdr[4] | (hdr[5] << 8) | (hdr[6] << 16) | ((unsigned long)hdr[7] << 24);
    l->h = hdr[8] | (hdr[9] << 8) | (hdr[10] << 16) | ((unsigned long)hdr[11] << 24);
    if (l->w == 0 || l->h == 0 || l->w > 4096 || l->h > 4096) { close(fd); return -1; }
    if (l->fmt == 1) {
        if (l->w & 3) { close(fd); return -1; }
        l->stride = (l->w * 2 + 7) / 8;
    } else {
        if ((l->w & 1) || l->w > 4096 / 2) { close(fd); return -1; }
        l->stride = l->w * 2;
    }
    l->buf = malloc(l->stride * l->h);
    if (!l->buf) { close(fd); return -1; }
    ssize_t got = 0;
    while (got < (ssize_t)(l->stride * l->h)) {
        ssize_t r = read(fd, l->buf + got, l->stride * l->h - got);
        if (r <= 0) break;
        got += r;
    }
    close(fd);
    if (got != (ssize_t)(l->stride * l->h)) { free(l->buf); l->buf = NULL; return -1; }
    return 0;
}

static void fb_px_rgb(const unsigned char *px, int bpp, int *r, int *g, int *b) {
    if (bpp == 2) {
        unsigned int v = (unsigned int)px[0] | ((unsigned int)px[1] << 8);
        *r = (int)(((v >> 11) & 0x1f) * 255 / 31);
        *g = (int)(((v >> 5) & 0x3f) * 255 / 63);
        *b = (int)((v & 0x1f) * 255 / 31);
    } else {
        *b = px[0]; *g = px[1]; *r = px[2]; /* XRGB8888 little-endian */
    }
}

/* ---------------- 官方开机动画（离线烘焙 ZBA1：1024x600 RGB565LE + 逐帧 LZ4） ---------------- */
static unsigned int ba_rd32(const unsigned char *p) {
    return (unsigned int)p[0] | ((unsigned int)p[1] << 8) |
           ((unsigned int)p[2] << 16) | ((unsigned int)p[3] << 24);
}

static int ba_lz4_decompress(const unsigned char *src, size_t n, unsigned char *dst, size_t outcap) {
    size_t ip = 0, op = 0;
    while (ip < n) {
        unsigned char tok = src[ip++];
        size_t lit = (size_t)(tok >> 4);
        if (lit == 15) {
            unsigned char b;
            do {
                if (ip >= n) return -1;
                b = src[ip++];
                lit += b;
            } while (b == 255);
        }
        if (ip + lit > n || op + lit > outcap) return -1;
        memcpy(dst + op, src + ip, lit);
        ip += lit;
        op += lit;
        if (ip >= n) break;
        if (ip + 2 > n) return -1;
        size_t off = (size_t)src[ip] | ((size_t)src[ip + 1] << 8);
        ip += 2;
        if (off == 0 || off > op) return -1;
        size_t mlen = (size_t)(tok & 15) + 4;
        if ((tok & 15) == 15) {
            unsigned char b;
            do {
                if (ip >= n) return -1;
                b = src[ip++];
                mlen += b;
            } while (b == 255);
        }
        if (op + mlen > outcap) return -1;
        size_t mpos = op - off;
        if (off >= mlen) {
            memcpy(dst + op, dst + mpos, mlen);
        } else {
            for (size_t k = 0; k < mlen; k++) dst[op + k] = dst[mpos + k];
        }
        op += mlen;
    }
    return op == outcap ? 0 : -1;
}

/* 播放 /tmp/sp/bootanim.zpk（官方 anm_logo 的 logo.mkv 有效运动段烘焙，30fps 19 帧约 0.6s）。
 * 最后一帧保持到 zui2 首帧接管；资产缺失/格式不符返回 -1，由调用方回退静态官方 Logo。 */
static int play_bootanim(void) {
    int fd = open("/tmp/sp/bootanim.zpk", O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 24) { close(fd); return -1; }
    size_t fsz = (size_t)st.st_size;
    unsigned char *file = malloc(fsz);
    if (!file) { close(fd); return -1; }
    size_t got = 0;
    while (got < fsz) {
        ssize_t r = read(fd, file + got, fsz - got);
        if (r <= 0) break;
        got += (size_t)r;
    }
    close(fd);
    if (got != fsz || memcmp(file, "ZBA1", 4) != 0) { free(file); return -1; }
    unsigned int w = ba_rd32(file + 4), h = ba_rd32(file + 8);
    unsigned int fps = ba_rd32(file + 12), nframes = ba_rd32(file + 16);
    if (w < 1 || h < 1 || w > 2048 || h > 2048 || fps < 1 || fps > 120 ||
        nframes < 1 || nframes > 300 || 24 + (size_t)nframes * 8 > fsz) {
        free(file); return -1;
    }
    int fbfd = open("/dev/fb0", O_RDWR);
    if (fbfd < 0) { free(file); return -1; }
    struct fb_var_screeninfo vi;
    memset(&vi, 0, sizeof vi);
    if (ioctl(fbfd, FBIOGET_VSCREENINFO, &vi) < 0 ||
        (unsigned int)vi.xres != w || (unsigned int)vi.yres != h) {
        close(fbfd); free(file); return -1;
    }
    int bpp = vi.bits_per_pixel / 8;
    if (bpp != 2 && bpp != 4) { close(fbfd); free(file); return -1; }
    unsigned long vstride = vi.xres_virtual ? vi.xres_virtual : w;
    unsigned long fbsz = vstride * h * (unsigned long)bpp;
    unsigned char *m = mmap(NULL, fbsz, PROT_READ | PROT_WRITE, MAP_SHARED, fbfd, 0);
    if (m == MAP_FAILED) { close(fbfd); free(file); return -1; }
    size_t rawsz = (size_t)w * h * 2;
    unsigned char *raw = malloc(rawsz);
    if (!raw) { munmap(m, fbsz); close(fbfd); free(file); return -1; }

    logmsg("[qinit] bootanim_start\n");
    double t0 = mono_sec();
    int fail = 0;
    for (unsigned int i = 0; i < nframes; i++) {
        unsigned int off = ba_rd32(file + 24 + (size_t)i * 8);
        unsigned int csz = ba_rd32(file + 28 + (size_t)i * 8);
        if (off > fsz || csz > fsz - off ||
            ba_lz4_decompress(file + off, csz, raw, rawsz) != 0) { fail = 1; break; }
        double deadline = t0 + (double)i / (double)fps;
        for (;;) {
            double now = mono_sec();
            if (now >= deadline) break;
            double wait = deadline - now;
            if (wait > 0.002) usleep((useconds_t)((wait - 0.001) * 1e6));
            else if (wait > 0.0002) usleep(100);
        }
        if (bpp == 2) {
            for (unsigned int y = 0; y < h; y++)
                memcpy(m + (size_t)y * vstride * 2, raw + (size_t)y * w * 2, w * 2);
        } else {
            for (unsigned int y = 0; y < h; y++) {
                unsigned int *row = (unsigned int *)m + (size_t)y * vstride;
                const unsigned char *s = raw + (size_t)y * w * 2;
                for (unsigned int x = 0; x < w; x++) {
                    unsigned int v = (unsigned int)s[x * 2] | ((unsigned int)s[x * 2 + 1] << 8);
                    unsigned int r = ((v >> 11) & 0x1f) * 255 / 31;
                    unsigned int g = ((v >> 5) & 0x3f) * 255 / 63;
                    unsigned int b = (v & 0x1f) * 255 / 31;
                    row[x] = (r << 16) | (g << 8) | b;
                }
            }
        }
    }
    double elapsed = mono_sec() - t0;
    munmap(m, fbsz);
    close(fbfd);
    free(raw);
    free(file);
    if (fail) { logmsg("[qinit] bootanim failed\n"); return -1; }
    char b[160], msbuf[32];
    fmt_fixed1(msbuf, sizeof msbuf, elapsed * 1000.0);
    snprintf(b, sizeof b, "[qinit] bootanim_done frames=%u ms=%s\n", nframes, msbuf);
    logmsg(b);
    return 0;
}

/* 读取 /tmp/sp/bootlogo.bin 并同步绘制到 /dev/fb0（支持 RGB565 与 XRGB8888）。 */
static int draw_bootlogo(void) {
    BootLogo l;
    if (load_bootlogo(&l) != 0) { logmsg("[qinit] bootlogo load failed\n"); return -1; }
    int fbfd = open("/dev/fb0", O_RDWR);
    if (fbfd < 0) { free(l.buf); return -1; }
    struct fb_var_screeninfo vi;
    memset(&vi, 0, sizeof vi);
    if (ioctl(fbfd, FBIOGET_VSCREENINFO, &vi) < 0) { close(fbfd); free(l.buf); return -1; }
    int bpp = vi.bits_per_pixel / 8;
    if (vi.xres != l.w || vi.yres != l.h || (bpp != 2 && bpp != 4)) {
        close(fbfd); free(l.buf); return -1;
    }
    unsigned long vstride = vi.xres_virtual ? vi.xres_virtual : l.w;
    unsigned long size = vstride * l.h * bpp;
    unsigned char *m = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fbfd, 0);
    if (m == MAP_FAILED) { close(fbfd); free(l.buf); return -1; }
    if (l.fmt == 2) {
        const unsigned short *src = (const unsigned short *)l.buf;
        if (bpp == 2) {
            for (unsigned long y = 0; y < l.h; y++)
                memcpy(m + y * vstride * 2, src + y * l.w, l.w * 2);
        } else {
            for (unsigned long y = 0; y < l.h; y++) {
                unsigned int *row = (unsigned int *)m + y * vstride;
                const unsigned short *s = src + y * l.w;
                for (unsigned long x = 0; x < l.w; x++) {
                    unsigned int v = s[x];
                    unsigned int r = ((v >> 11) & 0x1f) * 255 / 31;
                    unsigned int g = ((v >> 5) & 0x3f) * 255 / 63;
                    unsigned int b = (v & 0x1f) * 255 / 31;
                    row[x] = (r << 16) | (g << 8) | b;
                }
            }
        }
        munmap(m, size);
        close(fbfd);
        free(l.buf);
        return 0;
    }
    unsigned short pal565[4];
    for (int q = 0; q < 4; q++) pal565[q] = rgb565(bootlogo_pal[q]);
    if (bpp == 2) {
        for (unsigned long y = 0; y < l.h; y++) {
            const unsigned char *src = l.buf + y * l.stride;
            unsigned short *row = (unsigned short *)m + y * vstride;
            for (unsigned long x4 = 0; x4 < l.w / 4; x4++) {
                unsigned char byte = src[x4];
                row[0] = pal565[(byte >> 6) & 3];
                row[1] = pal565[(byte >> 4) & 3];
                row[2] = pal565[(byte >> 2) & 3];
                row[3] = pal565[byte & 3];
                row += 4;
            }
        }
    } else {
        for (unsigned long y = 0; y < l.h; y++) {
            const unsigned char *src = l.buf + y * l.stride;
            unsigned int *row = (unsigned int *)m + y * vstride;
            for (unsigned long x4 = 0; x4 < l.w / 4; x4++) {
                unsigned char byte = src[x4];
                row[0] = bootlogo_pal[(byte >> 6) & 3];
                row[1] = bootlogo_pal[(byte >> 4) & 3];
                row[2] = bootlogo_pal[(byte >> 2) & 3];
                row[3] = bootlogo_pal[byte & 3];
                row += 4;
            }
        }
    }
    munmap(m, size);
    close(fbfd);
    free(l.buf);
    return 0;
}

/* 开机动画/静态 Logo 显示结束后，保存一帧参考画面。之后 fbprobe 只把
 * 「比参考画面新出现的亮像素」当成 Launcher UI 首帧，避免把动画末帧误判为 UI。 */
static void capture_boot_reference(void) {
    int fd = open("/dev/fb0", O_RDONLY);
    if (fd < 0) return;
    struct fb_var_screeninfo vi;
    memset(&vi, 0, sizeof vi);
    if (ioctl(fd, FBIOGET_VSCREENINFO, &vi) < 0) { close(fd); return; }
    int bpp = vi.bits_per_pixel / 8;
    if (bpp != 2 && bpp != 4) { close(fd); return; }
    unsigned long xres = vi.xres ? vi.xres : 1024;
    unsigned long yres = vi.yres ? vi.yres : 600;
    unsigned long vstride = vi.xres_virtual ? vi.xres_virtual : xres;
    size_t size = (size_t)vstride * yres * (size_t)bpp;
    unsigned char *m = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (m == MAP_FAILED) return;
    unsigned char *copy = malloc(size);
    if (copy) {
        memcpy(copy, m, size);
        free(g_boot_frame);
        g_boot_frame = copy;
        g_boot_frame_size = size;
        g_boot_frame_stride = vstride;
        g_boot_frame_bpp = bpp;
        g_boot_frame_w = xres;
        g_boot_frame_h = yres;
    }
    munmap(m, size);
}

static void spawn_fbprobe(void) {
    pid_t p = fork();
    if (p != 0) return;
    int deferred_started = 0;
    int fd = open("/dev/fb0", O_RDONLY);
    if (fd < 0) {
        logmsg("[qinit] fbprobe open failed\n");
        if (defer_services) start_deferred_services();
        _exit(1);
    }
    struct fb_var_screeninfo vi;
    memset(&vi, 0, sizeof vi);
    if (ioctl(fd, FBIOGET_VSCREENINFO, &vi) < 0) {
        vi.xres = 1024; vi.yres = 600; vi.bits_per_pixel = 16;
    }
    unsigned long xres = vi.xres ? vi.xres : 1024;
    unsigned long yres = vi.yres ? vi.yres : 600;
    unsigned long vstride = vi.xres_virtual ? vi.xres_virtual : xres;
    int bpp = vi.bits_per_pixel / 8;
    if (bpp != 2 && bpp != 4) bpp = 2;
    unsigned long size = vstride * yres * bpp;
    unsigned char *m = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        logmsg("[qinit] fbprobe mmap failed\n");
        if (defer_services) start_deferred_services();
        _exit(1);
    }
    /* 与开机结束参考帧对比：只认比参考帧「新出现的亮像素」，避免把 Logo/动画末帧当 UI。 */
    int have_ref = (g_boot_frame && g_boot_frame_size == size &&
                    g_boot_frame_bpp == bpp && g_boot_frame_stride == vstride &&
                    g_boot_frame_w == xres && g_boot_frame_h == yres);
    for (int i = 0; i < 3000; i++) {
        int nz = 0, total = 0;
        for (unsigned long y = 8; y < yres; y += 16) {
            for (unsigned long x = 8; x < xres; x += 16) {
                const unsigned char *px = m + (y * vstride + x) * bpp;
                total++;
                int r, g, b;
                fb_px_rgb(px, bpp, &r, &g, &b);
                if (r + g + b <= 45) continue;
                if (have_ref) {
                    int rr, rg, rb;
                    fb_px_rgb(g_boot_frame + (y * vstride + x) * bpp, bpp, &rr, &rg, &rb);
                    int dr = r - rr, dg = g - rg, db = b - rb;
                    if (dr < 0) dr = -dr;
                    if (dg < 0) dg = -dg;
                    if (db < 0) db = -db;
                    if (dr + dg + db <= 60) continue; /* 仍是开机画面，不算 Launcher 首帧 */
                }
                nz++;
            }
        }
        if (total > 0 && nz * 200 >= total * 3) { /* 1.5% 新出现的亮像素 */
            char b[160], msbuf[32];
            fmt_fixed1(msbuf, sizeof msbuf, mono_sec() * 1000.0);
            snprintf(b, sizeof b, "[qinit] first_frame ms=%s nz=%d/%d\n", msbuf, nz, total);
            logmsg(b);
            if (defer_services && !deferred_started) {
                deferred_started = 1;
                start_deferred_services();
            }
            _exit(0);
        }
        /* 兜底：UI 3 秒仍没出首帧也拉起后台服务，避免功能永久缺失 */
        if (defer_services && !deferred_started && i == 150) {
            deferred_started = 1;
            start_deferred_services();
        }
        usleep(20000);
    }
    logmsg("[qinit] first_frame timeout\n");
    if (defer_services && !deferred_started) start_deferred_services();
    _exit(0);
}

static pid_t run_bg_env(const char *name, const char *path, const char *logpath, char *const env[]) {
    pid_t p = fork();
    if (p == 0) {
        int fd = open(logpath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
        int nfd = open("/dev/null", O_RDONLY);
        if (nfd >= 0) { dup2(nfd, 0); if (nfd > 0) close(nfd); }
        execve(path, (char *[]){ (char *)path, NULL }, env);
        dprintf(2, "exec %s failed: %s\n", path, strerror(errno));
        _exit(127);
    }
    char b[256];
    snprintf(b, sizeof b, "[qinit] started %s pid=%d\n", name, p);
    logmsg(b);
    return p;
}

static pid_t run_bg(const char *name, const char *path, const char *logpath) {
    return run_bg_env(name, path, logpath, envp);
}

/* ---- 原生属性服务（原厂 init 职责）----
 * /dev/__properties__ 由 qinit 按固件 libcutils 的 trie 布局现建（覆盖原 static __properties__.bin），
 * /dev/socket/property_service 按 prop_msg 协议接收固件进程的 setprop。 */
static void setup_property_service(void) {
    /* 默认与原厂 __system_property_area_init 一致：ftruncate 0x5000（data 0x4f80）。
     * 仅调试需要更大容量时用 cmdline qpropsize=<bytes>（0x1000..0x40000）显式覆盖。 */
    uint32_t area_size = prop_area_size;
    if (area_size != PROP_AREA_DEFAULT_SIZE) {
        char wb[160];
        snprintf(wb, sizeof wb, "[qinit] WARNING property area size overridden: %u bytes (fw default 20480)\n", area_size);
        logmsg(wb);
    }
    if (prop_service_init(&g_prop, "/dev/__properties__", PROP_SOCKET_PATH, area_size,
                          on_ctl_request, on_property_changed, NULL) != 0) {
        logmsg("[qinit] FATAL-ish: property service init failed, firmware property calls will fail\n");
        return;
    }
    g_prop_ready = 1;
    int n = prop_service_load_file(&g_prop, "/default.prop");
    if (n < 0) logmsg("[qinit] property: /default.prop missing\n");
    (void)prop_service_load_file(&g_prop, "/system/default.prop");
    (void)prop_service_load_file(&g_prop, "/system/build.prop");
    int np = prop_service_load_persist(&g_prop);
    char b[224];
    snprintf(b, sizeof b, "[qinit] property service: default.prop=%d persist=%d bytes_used=%u/%u\n",
             n > 0 ? n : 0, np > 0 ? np : 0,
             prop_area_bytes_used(&g_prop.area), (unsigned)(area_size - PROP_AREA_HDR_SIZE));
    logmsg(b);
}

static void apply_legacy_firmware_env(void) {
    for (int i = 0; legacy_firmware_env[i]; ++i) addenv(legacy_firmware_env[i]);
}

static void log_rc_warnings(void) {
    if (g_rc.overflow > 0) {
        char b[256];
        snprintf(b, sizeof b, "[qinit] WARNING init.rc capacity overflow x%d (first: %s)\n",
                 g_rc.overflow, g_rc.first_overflow);
        logmsg(b);
    }
    if (g_rc.missing_imports > 0) {
        char b[224];
        snprintf(b, sizeof b, "[qinit] WARNING init.rc missing imports x%d (first: %s)\n",
                 g_rc.missing_imports, g_rc.first_missing_import);
        logmsg(b);
    }
    int unsup = 0;
    char first[128] = "";
    for (int i = 0; i < g_rc.nservices; ++i) {
        rc_service_t *s = &g_rc.services[i];
        if (s->unsupported_opts > 0) {
            unsup += s->unsupported_opts;
            if (!first[0]) snprintf(first, sizeof first, "%s.%s", s->name, s->first_unsupported);
        }
    }
    if (unsup > 0) {
        char b[256];
        snprintf(b, sizeof b, "[qinit] WARNING init.rc service options not emulated x%d (first: %s)\n",
                 unsup, first);
        logmsg(b);
    }
}

static int rc_has_trigger(const char *name) {
    for (int i = 0; i < g_rc.nactions; ++i) {
        if (g_rc.actions[i].kind == RC_ACT_TRIGGER && strcmp(g_rc.actions[i].name, name) == 0) return 1;
    }
    return 0;
}

/* qinit 自己的标准启动序列入口：若该启动阶段已在此前执行过（例如固件 late-init 的命令里
 * 已经 `trigger early-boot` / `trigger boot`）则跳过，避免同一阶段命令跑两遍。
 * 固件运行期显式 `trigger boot` 走 rc_exec_trigger，不受此门限制（保持 Android 可重复触发语义）。 */
static void rc_boot_trigger(const char *name) {
    if (!rc_boot_phase_claim(&g_rc, name)) {
        char sm[160];
        snprintf(sm, sizeof sm, "[qinit] rc trigger %s skipped (already fired during boot sequence)\n", name);
        logmsg(sm);
        return;
    }
    rc_exec_trigger(name);
}

/* 标准 Android 启动序列：early-init → init → late-init（其命令里通常 trigger early-boot/boot）
 * → early-boot → boot。qinit 先补 late-init（若固件声明）；随后外部再触发 early-boot 与 boot，
 * 已被 late-init 触发过的阶段由 rc_boot_trigger 跳过，不会重复执行。
 * 本固件自定义 init 在 early-boot 里 trigger sdk-boot 等，不受影响。 */
static void rc_fire_standard_boot_triggers(void) {
    if (rc_has_trigger("late-init")) rc_boot_trigger("late-init");
}

static void rc_fire_boot_trigger(void) {
    if (rc_has_trigger("boot")) rc_boot_trigger("boot");
}

static void copyfile(const char *src, const char *dst) {
    int in = open(src, O_RDONLY);
    if (in < 0) return;
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0444);
    if (out < 0) { close(in); return; }
    char buf[8192]; ssize_t n;
    while ((n = read(in, buf, sizeof buf)) > 0) write(out, buf, n);
    close(in); close(out);
}

/* 拷贝小文件到新目标（O_EXCL 不覆盖）；成功 0，失败 -1 并清掉半截文件。 */
static int copy_new_file(const char *src, const char *dst) {
    int in = open(src, O_RDONLY);
    if (in < 0) return -1;
    int out = open(dst, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (out < 0) { close(in); return -1; }
    char buf[4096];
    int ok = 0;
    ssize_t n;
    while ((n = read(in, buf, sizeof buf)) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w <= 0) { ok = -1; break; }
            off += w;
        }
        if (ok != 0) break;
    }
    if (n < 0) ok = -1;
    close(in);
    close(out);
    if (ok != 0) unlink(dst);
    return ok;
}

/* 出厂 NVM 默认夹具：真机 /media/flash/nvm 是独立持久分区，btlib.ini 等文件出厂/首次探测即存在；
 * 模拟器的 nvm 每次启动是干净的 initramfs 目录，缺文件会让固件脚本误走“首次探测”分支
 * （chipcheck 在 QEMU 里读不到 GPIO/串口会返回 RG450，AE5i 的 BW2231/8733BS 就被选成 8821cs）。
 * 因此在跑 init.rc 前，按平台 profile 把 platform/etc/ae5i-sim/nvm/<profile>/ 下默认文件拷进
 * /tmp/sp/media/flash/nvm（已存在不覆盖）。profile 优先取 cmdline qnvm_profile=，否则从固件
 * /application/appinfo.rc 的 SP_CONFIG_MODEL_PLATFORM_CFG 自动识别（支持引号、跳过注释行）；
 * 找不到 profile 夹具或无 profile 时回退 /etc/ae5i-sim/nvm 根目录（仅当其中确有常规文件，
 * 兼容旧夹具），都没有则不注入，避免给未知车型塞 AE5i 专用 NVM。 */
static int nvm_profile_token_ok(const char *s) {
    if (!s || !*s) return 0;
    size_t n = strlen(s);
    if (n > 48) return 0;
    if (strstr(s, "..") != NULL) return 0;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = (unsigned char)s[i];
        if (!(isalnum(c) || c == '_' || c == '-' || c == '.')) return 0;
    }
    return 1;
}

/* 目录里是否有常规文件（profile 夹具/根回退目录是否为有效夹具）。 */
static int dir_has_regular_files(const char *dir) {
    DIR *d = opendir(dir);
    if (!d) return 0;
    int found = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        char path[320];
        snprintf(path, sizeof path, "%.200s/%.100s", dir, de->d_name);
        struct stat st;
        if (stat(path, &st) == 0 && S_ISREG(st.st_mode)) { found = 1; break; }
    }
    closedir(d);
    return found;
}

static int detect_platform_cfg(char *out, size_t cap) {
    static const char *const paths[] = {
        "/application/appinfo.rc",
        "/tmp/sp/application/appinfo.rc",
        NULL,
    };
    static const char kkey[] = "SP_CONFIG_MODEL_PLATFORM_CFG";
    for (int pi = 0; paths[pi]; ++pi) {
        int fd = open(paths[pi], O_RDONLY);
        if (fd < 0) continue;
        char buf[8192];
        ssize_t n = read(fd, buf, sizeof buf - 1);
        close(fd);
        if (n <= 0) continue;
        buf[n] = '\0';
        char *line = buf;
        while (line && *line) {
            char *eol = strchr(line, '\n');
            char *next = eol ? eol + 1 : NULL;
            if (eol) *eol = '\0';
            char *s = line;
            while (*s == ' ' || *s == '\t' || *s == '\r') s++;
            if (*s && *s != '#') { /* 跳过整行注释 */
                char *p = strstr(s, kkey);
                if (p && (p == s || p[-1] == ' ' || p[-1] == '\t')) {
                    char *v = p + sizeof(kkey) - 1;
                    if (*v == ' ' || *v == '\t') {
                        while (*v == ' ' || *v == '\t') v++;
                        char quote = 0;
                        if (*v == '"' || *v == '\'') quote = *v++;
                        size_t i = 0;
                        while (v[i] && i < cap - 1) {
                            if (quote) {
                                if (v[i] == quote) break;
                            } else if (v[i] == ' ' || v[i] == '\t' || v[i] == '\r' || v[i] == '#' || v[i] == '"' || v[i] == '\'') {
                                break;
                            }
                            out[i] = v[i];
                            i++;
                        }
                        out[i] = '\0';
                        if (nvm_profile_token_ok(out)) return 1;
                    }
                }
            }
            line = next;
        }
    }
    return 0;
}

static void seed_nvm_defaults(void) {
    char profile[64];
    char srcdir[192];
    profile[0] = '\0';
    srcdir[0] = '\0';

    /* 1) 显式覆盖优先；非法 token 记告警后回退自动识别（不直接放行到 root） */
    if (g_nvm_profile[0]) {
        if (nvm_profile_token_ok(g_nvm_profile)) {
            snprintf(profile, sizeof profile, "%s", g_nvm_profile);
        } else {
            char wb[200];
            snprintf(wb, sizeof wb, "[qinit] WARNING invalid qnvm_profile ignored (auto-detect fallback): %.48s\n", g_nvm_profile);
            logmsg(wb);
        }
    }
    /* 2) 否则从固件 appinfo.rc 的 SP_CONFIG_MODEL_PLATFORM_CFG 自动识别 */
    if (!profile[0]) {
        if (!detect_platform_cfg(profile, sizeof profile)) profile[0] = '\0';
    }
    /* 3) profile 夹具目录；不存在/无常规文件则回退 /etc/ae5i-sim/nvm 根目录（兼容旧夹具） */
    if (profile[0]) {
        snprintf(srcdir, sizeof srcdir, "/etc/ae5i-sim/nvm/%s", profile);
        if (!dir_has_regular_files(srcdir)) {
            char wb[280];
            snprintf(wb, sizeof wb, "[qinit] nvm profile %.48s has no fixture dir/files, fallback /etc/ae5i-sim/nvm\n", profile);
            logmsg(wb);
            srcdir[0] = '\0';
        }
    }
    if (!srcdir[0]) {
        snprintf(srcdir, sizeof srcdir, "/etc/ae5i-sim/nvm");
        if (!dir_has_regular_files(srcdir)) {
            char wb[220];
            snprintf(wb, sizeof wb, "[qinit] nvm profile: no fixture for profile '%.48s', skip default seeding\n",
                     profile[0] ? profile : "<none>");
            logmsg(wb);
            return;
        }
    }
    char pl[256];
    snprintf(pl, sizeof pl, "[qinit] nvm profile=%.48s dir=%.160s\n", profile[0] ? profile : "default", srcdir);
    logmsg(pl);

    const char *dstdir = "/tmp/sp/media/flash/nvm";
    mkdir_parents(dstdir);
    mkdir(dstdir, 0755);
    DIR *d = opendir(srcdir);
    if (!d) {
        char wb[240];
        snprintf(wb, sizeof wb, "[qinit] WARNING nvm fixture open failed: %.160s\n", srcdir);
        logmsg(wb);
        return;
    }
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        char sp[384], dp[384];
        snprintf(sp, sizeof sp, "%.220s/%.100s", srcdir, de->d_name);
        snprintf(dp, sizeof dp, "%.200s/%.100s", dstdir, de->d_name);
        struct stat st;
        if (stat(sp, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (access(dp, F_OK) == 0) continue; /* 已有 NVM 内容不覆盖 */
        char lb[300];
        if (copy_new_file(sp, dp) == 0) {
            snprintf(lb, sizeof lb, "[qinit] nvm default seeded: %.100s -> %.100s\n", de->d_name, dstdir);
            logmsg(lb);
        } else {
            snprintf(lb, sizeof lb, "[qinit] WARNING nvm default seed failed: %.100s\n", de->d_name);
            logmsg(lb);
        }
    }
    closedir(d);
}

int main(void) {
    mount("proc", "/proc", "proc", 0, NULL);
    mount("sysfs", "/sys", "sysfs", 0, NULL);
    mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    mkdir("/dev/pts", 0755); mkdir("/dev/shm", 0777);
    mount("devpts", "/dev/pts", "devpts", 0, NULL);
    load_wait_scale();
    /* 注意：这里不全局忽略 SIGPIPE——否则 fork/exec 出来的固件服务会继承该 disposition，
     * 与“原厂 init 未忽略 SIGPIPE”的行为（写断管道应被终止而非返回 EPIPE）产生细微差异。
     * 属性 socket 回包自身用 MSG_NOSIGNAL / SO_NOSIGPIPE 防 SIGPIPE（见 prop_service.c）。 */

    int cfd = open("/dev/console", O_WRONLY);
    if (cfd >= 0) { dup2(cfd, 0); dup2(cfd, 1); dup2(cfd, 2); if (cfd > 2) close(cfd); }
    logmsg("[qinit] start\n");
    /* 平台差异摘要（单一出口，便于区分“固件行为”与“QEMU 平台替代”）：不跑固件内核/驱动、无 WiFi/BT 芯片、
     * 显示后端用 linuxfb 代替 directfb；网络为 virtio-net；以下服务/脚本因硬件不在而跳过。 */
    logmsg("[qinit] platform-adapt: kernel=QEMU-vexpress(mach-gemini not run) display=linuxfb(fw directfb ignored)"
           " net=virtio-net hw=sim-plugins skip=[sys_setup.sh,launcherAdj.sh,console,watchdog_pet,readbtchip]\n");
    mkdir("/tmp/sp", 0755); mkdir("/tmp/sp/config", 0755);
    mount_persistent_userdata();
    seed_nvm_defaults(); /* 出厂 NVM 默认文件（btlib.ini 等）先就位，再跑固件 init.rc/脚本 */

    setup_binderfs();
    int chfd = open("/dev/chunkmem", O_RDWR | O_CREAT, 0666);
    if (chfd >= 0) close(chfd);
    /* 原厂 init 职责：现建 /dev/__properties__（libcutils trie 格式）+ /dev/socket/property_service，
     * 并加载 default.prop / persist.*。不再拷贝 platform/etc/__properties__.bin，也不再依赖 fakeprop。 */
    setup_property_service();

    int fd = open("/proc/sys/kernel/hostname", O_WRONLY); if (fd >= 0) { write(fd, "AE5I", 4); close(fd); }
    fd = open("/proc/sys/kernel/randomize_va_space", O_WRONLY); if (fd >= 0) { write(fd, "0", 1); close(fd); }

    char exe[4096]; ssize_t el = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (el > 0) exe[el] = 0; else strcpy(exe, "/init");
    int eb = open("/proc/sys/kernel/core_pattern", O_WRONLY);
    if (eb >= 0) { close(eb); }

    /* 1. 仅加载基础平台环境（排除 LD_PRELOAD，避免重复） */
    for (int i = 0; base_env[i]; i++) {
        if (strncmp(base_env[i], "AE5_CFCP_SIM=", 13) == 0) {
            char cfcp_env[32];
            snprintf(cfcp_env, sizeof cfcp_env, "AE5_CFCP_SIM=%d", cfcp_sim);
            addenv(cfcp_env);
        } else if (strncmp(base_env[i], "LD_PRELOAD=", 11) == 0) {
            continue;
        } else {
            addenv(base_env[i]);
        }
    }
    int has_ota_hook = (access("/usr/local/lib/libae5i_sim_ota_hook.so", R_OK) == 0);
    if (has_ota_hook) {
        char pl[256];
        snprintf(pl, sizeof pl, "LD_PRELOAD=/usr/local/lib/libae5i_sim_ota_hook.so %s", g_platform_preload);
        addenv(pl);
    } else {
        char pl[256];
        snprintf(pl, sizeof pl, "LD_PRELOAD=%s", g_platform_preload);
        addenv(pl);
    }

    /* 2. 解析固件 /init.rc（及其 import 的 init.*.rc），严格遵循固件服务与环境变量声明 */
    rc_init_config(&g_rc);
    if (rc_load_file(&g_rc, "/init.rc", 0) == 0 && g_rc.nservices > 0) {
        g_rc_active = 1;
        char rcb[160];
        snprintf(rcb, sizeof rcb, "[qinit] parsed /init.rc: services=%d actions=%d imports=%d\n",
                 g_rc.nservices, g_rc.nactions, g_rc.nimports);
        logmsg(rcb);
    } else {
        g_rc_active = 0;
        logmsg("[qinit] WARNING: /init.rc missing or empty, falling back to legacy boot\n");
        apply_legacy_firmware_env();
        load_laterc_file("/usr/local/sdkinfo.rc");
        load_laterc_file("/application/appinfo.rc");
    }
    if (g_rc_active) log_rc_warnings();
    build_launcher_env();

    logmsg("[qinit] devices check\n");
    {
        struct stat st;
        const char *devs[] = {"/dev/binder", "/dev/fb0", "/dev/ttyAMA0", "/dev/__properties__", NULL};
        for (int i = 0; devs[i]; i++) {
            char b[256];
            int r = stat(devs[i], &st);
            snprintf(b, sizeof b, "[qinit] %s -> %s\n", devs[i], r == 0 ? "OK" : strerror(errno));
            logmsg(b);
        }
    }

    ensure_machine_id();
    setup_sim_network();

    /* zlink-rescue 的重启也交由 rc_reap_services() 按 init.rc 管理 */
    pid_t rescue_pid = -1;
    double rescue_restart_at = 0.0;

    int launcher_early = 0;
    pid_t launcher_pid = -1;
    if (early_launcher && ui_mode == 0 && access("/application/bin/Launcher", X_OK) == 0) {
        unlink("/tmp/sp/bootanim.done");
        if (g_rc_active) {
            logmsg("[qinit] executing /init.rc (early)\n");
            rc_boot_trigger("early-init");
            rc_boot_trigger("init");
            rc_fire_standard_boot_triggers(); /* late-init（如声明） */
            rc_boot_trigger("early-boot");
            rc_fire_boot_trigger();           /* boot（如声明） */
            launcher_pid = g_launcher_pid;
            launcher_early = 1;
        } else {
            logmsg("[qinit] starting servicemanager (early fallback)\n");
            run_bg("servicemanager", "/usr/local/bin/servicemanager", "/tmp/sp/log/servicemanager.log");
            qsleep(1000);
            run_bg("resourcemanager", "/usr/local/bin/resourcemanager", "/tmp/sp/log/resourcemanager.log");
            qsleep(300);
            run_bg("pfc_server", "/usr/local/bin/pfc_server", "/tmp/sp/log/pfc_server.log");
            qsleep(300);
            run_bg("vs_server", "/usr/local/bin/vs_server", "/tmp/sp/log/vs_server.log");
            qsleep(300);
            logmsg("[qinit] starting Launcher (early fallback)\n");
            chdir("/application");
            launcher_pid = run_bg_env("Launcher", "/application/bin/Launcher", "/tmp/sp/log/launcher.log", launcher_envp);
            g_launcher_pid = launcher_pid;
            launcher_early = 1;
        }
    }

    double t_logo = mono_sec();
    int logo_rc = play_bootanim();
    if (logo_rc != 0) logo_rc = draw_bootlogo();
    char lb[160], msbuf[32];
    fmt_fixed1(msbuf, sizeof msbuf, (mono_sec() - t_logo) * 1000.0);
    snprintf(lb, sizeof lb, "[qinit] bootlogo_done rc=%d ms=%s\n", logo_rc, msbuf);
    logmsg(lb);
    capture_boot_reference();
    touch_file("/tmp/sp/bootanim.done");

    pid_t ui_pid = -1;
    const char *ui_name = NULL;
    const char *ui_path = NULL;
    const char *ui_log = NULL;
    if (ui_mode == 2 && access("/application/bin/zui2", X_OK) == 0) {
        ui_name = "zui2"; ui_path = "/application/bin/zui2"; ui_log = "/tmp/sp/log/zui2.log";
    } else if (ui_mode == 1 && access("/application/bin/zui", X_OK) == 0) {
        ui_name = "zui"; ui_path = "/application/bin/zui"; ui_log = "/tmp/sp/log/zui.log";
    }
    if (ui_name) {
        char mb[128];
        snprintf(mb, sizeof mb, "[qinit] starting %s (native framebuffer UI)\n", ui_name);
        logmsg(mb);
        chdir("/application");
        ui_pid = run_bg(ui_name, ui_path, ui_log);
        start_all_services();
        /* zui2 首帧是整屏直绘，不会先清黑；不再 fork logo guard，避免重绘竞争和额外读盘 */
        /* 模拟器不再重绘静态 Logo：纯固件 Launcher 清屏后很快自绘，重绘会与首帧竞争把 UI 盖掉 */
        spawn_fbprobe();
        logmsg("[qinit] init done, idling\n");
    } else {
        if (!launcher_early) {
            if (g_rc_active) {
                logmsg("[qinit] executing /init.rc (early-init -> init -> early-boot)\n");
                rc_boot_trigger("early-init");
                rc_boot_trigger("init");
                rc_fire_standard_boot_triggers(); /* late-init（如声明） */
                rc_boot_trigger("early-boot");
                rc_fire_boot_trigger();           /* boot（如声明） */
                launcher_pid = g_launcher_pid;
                logmsg("[qinit] services_ready\n");
            } else {
                logmsg("[qinit] starting servicemanager (fallback)\n");
                run_bg("servicemanager", "/usr/local/bin/servicemanager", "/tmp/sp/log/servicemanager.log");
                qsleep(1000);
                run_bg("resourcemanager", "/usr/local/bin/resourcemanager", "/tmp/sp/log/resourcemanager.log");
                qsleep(300);
                run_bg("pfc_server", "/usr/local/bin/pfc_server", "/tmp/sp/log/pfc_server.log");
                qsleep(300);
                run_bg("vs_server", "/usr/local/bin/vs_server", "/tmp/sp/log/vs_server.log");
                qsleep(300);
                if (!defer_services) start_deferred_services();
                qsleep(1000);
                qsleep(2000);
                logmsg("[qinit] services_ready\n");
                logmsg("[qinit] starting Launcher (fallback)\n");
                chdir("/application");
                launcher_pid = run_bg_env("Launcher", "/application/bin/Launcher", "/tmp/sp/log/launcher.log", launcher_envp);
                g_launcher_pid = launcher_pid;
            }
        }
        spawn_fbprobe();
        logmsg("[qinit] init done, idling\n");
    }

    spawn_simctl();
    spawn_carplayd();

    {
        /* ttyAMA1 保留为只读调试串口 shell（QEMU /tmp/ae5i-ser1.sock，Host 不依赖）。 */
        pid_t sp = fork();
        if (sp == 0) {
            setsid();
            int fd = open("/dev/ttyAMA1", O_RDWR);
            if (fd >= 0) { dup2(fd, 0); dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
            execl("/bin/sh", "sh", "-i", NULL);
            _exit(1);
        }
    }

    for (;;) {
        if (g_rc_active) {
            rc_reap_services();
            launcher_pid = g_launcher_pid;
        } else {
            if (rescue_pid > 0) {
                int rst = 0;
                pid_t rr = waitpid(rescue_pid, &rst, WNOHANG);
                if (rr == rescue_pid) {
                    char fb[128];
                    snprintf(fb, sizeof fb, "[qinit] zlink-rescue exited status=%d, restarting in 1s\n", rst);
                    logmsg(fb);
                    rescue_pid = -1;
                    rescue_restart_at = mono_sec() + 1.0;
                }
            } else if (rescue_restart_at > 0.0 && mono_sec() >= rescue_restart_at) {
                rescue_restart_at = 0.0;
                if (access("/usr/local/bin/zlink-rescue", X_OK) == 0) {
                    rescue_pid = run_bg_env("zlink-rescue", "/usr/local/bin/zlink-rescue",
                                            "/tmp/sp/log/zlink-rescue-stdout.log", envp);
                }
            }
        }

        if (access("/tmp/sp/fault.cmd", R_OK) == 0) {
            int ffd = open("/tmp/sp/fault.cmd", O_RDONLY);
            char fbuf[128] = {0};
            if (ffd >= 0) {
                ssize_t fn = read(ffd, fbuf, sizeof(fbuf) - 1);
                close(ffd);
                if (fn > 0) {
                    while (fn > 0 && (fbuf[fn - 1] == '\n' || fbuf[fn - 1] == '\r' || fbuf[fn - 1] == ' '))
                        fbuf[--fn] = 0;
                }
            }
            unlink("/tmp/sp/fault.cmd");
            rc_service_t *lsvc = g_rc_active ? rc_find_service(&g_rc, "Launcher") : NULL;
            if (strcmp(fbuf, "kill_launcher") == 0) {
                if (launcher_pid > 0) {
                    kill(launcher_pid, SIGKILL);
                    int kst = 0;
                    waitpid(launcher_pid, &kst, 0);
                    launcher_pid = -1;
                    g_launcher_pid = -1;
                    if (lsvc) { lsvc->pid = -1; lsvc->restart_at = 0.0; }
                }
                logmsg("[qinit] FAULT kill_launcher\n");
            } else if (strcmp(fbuf, "restart_launcher") == 0) {
                if (launcher_pid > 0) {
                    kill(launcher_pid, SIGKILL);
                    int kst = 0;
                    waitpid(launcher_pid, &kst, 0);
                    launcher_pid = -1;
                    g_launcher_pid = -1;
                    if (lsvc) { lsvc->pid = -1; lsvc->restart_at = 0.0; }
                }
                if (g_rc_active) {
                    launcher_pid = rc_start_service("Launcher");
                } else {
                    chdir("/application");
                    launcher_pid = run_bg_env("Launcher", "/application/bin/Launcher",
                                              "/tmp/sp/log/launcher.log", launcher_envp);
                    g_launcher_pid = launcher_pid;
                }
                logmsg("[qinit] FAULT restart_launcher\n");
            } else if (strcmp(fbuf, "crash_loop") == 0) {
                if (launcher_pid > 0) {
                    kill(launcher_pid, SIGKILL);
                    int kst = 0;
                    waitpid(launcher_pid, &kst, 0);
                    launcher_pid = -1;
                    g_launcher_pid = -1;
                    if (lsvc) { lsvc->pid = -1; lsvc->restart_at = 0.0; }
                }
                mkdir_parents("/media/flash/userdata/zlink");
                write_text_file("/media/flash/userdata/zlink/.boot_strikes", "3\n");
                if (g_rc_active) {
                    launcher_pid = rc_start_service("Launcher");
                } else {
                    chdir("/application");
                    launcher_pid = run_bg_env("Launcher", "/application/bin/Launcher",
                                              "/tmp/sp/log/launcher.log", launcher_envp);
                    g_launcher_pid = launcher_pid;
                }
                logmsg("[qinit] FAULT crash_loop\n");
            } else if (fbuf[0]) {
                char fb[160];
                snprintf(fb, sizeof fb, "[qinit] FAULT unknown=%s\n", fbuf);
                logmsg(fb);
            }
        }

        if (!g_rc_active && launcher_pid > 0) {
            int st = 0;
            pid_t r = waitpid(launcher_pid, &st, WNOHANG);
            if (r == launcher_pid) {
                char fb[192];
                int sig = WIFSIGNALED(st) ? WTERMSIG(st) : 0;
                int code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
                snprintf(fb, sizeof fb, "[qinit] Launcher exited signal=%d code=%d\n", sig, code);
                logmsg(fb);
                dump_log_tail("launcher.log", "/tmp/sp/log/launcher.log", 1400);
                int mf = open("/tmp/sp/log/launcher-exit", O_WRONLY | O_CREAT | O_TRUNC, 0644);
                if (mf >= 0) {
                    char mb[128];
                    int ml = snprintf(mb, sizeof mb, "signal=%d code=%d\n", sig, code);
                    write(mf, mb, (size_t)ml);
                    close(mf);
                }
                launcher_pid = -1;
                g_launcher_pid = -1;
            }
        }
        if (ui_pid > 0) {
            int st = 0;
            pid_t r = waitpid(ui_pid, &st, WNOHANG);
            if (r == ui_pid) {
                char fb[128];
                snprintf(fb, sizeof fb, "[qinit] %s exited, fallback to Launcher\n", ui_name ? ui_name : "ui");
                logmsg(fb);
                start_all_services();
                if (g_rc_active) {
                    launcher_pid = rc_start_service("Launcher");
                } else {
                    chdir("/application");
                    launcher_pid = run_bg_env("Launcher", "/application/bin/Launcher", "/tmp/sp/log/launcher.log", launcher_envp);
                    g_launcher_pid = launcher_pid;
                }
                ui_pid = -1;
            }
        }
        /* 主循环节拍：优先在属性服务 socket 上等待（有 setprop 立刻唤醒），否则 100ms 巡检 */
        if (g_prop_ready && prop_service_fd(&g_prop) >= 0) {
            /* 同时监听 listen fd 与活跃客户端 fd：拆包/延迟的数据一到就处理；超时不大于最近
             * 客户端截止时间，避免 100ms 巡检节拍把半包客户端拖过期 */
            struct pollfd pfs[PROP_MAX_CLIENTS + 1];
            int timeout_ms = 100;
            int nf = prop_service_pollfds(&g_prop, pfs, PROP_MAX_CLIENTS + 1, &timeout_ms);
            if (nf > 0) (void)poll(pfs, (nfds_t)nf, timeout_ms);
            else usleep((useconds_t)timeout_ms * 1000);
            prop_service_poll(&g_prop);
            drain_prop_actions(); /* 属性 socket 触发的 ctl.start/stop 等会发布 init.svc.*，统一在此排空 */
        } else {
            usleep(100000);
        }
    }
    return 0;
}