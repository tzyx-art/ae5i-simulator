#define _GNU_SOURCE
#include "prop_area.h"

#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define DATA_OFF            PROP_AREA_HDR_SIZE
#define NODE_HDR_SIZE       20u
#define PROP_INFO_NAME_OFF  0x84u

static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static void wr32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static uint8_t *area_data(prop_area_t *pa) { return pa->base + DATA_OFF; }
static uint32_t area_used(const prop_area_t *pa) { return rd32(pa->base); }

static void set_err(char *err, size_t errlen, const char *msg) {
    if (err && errlen) snprintf(err, errlen, "%s", msg);
}

/* 在 data 区按 4 字节对齐分配；返回相对 data 的偏移，0 表示失败（根节点占 0..19，0 永不为合法分配）。 */
static uint32_t area_alloc(prop_area_t *pa, uint32_t size) {
    uint32_t used = area_used(pa);
    if (used < NODE_HDR_SIZE) used = NODE_HDR_SIZE;
    uint32_t off = (used + 3u) & ~3u;
    uint32_t aligned = (size + 3u) & ~3u;
    if (aligned == 0 || off > pa->data_size || aligned > pa->data_size - off) return 0;
    memset(pa->base + DATA_OFF + used, 0, (size_t)(off + aligned - used));
    wr32(pa->base, off + aligned);
    return off;
}

static void area_reset(prop_area_t *pa) {
    memset(pa->base, 0, pa->size);
    wr32(pa->base + 0, NODE_HDR_SIZE);       /* bytes_used：根节点 20 字节 */
    wr32(pa->base + 4, 0);                   /* serial */
    wr32(pa->base + 8, PROP_AREA_MAGIC);     /* "PROP" */
    wr32(pa->base + 12, PROP_AREA_VERSION);
    /* data 偏移 0 处即根节点（20 字节全零；其 children 字段位于 +0x10） */
}

int prop_area_create(prop_area_t *pa, const char *path, uint32_t size, char *err, size_t errlen) {
    if (!pa || !path) return -1;
    memset(pa, 0, sizeof *pa);
    pa->fd = -1;
    if (size < 1024u) size = PROP_AREA_DEFAULT_SIZE; /* 过小视为未指定，回退原厂默认 20KB */
    if (size > PROP_AREA_MAX_SIZE) size = PROP_AREA_MAX_SIZE;

    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        char b[160];
        snprintf(b, sizeof b, "open %s: %s", path, strerror(errno));
        set_err(err, errlen, b);
        return -1;
    }
    if (ftruncate(fd, (off_t)size) != 0) {
        char b[160];
        snprintf(b, sizeof b, "ftruncate %s: %s", path, strerror(errno));
        set_err(err, errlen, b);
        close(fd);
        return -1;
    }
    void *m = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        char b[160];
        snprintf(b, sizeof b, "mmap %s: %s", path, strerror(errno));
        set_err(err, errlen, b);
        close(fd);
        return -1;
    }
    pa->base = (uint8_t *)m;
    pa->size = size;
    pa->data_size = size - DATA_OFF;
    pa->fd = fd;
    (void)fchmod(fd, 0644);
    area_reset(pa);
    return 0;
}

int prop_area_attach(prop_area_t *pa, const char *path, int writable) {
    if (!pa || !path) return -1;
    memset(pa, 0, sizeof *pa);
    pa->fd = -1;
    int fd = open(path, (writable ? O_RDWR : O_RDONLY) | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)DATA_OFF) {
        close(fd);
        return -1;
    }
    uint32_t size = (uint32_t)st.st_size;
    void *m = mmap(NULL, size, writable ? (PROT_READ | PROT_WRITE) : PROT_READ, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        close(fd);
        return -1;
    }
    pa->base = (uint8_t *)m;
    pa->size = size;
    pa->data_size = size - DATA_OFF;
    pa->fd = fd;
    if (rd32(pa->base + 8) != PROP_AREA_MAGIC || rd32(pa->base + 12) != PROP_AREA_VERSION) {
        munmap(m, size);
        close(fd);
        memset(pa, 0, sizeof *pa);
        pa->fd = -1;
        return -1;
    }
    return 0;
}

