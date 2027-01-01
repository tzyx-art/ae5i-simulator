#!/usr/bin/env python3
"""在运行中的模拟器 guest 里对 CFCP 驱动 0x4566 语义做端到端验证（/usr/local/bin/cfcp_probe）。

验证 rcar-taurus-cfcp.ko 的 ioctl(0x4566)：
  - copy_from_user(0x208) 失败（NULL / 非 NULL 坏地址）→ -1/EFAULT，且不触碰 private_data
    （毒 fd 上同样 EFAULT、不 oops，进程存活）
  - 拷贝成功 + 毒 fd（同进程第二次 open，private_data=NULL）→ 复刻原厂 oops（进程被 SIGSEGV 终止）
  - 主 fd + 合法 0x208 缓冲 → 返回 0
  - TX(0x4512/0x4522) 与 UPGRADE(0x4544) 传 NULL/野指针 → -1/EFAULT（原厂 copy_from_user 失败，
    不能直接解引用导致插件所在进程 SIGSEGV）；UPGRADE 可读但帧头非法 → -1/EINVAL

前提：由 tests/sim/boot_regression.sh 在 v025 用例中调用（模拟器已启动、ttyAMA1 调试 shell
/tmp/ae5i-ser1.sock 可用）。探针进程用 LD_PRELOAD 加载 libae5i_sim_core.so 且 AE5I_SIM_ONLY=cfcp，
使其 /dev/cfmoto_cfcp 访问走 cfcp 插件。退出码 0 全部通过，1 有失败。
"""
import re
import socket
import sys
import time

SER = "/tmp/ae5i-ser1.sock"
PROBE = "/usr/local/bin/cfcp_probe"
# 探针自己起一个核心库实例（只加载 cfcp 插件），0x4566 语义与 Launcher 进程内一致
RUN_ENV = (
    "LD_LIBRARY_PATH=/usr/local/lib:/lib:/usr/lib:/usr/local/qt/lib:/application/lib "
    "LD_PRELOAD=/usr/local/lib/libae5i_sim_core.so "
    "AE5I_SIM_ONLY=cfcp AE5I_SIM_STATE_DIR=/tmp/sp "
    "AE5_CFCP_SIM=1 AE5_CFCP_OOPS_DELAY_MS=0 "
)


def recv_until(s, pat, timeout):
    buf = b""
    end = time.time() + timeout
    rx = re.compile(pat.encode() if isinstance(pat, str) else pat)
    while time.time() < end:
        try:
            d = s.recv(8192)
            if not d:
                break
            buf += d
            if rx.search(buf):
                break
        except socket.timeout:
            continue
    return buf.decode("utf-8", "replace")


def run_probe(s, mode, timeout):
    """执行一个探针模式，等待 shell 打印退出码标记；返回完整串口输出。"""
    end = f"CFCP_MODE_{mode.upper().replace('-', '_')}_EXIT="
    cmd = f"{RUN_ENV}{PROBE} {mode}; echo {end}$?"
    s.sendall((cmd + "\r").encode())
    # 等到行尾（\r），避免分块到达时只匹配到前几位数字（如 "139" 被截成 "13"）
    return recv_until(s, re.escape(end) + r"\d+\r", timeout)


