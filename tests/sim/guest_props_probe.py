#!/usr/bin/env python3
"""在运行中的模拟器 guest 里，用固件自带的 getprop/setprop 验证属性服务（跨进程 / ro / ctl / init.svc）。

前提：模拟器已启动且 ttyAMA1 调试 shell（/tmp/ae5i-ser1.sock）可用；由 tests/sim/boot_regression.sh 在 v0.25 用例中调用。
退出码 0 全部通过，1 有失败。
"""
import re
import socket
import sys
import time

SER = "/tmp/ae5i-ser1.sock"
LD = "LD_LIBRARY_PATH=/usr/local/lib:/lib:/usr/lib:/usr/local/qt/lib:/application/lib"
GET = f"{LD} /usr/local/bin/getprop"
SET = f"{LD} /usr/local/bin/setprop"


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
        print(f"probe: cannot connect {SER}: {e}")
        return 1
    time.sleep(0.3)
    try:
        s.recv(8192)
    except socket.timeout:
        pass
    # 关回显，输出才干净（避免命令本身被串口回显后误匹配）
    s.sendall(b"stty -echo\r")
    time.sleep(0.3)
    try:
        s.recv(8192)
    except socket.timeout:
        pass

    script = "; ".join([
        f"{SET} test.probe.alpha 123",
        f"{SET} test.probe.alpha 456",
        f"echo PROBE_A=$({GET} test.probe.alpha)",
        f"echo PROBE_PLAT=$({GET} ro.platform.name)",
        f"echo PROBE_NW0=$({GET} init.svc.nwserver)",
        f"{SET} ro.start.Launcher 9",
        f"echo PROBE_RO=$({GET} ro.start.Launcher)",
        f"{SET} ctl.stop nwserver",
        # 轮询等待状态收敛（固定 sleep 0.5s 在随机时机不够：nwserver 重拉约 1s 才 running）
        f"i=0; while [ \"$({GET} init.svc.nwserver)\" != stopped ] && [ $i -lt 20 ]; do sleep 0.2; i=$((i+1)); done",
        f"echo PROBE_NW_STOP=$({GET} init.svc.nwserver)",
        f"{SET} ctl.start nwserver",
        f"i=0; while [ \"$({GET} init.svc.nwserver)\" != running ] && [ $i -lt 25 ]; do sleep 0.2; i=$((i+1)); done",
        f"echo PROBE_NW_START=$({GET} init.svc.nwserver)",
        # Launcher 进程环境直达检查：sdk_laterc/app_laterc 的 export 必须真的进了 service 环境
        # （不只靠 init 日志里的 applied 行）；/proc/<pid>/environ 是固件子进程实际看到的值。
        # Launcher 可能刚好在重启：每次重新取 pid 并等 /proc/<pid>/environ 可读，避免抓到已退出进程
        "i=0; while [ $i -lt 25 ]; do LP=$(pidof Launcher); [ -r /proc/$LP/environ ] && break; sleep 0.2; i=$((i+1)); done",
        "echo PROBE_LP=$LP",
        "echo PROBE_ENV_PROJECT=$(tr '\\0' '\\n' < /proc/$LP/environ | grep -c '^SP_CONFIG_MODEL_GEMINI_PROJECT_CODE=AE5I$')",
        "echo PROBE_ENV_SDK=$(tr '\\0' '\\n' < /proc/$LP/environ | grep -c '^SP_CONFIG_MODEL_SDK_PUBLISH_VERSION=22\\.0\\.1\\.0\\.0\\.0\\.1\\.0$')",
        "echo PROBE_ENV_CFG=$(tr '\\0' '\\n' < /proc/$LP/environ | grep -c '^SP_CONFIG_MODEL_PLATFORM_CFG=cfmoto_8368_U_5_inch_cfg$')",
        # NVM 出厂夹具：btlib.ini 必须是 AE5i 的 BW2231（否则脚本会按 chipcheck 的 RG450 分支加载错库）
        "echo PROBE_BTINI=$(cat /media/flash/nvm/btlib.ini)",
        f"i=0; while [ \"$({GET} init.svc.bluetooth_server)\" != running ] && [ $i -lt 25 ]; do sleep 0.2; i=$((i+1)); done",
        f"echo PROBE_BT_SVC=$({GET} init.svc.bluetooth_server)",
        "grep -q '/usr/local/lib/BW2231' /tmp/sp/log/bluetooth_server.log && echo PROBE_BT_LIB=yes || echo PROBE_BT_LIB=no",
        "grep -q '/usr/local/lib/RG450' /tmp/sp/log/bluetooth_server.log && echo PROBE_BT_RG450=yes || echo PROBE_BT_RG450=no",
        "echo PROBE_END",
    ])
    s.sendall(script.encode() + b"\r")
    out = recv_until(s, r"PROBE_END", 12.0)
    s.close()

    expect = {
        "PROBE_A": "456",
        "PROBE_PLAT": "gemini_disc",
        "PROBE_NW0": "running",
        "PROBE_RO": "1",          # ro.* 只写一次：setprop 请求被拒，值保持 1
        "PROBE_NW_STOP": "stopped",
        "PROBE_NW_START": "running",
        "PROBE_ENV_PROJECT": "1",  # Launcher /proc/<pid>/environ 含 sdk_laterc export 的 PROJECT_CODE
        "PROBE_ENV_SDK": "1",
        "PROBE_ENV_CFG": "1",
        "PROBE_BTINI": "/usr/local/lib/BW2231",
        "PROBE_BT_SVC": "running",
        "PROBE_BT_LIB": "yes",
        "PROBE_BT_RG450": "no",
    }
    ok = True
    for k, want in expect.items():
        m = re.search(rf"{k}=(\S+)", out)
        got = m.group(1) if m else "<missing>"
        status = "ok" if got == want else "FAIL"
        if got != want:
            ok = False
        print(f"probe {k}: got={got} want={want} [{status}]")
    if not ok:
        print("---- raw output ----")
        print(out[-1200:])
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