void prop_area_close(prop_area_t *pa) {
    if (!pa) return;
    if (pa->base) munmap(pa->base, pa->size);
    if (pa->fd >= 0) close(pa->fd);
    memset(pa, 0, sizeof *pa);
    pa->fd = -1;
}

/* 与固件 libcutils trie 比较规则一致：先比段长，再比内容。 */
static int seg_cmp(const char *s, uint32_t slen, const char *n, uint32_t nlen) {
    if (slen != nlen) return slen < nlen ? -1 : 1;
    int r = memcmp(s, n, slen);
    return r < 0 ? -1 : (r > 0 ? 1 : 0);
}

/* 沿 '.' 分段在 trie 中查找；create=1 时按需创建节点（但不会创建 prop_info）。
 * 返回 0 成功（leaf_ofs/prop_ofs 出参）；-1 未找到；-2 非法名或空间不足。 */
static int trie_find(prop_area_t *pa, const char *name, int create,
                     uint32_t *leaf_ofs, uint32_t *prop_ofs) {
    const char *p = name;
    uint32_t link_ofs = 16; /* 根节点 children 字段相对 data 的偏移 */
    for (;;) {
        const char *dot = strchr(p, '.');
        uint32_t slen = dot ? (uint32_t)(dot - p) : (uint32_t)strlen(p);
        if (slen == 0 || slen > 255) return -2;

        uint32_t prev_link = link_ofs;              /* 指向“本层 BST 根指针”的字段偏移 */
        uint32_t cur = rd32(area_data(pa) + prev_link);
        while (cur) {
            uint8_t *n = area_data(pa) + cur;
            uint32_t nlen = n[0];
            int c = seg_cmp(p, slen, (const char *)(n + NODE_HDR_SIZE), nlen);
            if (c == 0) break;
            if (c < 0) {
                prev_link = cur + 8;                /* left */
                cur = rd32(area_data(pa) + prev_link);
            } else {
                prev_link = cur + 12;               /* right */
                cur = rd32(area_data(pa) + prev_link);
            }
        }
        if (!cur) {
            if (!create) return -1;
            cur = area_alloc(pa, NODE_HDR_SIZE + slen + 1);
            if (!cur) return -2;
            uint8_t *n = area_data(pa) + cur;
            n[0] = (uint8_t)slen;
            memcpy(n + NODE_HDR_SIZE, p, slen);
            n[NODE_HDR_SIZE + slen] = 0;
            wr32(area_data(pa) + prev_link, cur);
        }
        if (dot) {
            p = dot + 1;
            link_ofs = cur + 16;                    /* children：下一段名称的 BST 根 */
            continue;
        }
        *leaf_ofs = cur;
        *prop_ofs = (cur ? rd32(area_data(pa) + cur + 4) : 0);
        return 0;
    }
}

int prop_area_get(const prop_area_t *pa, const char *name, char *out, size_t cap) {
    if (!pa || !pa->base || !name || !out || cap == 0) return -1;
    out[0] = '\0';
    uint32_t leaf = 0, pi_ofs = 0;
    if (trie_find((prop_area_t *)pa, name, 0, &leaf, &pi_ofs) != 0) return -1;
    if (pi_ofs == 0) return -1;
    const uint8_t *pi = pa->base + DATA_OFF + pi_ofs;
    for (int tries = 0; tries < 2000; ++tries) {
        uint32_t s1 = rd32(pi);
        if (s1 & 1u) { sched_yield(); continue; } /* 写入中，短暂自旋 */
        uint32_t len = s1 >> 24;
        if (len >= PROP_VALUE_MAX) len = PROP_VALUE_MAX - 1;
        size_t n = (size_t)len < cap - 1 ? (size_t)len : cap - 1;
        memcpy(out, pi + 4, n);
        out[n] = '\0';
        __sync_synchronize();
        if (rd32(pi) == s1) return 0;
    }
    out[0] = '\0';
    return -1;
}

