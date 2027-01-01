#ifndef AE5I_PROP_AREA_H
#define AE5I_PROP_AREA_H

/*
 * 固件 libcutils.so 属性区（/dev/__properties__）格式实现。
 *
 * 布局由两条证据确定（均为固件自带的 _analysis/sdk_SW/lib/libcutils.so）：
 *  1) 反汇编 __system_properties_init / __system_property_area_init：
 *       [0x00] uint32 bytes_used   （根节点起，相对 data 区，初始 0x14）
 *       [0x04] uint32 serial       （全局变更计数）
 *       [0x08] uint32 magic        = 0x504f5250 "PROP"
 *       [0x0c] uint32 version      = 0xfc6ed0ab
 *       [0x10..0x7f] reserved      （头部共 128 字节）
 *       data[] 从 0x80 开始，属性区大小 = 文件大小（init 固定 0x5000，客户端按 fstat）
 *  2) 反汇编 __system_property_find / __system_property_read / __system_property_update：
 *       - trie 节点（data 内偏移，4 字节对齐）：
 *           +0x00 uint8  namelen（本段名字长度，不含结尾 NUL）
 *           +0x01..0x03  padding
 *           +0x04 uint32 prop_ofs（指向 prop_info；0 = 该节点还没有属性值）
 *           +0x08 uint32 left（同层 BST 小于分支）
 *           +0x0c uint32 right（同层 BST 大于分支）
 *           +0x10 uint32 children（匹配本段后下一段的 BST 根）
 *           +0x14 char   name[namelen + 1]（NUL 结尾，随后补齐到 4 字节）
 *         根节点固定位于 data 偏移 0（20 字节全零，namelen=0），根节点的 children 为第一段名称的 BST 根。
 *         BST 比较规则（与反汇编一致）：先比长度，长度相同再 memcmp 内容。
 *       - prop_info（data 内偏移，4 字节对齐）：
 *           +0x00 uint32 serial   （bits24..31 = value 长度；bit0 = 写入中标志；其余为变更计数）
 *           +0x04 char   value[128]
 *           +0x84 char   name[]（完整属性名，NUL 结尾）
 *  名称按 '.' 分段存 trie（"ro.debuggable" → 根→"ro"→"debuggable"）。
 *
 * 本模块只负责“属性区数据”的读写；属性服务 socket、ro/persist/ctl 语义在 prop_service.c。
 */

#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>

#define PROP_NAME_MAX        64
#define PROP_VALUE_MAX       128
#define PROP_AREA_HDR_SIZE   128
#define PROP_AREA_MAGIC      0x504f5250u /* "PROP" */
#define PROP_AREA_VERSION    0xfc6ed0abu
#define PROP_AREA_DEFAULT_SIZE 0x5000u   /* 原厂 __system_property_area_init 固定 0x5000 */
#define PROP_AREA_MAX_SIZE   0x40000u

/* prop_msg：__system_property_set 固定 send 0xc4 = 196 字节：cmd(4) + name[64] + value[128] */
#define PROP_MSG_SETPROP     1u
struct prop_msg {
    uint32_t cmd;
    char name[PROP_NAME_MAX];
    char value[PROP_VALUE_MAX];
};

typedef struct {
    uint8_t *base;       /* mmap 起始（含 128 字节头） */
    uint32_t size;       /* 文件/映射总大小 */
    uint32_t data_size;  /* size - PROP_AREA_HDR_SIZE */
    int fd;              /* 保留 fd（-1 表示仅内存或已关闭） */
} prop_area_t;

/* 创建（或清空重建）属性区文件并 mmap 可写；成功返回 0。
 * err 非空时写入失败原因（中文），便于 qinit 打日志。 */
int prop_area_create(prop_area_t *pa, const char *path, uint32_t size, char *err, size_t errlen);
/* 附着到已有属性区文件（可写/只读），用于测试或外部工具。 */
int prop_area_attach(prop_area_t *pa, const char *path, int writable);
void prop_area_close(prop_area_t *pa);

/* 读取属性：找到返回 0 并把值写入 out（最多 cap-1 字节，保证 NUL）；不存在返回 -1。 */
int prop_area_get(const prop_area_t *pa, const char *name, char *out, size_t cap);
/* 写入/新增属性（不做 ro/persist 策略，仅数据区与 serial 协议）；成功 0，空间不足 -2，参数非法 -1。 */
int prop_area_set(prop_area_t *pa, const char *name, const char *value);

uint32_t prop_area_bytes_used(const prop_area_t *pa);
uint32_t prop_area_serial(const prop_area_t *pa);

/* 遍历所有已定义属性（trie DFS，按 prop_info 中记录的完整名字回调）；cb 返回非 0 提前结束。 */
int prop_area_foreach(const prop_area_t *pa, int (*cb)(const char *name, const char *value, void *ud), void *ud);

#endif
