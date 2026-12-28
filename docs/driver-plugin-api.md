# 驱动插件 API（ABI v1）

头文件：`guest/include/ae5i_sim_plugin.h`。

## 1. 插件类型

| kind | 值 | 说明 |
|---|---|---|
| `AE5I_SIM_PLUGIN_KIND_DEVICE` | 1 | 虚拟设备：按路径匹配拦截 `open/read/write/ioctl/close` |
| `AE5I_SIM_PLUGIN_KIND_SERVICE` | 2 | 常驻服务：初始化后由核心调用 `start()` 启线程 |

插件通过 `AE5I_SIM_PLUGIN_DEFINE(plugin)` 导出唯一符号 `ae5i_sim_plugin_v1`。

## 2. 核心结构

```c
typedef struct ae5i_sim_plugin_v1 {
    uint32_t abi_version;        // 必须等于 AE5I_SIM_PLUGIN_ABI_VERSION (1)
    const char *id;              // 唯一标识，如 "cfcp"、"keyinject"
    const char *version;         // 语义化版本
    const char *description;
    uint32_t kind;               // DEVICE / SERVICE
    int priority;                // 数值越大越优先匹配（DEVICE）
    int (*init)(const ae5i_sim_host_t *host);
    const ae5i_device_ops_t *devices;
    size_t device_count;
    int (*start)(void);          // 可为 NULL
    void (*shutdown)(void);      // 可为 NULL
} ae5i_sim_plugin_v1_t;
```

### host 能力（`ae5i_sim_host_t`）

- `uint64_t (*mono_ms)(void)`：单调毫秒时钟。
- `void (*log)(const char *fmt, ...)`：写核心日志。
- `const char *(*getenv)(const char *name)`：包装环境变量读取。
- `const char *state_dir`：状态目录（默认 `/tmp/sp`，可用 `AE5I_SIM_STATE_DIR` 覆盖）。
- `const char *log_dir`：日志目录（默认 `{state_dir}/log`）。
- `const char *plugin_dir`：插件目录（默认 `/usr/local/lib/ae5i-sim/plugins`，可用 `AE5I_SIM_PLUGIN_DIR` 覆盖）。

### 设备操作（`ae5i_device_ops_t`）

```c
typedef struct ae5i_device_ops_t {
    const char *path;      // 精确路径，或以 '*' 结尾表示前缀匹配（如 "/dev/ae5i*"）
    int priority;          // 与插件 priority 共同决定命中顺序
    int (*open)(void **ctx, const char *path, int flags, mode_t mode);
    ssize_t (*read)(void *ctx, void *buf, size_t count);
    ssize_t (*write)(void *ctx, const void *buf, size_t count);
    int (*ioctl)(void *ctx, unsigned long req, unsigned long arg);
    int (*close)(void *ctx);
} ae5i_device_ops_t;
```

约定：

- `open` 返回 `0` 表示成功并通过 `*ctx` 传出私有上下文；返回负 errno（`-ENOENT`/`-EBUSY` 等）表示失败。路径不归本插件处理时返回 `-ENOENT`。
- 核心为每次成功 `open` 分配一个内部 fd（>= 1000），后续 `read/write/ioctl/close` 按 fd 路由。
- `read` 返回读取字节数或负 errno；`write` 同理；无数据可返回 `-EAGAIN`（核心按 errno 回传，调用方按原厂驱动语义处理）。
- `ioctl` 返回 `0` 成功或负 errno；高 16 位/低 16 位参数原样通过 `arg` 传入。
- `close` 必须释放 `ctx` 及自身资源；核心只调用一次。
- DEVICE 插件不要求线程安全；核心对同一 fd 的操作顺序不做额外并行保证（各系统调用本身在调用者线程执行）。插件内部若使用后台线程，请自行加锁。
- SERVICE 插件在 `init` 后调用 `start()`（在独立线程里运行，或自行创建线程后立即返回），`shutdown` 时清理。

## 3. 加载流程

1. 核心读取 `AE5I_SIM_PLUGIN_DIR`，打开目录，遍历 `*.so`。
2. `dlopen(path, RTLD_NOW | RTLD_GLOBAL)`，`dlsym("ae5i_sim_plugin_v1")`。
3. 校验 `abi_version == 1`、`id` 非空；读取 `AE5I_SIM_DISABLE` 列表，若命中则跳过。
4. 调用 `init(host)`；DEVICE 插件按插件 `priority` 降序排序后再展开 `devices[]`（同一插件内保持数组顺序）；SERVICE 在其 `init` 完成后调用 `start()`（由核心建线程或插件自行建线程，取决于实现）。
5. 运行期拦截：对 `open/openat` 遍历设备表按顺序匹配路径：精确路径或以 `*` 结尾的前缀匹配；命中即交给对应插件的 `open()`。

## 4. 编写新设备插件

参考 `guest/examples/example_sensor.c`：

```c
static int ex_open(void **ctx, const char *path, int flags, mode_t mode) { ... return 0; }
static ssize_t ex_read(void *ctx, void *buf, size_t n) { ... }
static int ex_ioctl(void *ctx, unsigned long req, unsigned long arg) { ... }
static int ex_close(void *ctx) { ... }

static const ae5i_device_ops_t ex_devices[] = {{
    .path = "/dev/ae5i_example_sensor",
    .priority = 100,
    .open = ex_open, .read = ex_read, .write = ex_write,
    .ioctl = ex_ioctl, .close = ex_close,
}};

static const ae5i_sim_plugin_v1_t plugin = {
    .abi_version = AE5I_SIM_PLUGIN_ABI_VERSION,
    .id = "example_sensor",
    .version = "1.0.0",
    .description = "template sensor",
    .kind = AE5I_SIM_PLUGIN_KIND_DEVICE,
    .priority = 50,
    .init = ex_init,
    .devices = ex_devices,
    .device_count = 1,
};
AE5I_SIM_PLUGIN_DEFINE(plugin);
```

编译（在 guest 目录）：

```bash
make example   # 产物 build/example/libae5i_sim_example_sensor.so
```

安装到目标 initramfs 的 `/usr/local/lib/ae5i-sim/plugins/` 后重启即可被核心自动加载。

## 5. 调试与禁用

- 禁用插件：`export AE5I_SIM_DISABLE="cfcp,other"`（按 id 逗号分隔）。
- 替换插件目录：`export AE5I_SIM_PLUGIN_DIR=/tmp/my-plugins`。
- 修改状态/日志目录：`export AE5I_SIM_STATE_DIR=/tmp/sp2`。
- 核心日志：`{state_dir}/log/ae5i-sim-core.log`、`ae5i-sim.log`；Launcher 控制台 `dmesg`/串口日志也能看到 `[ae5i-sim]` 前缀信息。

## 6. 约束与注意事项

- 插件只能依赖目标 rootfs 的 glibc 与 Qt 版本（`keyinject` 需要 `libQt5Gui` ABI 兼容）；不要在插件里使用不存在的符号。
- `open` 拦截只针对 `LD_PRELOAD` 的 Launcher 进程（及其子线程）；原厂其它服务不受影响。
- 不要在插件初始化期间调用会被拦截的 `open` 打开不存在路径造成递归；核心已对初始化阶段做直通保护，但建议插件用 `host->getenv`、标准库方式读取配置。
- ABI 版本变更时递增 `AE5I_SIM_PLUGIN_ABI_VERSION` 并保留旧版兼容或明确拒绝加载。
