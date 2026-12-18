#!/bin/bash
# Regression for presenter features in docs/demo-guide.md (Playground, MaaS,
# Dev Spaces, Open WebUI). Safe to re-run. Does not print API keys.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/ensure-authenticated.sh"
source "${SCRIPT_DIR}/mcp-catalog.sh"

LLM_NAME="qwen3-8b-fp8"
PASS=0
FAIL=0

check() {
  local desc="$1"
  local result="$2"
  if [[ "$result" == "true" || "$result" == "True" || "$result" == "ok" ]]; then
    echo "  [PASS] $desc"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] $desc (got: $result)"
    FAIL=$((FAIL + 1))
  fi
}

probe_val() {
  local key="$1"
  echo "${OGX_PROBES}" | awk -F= -v k="${key}" '$1==k {print $2; exit}'
}

secret_key() {
  oc get secret "$1" -n "$2" -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d || true
}

maas_http() {
  local key="${1:-}"
  local path="${2:-/v1/models}"
  local auth=()
  if [[ -n "${key}" ]]; then
    auth=(-H "Authorization: Bearer ${key}")
  fi
  curl -sk -o /dev/null -w "%{http_code}" -m 20 \
    "${auth[@]}" \
    "https://maas.${CLUSTER_DOMAIN}/models-as-a-service/${LLM_NAME}${path}" 2>/dev/null || echo "000"
}

maas_chat() {
  local key="$1"
  curl -sk -S -m 90 -o /tmp/maas-chat.json -w "%{http_code}" \
    -H "Authorization: Bearer ${key}" \
    -H "Content-Type: application/json" \
    -d '{"model":"qwen3-8b-fp8","messages":[{"role":"user","content":"Reply with the single word OK."}],"max_tokens":32}' \
    "https://maas.${CLUSTER_DOMAIN}/models-as-a-service/${LLM_NAME}/v1/chat/completions" 2>/dev/null || echo "000"
}

echo "========================================="
echo "Demo feature regression"
echo "========================================="

