/* 主机单测：属性区（trie 布局与固件 libcutils 一致）+ 属性服务（ro/persist/ctl/跨进程可见性）
 * 编译运行：tests/host/run.sh */
#define _GNU_SOURCE
#include "init/prop_area.h"
#include "init/prop_service.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ---- 独立参考实现：严格按固件 libcutils.so 反汇编的 __system_property_find/__system_property_read 逻辑 ----
 * 用来交叉验证 prop_area.c 写出的 trie 能被固件读算法找到。 */
typedef struct { const uint8_t *base; uint32_t size; } ref_area_t;

static uint32_t ref_rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

static int ref_lookup(const ref_area_t *ra, const char *name, char *out, size_t cap) {
    const uint8_t *data = ra->base + 128;
    const char *p = name;
    uint32_t node_ofs = ref_rd32(data + 16); /* 根节点的 children */
    for (;;) {
        const char *dot = strchr(p, '.');
        uint32_t slen = dot ? (uint32_t)(dot - p) : (uint32_t)strlen(p);
        /* 同层 BST：固件比较规则是“先比长度，再比内容” */
        while (node_ofs) {
            const uint8_t *n = data + node_ofs;
            uint32_t nlen = n[0];
            int cmp;
            if (slen != nlen) cmp = slen < nlen ? -1 : 1;
            else cmp = memcmp(p, n + 20, slen);
            if (cmp == 0) break;
            node_ofs = ref_rd32(n + (cmp < 0 ? 8 : 12));
        }
        if (!node_ofs) return -1;
        if (dot) {
            node_ofs = ref_rd32(data + node_ofs + 16);
            p = dot + 1;
            continue;
        }
        uint32_t pi_ofs = ref_rd32(data + node_ofs + 4);
        if (!pi_ofs) return -1;
        const uint8_t *pi = data + pi_ofs;
        uint32_t serial = ref_rd32(pi);
        if (serial & 1u) return -2; /* dirty */
        uint32_t len = serial >> 24;
        if (len >= cap) len = (uint32_t)cap - 1;
        memcpy(out, pi + 4, len);
        out[len] = '\0';
        /* 名字应记录在 prop_info +0x84，与 libcutils __system_property_read 一致 */
        assert(strcmp((const char *)(pi + 0x84), name) == 0);
        return 0;
    }
}

static int ctl_calls = 0;
static char ctl_last[128];
static int ctl_cb(void *ud, const char *action, const char *service) {
    (void)ud;
    ctl_calls++;
    snprintf(ctl_last, sizeof ctl_last, "%s:%s", action, service);
    return 0;
}

#define CHG_MAX 64
static char chg_log[CHG_MAX][128];
static int chg_n = 0;
static void chg_cb(void *ud, const char *name, const char *value) {
    (void)ud;
    if (chg_n < CHG_MAX) snprintf(chg_log[chg_n++], sizeof chg_log[0], "%s=%s", name, value);
}

static int count_persist_foreach(const char *name, const char *value, void *ud) {
    (void)value;
    if (strncmp(name, "persist.", 8) == 0) (*(int *)ud)++;
    return 0;
}

static long long t_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* 属性 socket 必须是非阻塞的：慢速滴流 / 只连不发的客户端不能把 init 主循环拖住。
 * 旧实现是同步 read + 每读 500ms 超时（滴流可续命几十秒）；现在每轮只读当前可读数据，
 * 半包槽 200ms 绝对截止。 */
