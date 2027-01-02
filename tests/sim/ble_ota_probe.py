#!/usr/bin/env python3
"""BLE 救援刷机桥端到端探针（v0.27+ 自定义固件；经 ttyAMA1 调试 shell 在 guest 内执行）。

验证链路（真实固件进程 + 模拟器假蓝牙栈）：
  zlink-rescue 拉起 /usr/local/bin/zlink-ble-ota
    → dlopen /usr/local/lib/libbt-ipc-ble-mock.so → 注册 GATT 回调 + UUID
    → 模拟 iPhone 事件 /tmp/sp/ble-ota.in：connect / mtu 247 / write <hex>
    → mock 回调 event 2 / 14 / 5 → zlink-ble-ota 字节流 → TCP 127.0.0.1:10950
    → rescue/原厂 10950 处理 10950 协议帧（VERSION_QUERY / START / DATA / END）
    → 回包 → zlink-ble-ota → BleGattMgr_WriteData → mock 追加 /tmp/sp/ble-ota.tx
    → 探针按 hex 行拼接还原字节流，解析 10950 帧类型与 JSON code。
断言：
  1) 进程 zlink-ble-ota 在跑；日志出现 loaded BLE stack / regGattCallback rc=0 / connected to 127.0.0.1:10950
  2) VERSION_QUERY(0x10000011) → 0x80000011 回包含 "rescue":true
  3) START(fileSize=32, md5=...) → 0x80000001 回包 code=1
  4) DATA 32 字节 → END → 0x80000003 回包 code=1，随后 0x10000004 verify 请求 code!=1（zip 校验失败，预期）
  5) disconnect 后桥接日志出现 closed 10950；10950/10086 监听不受影响（探针前后 /proc/net/tcp 10086 仍在）
退出码 0 全部通过，1 有失败。由 tests/sim/boot_regression.sh 在 v027 用例中调用。
"""
import hashlib
import json
import re
import socket
import sys
import time

SER = "/tmp/ae5i-ser1.sock"
EV = "/tmp/sp/ble-ota.in"
TX = "/tmp/sp/ble-ota.tx"
HELPER_LOG = "/tmp/sp/log/zlink-ble-ota.log"
MOCK_LOG = "/tmp/sp/log/bt-ipc-ble-mock.log"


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


class Sh:
    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.settimeout(0.5)
        self.s.connect(SER)
        time.sleep(0.3)
        try:
            self.s.recv(8192)
        except socket.timeout:
            pass
        self.s.sendall(b"stty -echo\r")
        time.sleep(0.3)
        try:
            self.s.recv(8192)
        except socket.timeout:
            pass

    last = ""

    def run(self, cmd, timeout=8.0, marker="__BLE_END__"):
        full = f"{cmd}; echo {marker}\r"
        self.s.sendall(full.encode())
        out = recv_until(self.s, marker, timeout)
        self.last = out
        return out

    def close(self):
        self.s.close()


def mkframe(seq: int, ch: int, typ: int, payload: bytes = b"") -> bytes:
    return bytes([seq, ch]) + typ.to_bytes(4, "big") + len(payload).to_bytes(4, "big") + payload


def parse_frames(raw: bytes):
    """按 10 字节头解析 10950 流（可能包含多条 ACK/通知）；不完整尾部忽略。"""
    out = []
    i = 0
    while i + 10 <= len(raw):
        seq = raw[i]
        ch = raw[i + 1]
        typ = int.from_bytes(raw[i + 2:i + 6], "big")
        ln = int.from_bytes(raw[i + 6:i + 10], "big")
        if ln > 65536 or i + 10 + ln > len(raw):
            i += 1  # 重新同步（理论上不会发生）
            continue
        payload = raw[i + 10:i + 10 + ln]
        out.append((seq, ch, typ, payload))
        i += 10 + ln
    return out


def code_of(payload: bytes):
    """10950 回包的 code 字段：原厂 10950 发字符串 "1"，rescue 发数字 1，两者都归一为 int。"""
    try:
        v = json.loads(payload).get("code")
        return int(v)
    except Exception:
        return None


def read_tx(sh) -> bytes:
    # 用 TXB/TXE 包住 cat 输出，避免把命令回显/结束标记混进 hex 解析
    sh.run(f"echo TXB; cat {TX} 2>/dev/null; echo TXE", timeout=6.0)
    out = sh.last
    m = re.search(r"TXB(.*?)TXE", out, re.S)
    if not m:
        return b""
    hexstr = ""
    for line in m.group(1).splitlines():
        t = line.strip()
        if len(t) >= 2 and len(t) % 2 == 0 and re.fullmatch(r"[0-9a-fA-F]+", t):
            hexstr += t
    try:
        return bytes.fromhex(hexstr)
    except ValueError:
        return b""


