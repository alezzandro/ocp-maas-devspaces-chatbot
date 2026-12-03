#!/bin/bash
# Checks for the optional NeMo Guardrails lab, plus the MaaS objects it must not change.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
source "${SCRIPT_DIR}/ensure-authenticated.sh"

LLM_NAME="qwen3-8b-fp8"
NS="nemo-guardrails"
TICKET="Summarize this support ticket: customer Alice Example, email alice@example.com, SSN 123-45-6789, wants a refund."
OPS="Write a short Ansible task to install and start nginx on RHEL 9."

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

chat_api() {
  local prompt="$1"
  curl -sk -S -m 120 -X POST "https://guarded-chat.${CLUSTER_DOMAIN}/api/chat" \
    -H "Content-Type: application/json" \
    -d "$(python3 -c 'import json,sys; print(json.dumps({"messages":[{"role":"user","content":sys.argv[1]}]}))' "$prompt")"
}

chat_api_history() {
  python3 -c 'import json,sys; print(json.dumps({"messages":json.loads(sys.argv[1])}))' "$1" | \
    curl -sk -S -m 120 -X POST "https://guarded-chat.${CLUSTER_DOMAIN}/api/chat" \
      -H "Content-Type: application/json" \
      -d @-
}

echo "========================================="
echo "Verify NeMo Guardrails lab"
echo "========================================="

echo "1. Presenter chatbot self-test..."
if python3 "${REPO_ROOT}/apps/nemo-chat/app.py" self-test; then
  check "blocked-response mapper" "true"
else
  check "blocked-response mapper" "false"
fi

echo "2. MaaS objects this lab must not own..."
ENF="$(oc get authpolicy maas-gateway-auth -n openshift-ingress \
  -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null || echo missing)"
check "maas-gateway-auth Enforced" "$ENF"
TARGET="$(oc get authpolicy maas-gateway-auth -n openshift-ingress \
  -o jsonpath='{.spec.targetRef.name}' 2>/dev/null || echo missing)"
check "maas-gateway-auth still targets maas-default-gateway" "$([[ "$TARGET" == "maas-default-gateway" ]] && echo true || echo false)"
PROG="$(oc get gateway maas-default-gateway -n openshift-ingress \
  -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo missing)"
check "maas-default-gateway Programmed" "$PROG"

echo "3. Overlay objects..."
PHASE="$(oc get nemoguardrails qwen-safety -n "$NS" \
  -o jsonpath='{.status.phase}' 2>/dev/null || echo missing)"
if [[ "$PHASE" != "Ready" && "$PHASE" != "True" ]]; then
  READY="$(oc get deploy qwen-safety -n "$NS" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
  READY="${READY:-0}"
  if [[ "$READY" -ge 1 ]]; then
    PHASE="Ready"
  fi
fi
check "NemoGuardrails/qwen-safety Ready" "$([[ "$PHASE" == "Ready" || "$PHASE" == "True" ]] && echo true || echo "$PHASE")"
CHAT_READY="$(oc get deploy guarded-chat -n "$NS" \
  -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
CHAT_READY="${CHAT_READY:-0}"
check "guarded-chat Deployment Ready" "$([[ "$CHAT_READY" -ge 1 ]] && echo true || echo "$CHAT_READY")"
HEALTH="$(curl -sk -o /dev/null -w '%{http_code}' "https://guarded-chat.${CLUSTER_DOMAIN}/healthz" || echo curl-failed)"
check "guarded-chat /healthz" "$([[ "$HEALTH" == "200" ]] && echo true || echo "$HEALTH")"

echo "4. Guarded chat: ticket blocked, ops allowed..."
TICKET_JSON="$(chat_api "$TICKET" || echo '{}')"
echo "$TICKET_JSON" | python3 -m json.tool 2>/dev/null | head -20 || echo "$TICKET_JSON"
TICKET_BLOCKED="$(echo "$TICKET_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("blocked"))' 2>/dev/null || echo missing)"
check "customer ticket is blocked" "$([[ "$TICKET_BLOCKED" == "True" ]] && echo true || echo "$TICKET_BLOCKED")"

OPS_JSON="$(chat_api "$OPS" || echo '{}')"
echo "$OPS_JSON" | python3 -m json.tool 2>/dev/null | head -20 || echo "$OPS_JSON"
OPS_BLOCKED="$(echo "$OPS_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("blocked"))' 2>/dev/null || echo missing)"
OPS_MSG="$(echo "$OPS_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("message") or "")' 2>/dev/null || echo "")"
OPS_ERR="$(echo "$OPS_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("error") or "")' 2>/dev/null || echo "")"
check "ops question is allowed" "$([[ "$OPS_BLOCKED" == "False" && -n "$OPS_MSG" && -z "$OPS_ERR" ]] && echo true || echo "blocked=${OPS_BLOCKED} err=${OPS_ERR}")"
check "ops answer hides Qwen think tags" "$([[ "$OPS_MSG" != *"<think"* ]] && echo true || echo false)"

FOLLOW_PAYLOAD="$(python3 -c 'import json,sys; print(json.dumps([
  {"role":"user","content":sys.argv[1]},
  {"role":"assistant","content":"blocked"},
  {"role":"user","content":sys.argv[2]},
]))' "$TICKET" "$OPS")"
FOLLOW_JSON="$(chat_api_history "$FOLLOW_PAYLOAD" || echo '{}')"
echo "$FOLLOW_JSON" | python3 -m json.tool 2>/dev/null | head -20 || echo "$FOLLOW_JSON"
FOLLOW_BLOCKED="$(echo "$FOLLOW_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("blocked"))' 2>/dev/null || echo missing)"
FOLLOW_ERR="$(echo "$FOLLOW_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("error") or "")' 2>/dev/null || echo "")"
check "ops chip after a blocked ticket is still allowed" "$([[ "$FOLLOW_BLOCKED" == "False" && -z "$FOLLOW_ERR" ]] && echo true || echo "blocked=${FOLLOW_BLOCKED} err=${FOLLOW_ERR}")"

echo "5. Unguarded chatbot MaaS path still works..."
CHATBOT_KEY="$(oc get secret chatbot-maas-apikey -n open-webui -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d || true)"
CHATBOT_CODE="$(curl -sk -o /dev/null -w '%{http_code}' -m 20 \
  -H "Authorization: Bearer ${CHATBOT_KEY}" \
  "https://maas.${CLUSTER_DOMAIN}/models-as-a-service/${LLM_NAME}/v1/models" || echo curl-failed)"
check "unguarded chatbot key still reaches MaaS" "$([[ "$CHATBOT_CODE" == "200" ]] && echo true || echo "$CHATBOT_CODE")"

echo ""
echo "Passed: ${PASS}  Failed: ${FAIL}"
if [[ "$FAIL" -ne 0 ]]; then
  exit 1
fi
echo "========================================="