echo "1. Model serving..."
IS_READY=$(oc get llminferenceservice "${LLM_NAME}" -n models-as-a-service \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
check "LLMInferenceService ${LLM_NAME} Ready" "$([ "${IS_READY}" == "True" ] && echo true || echo "${IS_READY}")"

echo ""
echo "2. Gen AI Playground (OGX + BFF prefix)..."
OGX_PROBES="$(ogx_playground_demo_probes)"
check "OGX registers genai-bff-proxy/vllm-inference/${LLM_NAME}" "$(probe_val HAS_BFF_SHORT)"
check "OGX registers publishers BFF alias" "$(probe_val HAS_BFF_PUBLISHERS)"
check "OGX lists granite-embedding-125m-english" "$(probe_val HAS_GRANITE)"
check "Playground chat genai-bff-proxy/vllm-inference/${LLM_NAME}" "$(probe_val CHAT_BFF_SHORT)"
check "Playground chat publishers BFF alias" "$(probe_val CHAT_BFF_PUBLISHERS)"
check "Playground ClusterIP MCP lists tools" "$(probe_val MCP_BFF)"
MCP_TOOLS="$(probe_val MCP_TOOLS)"
check "OpenShift MCP exposes a pods tool" "$(probe_val MCP_PODS_TOOL)"
if [[ "${MCP_TOOLS}" -ge 1 ]] 2>/dev/null; then
  check "OpenShift MCP tool count >= 1 (${MCP_TOOLS})" "true"
else
  check "OpenShift MCP tool count >= 1" "${MCP_TOOLS:-0}"
fi
check "Playground CreateVectorStore (Granite/FAISS)" "$(probe_val VECTOR_STORE)"

BFF_CHAT="$(playground_bff_lsd_chat_status)"
check "Playground BFF /lsd/responses (UI model ids)" "${BFF_CHAT}"

MCP_ROUTE=$(oc get route openshift-mcp -n models-as-a-service -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
MCP_SSRF="$(ogx_clusterip_mcp_status)"
if [[ "${MCP_SSRF}" == "allowed" ]]; then
  check "OpenShift MCP Route absent (ClusterIP only)" "$([[ -z "${MCP_ROUTE}" ]] && echo true || echo "${MCP_ROUTE}")"
fi

echo ""
echo "3. MaaS governance..."
UNAUTH="$(maas_http "")"
check "MaaS without API key is 401 or 403" "$([[ "${UNAUTH}" == "401" || "${UNAUTH}" == "403" ]] && echo true || echo "${UNAUTH}")"

for sub in chatbot-subscription devspaces-subscription; do
  PHASE=$(oc get maassubscription "${sub}" -n models-as-a-service \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "missing")
  check "MaaSSubscription ${sub}" "$([[ "${PHASE}" == "Ready" || "${PHASE}" == "Active" ]] && echo true || echo "${PHASE}")"
done

CHATBOT_KEY="$(secret_key chatbot-maas-apikey open-webui)"
DEVSPACES_KEY="$(secret_key devspaces-maas-apikey openshift-devspaces)"
CHATBOT_MODELS="$(maas_http "${CHATBOT_KEY}")"
DEVSPACES_MODELS="$(maas_http "${DEVSPACES_KEY}")"
check "chatbot-subscription API key lists models" "$([[ "${CHATBOT_MODELS}" == "200" ]] && echo true || echo "${CHATBOT_MODELS}")"
check "devspaces-subscription API key lists models" "$([[ "${DEVSPACES_MODELS}" == "200" ]] && echo true || echo "${DEVSPACES_MODELS}")"

if [[ -n "${CHATBOT_KEY}" ]]; then
  CHAT_CODE="$(maas_chat "${CHATBOT_KEY}")"
  HAS_CHOICE=$(python3 -c 'import json,sys
try:
  d=json.load(open("/tmp/maas-chat.json"))
except Exception:
  print("false"); raise SystemExit
print("true" if d.get("choices") else "false")' 2>/dev/null || echo "false")
  check "Open WebUI MaaS chat completions" "$([[ "${CHAT_CODE}" == "200" && "${HAS_CHOICE}" == "true" ]] && echo true || echo "${CHAT_CODE}")"
else
  check "Open WebUI MaaS chat completions" "missing-key"
fi

if [[ -n "${DEVSPACES_KEY}" ]]; then
  CHAT_CODE="$(maas_chat "${DEVSPACES_KEY}")"
  HAS_CHOICE=$(python3 -c 'import json,sys
try:
  d=json.load(open("/tmp/maas-chat.json"))
except Exception:
  print("false"); raise SystemExit
print("true" if d.get("choices") else "false")' 2>/dev/null || echo "false")
  check "Dev Spaces MaaS chat completions" "$([[ "${CHAT_CODE}" == "200" && "${HAS_CHOICE}" == "true" ]] && echo true || echo "${CHAT_CODE}")"
else
  check "Dev Spaces MaaS chat completions" "missing-key"
fi

echo ""
echo "4. Open WebUI..."
WEBUI_READY=$(oc get deploy open-webui -n open-webui -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
check "Open WebUI Running" "$([ "${WEBUI_READY}" -ge 1 ] 2>/dev/null && echo true || echo false)"
WEBUI_PARAMS=$(oc set env deploy/open-webui -n open-webui --list 2>/dev/null | grep '^DEFAULT_MODEL_PARAMS=' || true)
check "Open WebUI function_calling=legacy" "$(echo "${WEBUI_PARAMS}" | grep -q 'legacy' && echo true || echo false)"
WEBUI_HOST=$(oc get route open-webui -n open-webui -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
check "Open WebUI Route" "$([[ -n "${WEBUI_HOST}" ]] && echo true || echo false)"

echo ""
echo "5. OpenShift Dev Spaces..."
CHE_PHASE=$(oc get checluster devspaces -n openshift-devspaces -o jsonpath='{.status.chePhase}' 2>/dev/null || echo "Unknown")
check "CheCluster Active" "$([[ "${CHE_PHASE}" == "Active" ]] && echo true || echo "${CHE_PHASE}")"
check "Continue config Secret" "$(oc get secret continue-ai-config -n openshift-devspaces &>/dev/null && echo true || echo false)"

echo ""
echo "6. Model Registry..."
MODEL_COUNT=$(oc exec deployment/default-registry -n rhoai-model-registries -c rest-container -- \
  curl -sS -m 20 "http://127.0.0.1:8080/api/model_registry/v1alpha3/registered_models" 2>/dev/null | \
  python3 -c "import sys,json; print(json.load(sys.stdin).get('size',0))" 2>/dev/null || echo "0")
check "Registered model in registry" "$([ "${MODEL_COUNT}" -ge 1 ] 2>/dev/null && echo true || echo false)"

echo ""
echo "========================================="
echo "Demo regression summary"
echo "========================================="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
if [[ "${FAIL}" -eq 0 ]]; then
  echo "Status: ALL CHECKS PASSED"
  exit 0
fi
echo "Status: SOME CHECKS FAILED"
exit 1