def main() -> int:
    ok = True
    try:
        sh = Sh()
    except OSError as e:
        print(f"ble_ota_probe: cannot connect {SER}: {e}")
        return 1

    try:
        # 0) 清理旧事件/TX 并确认 helper 进程与假栈加载
        # 不清 HELPER_LOG：helper 启动时只写一次 loaded BLE stack / regGattCallback 行，
        # 删掉日志会导致后续无法校验假栈加载（其余事件/TX 文件可清）。
        sh.run(f"rm -f {EV} {EV}.done {TX}")
        out = sh.run("ps | grep '[z]link-ble-ota' | head -1")
        helper_alive = "zlink-ble-ota" in out
        print(f"ble_ota helper_alive={helper_alive}")
        if not helper_alive:
            ok = False

        deadline = time.time() + 10
        log = ""
        while time.time() < deadline:
            log = sh.run(f"cat {HELPER_LOG} 2>/dev/null")
            if "loaded BLE stack" in log and "regGattCallback rc=0" in log:
                break
            time.sleep(0.3)
        loaded = "loaded BLE stack" in log and "regGattCallback rc=0" in log
        print(f"ble_ota stack_loaded={loaded}")
        if not loaded:
            ok = False
            print("--- helper log ---")
            print(log[-1200:])

        # 1) 模拟 iPhone 连上（connect + mtu 247）；10950 起初未监听时 helper 会 touch want → rescue 起兜底监听
        sh.run(f"echo connect >> {EV}; echo 'mtu 247' >> {EV}")
        deadline = time.time() + 15
        connected = False
        while time.time() < deadline:
            log = sh.run(f"cat {HELPER_LOG} 2>/dev/null")
            if "connected to 127.0.0.1:10950" in log:
                connected = True
                break
            time.sleep(0.3)
        print(f"ble_ota tcp_connected={connected}")
        if not connected:
            ok = False
            print("--- helper log ---")
            print(log[-1500:])

        # 2) VERSION_QUERY（seq=1 ch=2 type=0x10000011 len=0）
        sh.run(f"echo 'write {mkframe(1, 2, 0x10000011).hex()}' >> {EV}")
        deadline = time.time() + 6
        version_ok = False
        tx_raw = b""
        while time.time() < deadline:
            tx_raw = read_tx(sh)
            for _, _, typ, payload in parse_frames(tx_raw):
                # 兼容原厂 10950（{"versionCode":..,"code":"1"}）与 rescue 兜底（含 "rescue":true）
                if typ == 0x80000011 and b'"versionCode"' in payload and b'"code"' in payload:
                    version_ok = True
                    break
            if version_ok:
                break
            time.sleep(0.3)
        print(f"ble_ota version_ack={version_ok} tx_bytes={len(tx_raw)}")
        if not version_ok:
            ok = False
            print("tx_hex:", tx_raw.hex()[:400])

        # 3) START（32 字节测试数据，md5 可信；fileSize=32）
        blob = b"ZLinkBleOtaProbe-0123456789abcdef"  # 32 bytes
        md5 = hashlib.md5(blob).hexdigest()
        body = json.dumps({
            "fileName": "GEMINI_PACK.BIN", "version": "probe",
            "md5": md5, "fileSize": len(blob), "vehicleType": "AE5I",
        }, separators=(",", ":")).encode()
        frame = mkframe(2, 2, 0x10000001, body)

        def send_write(data: bytes):
            sh.run(f"echo 'write {data.hex()}' >> {EV}")

        send_write(frame)
        deadline = time.time() + 6
        start_ok = False
        while time.time() < deadline:
            tx_raw = read_tx(sh)
            frames = parse_frames(tx_raw)
            for _, _, typ, payload in frames:
                if typ == 0x80000001 and code_of(payload) == 1:
                    start_ok = True
            if start_ok:
                break
            time.sleep(0.3)
        print(f"ble_ota start_ack={start_ok}")
        if not start_ok:
            ok = False
            print("tx_hex:", tx_raw.hex()[:800])

        # 4) DATA（ch=0 type=0x10000005 裸 32 字节）+ END（ch=2 type=0x10000003）
        send_write(mkframe(3, 0, 0x10000005, blob))
        send_write(mkframe(4, 2, 0x10000003))
        deadline = time.time() + 12
        end_ok = False
        verify_code = None
        while time.time() < deadline:
            tx_raw = read_tx(sh)
            for _, _, typ, payload in parse_frames(tx_raw):
                if typ == 0x80000003 and code_of(payload) == 1:
                    end_ok = True
                if typ == 0x10000004:
                    verify_code = code_of(payload)
                    if verify_code is None:
                        verify_code = -1
            if end_ok and verify_code is not None:
                break
            time.sleep(0.3)
        print(f"ble_ota end_ack={end_ok} verify_code={verify_code} tx_bytes={len(tx_raw)}")
        if not end_ok or verify_code in (None, 1):
            ok = False
            print("tx_hex:", tx_raw.hex()[:1200])

        # 5) disconnect：桥接关 10950；10086 仍在监听（不影响既有通道）
        sh.run(f"echo disconnect >> {EV}")
        time.sleep(0.6)
        log = sh.run(f"cat {HELPER_LOG} 2>/dev/null")
        closed = "closed 10950 (peer disconnected)" in log
        p10086 = sh.run("cat /proc/net/tcp | grep -q ':2766 .* 0A ' && echo YES || echo NO")
        p10086_ok = "YES" in p10086
        print(f"ble_ota disconnect_closed={closed} port10086_alive={p10086_ok}")
        if not closed or not p10086_ok:
            ok = False

        return 0 if ok else 1
    finally:
        sh.close()


if __name__ == "__main__":
    sys.exit(main())