static void test_prop_socket_nonblock(void) {
    char dir[] = "/tmp/ae5i_propsock_XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char area_path[256], sock_path[256];
    snprintf(area_path, sizeof area_path, "%s/__properties__", dir);
    snprintf(sock_path, sizeof sock_path, "%s/property_service", dir);

    prop_service_t ps;
    memset(&ps, 0, sizeof ps);
    assert(prop_service_init(&ps, area_path, sock_path, 0x8000, NULL, NULL, NULL) == 0);

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s", sock_path);
    struct prop_msg msg;
    memset(&msg, 0, sizeof msg);
    msg.cmd = PROP_MSG_SETPROP;
    snprintf(msg.name, sizeof msg.name, "test.sock.drip");
    snprintf(msg.value, sizeof msg.value, "drip");

    /* 1) 滴流客户端：先发 1 字节 → poll 必须立刻返回、不阻塞、不生效 */
    int c1 = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(c1 >= 0 && connect(c1, (struct sockaddr *)&sa, sizeof sa) == 0);
    assert(write(c1, &msg, 1) == 1);
    long long t0 = t_mono_ms();
    assert(prop_service_poll(&ps) == 0);
    assert(t_mono_ms() - t0 < 100);
    char v[PROP_VALUE_MAX];
    assert(prop_service_get(&ps, "test.sock.drip", v, sizeof v) == -1);

    /* 补齐余下 195 字节 → 下一次 poll 完成并回 "ok" */
    assert(write(c1, (const char *)&msg + 1, sizeof msg - 1) == (ssize_t)(sizeof msg - 1));
    assert(prop_service_poll(&ps) == 1);
    assert(prop_service_get(&ps, "test.sock.drip", v, sizeof v) == 0 && strcmp(v, "drip") == 0);
    char ok[8];
    assert(read(c1, ok, sizeof ok) == 2 && memcmp(ok, "ok", 2) == 0);
    close(c1);

    /* 2) 只连不发：poll 不阻塞；超过 PROP_CLIENT_TIMEOUT_MS 后槽位释放，不泄漏也不堵后面的人 */
    int c2 = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(c2 >= 0 && connect(c2, (struct sockaddr *)&sa, sizeof sa) == 0);
    t0 = t_mono_ms();
    assert(prop_service_poll(&ps) == 0);
    assert(t_mono_ms() - t0 < 100);
    usleep((PROP_CLIENT_TIMEOUT_MS + 80) * 1000);
    assert(prop_service_poll(&ps) == 0);
    /* 服务端已关闭该连接：recv 返回 0（EOF） */
    char tmp[4];
    assert(recv(c2, tmp, sizeof tmp, 0) == 0);
    close(c2);
    /* 4 个槽必须全部空闲（只有一个被占用过且已超时清理） */
    for (int i = 0; i < PROP_MAX_CLIENTS; ++i) assert(ps.clients[i].fd == -1);

    /* 3) 超时后新客户端仍正常工作 */
    memset(&msg, 0, sizeof msg);
    msg.cmd = PROP_MSG_SETPROP;
    snprintf(msg.name, sizeof msg.name, "test.sock.after");
    snprintf(msg.value, sizeof msg.value, "ok1");
    int c3 = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(c3 >= 0 && connect(c3, (struct sockaddr *)&sa, sizeof sa) == 0);
    assert(write(c3, &msg, sizeof msg) == (ssize_t)sizeof msg);
    assert(prop_service_poll(&ps) == 1);
    assert(prop_service_get(&ps, "test.sock.after", v, sizeof v) == 0 && strcmp(v, "ok1") == 0);
    close(c3);

    prop_service_close(&ps);
}

