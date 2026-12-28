/* qemu_launcher.c — 在 macOS 上把 UTM 的 qemu-<arch>-softmmu.framework 可执行体
 * 当作动态库 dlopen 并调用 QEMU 入口，避免 App 内直接 exec 无法签名/找不到 framework。
 *
 * 用法：QEMULauncher <qemu-arm-softmmu binary> <qemu 参数...>
 */
#include <dlfcn.h>
#include <stdio.h>

typedef void (*qemu_init_fn)(int argc, char **argv);
typedef int (*qemu_main_loop_fn)(void);
typedef void (*qemu_cleanup_fn)(void);

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: QEMULauncher dylibPath qemuArguments...\n");
        return 2;
    }
    void *h = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        fprintf(stderr, "Error loading %s: %s\n", argv[1], dlerror());
        return 1;
    }
    qemu_init_fn qinit = (qemu_init_fn)dlsym(h, "qemu_init");
    qemu_main_loop_fn qloop = (qemu_main_loop_fn)dlsym(h, "qemu_main_loop");
    qemu_cleanup_fn qcleanup = (qemu_cleanup_fn)dlsym(h, "qemu_cleanup");
    if (!qinit || !qloop) {
        fprintf(stderr, "Error resolving qemu entry: %s\n", dlerror());
        return 1;
    }
    qinit(argc - 1, argv + 1);
    int rc = qloop();
    if (qcleanup) qcleanup();
    return rc;
}
