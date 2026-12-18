# Playground MCP catalog helpers. Source from setup scripts.
# Probe the Playground MCP data path (OGX POST /v1/responses), not
# validate_url_not_private. On 3.5.6 that helper was applied to MCP and
# ClusterIP failed; on 3.6.0 OGX lists ClusterIP MCP tools. Apply an apps
# Route only if this OGX still returns the private-IP 400.

MCP_CLUSTERIP_URL="${MCP_CLUSTERIP_URL:-http://openshift-mcp-server.models-as-a-service.svc.cluster.local:8080/mcp}"
_MCP_CATALOG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

mcp_route_url() {
  echo "https://openshift-mcp.${CLUSTER_DOMAIN}/mcp"
}

# Prints allowed | blocked | unknown
ogx_clusterip_mcp_status() {
  local pod
  pod=$(oc get pod -n models-as-a-service -l app=ogx --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [[ -z "${pod}" ]]; then
    echo "unknown"
    return 0
  fi
  local out
  out=$(oc exec -n models-as-a-service "${pod}" -- python3 -c '
import json, urllib.error, urllib.request
cip = "http://openshift-mcp-server.models-as-a-service.svc.cluster.local:8080/mcp"
model = "vllm-inference/qwen3-8b-fp8"
try:
    with urllib.request.urlopen("http://127.0.0.1:8321/v1/models", timeout=8) as r:
        ids = [m.get("id", "") for m in json.load(r).get("data", [])]
    prefer = [
        "vllm-inference/qwen3-8b-fp8",
        "genai-bff-proxy/vllm-inference/qwen3-8b-fp8",
    ]
    for p in prefer:
        if p in ids:
            model = p
            break
    else:
        for i in ids:
            if "qwen3-8b" in i:
                model = i
                break
        else:
            print("unknown")
            raise SystemExit(0)
except Exception:
    print("unknown")
    raise SystemExit(0)
body = {
    "model": model,
    "input": "Reply with OK only.",
    "tools": [{
        "type": "mcp",
        "server_label": "openshift-clusterip",
        "server_url": cip,
    }],
}
req = urllib.request.Request(
    "http://127.0.0.1:8321/v1/responses",
    data=json.dumps(body).encode(),
    method="POST",
    headers={"Content-Type": "application/json"},
)
try:
    with urllib.request.urlopen(req, timeout=90) as r:
        raw = r.read().decode(errors="replace")
        status = r.status
except urllib.error.HTTPError as e:
    raw = e.read().decode(errors="replace")
    status = e.code
except Exception:
    print("unknown")
    raise SystemExit(0)
if "private IP addresses are not allowed" in raw:
    print("blocked")
elif status == 200 and "mcp_list_tools" in raw:
    print("allowed")
else:
    print("unknown")
' 2>/dev/null | tail -1 || true)
  [[ -n "${out}" ]] || out="unknown"
  echo "${out}"
}

ogx_running_pod() {
  oc get pod -n models-as-a-service -l app=ogx --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo ""
}

# Prints KEY=value lines (HAS_BFF_SHORT, CHAT_BFF_SHORT, MCP_BFF, VECTOR_STORE, ...).
ogx_playground_demo_probes() {
  local pod
  pod="$(ogx_running_pod)"
  if [[ -z "${pod}" ]]; then
    echo "HAS_BFF_SHORT=unknown"
    echo "HAS_BFF_PUBLISHERS=unknown"
    echo "HAS_GRANITE=unknown"
    echo "CHAT_BFF_SHORT=unknown"
    echo "CHAT_BFF_PUBLISHERS=unknown"
    echo "MCP_BFF=unknown"
    echo "MCP_TOOLS=0"
    echo "MCP_PODS_TOOL=unknown"
    echo "VECTOR_STORE=unknown"
    return 0
  fi
  oc exec -i -n models-as-a-service "${pod}" -- python3 - \
    < "${_MCP_CATALOG_DIR}/ogx-playground-probe.py" 2>/dev/null || true
}

# Playground BFF prefixes vllm-inference/* as genai-bff-proxy/vllm-inference/*.
# Prints ok | fail | unknown
playground_bff_lsd_chat_status() {
  local token host
  token=$(oc whoami -t 2>/dev/null || echo "")
  host="https://rh-ai.${CLUSTER_DOMAIN}"
  if [[ -z "${token}" || -z "${CLUSTER_DOMAIN}" ]]; then
    echo "unknown"
    return 0
  fi
  python3 - "${token}" "${host}" <<'PY' 2>/dev/null || echo "unknown"
import json, ssl, sys, urllib.error, urllib.request
token, host = sys.argv[1], sys.argv[2]
ctx = ssl._create_unverified_context()
url = host + "/gen-ai/api/v1/lsd/responses?namespace=models-as-a-service"
headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
models = [
    "vllm-inference/qwen3-8b-fp8",
    "vllm-inference/publishers/models-as-a-service/models/qwen3-8b-fp8",
]
ok = 0
for model in models:
    body = json.dumps({
        "model": model,
        "input": "Reply with the single word OK.",
        "stream": False,
    }).encode()
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=120, context=ctx) as r:
            raw = r.read().decode(errors="replace")
            status = r.status
    except urllib.error.HTTPError as e:
        raw = e.read().decode(errors="replace")
        status = e.code
    except Exception:
        print("unknown")
        raise SystemExit(0)
    if "oauth" in raw.lower() and "login" in raw.lower():
        print("unknown")
        raise SystemExit(0)
    if "not found" in raw.lower() and "genai-bff-proxy" in raw:
        print("fail")
        raise SystemExit(0)
    try:
        data = json.loads(raw)
    except Exception:
        print("fail")
        raise SystemExit(0)
    inner = data.get("data") or data
    err = str(data.get("error") or inner.get("error") or "")
    if status in (200, 201) and inner.get("status") == "completed" and "not found" not in err.lower():
        ok += 1
if ok == len(models):
    print("ok")
else:
    print("fail")
PY
}

apply_mcp_servers_configmap() {
  local url="$1"
  python3 - "${url}" <<'PY' | oc apply -f -
import sys
url = sys.argv[1]
print(f"""apiVersion: v1
kind: ConfigMap
metadata:
  name: gen-ai-aa-mcp-servers
  namespace: redhat-ods-applications
data:
  OpenShift-MCP-Server: |
    {{
      "url": "{url}",
      "type": "streamable-http",
      "description": "Red Hat OpenShift MCP server for cluster management and troubleshooting. Provides read-only access to cluster resources, configurations, and status through AI-powered natural language interaction."
    }}
  Fetch: |
    {{
      "url": "https://remote.mcpservers.org/fetch",
      "description": "Fetch web content and convert HTML to markdown for analysis and summarization."
    }}
  Sequential-Thinking: |
    {{
      "url": "https://remote.mcpservers.org/sequentialthinking",
      "description": "Structured problem-solving through a dynamic, reflective thinking process."
    }}
""")
PY
}

# 3.5 Route fallback needs router pods; 3.6 ClusterIP must not.
mcp_set_ingress_from_router() {
  local enable="$1"
  local patch
  patch=$(python3 - "${enable}" <<'PY'
import json, sys
enable = sys.argv[1] == "true"
peers = [
    {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "models-as-a-service"}}},
    {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "redhat-ods-applications"}}},
]
if enable:
    peers.append({"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "openshift-ingress"}}})
print(json.dumps({"spec": {"network": {"ingressFrom": peers}}}))
PY
)
  oc patch mcpserver.v1beta1.mcp.x-k8s.io openshift-mcp-server \
    -n models-as-a-service --type merge -p "${patch}" >/dev/null 2>&1 || true
}

