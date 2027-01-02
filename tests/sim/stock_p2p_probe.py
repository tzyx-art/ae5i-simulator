#!/usr/bin/env python3
"""原厂固件 10086 链路端到端探针（在运行中的模拟器 guest 里经 ttyAMA1 调试 shell 执行）。

验证路径（全部在原厂固件 GEMINI_PACK_SW 上）：
  1) 写 /tmp/sp/ae5.key 注入 KEY_OTA(0x1100232，十进制 17826354) 单次点击
     → 原厂 Launcher app_key_ota() 启动 p2ptoolserver（cfmoto_P2p_server）；
  2) 写 /tmp/sp/trigger “<seq> wifi_p2p connect” → Launcher core 分发到 wifi_p2p 插件
     → 写 /tmp/sp/wifi-p2p.event → p2ptoolserver 进程里的 libae5i_sim_wifi_p2p.so 读事件
     → 调 SPWifiEventListenerImpl::onWifiP2pEvent(事件 8 = CONNECT_SUCCESS)
     → 拦截 p2pConnect 返回成功（模拟器无真实 Wi-Fi supplicant）
     → 原厂 server pthread_create 监听线程 → TCP 10086 LISTEN。
  3) 断言：cfmoto_P2p_server 仍在运行（未因 p2pConnect 失败退出）、/proc/net/tcp 出现
     00000000:2766 状态 0A、Launcher 未被拖崩。

退出码 0 全部通过，1 有失败。由 tests/sim/boot_regression.sh 在 stock 用例中调用。
"""
import re
import socket
import sys
import time

SER = "/tmp/ae5i-ser1.sock"
HOOK_LOG = "/tmp/sp/log/wifi-p2p-sim.log"
TRIGGER = "/tmp/sp/trigger"
KEY_FILE = "/tmp/sp/ae5.key"
KEY_OTA = 0x1100232  # 17826354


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
        print(f"stock_p2p_probe: cannot connect {SER}: {e}")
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

    script = "; ".join([
        # 1) OTA 键：单次点击 KEY_OTA（ae5.key 格式 "seq key mode hold"，不含 KEY 前缀）
        f"echo '5001 {KEY_OTA} 0 60' > {KEY_FILE}",
        # 等 p2ptoolserver 进程起来（最多 6s）并确认 hook 已加载
        "i=0; while ! grep -q 'hook loaded in cfmoto_P2p_server' "
        f"{HOOK_LOG} 2>/dev/null && [ $i -lt 30 ]; do sleep 0.2; i=$((i+1)); done",
        f"grep -q 'hook loaded in cfmoto_P2p_server' {HOOK_LOG} && echo P2P_HOOK=yes || echo P2P_HOOK=no",
        # 2) 经 core 插件触发器发起「模拟手机 Wi-Fi P2P 连接」
        f"echo '5001 wifi_p2p connect  ' > {TRIGGER}",
        "i=0; while ! grep -q 'p2pConnect interposed' "
        f"{HOOK_LOG} 2>/dev/null && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done",
        # 3) 断言 10086 在监听 + 进程还在
        "cat /proc/net/tcp | grep -q ':2766 .* 0A ' && echo PORT10086=yes || echo PORT10086=no",
        "ps | grep -q '[c]fmoto_P2p_server' && echo P2P_ALIVE=yes || echo P2P_ALIVE=no",
        "ps | grep -q '[a]pplication/bin/Launcher' && echo LAUNCHER_ALIVE=yes || echo LAUNCHER_ALIVE=no",
        f"grep -q 'deliver event=8 rc=0' {HOOK_LOG} && echo EVENT8=yes || echo EVENT8=no",
        "echo STOCK_P2P_END",
    ])
    s.sendall(script.encode() + b"\r")
    out = recv_until(s, r"STOCK_P2P_END", 40.0)
    s.close()

    expect = {
        "P2P_HOOK": "yes",
        "EVENT8": "yes",
        "PORT10086": "yes",
        "P2P_ALIVE": "yes",
        "LAUNCHER_ALIVE": "yes",
    }
    ok = True
    for k, want in expect.items():
        m = re.search(rf"{k}=(\S+)", out)
        got = m.group(1) if m else "<missing>"
        status = "ok" if got == want else "FAIL"
        if got != want:
            ok = False
        print(f"stock_p2p {k}: got={got} want={want} [{status}]")
    if not ok:
        print("--- probe output tail ---")
        print(out[-1200:])
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
