#!/usr/bin/env python3
"""synthetic init.rc 配合用例：验证 qinit 在同步 rc `exec /bin/sleep 2` 期间仍能处理固件 setprop。

前提：boot_regression.sh 的 trigger-order 用例已启动模拟器，且 synthetic init.rc 包含
`on property:test.block=1` -> `exec /bin/sleep 2` -> `setprop test.block_done 1`。
退出码 0 通过，1 失败。
"""
import re
import socket
import sys
import time

SER = "/tmp/ae5i-ser1.sock"
PRELUDE = (
    "export LD_LIBRARY_PATH=/usr/local/lib:/lib:/usr/lib; "
    "SET=/usr/local/bin/setprop; GET=/usr/local/bin/getprop; "
)


def recv_until(s, pat, timeout):
    buf = b""
    end = time.time() + timeout
    while time.time() < end:
        try:
            d = s.recv(8192)
            if not d:
                break
            buf += d
            if re.search(pat, buf):
                break
        except socket.timeout:
            continue
    return buf.decode("utf-8", "replace")


def connect_shell(timeout=12.0):
    end = time.time() + timeout
    last = None
    while time.time() < end:
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(0.3)
            s.connect(SER)
            return s
        except OSError as e:
            last = e
            time.sleep(0.2)
    raise RuntimeError(f"cannot connect {SER}: {last}")


def main() -> int:
    try:
        s = connect_shell()
    except RuntimeError as e:
        print(f"exec-pump probe: {e}")
        return 1
    time.sleep(0.3)
    recv_until(s, b"__never__", 0.1)  # drain banner if any
    s.sendall(b"stty -echo\r")
    time.sleep(0.2)
    recv_until(s, b"__never__", 0.1)
    s.sendall(b"echo SHELL_READY\r")
    if "SHELL_READY" not in recv_until(s, b"SHELL_READY", 10.0):
        print("exec-pump probe: guest shell did not respond")
        s.close()
        return 1
    s.sendall((PRELUDE + "$SET test.block 1; echo BLOCK_SET\r").encode())
    if "BLOCK_SET" not in recv_until(s, b"BLOCK_SET", 5.0):
        print("exec-pump probe: failed to trigger test.block action")
        s.close()
        return 1
    time.sleep(0.35)  # qinit should now be inside exec /bin/sleep 2

    t0 = time.time()
    s.sendall((PRELUDE + "$SET test.pump 777; v=$($GET test.pump); echo PUMP=$v\r").encode())
    out = recv_until(s, rb"PUMP=777\r?\n|PUMP=777", 2.5)
    dt = time.time() - t0
    m = re.search(r"PUMP=(\d+)", out)
    got = m.group(1) if m else "<missing>"
    ok = True
    print(f"exec-pump probe: setprop during exec sleep returned PUMP={got} in {dt:.3f}s")
    if got != "777" or dt > 1.2:
        print("exec-pump probe: FAIL (property service stalled while exec sleep was running)")
        ok = False

    out2 = recv_until(s, b"__never__", 2.5)  # allow sleep to finish
    s.sendall((PRELUDE + "echo DONE=$($GET test.block_done)\r").encode())
    out3 = recv_until(s, rb"DONE=1\r?\n|DONE=1", 3.0) + out2
    m2 = re.search(r"DONE=(\d+)", out3)
    done = m2.group(1) if m2 else "<missing>"
    print(f"exec-pump probe: test.block_done={done}")
    if done != "1":
        print("exec-pump probe: FAIL (exec action did not complete)")
        ok = False
    s.close()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