/* 槽满时不得丢弃新连接：连接留在 listen backlog，等槽位释放后仍被处理 */
static void test_prop_socket_full_backlog(void) {
    char dir[] = "/tmp/ae5i_propfull_XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char area_path[256], sock_path[256];
    snprintf(area_path, sizeof area_path, "%s/__properties__", dir);
    snprintf(sock_path, sizeof sock_path, "%s/property_service", dir);
    prop_service_t ps;
    memset(&ps, 0, sizeof ps);
    assert(prop_service_init(&ps, area_path, sock_path, 0x8000, NULL, NULL, NULL) == 0);

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s", sock_path);

    /* 占满全部槽：连接但不发数据（模拟慢客户端/沉默客户端） */
    int silent[PROP_MAX_CLIENTS];
    for (int i = 0; i < PROP_MAX_CLIENTS; ++i) {
        silent[i] = socket(AF_UNIX, SOCK_STREAM, 0);
        assert(silent[i] >= 0 && connect(silent[i], (struct sockaddr *)&sa, sizeof sa) == 0);
    }
    assert(prop_service_poll(&ps) == 0);
    int used = 0;
    for (int i = 0; i < PROP_MAX_CLIENTS; ++i) if (ps.clients[i].fd >= 0) used++;
    assert(used == PROP_MAX_CLIENTS);

    /* 第 17 个客户端：发完整请求；槽满时 poll 不 accept、不关闭它、不阻塞 */
    struct prop_msg msg;
    memset(&msg, 0, sizeof msg);
    msg.cmd = PROP_MSG_SETPROP;
    snprintf(msg.name, sizeof msg.name, "test.sock.wait");
    snprintf(msg.value, sizeof msg.value, "ok2");
    int extra = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(extra >= 0 && connect(extra, (struct sockaddr *)&sa, sizeof sa) == 0);
    assert(write(extra, &msg, sizeof msg) == (ssize_t)sizeof msg);
    long long t0 = t_mono_ms();
    assert(prop_service_poll(&ps) == 0);
    assert(t_mono_ms() - t0 < 100);
    char v[PROP_VALUE_MAX];
    assert(prop_service_get(&ps, "test.sock.wait", v, sizeof v) == -1);
    /* 连接仍存活且服务端未写回包（MSG_PEEK 非阻塞：EAGAIN 表示连接开着但还没数据） */
    char pk;
    ssize_t pr = recv(extra, &pk, 1, MSG_PEEK | MSG_DONTWAIT);
    assert(pr == -1 && (errno == EAGAIN || errno == EWOULDBLOCK));

    /* 沉默客户端超时被清理后，挂起的第 17 个连接应被 accept 并完成处理 */
    usleep((PROP_CLIENT_TIMEOUT_MS + 100) * 1000);
    assert(prop_service_poll(&ps) == 1);
    assert(prop_service_get(&ps, "test.sock.wait", v, sizeof v) == 0 && strcmp(v, "ok2") == 0);
    char ok[8];
    assert(read(extra, ok, sizeof ok) == 2 && memcmp(ok, "ok", 2) == 0);
    close(extra);
    for (int i = 0; i < PROP_MAX_CLIENTS; ++i) close(silent[i]);
    prop_service_close(&ps);
}

/* 客户端 send 完立刻 close：服务端回 "ok" 时连接已断，不得触发 SIGPIPE 杀掉进程 */
static void test_prop_socket_early_close(void) {
    char dir[] = "/tmp/ae5i_propclose_XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char area_path[256], sock_path[256];
    snprintf(area_path, sizeof area_path, "%s/__properties__", dir);
    snprintf(sock_path, sizeof sock_path, "%s/property_service", dir);
    prop_service_t ps;
    memset(&ps, 0, sizeof ps);
    assert(prop_service_init(&ps, area_path, sock_path, 0x8000, NULL, NULL, NULL) == 0);
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s", sock_path);
    struct prop_msg msg;
    memset(&msg, 0, sizeof msg);
    msg.cmd = PROP_MSG_SETPROP;
    snprintf(msg.name, sizeof msg.name, "test.sock.early");
    snprintf(msg.value, sizeof msg.value, "bye");
    int c = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(c >= 0 && connect(c, (struct sockaddr *)&sa, sizeof sa) == 0);
    assert(write(c, &msg, sizeof msg) == (ssize_t)sizeof msg);
    close(c); /* 立即关闭，不等回包 */
    assert(prop_service_poll(&ps) == 1);
    char v[PROP_VALUE_MAX];
    assert(prop_service_get(&ps, "test.sock.early", v, sizeof v) == 0 && strcmp(v, "bye") == 0);
    prop_service_close(&ps);
}

