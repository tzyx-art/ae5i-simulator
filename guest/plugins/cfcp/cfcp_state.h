/* cfcp_state.h — pure CFCP device state/ioctl rules extracted for host tests.
 *
 * Evidence sources (rcar-taurus-cfcp.ko, sdk_SW sha256 edb0b663...):
 * - cfcp_device_map_open increments a global open refcount; when the new refcount > 1 it logs
 *   "already open !" and returns 0 without setting file->private_data (the poison fd).
 * - cfcp_device_map_release decrements that refcount ("do not close !" while > 0); closing all
 *   fds lets the next open become a normal primary fd again.
 * - cfcp_device_map_ioctl handles 0x4512/0x4522/0x4532 via the TX path, 0x4544 via upgrade,
 *   0x4545 via START (dereferences private_data -> oops on poison fd); unknown cmds hit the
 *   invalid-cmd log path and return 0.
 */
#ifndef AE5I_CFCP_STATE_H
#define AE5I_CFCP_STATE_H

#define CFCP_IOCTL_TX      0x4512UL
#define CFCP_IOCTL_TX_4522 0x4522UL
#define CFCP_IOCTL_TX_4532 0x4532UL
#define CFCP_IOCTL_UPGRADE 0x4544UL
#define CFCP_IOCTL_START   0x4545UL

enum cfcp_ioctl_class {
    CFCP_IOCTL_CLASS_OTHER = 0,
    CFCP_IOCTL_CLASS_TX,
    CFCP_IOCTL_CLASS_UPGRADE,
    CFCP_IOCTL_CLASS_START,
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
    default:
        return CFCP_IOCTL_CLASS_OTHER;
    }
}

static inline int cfcp_open_ref(int *active) {
    if (!active) return 0;
    return ++*active;
}

static inline int cfcp_close_unref(int *active) {
    if (!active) return 0;
    if (*active > 0) --*active;
    return *active;
}

/* refcount is the value AFTER incrementing for this open. */
static inline int cfcp_open_should_poison(int refcount, int compat_mode) {
    return refcount > 1 && !compat_mode;
}

#endif
