/* cfcp_probe.c — CFCP 驱动语义诊断/回归探针（随模拟器运行时注入 /usr/local/bin/cfcp_probe）
 *
 * 用途：在 guest 内直接对 /dev/cfmoto_cfcp 发 ioctl(0x4566)，验证 rcar-taurus-cfcp.ko 语义：
 *   - 0x4566 先 copy_from_user(0x208)；失败返回 -1/EFAULT 且不触碰 private_data（毒 fd 也不 oops）
 *   - 拷贝成功后与 0x4545 共用 private_data(+9)=1 分支：毒 fd（同进程第二次 open）→ 复刻原厂
 *     NULL 写 oops（这里以 SIGSEGV 终止本进程模拟），主 fd → 返回 0。
 *
 * 必须预加载模拟器核心库让设备访问走 cfcp 插件（由 tests/sim/cfcp_probe.py 传入）：
 *   LD_PRELOAD=/usr/local/lib/libae5i_sim_core.so AE5I_SIM_ONLY=cfcp AE5I_SIM_STATE_DIR=/tmp/sp \
 *   AE5_CFCP_SIM=1 AE5_CFCP_OOPS_DELAY_MS=0 /usr/local/bin/cfcp_probe <primary|poison-bad|poison-good>
 *
 * 模式：
 *   primary      单次 open（主 fd）：非法指针应 EFAULT，合法 0x208 缓冲应返回 0
 *   poison-bad   open 两次（第 2 个为毒 fd）：毒 fd 上非法指针（NULL 与非 NULL 坏地址）应 EFAULT 且进程存活
 *   poison-good  open 两次：毒 fd 上合法 0x208 缓冲 → 进程被 SIGSEGV 终止（shell 退出码 139）
 *   tx-bad       TX(0x4512/0x4522) 传 NULL 与野指针 → -1/EFAULT（原厂 copy_from_user 失败），进程存活
 *   upgrade-bad  UPGRADE(0x4544) 传 NULL/野指针 → -1/EFAULT；可读但帧头非法的 20 字节缓冲 → -1/EINVAL
 *
 * 退出码：0 全部符合预期；1 有断言不符；2 open 失败；3 poison-good 意外返回（未 oops）。
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define CFCP_DEV "/dev/cfmoto_cfcp"
#define CFCP_IOCTL_4566 0x4566UL
#define CFCP_COPY_LEN 0x208

/* 合法可读的 0x208 字节缓冲（对应驱动里的 copy_from_user 目标栈帧） */
static unsigned char g_copy_buf[CFCP_COPY_LEN];

static int open_cfcp(void) {
    int fd = open(CFCP_DEV, O_RDWR);
    if (fd < 0) printf("CFCP_PROBE_OPEN_FAIL errno=%d\n", errno);
    return fd;
}

/* 同进程连续 open 两次：第 1 个主 fd，第 2 个按原厂 refcount 语义应为毒 fd。 */
static int open_pair(int *primary, int *poison) {
    *primary = open_cfcp();
    if (*primary < 0) return -1;
    *poison = open_cfcp();
    if (*poison < 0) {
        close(*primary);
        return -1;
    }
    return 0;
}

