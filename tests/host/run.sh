#!/bin/bash
# 主机侧单测（不依赖 QEMU / 固件）：属性区 trie 与固件 libcutils 算法一致性、属性服务语义、init.rc 解析器
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CC="${CC:-cc}"
OUT="$ROOT/build/host-tests"
mkdir -p "$OUT"

$CC -O1 -Wall -Wextra -std=gnu11 -I "$ROOT/guest" -I "$ROOT/guest/init" \
  "$ROOT/tests/host/test_props.c" "$ROOT/guest/init/prop_area.c" "$ROOT/guest/init/prop_service.c" \
  -o "$OUT/test_props"
$CC -O1 -Wall -Wextra -std=gnu11 -I "$ROOT/guest" -I "$ROOT/guest/init" \
  "$ROOT/tests/host/test_init_rc.c" "$ROOT/guest/init/init_rc.c" \
  -o "$OUT/test_init_rc"
$CC -O1 -Wall -Wextra -std=gnu11 -I "$ROOT/guest/plugins/cfcp" \
  "$ROOT/tests/host/test_cfcp.c" -o "$OUT/test_cfcp"

"$OUT/test_props"
"$OUT/test_init_rc"
"$OUT/test_cfcp"
