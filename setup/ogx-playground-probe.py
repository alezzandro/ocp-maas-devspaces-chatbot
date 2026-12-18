#!/usr/bin/env python3
"""Run inside the OGX pod. Prints KEY=value lines for demo Playground probes."""
import json
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8321"
CIP = "http://openshift-mcp-server.models-as-a-service.svc.cluster.local:8080/mcp"
SHORT = "genai-bff-proxy/vllm-inference/qwen3-8b-fp8"
PUBLISHERS = (
    "genai-bff-proxy/vllm-inference/publishers/models-as-a-service/models/qwen3-8b-fp8"
)


def kv(key, value):
    print(f"{key}={value}")


def get_json(path, timeout=8):
    with urllib.request.urlopen(f"{BASE}{path}", timeout=timeout) as r:
        return r.status, json.load(r)


def post_json(path, body, timeout=120):
    req = urllib.request.Request(
        f"{BASE}{path}",
        data=json.dumps(body).encode(),
        method="POST",
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        raw = e.read().decode(errors="replace")
        try:
            data = json.loads(raw)
        except Exception:
            data = {"raw": raw[:400]}
        return e.code, data


def chat_ok(payload):
    status, data = post_json("/v1/responses", payload)
    err = data.get("error") or data.get("detail") or ""
    if isinstance(err, dict):
        err = str(err)
    types = [x.get("type") for x in (data.get("output") or [])]
    if status in (200, 201) and "message" in types and "not found" not in str(err).lower():
        return "ok", types, data
    return "fail", types, data


try:
    _, models = get_json("/v1/models")
    ids = [m.get("id", "") for m in models.get("data", [])]
except Exception:
    kv("HAS_BFF_SHORT", "unknown")
    kv("HAS_BFF_PUBLISHERS", "unknown")
    kv("HAS_GRANITE", "unknown")
    kv("CHAT_BFF_SHORT", "unknown")
    kv("CHAT_BFF_PUBLISHERS", "unknown")
    kv("MCP_BFF", "unknown")
    kv("MCP_TOOLS", "0")
    kv("MCP_PODS_TOOL", "unknown")
    kv("VECTOR_STORE", "unknown")
    raise SystemExit(0)

kv("HAS_BFF_SHORT", "ok" if SHORT in ids else "fail")
kv("HAS_BFF_PUBLISHERS", "ok" if PUBLISHERS in ids else "fail")
kv(
    "HAS_GRANITE",
    "ok" if any("granite-embedding-125m-english" in i for i in ids) else "fail",
)

short_status, _, _ = chat_ok(
    {"model": SHORT, "input": "Reply with the single word OK.", "stream": False}
)
kv("CHAT_BFF_SHORT", short_status)

pub_status, _, _ = chat_ok(
    {"model": PUBLISHERS, "input": "Reply with the single word OK.", "stream": False}
)
kv("CHAT_BFF_PUBLISHERS", pub_status)

mcp_status, types, data = chat_ok(
    {
        "model": SHORT,
        "input": "Reply with OK only.",
        "tools": [
            {
                "type": "mcp",
                "server_label": "openshift-clusterip",
                "server_url": CIP,
            }
        ],
    }
)
tool_names = []
for item in data.get("output") or []:
    if item.get("type") == "mcp_list_tools":
        for t in item.get("tools") or []:
            tool_names.append(str(t.get("name") or t.get("id") or ""))
if "private IP addresses are not allowed" in json.dumps(data):
    kv("MCP_BFF", "blocked")
elif mcp_status == "ok" and "mcp_list_tools" in types:
    kv("MCP_BFF", "ok")
else:
    kv("MCP_BFF", "fail")
kv("MCP_TOOLS", str(len(tool_names)))
kv(
    "MCP_PODS_TOOL",
    "ok" if any("pod" in n.lower() for n in tool_names) else "fail",
)

vs_status, vs_data = post_json(
    "/v1/vector_stores",
    {"name": "demo-regression", "expires_after": {"anchor": "last_active_at", "days": 1}},
    timeout=60,
)
if vs_status in (200, 201) and vs_data.get("id"):
    kv("VECTOR_STORE", "ok")
else:
    kv("VECTOR_STORE", "fail")
