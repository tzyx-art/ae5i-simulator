#include <assert.h>
#include <stdio.h>
#include "cfcp_state.h"

int main(void) {
    /* refcount/open poison semantics from rcar-taurus-cfcp.ko cfcp_device_map_open/release */
    int active = 0;
    assert(cfcp_open_ref(&active) == 1);
    assert(cfcp_open_should_poison(1, 0) == 0);
    assert(cfcp_open_ref(&active) == 2);
    assert(cfcp_open_should_poison(2, 0) == 1);
    assert(cfcp_open_should_poison(2, 1) == 0); /* compat mode */
    assert(cfcp_close_unref(&active) == 1);
    assert(cfcp_open_ref(&active) == 2);       /* still another open -> poison */
    assert(cfcp_open_should_poison(2, 0) == 1);
    assert(cfcp_close_unref(&active) == 1);
    assert(cfcp_close_unref(&active) == 0);
    assert(cfcp_open_ref(&active) == 1);       /* all closed -> next open primary again */
    assert(cfcp_open_should_poison(1, 0) == 0);
    assert(cfcp_close_unref(&active) == 0);
    assert(cfcp_close_unref(&active) == 0);    /* underflow guarded */

    /* 0x4566 also needs private_data after copy_from_user: separate class from 0x4545 */
    /* ioctl class table from cfcp_device_map_ioctl */
    assert(cfcp_classify_ioctl(0x4512) == CFCP_IOCTL_CLASS_TX);
    assert(cfcp_classify_ioctl(0x4522) == CFCP_IOCTL_CLASS_TX);
    assert(cfcp_classify_ioctl(0x4532) == CFCP_IOCTL_CLASS_TX);
    assert(cfcp_classify_ioctl(0x4544) == CFCP_IOCTL_CLASS_UPGRADE);
    assert(cfcp_classify_ioctl(0x4545) == CFCP_IOCTL_CLASS_START);
    assert(cfcp_classify_ioctl(0x4566) == CFCP_IOCTL_CLASS_START_COPY);
    assert(cfcp_classify_ioctl(0x9999) == CFCP_IOCTL_CLASS_OTHER);
    printf("test_cfcp: OK (refcount/poison/ioctl-class)\n");
    return 0;
}