int prop_area_set(prop_area_t *pa, const char *name, const char *value) {
    if (!pa || !pa->base || !name || !value) return -1;
    size_t nlen = strlen(name), vlen = strlen(value);
    if (nlen == 0 || nlen >= PROP_NAME_MAX || vlen >= PROP_VALUE_MAX) return -1;

    uint32_t leaf = 0, pi_ofs = 0;
    int r = trie_find(pa, name, 1, &leaf, &pi_ofs);
    if (r != 0) return r;
    uint8_t *d = area_data(pa);

    if (pi_ofs == 0) {
        uint32_t need = PROP_INFO_NAME_OFF + (uint32_t)nlen + 1;
        uint32_t ofs = area_alloc(pa, need);
        if (!ofs) return -2;
        uint8_t *pi = d + ofs;
        memcpy(pi + 4, value, vlen);
        pi[4 + vlen] = '\0';
        memcpy(pi + PROP_INFO_NAME_OFF, name, nlen);
        pi[PROP_INFO_NAME_OFF + nlen] = '\0';
        __sync_synchronize();
        wr32(pi, ((uint32_t)vlen << 24) | 2u);      /* dirty=0，计数从 2 起 */
        __sync_synchronize();
        wr32(d + leaf + 4, ofs);                    /* 内容就绪后再挂进 trie */
        pi_ofs = ofs;
    } else {
        uint8_t *pi = d + pi_ofs;
        uint32_t serial = rd32(pi);
        for (int spins = 0; (serial & 1u) && spins < 1000; ++spins) {
            sched_yield();
            serial = rd32(pi);
        }
        uint32_t dirty = serial | 1u;
        wr32(pi, dirty);
        __sync_synchronize();
        memset(pi + 4, 0, PROP_VALUE_MAX);
        memcpy(pi + 4, value, vlen);
        pi[4 + vlen] = '\0';
        __sync_synchronize();
        uint32_t next = ((dirty + 1u) & 0x00ffffffu);
        if (next == 0) next = 2u;
        wr32(pi, ((uint32_t)vlen << 24) | next);
    }
    __sync_synchronize();
    wr32(pa->base + 4, rd32(pa->base + 4) + 1u);    /* 全局 serial 递增 */
    return 0;
}

uint32_t prop_area_bytes_used(const prop_area_t *pa) { return pa && pa->base ? area_used(pa) : 0; }
uint32_t prop_area_serial(const prop_area_t *pa) { return pa && pa->base ? rd32(pa->base + 4) : 0; }

typedef struct {
    const prop_area_t *pa;
    int (*cb)(const char *name, const char *value, void *ud);
    void *ud;
    int stop;
} walk_ctx_t;

static void walk_level(walk_ctx_t *w, uint32_t first, int depth) {
    if (!first || w->stop || depth > 64) return;
    uint8_t *d = area_data((prop_area_t *)w->pa);
    uint32_t stack[64];
    int sp = 0;
    uint32_t cur = first;
    while ((cur || sp > 0) && !w->stop) {
        while (cur) {
            if (sp < 64) stack[sp++] = cur;
            cur = rd32(d + cur + 8);                /* left */
        }
        if (sp == 0) break;
        uint32_t ofs = stack[--sp];
        uint8_t *n = d + ofs;
        uint32_t pi_ofs = rd32(n + 4);
        if (pi_ofs) {
            uint8_t *pi = d + pi_ofs;
            const char *nm = (const char *)(pi + PROP_INFO_NAME_OFF);
            const char *val = (const char *)(pi + 4);
            if (w->cb(nm, val, w->ud) != 0) { w->stop = 1; break; }
        }
        uint32_t kids = rd32(n + 16);
        if (kids) walk_level(w, kids, depth + 1);
        cur = rd32(n + 12);                         /* right */
    }
}

int prop_area_foreach(const prop_area_t *pa, int (*cb)(const char *name, const char *value, void *ud), void *ud) {
    if (!pa || !pa->base || !cb) return -1;
    walk_ctx_t w = { pa, cb, ud, 0 };
    uint32_t root_kids = rd32(area_data((prop_area_t *)pa) + 16);
    walk_level(&w, root_kids, 0);
    return w.stop ? 1 : 0;
}
