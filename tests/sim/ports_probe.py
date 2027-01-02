#!/usr/bin/env python3
"""宿主机状态栏「监听端口」实时显示探针（经模拟器调试 HTTP /state 查询 Host 状态）。

验证链路：
  guest qinit(simctl) 每 500ms 扫 /proc/net/tcp{,6} 的 TCP LISTEN 端口
    → ttyAMA2 上报 "PORTS 10086 10950 ..."（集合变化才发）
    → Host SimControlClient.onPorts → AppDelegate.listenPorts
    → 状态栏右上 modeLabel「平台：AE5i · 完全仿真 · 监听 10086 10950 18080」。

用法：ports_probe.py [--timeout 8] <port> [port ...]
  期望端口全部出现在 /state 的 listenPorts 里，且 modeText 中包含每个端口号（作为独立数字），
  并且与 guest 实际 /proc/net/tcp 监听集合一致（可选用 --tcp 检查已由回归脚本另行断言）。
退出码 0 通过，1 失败。由 tests/sim/boot_regression.sh 在 stock / v026 用例中调用。
"""
import json
import re
import sys
import time
import urllib.request


def read_port():
    try:
        with open("/tmp/ae5i-debug.port") as f:
            return int(f.read().strip())
    except Exception:
        return 19353


def fetch_state(timeout=2.0):
    url = f"http://127.0.0.1:{read_port()}/state"
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def main() -> int:
    args = sys.argv[1:]
    wait = 8.0
    while args and args[0] == "--timeout":
        wait = float(args[1])
        args = args[2:]
    want = [int(a) for a in args]
    if not want:
        print("ports_probe: usage: ports_probe.py [--timeout S] <port> [...]")
        return 2
    deadline = time.time() + wait
    last = None
    while time.time() < deadline:
        try:
            st = fetch_state()
            last = st
            listen = st.get("listenPorts") or []
            mode = st.get("modeText") or ""
            known = bool(st.get("listenPortsKnown"))
            ok_ports = all(p in listen for p in want)
            # modeText 中端口需作为独立数字出现（避免 10086 被 100860 等误匹配）
            tokens = set(int(x) for x in re.findall(r"\d+", mode))
            ok_mode = all(p in tokens for p in want) and "监听" in mode
            if known and ok_ports and ok_mode:
                print(f"ports_probe: PASS listenPorts={listen} modeText={mode!r}")
                return 0
        except Exception as e:  # 模拟器可能还在启动/调试端口尚未写入
            last = {"error": str(e)}
        time.sleep(0.25)
    print(f"ports_probe: FAIL want={want} last={last}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