def main() -> int:
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(0.5)
        s.connect(SER)
    except OSError as e:
        print(f"cfcp probe: cannot connect {SER}: {e}")
        return 1
    time.sleep(0.3)
    try:
        s.recv(8192)
    except socket.timeout:
        pass
    # 关回显，避免命令本身被串口回显造成误匹配
    s.sendall(b"stty -echo\r")
    time.sleep(0.3)
    try:
        s.recv(8192)
    except socket.timeout:
        pass

    ok = True

    def check(name, got, want):
        nonlocal ok
        good = got == want
        if not good:
            ok = False
        print(f"cfcp probe {name}: got={got} want={want} [{'ok' if good else 'FAIL'}]")

    def parse(out, key, pat=r"(\S+)"):
        # 串口若回显命令，命令行里的 `$?` 等字面量会先于真实输出出现；取最后一次匹配
        vals = re.findall(rf"{re.escape(key)}{pat}", out)
        return vals[-1] if vals else "<missing>"

    # 0) 探针二进制必须已由 overlay 注入
    s.sendall(b"[ -x " + PROBE.encode() + b" ] && echo CFCP_PROBE_BIN=yes || echo CFCP_PROBE_BIN=no\r")
    # 等到行尾：串口输出可能分块到达（曾把 "yes" 截成 "ye" 导致误判失败）
    out = recv_until(s, r"CFCP_PROBE_BIN=\w+\r", 5.0)
    check("binary", parse(out, "CFCP_PROBE_BIN="), "yes")
    if not ok:
        s.close()
        return 1

    # 1) primary：非法指针 EFAULT、合法缓冲返回 0
    out = run_probe(s, "primary", 15.0)
    check("primary null EFAULT", parse(out, "CFCP_PROBE_PRIMARY_NULL_ERRNO="), "14")
    check("primary bad->EFAULT", parse(out, "CFCP_PROBE_PRIMARY_BAD="), "1")
    check("primary good rc 0", parse(out, "CFCP_PROBE_PRIMARY_GOOD_RC="), "0")
    check("primary good ok", parse(out, "CFCP_PROBE_PRIMARY_GOOD="), "1")
    check("primary exit", parse(out, "CFCP_MODE_PRIMARY_EXIT="), "0")

    # 2) poison-bad：毒 fd + 非法指针（NULL 与非 NULL 坏地址）→ EFAULT，不 oops，进程存活
    out = run_probe(s, "poison-bad", 15.0)
    check("poison-bad opened", parse(out, "CFCP_PROBE_POISON_OPENED="), "1")
    check("poison null EFAULT", parse(out, "CFCP_PROBE_POISON_NULL_ERRNO="), "14")
    check("poison null bad->EFAULT", parse(out, "CFCP_PROBE_POISON_NULL_BAD="), "1")
    check("poison ptr EFAULT", parse(out, "CFCP_PROBE_POISON_PTR_ERRNO="), "14")
    check("poison ptr bad->EFAULT", parse(out, "CFCP_PROBE_POISON_PTR_BAD="), "1")
    check("poison alive", parse(out, "CFCP_PROBE_POISON_ALIVE="), "1")
    check("poison closed", parse(out, "CFCP_PROBE_POISON_CLOSED="), "1")
    check("poison-bad exit", parse(out, "CFCP_MODE_POISON_BAD_EXIT="), "0")

    # 2b) tx-bad：TX 传 NULL/野指针 → EFAULT（原厂 copy_from_user 失败），不崩溃、进程存活
    out = run_probe(s, "tx-bad", 15.0)
    check("tx null EFAULT", parse(out, "CFCP_PROBE_TX_NULL_ERRNO="), "14")
    check("tx null bad->EFAULT", parse(out, "CFCP_PROBE_TX_NULL_BAD="), "1")
    check("tx ptr EFAULT", parse(out, "CFCP_PROBE_TX_PTR_ERRNO="), "14")
    check("tx ptr bad->EFAULT", parse(out, "CFCP_PROBE_TX_PTR_BAD="), "1")
    check("tx 0x4522 ptr EFAULT", parse(out, "CFCP_PROBE_TX4522_PTR_ERRNO="), "14")
    check("tx 0x4522 ptr bad->EFAULT", parse(out, "CFCP_PROBE_TX4522_PTR_BAD="), "1")
    check("tx alive", parse(out, "CFCP_PROBE_TX_ALIVE="), "1")
    check("tx-bad exit", parse(out, "CFCP_MODE_TX_BAD_EXIT="), "0")

    # 2c) upgrade-bad：UPGRADE(0x4544) 传 NULL/野指针 → EFAULT；可读但帧头非法 → EINVAL
    out = run_probe(s, "upgrade-bad", 15.0)
    check("upgrade null EFAULT", parse(out, "CFCP_PROBE_UP_NULL_ERRNO="), "14")
    check("upgrade null bad->EFAULT", parse(out, "CFCP_PROBE_UP_NULL_BAD="), "1")
    check("upgrade ptr EFAULT", parse(out, "CFCP_PROBE_UP_PTR_ERRNO="), "14")
    check("upgrade ptr bad->EFAULT", parse(out, "CFCP_PROBE_UP_PTR_BAD="), "1")
    check("upgrade bad markers EINVAL", parse(out, "CFCP_PROBE_UP_BADMARK_ERRNO="), "22")
    check("upgrade bad markers ok", parse(out, "CFCP_PROBE_UP_BADMARK="), "1")
    check("upgrade alive", parse(out, "CFCP_PROBE_UP_ALIVE="), "1")
    check("upgrade-bad exit", parse(out, "CFCP_MODE_UPGRADE_BAD_EXIT="), "0")

    # 3) poison-good：毒 fd + 合法 0x208 缓冲 → 原厂 private_data+9 写 oops（SIGSEGV=11 → shell 139）
    out = run_probe(s, "poison-good", 15.0)
    check("poison-good begin", parse(out, "CFCP_PROBE_POISON_GOOD_BEGIN="), "1")
    check("poison-good unexpected return", "yes" if "CFCP_PROBE_POISON_GOOD_UNEXPECTED" in out else "no", "no")
    # ash 对信号终止的命令返回 128+11=139；若不同版本 shell 用别的表达，值会直接暴露在日志里
    check("poison-good exit (SIGSEGV)", parse(out, "CFCP_MODE_POISON_GOOD_EXIT="), "139")

    s.close()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
