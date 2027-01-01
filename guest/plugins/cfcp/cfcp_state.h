/* cfcp_state.h — pure CFCP device state/ioctl rules extracted for host tests.
 *
 * Evidence sources (rcar-taurus-cfcp.ko, sdk_SW sha256 edb0b663...):
 * - cfcp_device_map_open increments a global open refcount; when the new refcount > 1 it logs
 *   "already open !" and returns 0 without setting file->private_data (the poison fd).
 * - cfcp_device_map_release decrements that refcount ("do not close !" while > 0); closing all
 *   fds lets the next open become a normal primary fd again.
 * - cfcp_device_map_ioctl handles 0x4512/0x4522/0x4532 via the TX path (copy_from_user of the
 *   frame header/payload: NULL/wild/unreadable user buffer -> -EFAULT), 0x4544 via upgrade
 *   (copy_from_user of the frame -> NULL/wild pointer -EFAULT; readable but bad marker/checksum
 *   -> -EINVAL), 0x4545 via START (dereferences private_data -> oops on poison fd); 0x4566 first
 *   does copy_from_user(0x208) and on success jumps to the same private_data(+9)=1 store as 0x4545
 *   (so it also oopses on a poison fd; on copy failure returns -EFAULT without touching
 *   private_data); unknown cmds hit the invalid-cmd log path and return 0.
 *
 * 注意：本文件的状态辅助函数在模拟器里是进程内静态实例（cfcp 插件随 libae5i_sim_core.so
 * 注入，当前仅 Launcher 进程加载）。原厂驱动 refcount 是内核全局的，跨进程 open 目前未建模；
 * 需要覆盖多进程并发 open/close 时应改为 /tmp/sp 下的共享状态 + 锁。
 */
#ifndef AE5I_CFCP_STATE_H
#define AE5I_CFCP_STATE_H

#define CFCP_IOCTL_TX      0x4512UL
#define CFCP_IOCTL_TX_4522 0x4522UL
#define CFCP_IOCTL_TX_4532 0x4532UL
#define CFCP_IOCTL_UPGRADE 0x4544UL
#define CFCP_IOCTL_START   0x4545UL
#define CFCP_IOCTL_CMD_4566 0x4566UL

enum cfcp_ioctl_class {
    CFCP_IOCTL_CLASS_OTHER = 0,
    CFCP_IOCTL_CLASS_TX,
    CFCP_IOCTL_CLASS_UPGRADE,
    CFCP_IOCTL_CLASS_START,
    CFCP_IOCTL_CLASS_START_COPY, /* 0x4566: copy_from_user(0x208) then private_data+9 store */
};

static inline enum cfcp_ioctl_class cfcp_classify_ioctl(unsigned long req) {
    switch (req) {
    case CFCP_IOCTL_TX:
    case CFCP_IOCTL_TX_4522:
    case CFCP_IOCTL_TX_4532:
        return CFCP_IOCTL_CLASS_TX;
    case CFCP_IOCTL_UPGRADE:
        return CFCP_IOCTL_CLASS_UPGRADE;
    case CFCP_IOCTL_START:
        return CFCP_IOCTL_CLASS_START;
    case CFCP_IOCTL_CMD_4566:
        return CFCP_IOCTL_CLASS_START_COPY;
    default:
        return CFCP_IOCTL_CLASS_OTHER;
    }
}

/* 原子引用计数（插件实际使用的同一实现；主机单测直接覆盖这里）。 */
static inline int cfcp_open_ref(int *active) {
    if (!active) return 0;
    return __sync_add_and_fetch(active, 1);
}

static inline int cfcp_close_unref(int *active) {
    if (!active) return 0;
    int v;
    do {
        v = __sync_fetch_and_add(active, 0); /* 原子读当前值 */
        if (v <= 0) return 0;                /* 防下溢：归零后不再减 */
    } while (!__sync_bool_compare_and_swap(active, v, v - 1));
    return v - 1;
}

/* refcount is the value AFTER incrementing for this open. */
static inline int cfcp_open_should_poison(int refcount, int compat_mode) {
    return refcount > 1 && !compat_mode;
}

#endif