static int mode_primary(void) {
    int fd = open_cfcp();
    if (fd < 0) return 2;
    errno = 0;
    int bad_rc = ioctl(fd, CFCP_IOCTL_4566, NULL);
    int bad_errno = errno;
    printf("CFCP_PROBE_PRIMARY_NULL_RC=%d\n", bad_rc);
    printf("CFCP_PROBE_PRIMARY_NULL_ERRNO=%d\n", bad_errno);
    int bad_ok = (bad_rc == -1 && bad_errno == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_PRIMARY_BAD=%d\n", bad_ok);

    errno = 0;
    int good_rc = ioctl(fd, CFCP_IOCTL_4566, g_copy_buf);
    int good_errno = errno;
    printf("CFCP_PROBE_PRIMARY_GOOD_RC=%d\n", good_rc);
    printf("CFCP_PROBE_PRIMARY_GOOD_ERRNO=%d\n", good_errno);
    int good_ok = (good_rc == 0) ? 1 : 0;
    printf("CFCP_PROBE_PRIMARY_GOOD=%d\n", good_ok);

    close(fd);
    return (bad_ok && good_ok) ? 0 : 1;
}

static int mode_poison_bad(void) {
    int primary = -1, poison = -1;
    if (open_pair(&primary, &poison) != 0) return 2;
    printf("CFCP_PROBE_POISON_OPENED=1\n");

    /* NULL 指针：copy_from_user 失败 → -EFAULT，不应触碰 private_data。 */
    errno = 0;
    int r1 = ioctl(poison, CFCP_IOCTL_4566, NULL);
    int e1 = errno;
    printf("CFCP_PROBE_POISON_NULL_RC=%d\n", r1);
    printf("CFCP_PROBE_POISON_NULL_ERRNO=%d\n", e1);
    int ok1 = (r1 == -1 && e1 == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_POISON_NULL_BAD=%d\n", ok1);

    /* 非 NULL 坏地址：同样 copy_from_user 失败 → -EFAULT，进程必须还活着。 */
    errno = 0;
    int r2 = ioctl(poison, CFCP_IOCTL_4566, (void *)(uintptr_t)0xdead0000UL);
    int e2 = errno;
    printf("CFCP_PROBE_POISON_PTR_RC=%d\n", r2);
    printf("CFCP_PROBE_POISON_PTR_ERRNO=%d\n", e2);
    int ok2 = (r2 == -1 && e2 == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_POISON_PTR_BAD=%d\n", ok2);

    printf("CFCP_PROBE_POISON_ALIVE=1\n");
    close(poison);
    close(primary);
    printf("CFCP_PROBE_POISON_CLOSED=1\n");
    return (ok1 && ok2) ? 0 : 1;
}

static int mode_poison_good(void) {
    int primary = -1, poison = -1;
    if (open_pair(&primary, &poison) != 0) return 2;
    printf("CFCP_PROBE_POISON_GOOD_BEGIN=1\n");
    fflush(stdout);
    /* 合法 0x208 缓冲 → copy_from_user 成功 → 原厂驱动在 private_data(NULL)+0x9 上写 1 → oops。
     * 模拟器里 cfcp 插件会 raise(SIGSEGV) 终止本进程；正常情况下不会执行到下面的打印。 */
    int rc = ioctl(poison, CFCP_IOCTL_4566, g_copy_buf);
    printf("CFCP_PROBE_POISON_GOOD_UNEXPECTED_RC=%d ERRNO=%d\n", rc, errno);
    return 3;
}

static int mode_tx_bad(void) {
    int fd = open_cfcp();
    if (fd < 0) return 2;

    errno = 0;
    int r1 = ioctl(fd, 0x4512UL, NULL);
    int e1 = errno;
    printf("CFCP_PROBE_TX_NULL_RC=%d\n", r1);
    printf("CFCP_PROBE_TX_NULL_ERRNO=%d\n", e1);
    int ok1 = (r1 == -1 && e1 == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_TX_NULL_BAD=%d\n", ok1);

    errno = 0;
    int r2 = ioctl(fd, 0x4512UL, (void *)(uintptr_t)0xdead0000UL);
    int e2 = errno;
    printf("CFCP_PROBE_TX_PTR_RC=%d\n", r2);
    printf("CFCP_PROBE_TX_PTR_ERRNO=%d\n", e2);
    int ok2 = (r2 == -1 && e2 == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_TX_PTR_BAD=%d\n", ok2);

    /* 同类 TX 的另一条命令码 0x4522：坏指针同样应 EFAULT 而非崩溃 */
    errno = 0;
    int r3 = ioctl(fd, 0x4522UL, (void *)(uintptr_t)0xdead0000UL);
    int e3 = errno;
    printf("CFCP_PROBE_TX4522_PTR_RC=%d\n", r3);
    printf("CFCP_PROBE_TX4522_PTR_ERRNO=%d\n", e3);
    int ok3 = (r3 == -1 && e3 == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_TX4522_PTR_BAD=%d\n", ok3);

    printf("CFCP_PROBE_TX_ALIVE=1\n");
    close(fd);
    return (ok1 && ok2 && ok3) ? 0 : 1;
}

static int mode_upgrade_bad(void) {
    int fd = open_cfcp();
    if (fd < 0) return 2;

    errno = 0;
    int r1 = ioctl(fd, 0x4544UL, NULL);
    int e1 = errno;
    printf("CFCP_PROBE_UP_NULL_RC=%d\n", r1);
    printf("CFCP_PROBE_UP_NULL_ERRNO=%d\n", e1);
    int ok1 = (r1 == -1 && e1 == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_UP_NULL_BAD=%d\n", ok1);

    errno = 0;
    int r2 = ioctl(fd, 0x4544UL, (void *)(uintptr_t)0xdead0000UL);
    int e2 = errno;
    printf("CFCP_PROBE_UP_PTR_RC=%d\n", r2);
    printf("CFCP_PROBE_UP_PTR_ERRNO=%d\n", e2);
    int ok2 = (r2 == -1 && e2 == EFAULT) ? 1 : 0;
    printf("CFCP_PROBE_UP_PTR_BAD=%d\n", ok2);

    /* 可读但帧头不是 FE 5A AA A5 的 20 字节缓冲：可读性检查通过后走原校验 → EINVAL，不触发 ota.trigger */
    unsigned char bad_frame[20];
    memset(bad_frame, 0, sizeof bad_frame);
    errno = 0;
    int r3 = ioctl(fd, 0x4544UL, bad_frame);
    int e3 = errno;
    printf("CFCP_PROBE_UP_BADMARK_RC=%d\n", r3);
    printf("CFCP_PROBE_UP_BADMARK_ERRNO=%d\n", e3);
    int ok3 = (r3 == -1 && e3 == EINVAL) ? 1 : 0;
    printf("CFCP_PROBE_UP_BADMARK=%d\n", ok3);

    printf("CFCP_PROBE_UP_ALIVE=1\n");
    close(fd);
    return (ok1 && ok2 && ok3) ? 0 : 1;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    memset(g_copy_buf, 0, sizeof(g_copy_buf));
    if (argc != 2) {
        printf("usage: %s <primary|poison-bad|poison-good|tx-bad|upgrade-bad>\n", argv[0]);
        return 64;
    }
    if (strcmp(argv[1], "primary") == 0) return mode_primary();
    if (strcmp(argv[1], "poison-bad") == 0) return mode_poison_bad();
    if (strcmp(argv[1], "poison-good") == 0) return mode_poison_good();
    if (strcmp(argv[1], "tx-bad") == 0) return mode_tx_bad();
    if (strcmp(argv[1], "upgrade-bad") == 0) return mode_upgrade_bad();
    printf("unknown mode: %s\n", argv[1]);
    return 64;
}
