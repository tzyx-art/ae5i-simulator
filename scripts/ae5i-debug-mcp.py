#!/usr/bin/env python3
"""AE5i 模拟器调试 MCP server（stdio，无第三方依赖）。

前置：AE5i 模拟器正在运行，Host 已启动本地调试 HTTP 服务（默认 127.0.0.1:19353，
实际端口见 /tmp/ae5i-debug.port，可用环境变量 AE5I_DEBUG_URL/ AE5I_DEBUG_PORT 覆盖）。

MCP 客户端配置示例：
{
  "mcpServers": {
    "ae5i-simulator": {
      "command": "python3",
      "args": ["/Users/liruixin/IdeaProjects/ae5i-simulator/scripts/ae5i-debug-mcp.py"]
    }
  }
}
"""
import base64
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

PROTOCOL_VERSION = "2024-11-05"


def debug_base():
    url = os.environ.get("AE5I_DEBUG_URL")
    if url:
        return url.rstrip("/")
    port = os.environ.get("AE5I_DEBUG_PORT")
    if not port:
        try:
            with open("/tmp/ae5i-debug.port", "r", encoding="utf-8") as f:
                port = f.read().strip()
        except OSError:
            port = "19353"
    return f"http://127.0.0.1:{port}"


def http_get(path):
    req = urllib.request.Request(debug_base() + path, method="GET")
    with urllib.request.urlopen(req, timeout=8) as resp:
        data = resp.read()
        ctype = resp.headers.get("Content-Type", "")
        return data, ctype


def http_post_json(path, payload):
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(debug_base() + path, data=body, method="POST",
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=8) as resp:
        return json.loads(resp.read().decode("utf-8"))


def tool_definition(name, description, properties=None, required=None):
    return {
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object",
            "properties": properties or {},
            "required": required or [],
        },
    }


TOOLS = [
    tool_definition("sim_status", "获取模拟器总览状态：QEMU/串口/VNC/固件/档位/巡航/刹车/调试端口。"),
    tool_definition("sim_state", "获取完整 Host 状态（物理输入 state、遥测、控制器/电池配置、状态栏文本）。"),
    tool_definition("sim_telemetry", "获取 guest 插件遥测 key=value（控制器速度/功率、电池电压/电流、传感器等）。"),
    tool_definition("sim_logs", "读取日志尾部。source=all 返回 host/console/qemu 三路；source 可为 host|console|qemu。",
                    properties={
                        "source": {"type": "string", "description": "all / host / console / qemu", "default": "all"},
                        "lines": {"type": "integer", "description": "每个来源最多返回多少行", "default": 200},
                        "grep": {"type": "string", "description": "可选子串过滤（不区分大小写）"},
                    }),
    tool_definition("sim_screenshot", "读取模拟器当前仪表画面 PNG；返回图片和可选的本地保存路径。",
                    properties={"save_path": {"type": "string", "description": "可选本地 PNG 保存路径"}}),
    tool_definition("sim_input", "注入真实物理输入（用于复现固件故障）。action 或 state 二选一。",
                    properties={
                        "action": {"type": "string",
                                   "description": "start / cruise / turn_left / turn_right / hazard / high_beam / low_beam / gear_up / gear_down / brake_left_down / brake_left_up / brake_right_down / brake_right_up / focus_loss"},
                        "state": {"type": "object",
                                  "description": "物理控制键值，如 {\"throttle\":\"60\",\"turn_left\":\"1\",\"gear\":\"2\"}"},
                    }),
]


def call_tool(name, args):
    args = args or {}
    if name == "sim_status":
        data, _ = http_get("/state")
        obj = json.loads(data.decode("utf-8"))
        keys = ["qemuRunning", "streaming", "controlReady", "vncReady", "vncHasFrame", "vncFrameSeq",
                "firmware", "gearState", "cruiseOn", "leftBrakeOn", "rightBrakeOn", "throttleSlider",
                "status", "debugPort", "uptimeSec"]
        out = {k: obj.get(k) for k in keys if k in obj}
        out["state"] = obj.get("state")
        return [{"type": "text", "text": json.dumps(out, ensure_ascii=False, indent=2)}]
    if name == "sim_state":
        data, _ = http_get("/state")
        return [{"type": "text", "text": data.decode("utf-8")}]
    if name == "sim_telemetry":
        data, _ = http_get("/telemetry")
        return [{"type": "text", "text": data.decode("utf-8")}]
    if name == "sim_logs":
        source = str(args.get("source", "all"))
        lines = int(args.get("lines", 200))
        q = {"source": source, "lines": str(max(1, min(2000, lines)))}
        if args.get("grep"):
            q["grep"] = str(args["grep"])
        data, _ = http_get("/logs?" + urllib.parse.urlencode(q))
        return [{"type": "text", "text": data.decode("utf-8")}]
    if name == "sim_screenshot":
        data, ctype = http_get("/screenshot.png")
        content = []
        if args.get("save_path"):
            save_path = str(args["save_path"])
            with open(save_path, "wb") as f:
                f.write(data)
            content.append({"type": "text", "text": f"saved {save_path} ({len(data)} bytes)"})
        content.append({"type": "image", "mimeType": "image/png", "data": base64.b64encode(data).decode("ascii")})
        return content
    if name == "sim_input":
        payload = {}
        if args.get("action"):
            payload["action"] = str(args["action"])
        if isinstance(args.get("state"), dict):
            payload["state"] = args["state"]
        res = http_post_json("/input", payload)
        return [{"type": "text", "text": json.dumps(res, ensure_ascii=False, indent=2)}]
    raise ValueError(f"unknown tool: {name}")


def send(msg):
    sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def handle(msg):
    method = msg.get("method")
    mid = msg.get("id")
    if mid is None:
        return None
    if method == "initialize":
        params = msg.get("params") or {}
        ver = params.get("protocolVersion") or PROTOCOL_VERSION
        return {"jsonrpc": "2.0", "id": mid,
                "result": {"protocolVersion": ver,
                           "capabilities": {"tools": {}},
                           "serverInfo": {"name": "ae5i-simulator-debug", "version": "1.0.0"}}}
    if method == "ping":
        return {"jsonrpc": "2.0", "id": mid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}}
    if method == "tools/call":
        params = msg.get("params") or {}
        name = params.get("name")
        try:
            content = call_tool(name, params.get("arguments") or {})
            return {"jsonrpc": "2.0", "id": mid, "result": {"content": content, "isError": False}}
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", "replace")
            return {"jsonrpc": "2.0", "id": mid,
                    "result": {"content": [{"type": "text", "text": f"HTTP {e.code}: {detail}"}], "isError": True}}
        except Exception as e:
            return {"jsonrpc": "2.0", "id": mid,
                    "result": {"content": [{"type": "text", "text": f"error: {e}"}], "isError": True}}
    return {"jsonrpc": "2.0", "id": mid,
            "error": {"code": -32601, "message": f"method not found: {method}"}}


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception as e:
            sys.stderr.write(f"invalid json: {e}\n")
            continue
        resp = handle(msg)
        if resp is not None:
            send(resp)


if __name__ == "__main__":
    main()
