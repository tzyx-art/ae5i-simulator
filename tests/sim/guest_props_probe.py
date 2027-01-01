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
LD_PATH = "/usr/local/lib:/lib:/usr/lib:/usr/local/qt/lib:/application/lib"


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
        f"export LD_LIBRARY_PATH={LD_PATH}",
        "GET=/usr/local/bin/getprop; SET=/usr/local/bin/setprop",
        # 探针可能在 qinit 同步执行 rc 的 exec（例如 mdev/insmod 脚本）时启动：此时主循环不处理
        # property socket，单次 setprop 的 250ms 回包等待会超时，紧接着的 getprop 就会读到空值。
        # 因此先轮询直到 123 -> 456 更新真正可见，再继续其他断言。
        "i=0; v=''; while [ $i -lt 40 ]; do $SET test.probe.alpha 123; v=$($GET test.probe.alpha); [ \"$v\" = 123 ] && break; sleep 0.2; i=$((i+1)); done",
        "i=0; while [ $i -lt 30 ]; do $SET test.probe.alpha 456; v=$($GET test.probe.alpha); [ \"$v\" = 456 ] && break; sleep 0.2; i=$((i+1)); done",
        "echo PROBE_A=$v",
        "echo PROBE_PLAT=$($GET ro.platform.name)",
        # init.svc.* 的 started 日志先于属性发布，首读也可能撞上发布瞬间
        "i=0; while [ \"$($GET init.svc.nwserver)\" != running ] && [ $i -lt 30 ]; do sleep 0.2; i=$((i+1)); done",
        "echo PROBE_NW0=$($GET init.svc.nwserver)",
        "$SET ro.start.Launcher 9",
        "echo PROBE_RO=$($GET ro.start.Launcher)",
        # 用 logserver 验证 ctl.stop/start：v025 的 Launcher 在 nwserver 停止/缺失时会走到
        # WifiManager::getSupplicantApAttr 断言崩溃（QEMU 无真实 Wi-Fi 后端），不能拿它做 ctl 探针。
        # qinit 可能短暂被同步 exec 占住：停止/启动请求要周期性重发，状态收敛窗口放宽。
        "i=0; while [ \"$($GET init.svc.logserver)\" != running ] && [ $i -lt 40 ]; do sleep 0.2; i=$((i+1)); done",
        "echo PROBE_LOG0=$($GET init.svc.logserver)",
        "i=0; while [ \"$($GET init.svc.logserver)\" != stopped ] && [ $i -lt 60 ]; do [ $((i % 5)) -eq 0 ] && $SET ctl.stop logserver; sleep 0.2; i=$((i+1)); done",
        "echo PROBE_LOG_STOP=$($GET init.svc.logserver)",
        "i=0; while [ \"$($GET init.svc.logserver)\" != running ] && [ $i -lt 60 ]; do [ $((i % 5)) -eq 0 ] && $SET ctl.start logserver; sleep 0.2; i=$((i+1)); done",
        "echo PROBE_LOG_START=$($GET init.svc.logserver)",
        # Launcher 进程环境直达检查：sdk_laterc/app_laterc 的 export 必须真的进了 service 环境
        # （不只靠 init 日志里的 applied 行）；/proc/<pid>/environ 是固件子进程实际看到的值。
        # Launcher 可能刚好在重启：轮询到三个变量同时可见再采样，避免读到崩溃/重启中的半截 environ。
        "i=0; e1=0; e2=0; e3=0; LP=; while [ $i -lt 50 ]; do LP=$(pidof Launcher); set -- $LP; LP=$1; if [ -r /proc/$LP/environ ]; then tr '\\0' '\\n' < /proc/$LP/environ > /tmp/probe_env.txt 2>/dev/null; e1=$(grep -c '^SP_CONFIG_MODEL_GEMINI_PROJECT_CODE=AE5I$' /tmp/probe_env.txt); e2=$(grep -c '^SP_CONFIG_MODEL_SDK_PUBLISH_VERSION=22\\.0\\.1\\.0\\.0\\.0\\.1\\.0$' /tmp/probe_env.txt); e3=$(grep -c '^SP_CONFIG_MODEL_PLATFORM_CFG=cfmoto_8368_U_5_inch_cfg$' /tmp/probe_env.txt); [ \"$e1$e2$e3\" = 111 ] && break; fi; sleep 0.2; i=$((i+1)); done",
        "echo PROBE_LP=$LP",
        "echo PROBE_ENV_PROJECT=${e1:-0}",
        "echo PROBE_ENV_SDK=${e2:-0}",
        "echo PROBE_ENV_CFG=${e3:-0}",
        # NVM 出厂夹具：btlib.ini 必须是 AE5i 的 BW2231（否则脚本会按 chipcheck 的 RG450 分支加载错库）
        "echo PROBE_BTINI=$(cat /media/flash/nvm/btlib.ini)",
        "i=0; while [ \"$($GET init.svc.bluetooth_server)\" != running ] && [ $i -lt 40 ]; do sleep 0.2; i=$((i+1)); done",
        "echo PROBE_BT_SVC=$($GET init.svc.bluetooth_server)",
        "grep -q '/usr/local/lib/BW2231' /tmp/sp/log/bluetooth_server.log && echo PROBE_BT_LIB=yes || echo PROBE_BT_LIB=no",
        "grep -q '/usr/local/lib/RG450' /tmp/sp/log/bluetooth_server.log && echo PROBE_BT_RG450=yes || echo PROBE_BT_RG450=no",
        "echo PROBE_END",
    ])
    s.sendall(script.encode() + b"\r")
    out = recv_until(s, r"PROBE_END", 45.0)
    s.close()

    expect = {
        "PROBE_A": "456",
        "PROBE_PLAT": "gemini_disc",
        "PROBE_NW0": "running",
        "PROBE_RO": "1",          # ro.* 只写一次：setprop 请求被拒，值保持 1
        "PROBE_LOG0": "running",
        "PROBE_LOG_STOP": "stopped",
        "PROBE_LOG_START": "running",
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
