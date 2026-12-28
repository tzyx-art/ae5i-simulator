#!/usr/bin/env python3
"""把 guest 模拟运行时（init + libae5i_sim_core + plugins）以 newc CPIO 追加到基础 initramfs。

用法:
  overlay_initramfs.py --base <base-initramfs.cpio> --root <build/guest/rootfs> --out <out.cpio>

基础 initramfs 必须已经包含目标固件的 userspace（Launcher/UI/服务等）；
本脚本只替换 /init 并注入模拟器运行时，不修改原厂协议与库。
"""
import argparse, os, stat, struct
from pathlib import Path

def newc_entry(name: str, mode: int, ino: int, data: bytes, nlink=1) -> bytes:
    name_b = name.encode() + b"\0"
    hdr = b"070701" + b"".join(
        f"{v:08x}".encode() for v in (
            ino, mode, 0, 0, nlink, 0, 0, len(data), 0, 0, 0, 0, len(name_b)
        )
    )
    out = hdr + name_b
    out += b"\0" * ((-len(out)) % 4)
    out += data
    out += b"\0" * ((-len(data)) % 4)
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    base = Path(args.base).read_bytes()
    root = Path(args.root)
    out = bytearray(base)
    out += b"\0" * ((-len(out)) % 4)

    ino = 100000
    # 需要新建的目录先显式写入，保证内核解包时父目录存在
    dirs = sorted({p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_dir()})
    for d in dirs:
        ino += 1
        out += newc_entry(d, stat.S_IFDIR | 0o755, ino, b"", nlink=2)

    files = sorted(p for p in root.rglob("*") if p.is_file())
    for p in files:
        rel = p.relative_to(root).as_posix()
        data = p.read_bytes()
        ino += 1
        mode = 0o755 if os.access(p, os.X_OK) else 0o644
        out += newc_entry(rel, stat.S_IFREG | mode, ino, data)

    ino += 1
    out += newc_entry("TRAILER!!!", 0, ino, b"")
    out += b"\0" * ((-len(out)) % 4)

    Path(args.out).parent.mkdir(parents=True, exist_ok=True)
    Path(args.out).write_bytes(out)
    print(f"[overlay] {len(files)} files, {len(dirs)} dirs -> {args.out} ({len(out)} bytes)")

if __name__ == "__main__":
    main()