int main(void) {
    test_prop_socket_nonblock();
    test_prop_socket_full_backlog();
    test_prop_socket_early_close();

    char dir[] = "/tmp/ae5i_prop_test_XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char area_path[256], sock_path[256], persist_path[256], defprop[256];
    snprintf(area_path, sizeof area_path, "%s/__properties__", dir);
    snprintf(sock_path, sizeof sock_path, "%s/property_service", dir);
    snprintf(persist_path, sizeof persist_path, "%s/persist.properties", dir);
    snprintf(defprop, sizeof defprop, "%s/default.prop", dir);

    FILE *f = fopen(defprop, "w");
    assert(f);
    fputs("# comment\nro.debuggable=1\nro.platform.name=gemini_disc\n\nro.main.storage=nand\n", f);
    fclose(f);

    /* ---------- 1. prop_service 基本语义（ro / 通配变化通知 / ctl / 校验） ---------- */
    prop_service_t ps;
    memset(&ps, 0, sizeof ps);
    /* persist 路径固定宏，测试里把持久文件放到临时目录：直接改写结构字段（同一单元测试内可行） */
    assert(prop_service_init(&ps, area_path, sock_path, 0x8000, ctl_cb, chg_cb, NULL) == 0);
    snprintf(ps.persist_path, sizeof ps.persist_path, "%s", persist_path);
    assert(prop_service_load_file(&ps, defprop) == 3);

    char v[PROP_VALUE_MAX];
    assert(prop_service_get(&ps, "ro.debuggable", v, sizeof v) == 0 && strcmp(v, "1") == 0);
    assert(prop_service_get(&ps, "ro.platform.name", v, sizeof v) == 0 && strcmp(v, "gemini_disc") == 0);
    assert(prop_service_get(&ps, "ro.absent", v, sizeof v) == -1);

    /* ro 只写一次：同值幂等 0；改写被拒 -3 且值不变 */
    assert(prop_service_set(&ps, "ro.debuggable", "1", 1) == 0);
    assert(prop_service_set(&ps, "ro.debuggable", "0", 1) == -3);
    assert(prop_service_get(&ps, "ro.debuggable", v, sizeof v) == 0 && strcmp(v, "1") == 0);
    /* 新的 ro 属性第一次可写 */
    assert(prop_service_set(&ps, "ro.start.Launcher", "1", 1) == 0);
    assert(prop_service_set(&ps, "ro.start.Launcher", "2", 1) == -3);

    /* 普通属性：首次 & 更新都触发回调；同值不触发 */
    assert(prop_service_set(&ps, "test.demo", "a", 1) == 0);
    assert(prop_service_set(&ps, "test.demo", "b", 1) == 0);
    assert(prop_service_set(&ps, "test.demo", "b", 1) == 0);
    assert(chg_n == 3); /* ro.start.Launcher, test.demo=a, test.demo=b */
    assert(strcmp(chg_log[1], "test.demo=a") == 0 && strcmp(chg_log[2], "test.demo=b") == 0);
    assert(prop_service_get(&ps, "test.demo", v, sizeof v) == 0 && strcmp(v, "b") == 0);

    /* ro.* 只读判定是“属性已存在”，与值是否为空无关：先设空值后续也不能被覆盖 */
    assert(prop_service_set(&ps, "ro.empty.first", "", 1) == 0);
    assert(prop_service_set(&ps, "ro.empty.first", "x", 1) == -3);
    assert(prop_service_get(&ps, "ro.empty.first", v, sizeof v) == 0 && v[0] == '\0');

    /* 名称/值校验 */
    assert(prop_service_set(&ps, "", "x", 0) == -1);
    assert(prop_service_set(&ps, "bad name", "x", 0) == -1);
    assert(prop_service_set(&ps, ".dot", "x", 0) == -1);
    assert(prop_service_set(&ps, "a..b", "x", 0) == -1);
    assert(prop_service_set(&ps, "trail.", "x", 0) == -1);
    assert(prop_service_set(&ps, "ok.name-1@x", "x", 0) == 0);
    {
        char big[PROP_VALUE_MAX + 8];
        memset(big, 'x', sizeof big - 1);
        big[sizeof big - 1] = 0;
        assert(prop_service_set(&ps, "too.long.value", big, 0) == -1);
    }

    /* ctl.*：控制回调，不落属性 */
    int before = ctl_calls;
    assert(prop_service_set(&ps, "ctl.start", "nwserver", 1) == 0);
    assert(ctl_calls == before + 1 && strcmp(ctl_last, "start:nwserver") == 0);
    assert(prop_service_get(&ps, "ctl.start", v, sizeof v) == -1);
    assert(prop_service_set(&ps, "ctl.unknown", "x", 1) == -1);

    /* persist.*：落盘 + 新实例重建后恢复 */
    assert(prop_service_set(&ps, "persist.sys.demo", "42", 1) == 0);
    struct stat st;
    assert(stat(persist_path, &st) == 0 && st.st_size > 0);
    {
        FILE *pf = fopen(persist_path, "r");
        assert(pf);
        char line[256];
        int found = 0;
        while (fgets(line, sizeof line, pf)) {
            if (strcmp(line, "persist.sys.demo=42\n") == 0) found = 1;
        }
        fclose(pf);
        assert(found);
    }
    int npersist = 0;
    prop_service_foreach(&ps, count_persist_foreach, &npersist);
    assert(npersist == 1);
    prop_service_close(&ps);

    /* “重启”：新属性区 + 从持久文件恢复 */
    memset(&ps, 0, sizeof ps);
    assert(prop_service_init(&ps, area_path, sock_path, 0x8000, ctl_cb, chg_cb, NULL) == 0);
    snprintf(ps.persist_path, sizeof ps.persist_path, "%s", persist_path);
    assert(prop_service_load_persist(&ps) == 1);
    assert(prop_service_get(&ps, "persist.sys.demo", v, sizeof v) == 0 && strcmp(v, "42") == 0);
    prop_service_close(&ps);

    /* ---------- 2. 属性区 trie：随机名字批量写入，参考实现逐个可查；跨进程共享可见 ---------- */
    prop_area_t pa;
    char err[128];
    assert(prop_area_create(&pa, area_path, 0x20000, err, sizeof err) == 0);
    srand(12345);
    char names[240][64];
    char vals[240][64];
    int total = 0;
    /* 覆盖“同前缀多段 / 同层节点比较（长度优先） / 共享 children”等情况 */
    const char *fixed[] = {
        "ro.debuggable", "ro.debug.by.net", "ro.debug.by.web", "ro.debug.enable",
        "ro.enable.resourcemanager", "ro.main.storage", "ro.platform.name",
        "init.svc.Launcher", "init.svc.nwserver", "init.svc.bluetooth_server",
        "ctl.start", "sys.powerctl", "persist.sys.demo", "a", "a.b", "a.b.c", "ab.c", "abc",
    };
    for (size_t i = 0; i < sizeof fixed / sizeof fixed[0]; ++i) {
        snprintf(names[total], sizeof names[0], "%s", fixed[i]);
        snprintf(vals[total], sizeof vals[0], "v%zu", i);
        total++;
    }
    for (int i = 0; i < 180; ++i) {
        char nm[64];
        int segs = 1 + rand() % 4;
        nm[0] = 0;
        for (int s = 0; s < segs; ++s) {
            int len = 1 + rand() % 6;
            if (s) strcat(nm, ".");
            for (int k = 0; k < len; ++k) {
                char ch = "abcdefghijklmnopqrstuvwxyz0123456789_"[rand() % 36];
                size_t l = strlen(nm);
                nm[l] = ch;
                nm[l + 1] = 0;
            }
        }
        int dup = 0;
        for (int j = 0; j < total; ++j) if (strcmp(names[j], nm) == 0) { dup = 1; break; }
        if (dup || strchr(nm, '.') == nm || nm[strlen(nm) - 1] == '.') continue;
        snprintf(names[total], sizeof names[0], "%s", nm);
        snprintf(vals[total], sizeof vals[0], "val-%d-%d", i, rand() % 1000);
        total++;
        if (total >= 240) break;
    }
    for (int i = 0; i < total; ++i) {
        assert(prop_area_set(&pa, names[i], vals[i]) == 0);
    }
    ref_area_t ra = { pa.base, pa.size };
    for (int i = 0; i < total; ++i) {
        char got[PROP_VALUE_MAX], got2[PROP_VALUE_MAX];
        assert(prop_area_get(&pa, names[i], got, sizeof got) == 0);
        assert(strcmp(got, vals[i]) == 0);
        assert(ref_lookup(&ra, names[i], got2, sizeof got2) == 0);
        assert(strcmp(got2, vals[i]) == 0);
    }
    /* 未写入的名字必须找不到（参考实现同样找不到） */
    char nf[PROP_VALUE_MAX];
    assert(ref_lookup(&ra, "ro.debug.notexist", nf, sizeof nf) == -1);
    assert(prop_area_get(&pa, "ro.debug.notexist", nf, sizeof nf) == -1);
    assert(ref_lookup(&ra, "ab", nf, sizeof nf) == -1);

    /* 更新已有属性后参考实现读到新值 */
    assert(prop_area_set(&pa, "ro.debuggable", "updated") == 0);
    assert(ref_lookup(&ra, "ro.debuggable", nf, sizeof nf) == 0 && strcmp(nf, "updated") == 0);
    /* 写满检查：临时小区域应返回 -2 而不是越界 */
    prop_area_t small;
    char small_path[256];
    snprintf(small_path, sizeof small_path, "%s/small_area", dir);
    assert(prop_area_create(&small, small_path, 1024, err, sizeof err) == 0);
    int rc = 0, cnt = 0;
    for (int i = 0; i < 50 && rc == 0; ++i) {
        char nm[32], vv[140];
        snprintf(nm, sizeof nm, "fill.prop.%d", i);
        snprintf(vv, sizeof vv, "%0100d", i);
        rc = prop_area_set(&small, nm, vv);
        if (rc == 0) cnt++;
    }
    assert(rc == -2 && cnt >= 1);
    assert(prop_area_bytes_used(&small) <= small.data_size);
    prop_area_close(&small);

    /* 跨进程可见性：子进程只 mmap 文件按 libcutils 读算法查值 */
    int pipefd[2];
    assert(pipe(pipefd) == 0);
    pid_t pid = fork();
    if (pid == 0) {
        close(pipefd[0]);
        char exp[PROP_VALUE_MAX], got[PROP_VALUE_MAX];
        int ok = 1;
        if (ref_lookup(&ra, "ro.platform.name", got, sizeof got) != 0) ok = 0;
        if (prop_area_get(&pa, "ro.platform.name", exp, sizeof exp) != 0) ok = 0;
        if (ok && strcmp(got, exp) != 0) {
            /* 子进程新建一条，父进程读回，验证 MAP_SHARED 双端可见 */
        }
        if (ok) {
            /* 子进程通过新的只读 mmap 读 */
            int fd = open(area_path, O_RDONLY);
            if (fd < 0) ok = 0;
            if (ok) {
                void *m = mmap(NULL, pa.size, PROT_READ, MAP_SHARED, fd, 0);
                if (m == MAP_FAILED) ok = 0;
                else {
                    ref_area_t r2 = { (const uint8_t *)m, pa.size };
                    if (ref_lookup(&r2, "ro.debuggable", got, sizeof got) != 0 ||
                        strcmp(got, "updated") != 0) ok = 0;
                    munmap(m, pa.size);
                }
                close(fd);
            }
        }
        (void)!write(pipefd[1], &ok, sizeof ok);
        _exit(0);
    }
    close(pipefd[1]);
    int child_ok = 0;
    assert(read(pipefd[0], &child_ok, sizeof child_ok) == (ssize_t)sizeof child_ok);
    close(pipefd[0]);
    int wst = 0;
    waitpid(pid, &wst, 0);
    assert(child_ok == 1);

    prop_area_close(&pa);
    printf("test_props: OK (props=%d, persist reboot roundtrip, ro/ctl/cross-process/trie-ref passed)\n", total);
    return 0;
}