# After OGX is up: ClusterIP catalog if the Responses path allows it, else Route.
reconcile_playground_mcp() {
  local repo_root="${1:-}"
  local status
  status="$(ogx_clusterip_mcp_status)"
  if [[ "${status}" == "allowed" ]]; then
    oc delete route openshift-mcp -n models-as-a-service --ignore-not-found 2>/dev/null || true
    mcp_set_ingress_from_router false
    apply_mcp_servers_configmap "${MCP_CLUSTERIP_URL}"
    echo "   Playground MCP: ClusterIP (OGX Responses lists ClusterIP MCP tools; no public Route)"
    return 0
  fi
  if [[ "${status}" == "blocked" ]]; then
    if [[ -n "${repo_root}" && -f "${repo_root}/manifests/playground/openshift-mcp-route.yaml" ]]; then
      sed "s|__CLUSTER_DOMAIN__|${CLUSTER_DOMAIN}|g" \
        "${repo_root}/manifests/playground/openshift-mcp-route.yaml" | oc apply -f -
    fi
    mcp_set_ingress_from_router true
    apply_mcp_servers_configmap "$(mcp_route_url)"
    echo "   Playground MCP: Route workaround (OGX still blocks ClusterIP; RHOAI-3.5-playground-mcp-ssrf)"
    return 0
  fi
  apply_mcp_servers_configmap "${MCP_CLUSTERIP_URL}"
  echo "   Playground MCP: ClusterIP catalog (OGX ClusterIP MCP probe not ready yet)"
}
