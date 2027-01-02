#!/usr/bin/env python3
"""v0.26 固件 ANCS 通知链路端到端探针（在运行中的模拟器 guest 里经 ttyAMA1 调试 shell 执行）。

验证路径：写 /tmp/ae5i-ancs.events（插件在真机上也是这么写）
  → mock 库 libbt-ipc-ancs-mock.so 轮询 → 按原厂回调签名 cb(&addr, 13, &ancs_ind_data_t)
  → 固件 zancsd 解析 app_id/title/body → 写 /media/flash/userdata/zlink/zlink-notify.log
  → Qt 皮肤 1 秒轮询 → 全局 toast（zui2.log 出现 [toast] push）。

由 tests/sim/boot_regression.sh 在 v026 用例中调用。退出码 0 全部通过，1 有失败。
"""
import re
import socket
import sys
import time

SER = "/tmp/ae5i-ser1.sock"
ZANCSD_LOG = "/tmp/sp/log/zancsd.log"
NOTIFY_LOG = "/media/flash/userdata/zlink/zlink-notify.log"
ZUI_LOG = "/media/flash/userdata/zlink/zui2.log"
EVENTS = "/tmp/ae5i-ancs.events"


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
        print(f"ancs_probe: cannot connect {SER}: {e}")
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
        # 1) zancsd 已 attach 到 mock 假栈并收到 connected_ancs（9/11 由 mock 在 AncsStart 后同步上报）
        # v0.26~v0.29 的 zancsd 打 "ANCS subscribe started via ..."；v0.30+ 打 "using bt lib ..."（先选库再等 register 回调）
        f"i=0; while ! grep -qE 'ANCS subscribe started via /usr/local/lib/libbt-ipc-ancs-mock.so|using bt lib /usr/local/lib/libbt-ipc-ancs-mock.so' {ZANCSD_LOG} 2>/dev/null && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done",
        f"grep -qE 'ANCS subscribe started via /usr/local/lib/libbt-ipc-ancs-mock.so|using bt lib /usr/local/lib/libbt-ipc-ancs-mock.so' {ZANCSD_LOG} && grep -q 'ancs event=register_ancs' {ZANCSD_LOG} && echo ANCS_ATTACH=yes || echo ANCS_ATTACH=no",
        f"grep -q 'ancs event=connected_ancs addr=AA:BB:CC:DD:EE:FF' {ZANCSD_LOG} && echo ANCS_CONN=yes || echo ANCS_CONN=no",
        # 2) 微信通知：只写事件文件，其余由 mock + zancsd 真实链路完成
        f"printf 'notify\\tcom.tencent.xin\\t张三\\t在吗\\n' >> {EVENTS}",
        f"i=0; while ! grep -q 'app=com.tencent.xin icon=notify_wechat' {ZANCSD_LOG} 2>/dev/null && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done",
        f"grep -q 'app=com.tencent.xin icon=notify_wechat' {ZANCSD_LOG} && echo ANCS_WX_CB=yes || echo ANCS_WX_CB=no",
        f"i=0; while ! grep -q 'notify_wechat.张三.在吗' {NOTIFY_LOG} 2>/dev/null && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done",
        f"grep -q 'notify_wechat.张三.在吗' {NOTIFY_LOG} && echo ANCS_WX_FILE=yes || echo ANCS_WX_FILE=no",
        f"i=0; while ! grep -q '\\[toast\\] push icon=notify_wechat' {ZUI_LOG} 2>/dev/null && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done",
        f"grep -q '\\[toast\\] push icon=notify_wechat' {ZUI_LOG} && echo ANCS_WX_TOAST=yes || echo ANCS_WX_TOAST=no",
        # 3) QQ 通知：app_id 换成 com.tencent.mqq（走同一链路，验证映射到 notify_qq 图标）
        f"printf 'notify\\tcom.tencent.mqq\\t李四\\t在楼下等你\\n' >> {EVENTS}",
        f"i=0; while ! grep -q 'app=com.tencent.mqq icon=notify_qq' {ZANCSD_LOG} 2>/dev/null && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done",
        f"grep -q 'app=com.tencent.mqq icon=notify_qq' {ZANCSD_LOG} && echo ANCS_QQ_CB=yes || echo ANCS_QQ_CB=no",
        f"i=0; while ! grep -q 'notify_qq.李四.在楼下等你' {NOTIFY_LOG} 2>/dev/null && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done",
        f"grep -q 'notify_qq.李四.在楼下等你' {NOTIFY_LOG} && echo ANCS_QQ_FILE=yes || echo ANCS_QQ_FILE=no",
        # 4) disconnect 事件 → 回调 event 12
        f"printf 'disconnect\\n' >> {EVENTS}",
        f"i=0; while ! grep -q 'ancs event=disconnected_ancs' {ZANCSD_LOG} 2>/dev/null && [ $i -lt 20 ]; do sleep 0.25; i=$((i+1)); done",
        f"grep -q 'ancs event=disconnected_ancs' {ZANCSD_LOG} && echo ANCS_DISC=yes || echo ANCS_DISC=no",
        "echo ANCS_END",
    ])
    s.sendall(script.encode() + b"\r")
    out = recv_until(s, r"ANCS_END", 60.0)
    s.close()

    expect = {
        "ANCS_ATTACH": "yes",
        "ANCS_CONN": "yes",
        "ANCS_WX_CB": "yes",
        "ANCS_WX_FILE": "yes",
        "ANCS_WX_TOAST": "yes",
        "ANCS_QQ_CB": "yes",
        "ANCS_QQ_FILE": "yes",
        "ANCS_DISC": "yes",
    }
    ok = True
    for k, want in expect.items():
        m = re.search(rf"{k}=(\S+)", out)
        got = m.group(1) if m else "<missing>"
        status = "ok" if got == want else "FAIL"
        if got != want:
            ok = False
        print(f"ancs {k}: got={got} want={want} [{status}]")
    if not ok:
        print("--- probe output tail ---")
        print(out[-1200:])
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
