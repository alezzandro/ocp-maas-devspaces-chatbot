# Playground MCP catalog helpers. Source from setup scripts.
# REGRESSION RHOAI-3.5-playground-mcp-ssrf: OGX on 3.5.6 rejected ClusterIP
# MCP URLs. Prefer ClusterIP; apply an apps Route only if this OGX still blocks.

MCP_CLUSTERIP_URL="${MCP_CLUSTERIP_URL:-http://openshift-mcp-server.models-as-a-service.svc.cluster.local:8080/mcp}"

mcp_route_url() {
  echo "https://openshift-mcp.${CLUSTER_DOMAIN}/mcp"
}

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
from ogx.providers.utils.common.url_validation import validate_url_not_private
url = "http://openshift-mcp-server.models-as-a-service.svc.cluster.local:8080/mcp"
try:
    validate_url_not_private(url)
    print("allowed")
except Exception:
    print("blocked")
' 2>/dev/null | tail -1 || true)
  [[ -n "${out}" ]] || out="unknown"
  echo "${out}"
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

# After OGX is up: ClusterIP catalog if SSRF allows, else Route workaround.
reconcile_playground_mcp() {
  local repo_root="${1:-}"
  local status
  status="$(ogx_clusterip_mcp_status)"
  if [[ "${status}" == "allowed" ]]; then
    oc delete route openshift-mcp -n models-as-a-service --ignore-not-found 2>/dev/null || true
    apply_mcp_servers_configmap "${MCP_CLUSTERIP_URL}"
    echo "   Playground MCP: ClusterIP (OGX allows private MCP URLs; no public Route)"
    return 0
  fi
  if [[ "${status}" == "blocked" ]]; then
    if [[ -n "${repo_root}" && -f "${repo_root}/manifests/playground/openshift-mcp-route.yaml" ]]; then
      sed "s|__CLUSTER_DOMAIN__|${CLUSTER_DOMAIN}|g" \
        "${repo_root}/manifests/playground/openshift-mcp-route.yaml" | oc apply -f -
    fi
    apply_mcp_servers_configmap "$(mcp_route_url)"
    echo "   Playground MCP: Route workaround (OGX still blocks ClusterIP; RHOAI-3.5-playground-mcp-ssrf)"
    return 0
  fi
  apply_mcp_servers_configmap "${MCP_CLUSTERIP_URL}"
  echo "   Playground MCP: ClusterIP catalog (OGX SSRF probe not ready yet)"
}
