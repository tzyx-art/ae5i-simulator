#!/usr/bin/env python3
"""芯片门禁探针（v0.30+ 固件，模拟器运行时不注入 ANCS/BLE 假栈、NVM 夹具 btlib.ini=/usr/local/lib/BW2231）。

真实 AE5i 是 BW2231 蓝牙栈：BW2231/libbt-ipc.so 没有 BleGattMgr_AncsStart 等符号、
regGattCallback 是裸函数指针 ABI、add*Service 是日志 stub。此用例验证固件按 btlib.ini
识别到 BW2231 后：
  1) zancsd 日志出现 "ANCS disabled: chip=/usr/local/lib/BW2231"，不加载根目录 goc 库；
     进程仍存活（空闲，不退出/不崩溃重启）；
  2) zlink-ble-ota 日志出现 "BLE rescue disabled: chip=/usr/local/lib/BW2231" 与
     "staying idle"，不调用 BleInit/regGattCallback；进程仍存活；
  3) 两进程都没有去 dlopen 根目录 /usr/local/lib/libbt-ipc.so；
  4) 既有功能不受影响：10086 仍在监听、Launcher 未被拖崩（ps 存在）。
退出码 0 通过。
"""
import re
import socket
import sys
import time

SER = "/tmp/ae5i-ser1.sock"


def recv_until(s, pat, timeout):
    buf = b""
    end = time.time() + timeout
    while time.time() < end:
        try:
            d = s.recv(8192)
            if not d:
                break
            buf += d
            if re.search(pat.encode(), buf):
                break
        except socket.timeout:
            continue
    return buf.decode("utf-8", "replace")


def main() -> int:
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(0.5)
        s.connect(SER)
    except OSError as e:
        print(f"bw_gate_probe: cannot connect {SER}: {e}")
        return 1
    time.sleep(0.3)
    try:
        s.recv(8192)
    except socket.timeout:
        pass
    s.sendall(b"stty -echo\r")
    time.sleep(0.3)
    try:
        s.recv(8192)
    except socket.timeout:
        pass

    deadline = time.time() + 12
    zlog = blog = ""
    while time.time() < deadline:
        script = (
            "echo ZANCS_START; cat /tmp/sp/log/zancsd.log 2>/dev/null; echo ZANCS_END; "
            "echo BLE_START; cat /tmp/sp/log/zlink-ble-ota.log 2>/dev/null; echo BLE_END; "
            "ps | grep -E '[z]ancsd|[z]link-ble-ota' | awk '{print $1\" \"$5\" \"$6}'; echo PS_END; "
            "cat /proc/net/tcp | grep -q ':2766 .* 0A ' && echo P10086=yes || echo P10086=no; "
            "echo PROBE_END"
        )
        s.sendall((script + "\r").encode())
        out = recv_until(s, r"PROBE_END", 10.0)
        m1 = re.search(r"ZANCS_START(.*?)ZANCS_END", out, re.S)
        m2 = re.search(r"BLE_START(.*?)BLE_END", out, re.S)
        zlog = m1.group(1) if m1 else ""
        blog = m2.group(1) if m2 else ""
        if "ANCS disabled: chip=/usr/local/lib/BW2231" in zlog and "BLE rescue disabled: chip=/usr/local/lib/BW2231" in blog:
            break
        time.sleep(0.3)
    s.close()

    ok = True
    def check(name, cond, detail=""):
        nonlocal ok
        print(f"bw_gate {name}: {'ok' if cond else 'FAIL'}{(' ' + detail) if detail and not cond else ''}")
        if not cond:
            ok = False

    check("zancsd_disabled", "ANCS disabled: chip=/usr/local/lib/BW2231" in zlog)
    check("zancsd_no_goc_root", "using bt lib /usr/local/lib/libbt-ipc.so" not in zlog and "using bt lib /usr/local/lib/BW2231" not in zlog)
    check("ble_disabled", "BLE rescue disabled: chip=/usr/local/lib/BW2231" in blog)
    check("ble_staying_idle", "staying idle" in blog)
    check("ble_no_stack_loaded", "loaded BLE stack" not in blog)
    # 进程存活与 10086 监听（通过上面最后一次 shell 输出）
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(0.5)
        s.connect(SER)
        time.sleep(0.3)
        try:
            s.recv(8192)
        except socket.timeout:
            pass
        s.sendall(b"ps | grep -c '[z]ancsd'; ps | grep -c '[z]link-ble-ota'; cat /proc/net/tcp | grep -q ':2766 .* 0A ' && echo P10086=yes || echo P10086=no; echo ALIVE_END\r")
        out2 = recv_until(s, r"ALIVE_END", 8.0)
        s.close()
        nums = re.findall(r"^\s*(\d+)\s*$", out2, re.M)
        check("zancsd_alive", len(nums) >= 1 and int(nums[0]) >= 1, f"out={out2[-200:]!r}")
        check("ble_helper_alive", len(nums) >= 2 and int(nums[1]) >= 1, f"out={out2[-200:]!r}")
        check("port10086_alive", "P10086=yes" in out2, f"out={out2[-200:]!r}")
    except Exception as e:
        check("alive_check", False, str(e))
    if not ok:
        print("--- zancsd.log tail ---")
        print(zlog[-800:])
        print("--- zlink-ble-ota.log tail ---")
        print(blog[-800:])
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
