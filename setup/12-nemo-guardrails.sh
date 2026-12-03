#!/bin/bash
# Optional TrustyAI NeMo Guardrails lab. Not called by setup/full-setup.sh.
# Requires the Models-as-a-Service lab (phases 0-10) to already be in place.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
MANIFESTS="${REPO_ROOT}/manifests/nemo-guardrails"
PART="nemo-guardrails-lab"
LLM_NAME="qwen3-8b-fp8"
NS="nemo-guardrails"
CHAT_IMAGE="image-registry.openshift-image-registry.svc:5000/nemo-guardrails/guarded-chat:latest"
NEMO_URL="https://qwen-safety.nemo-guardrails.svc:8443"

source "${SCRIPT_DIR}/ensure-authenticated.sh"

echo "========================================="
echo "Optional: TrustyAI NeMo Guardrails"
echo "========================================="

MAAS_BASE_URL="https://maas.${CLUSTER_DOMAIN}/models-as-a-service/${LLM_NAME}/v1"

render() {
  sed \
    -e "s|__CLUSTER_DOMAIN__|${CLUSTER_DOMAIN}|g" \
    -e "s|__MAAS_BASE_URL__|${MAAS_BASE_URL}|g" \
    -e "s|__CHAT_IMAGE__|${CHAT_IMAGE}|g" \
    -e "s|__NEMO_URL__|${NEMO_URL}|g" \
    "$1"
}

apply_rendered() {
  render "$1" | oc apply -f -
}

refuse_foreign() {
  local kind="$1"
  local name="$2"
  local ns="${3:-}"
  local args=(get "$kind" "$name" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/part-of}')
  if [[ -n "$ns" ]]; then
    args=(get "$kind" "$name" -n "$ns" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/part-of}')
  fi
  if ! oc get "$kind" "$name" ${ns:+-n "$ns"} >/dev/null 2>&1; then
    return 0
  fi
  local part
  part="$(oc "${args[@]}" 2>/dev/null || true)"
  if [[ "$part" != "$PART" ]]; then
    echo "ERROR: ${kind}/${name} already exists and is not labeled ${PART}."
    echo "       Refusing to replace an object this lab did not create."
    exit 1
  fi
}

assert_maas() {
  local enf prog
  enf="$(oc get authpolicy maas-gateway-auth -n openshift-ingress \
    -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null || echo missing)"
  prog="$(oc get gateway maas-default-gateway -n openshift-ingress \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo missing)"
  if [[ "$enf" != "True" || "$prog" != "True" ]]; then
    echo "ERROR: MaaS gateway check failed (Enforced=${enf} Programmed=${prog})."
    return 1
  fi
  local target
  target="$(oc get authpolicy maas-gateway-auth -n openshift-ingress \
    -o jsonpath='{.spec.targetRef.name}' 2>/dev/null || echo missing)"
  if [[ "$target" != "maas-default-gateway" ]]; then
    echo "ERROR: maas-gateway-auth target is ${target}."
    return 1
  fi
  echo "   MaaS gateway Programmed, maas-gateway-auth Enforced."
}

wait_nemo_ready() {
  local timeout="${1:-300}"
  local elapsed=0
  while [[ "$elapsed" -lt "$timeout" ]]; do
    local phase
    phase="$(oc get nemoguardrails qwen-safety -n "$NS" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")"
    if [[ -z "$phase" ]]; then
      phase="$(oc get nemoguardrails qwen-safety -n "$NS" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")"
    fi
    if [[ "$phase" == "Ready" || "$phase" == "True" ]]; then
      echo "   NemoGuardrails/qwen-safety is Ready."
      return 0
    fi
    local ready
    ready="$(oc get deploy qwen-safety -n "$NS" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
    ready="${ready:-0}"
    if [[ "$ready" -ge 1 && ( "$phase" == "" || "$phase" == "Deploying" ) ]]; then
      echo "   NemoGuardrails deployment is Ready (phase=${phase:-none})."
      return 0
    fi
    echo "   waiting NemoGuardrails phase=${phase:-unknown} readyReplicas=${ready} (${elapsed}s / ${timeout}s)"
    sleep 10
    elapsed=$((elapsed + 10))
  done
  oc get nemoguardrails qwen-safety -n "$NS" -o yaml | tail -40 || true
  oc get pods -n "$NS" || true
  return 1
}

discover_nemo_url() {
  local ports name port scheme
  if ! oc get svc qwen-safety -n "$NS" >/dev/null 2>&1; then
    echo "$NEMO_URL"
    return
  fi
  ports="$(oc get svc qwen-safety -n "$NS" \
    -o jsonpath='{range .spec.ports[*]}{.name}:{.port}:{.targetPort}{"\n"}{end}' 2>/dev/null || true)"
  scheme="https"
  port=""
  while IFS= read -r line; do
    name="${line%%:*}"
    port="${line#*:}"
    port="${port%%:*}"
    if [[ "$name" == https || "$name" == oauth-proxy || "$name" == kube-rbac-proxy || "$port" == "8443" || "$port" == "443" ]]; then
      echo "https://qwen-safety.${NS}.svc:${port}"
      return
    fi
  done <<< "$ports"
  while IFS= read -r line; do
    name="${line%%:*}"
    port="${line#*:}"
    port="${port%%:*}"
    if [[ "$name" == http || "$port" == "8032" || "$port" == "8080" ]]; then
      echo "http://qwen-safety.${NS}.svc:${port}"
      return
    fi
  done <<< "$ports"
  echo "$NEMO_URL"
}

copy_ingress_ca() {
  local tmp
  tmp="$(mktemp)"
  if oc get configmap default-ingress-cert -n openshift-config-managed >/dev/null 2>&1; then
    oc get configmap default-ingress-cert -n openshift-config-managed \
      -o jsonpath='{.data.ca-bundle\.crt}' > "$tmp"
  fi
  if [[ ! -s "$tmp" ]] && oc get configmap default-ingress-cert -n openshift-config-managed >/dev/null 2>&1; then
    oc extract configmap/default-ingress-cert -n openshift-config-managed --to=- 2>/dev/null | head -c 200000 > "$tmp" || true
  fi
  if [[ ! -s "$tmp" ]]; then
    oc get secret router-ca -n openshift-ingress-operator \
      -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d > "$tmp" || true
  fi
  if [[ ! -s "$tmp" ]]; then
    echo "ERROR: could not copy the OpenShift ingress CA into maas-ingress-ca."
    rm -f "$tmp"
    exit 1
  fi
  oc create configmap maas-ingress-ca -n "$NS" \
    --from-file=ca-bundle.crt="$tmp" \
    --dry-run=client -o yaml | oc apply -f -
  oc label configmap maas-ingress-ca -n "$NS" \
    app.kubernetes.io/part-of="${PART}" --overwrite
  rm -f "$tmp"
  echo "   Ingress CA stored in configmap/maas-ingress-ca."
}

echo "1. Confirming the existing MaaS lab is intact..."
assert_maas
if ! oc get crd nemoguardrails.trustyai.opendatahub.io >/dev/null 2>&1; then
  echo "ERROR: NemoGuardrails CRD is missing."
  echo "       Phase 4 must leave DataScienceCluster trustyai Managed."
  exit 1
fi

echo "2. Refusing to overwrite a namespace this lab did not create..."
refuse_foreign namespace "$NS"
refuse_foreign maassubscription nemo-guardrails-subscription models-as-a-service
refuse_foreign maasauthpolicy nemo-guardrails-access models-as-a-service

echo "3. Namespace, ServiceAccount, RBAC, NetworkPolicy..."
oc apply -f "${MANIFESTS}/namespace.yaml"
oc apply -f "${MANIFESTS}/serviceaccounts.yaml"
oc apply -f "${MANIFESTS}/rbac.yaml"
oc apply -f "${MANIFESTS}/network-policy.yaml"

echo "4. OpenShift group and MaaS subscription..."
CURRENT_USER="$(oc whoami)"
KEY_OWNER="${DEMO_ADMIN_USER:-}"
if [[ -z "${KEY_OWNER}" || "${KEY_OWNER}" == system:* ]]; then
  if [[ "${CURRENT_USER}" != system:* ]]; then
    KEY_OWNER="${CURRENT_USER}"
  else
    KEY_OWNER="admin"
  fi
fi
oc get group nemo-guardrails-users &>/dev/null || oc adm groups new nemo-guardrails-users
oc adm groups add-users nemo-guardrails-users "${KEY_OWNER}" 2>/dev/null || true
if [[ "${CURRENT_USER}" != "${KEY_OWNER}" && "${CURRENT_USER}" != system:* ]]; then
  oc adm groups add-users nemo-guardrails-users "${CURRENT_USER}" 2>/dev/null || true
fi
oc apply -f "${MANIFESTS}/subscription.yaml"
oc apply -f "${MANIFESTS}/auth-policy.yaml"
POL_WAIT=120
POL_ELAPSED=0
while true; do
  PHASE="$(oc get maasauthpolicy nemo-guardrails-access -n models-as-a-service \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo Pending)"
  if [[ "${PHASE}" != "Pending" && -n "${PHASE}" ]]; then
    echo "   MaaSAuthPolicy nemo-guardrails-access is ${PHASE}."
    break
  fi
  if [[ "${POL_ELAPSED}" -ge "${POL_WAIT}" ]]; then
    echo "   WARNING: MaaSAuthPolicy still Pending after ${POL_WAIT}s."
    break
  fi
  echo "   Waiting for MaaSAuthPolicy (${POL_ELAPSED}s / ${POL_WAIT}s)"
  sleep 5
  POL_ELAPSED=$((POL_ELAPSED + 5))
done

echo "5. Minting a dedicated MaaS API key for NeMo..."
MAAS_API_NS="redhat-ai-gateway-infra"
if ! oc get deploy maas-api -n "${MAAS_API_NS}" &>/dev/null; then
  MAAS_API_NS="redhat-ods-applications"
fi

secret_key() {
  oc get secret "$1" -n "$2" -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d || true
}

maas_key_works() {
  local key="$1"
  [[ -n "${key}" ]] || return 1
  local code
  code=$(curl -sk -o /dev/null -w "%{http_code}" -m 15 \
    -H "Authorization: Bearer ${key}" \
    "https://maas.${CLUSTER_DOMAIN}/models-as-a-service/${LLM_NAME}/v1/models" 2>/dev/null || echo "000")
  [[ "${code}" == "200" ]]
}

NEMO_KEY="$(secret_key nemo-maas-apikey "$NS")"
if maas_key_works "${NEMO_KEY}"; then
  echo "   Reusing existing NeMo MaaS API key."
else
  NEMO_RESP="$(oc exec -n "${MAAS_API_NS}" deploy/maas-api -- \
    curl -sk -S -m 30 -X POST "https://127.0.0.1:8443/v1/api-keys" \
      -H "Content-Type: application/json" \
      -H "X-MaaS-Username: ${KEY_OWNER}" \
      -H "X-MaaS-Group: [\"nemo-guardrails-users\"]" \
      -d '{"name":"nemo-guardrails-key","subscription":"nemo-guardrails-subscription","expiresIn":"90d"}')"
  NEMO_KEY="$(python3 -c "import sys,json; print(json.loads(sys.argv[1]).get('key',''))" "${NEMO_RESP}" 2>/dev/null || echo "")"
  if [[ -z "${NEMO_KEY}" ]]; then
    echo "   NeMo key response: ${NEMO_RESP}"
    echo "ERROR: could not mint a MaaS API key for NeMo Guardrails."
    exit 1
  fi
fi
oc create secret generic nemo-maas-apikey -n "$NS" \
  --from-literal=api-key="${NEMO_KEY}" \
  --dry-run=client -o yaml | oc apply -f -
oc label secret nemo-maas-apikey -n "$NS" \
  app.kubernetes.io/part-of="${PART}" --overwrite
echo "   MaaS API key stored in secret/nemo-maas-apikey."

echo "6. Ingress CA for NeMo to call MaaS over HTTPS..."
copy_ingress_ca

echo "7. NemoGuardrails CR..."
apply_rendered "${MANIFESTS}/configmap.yaml"
oc apply -f "${MANIFESTS}/nemoguardrails.yaml"
wait_nemo_ready 420
NEMO_URL="$(discover_nemo_url)"
echo "   NeMo ClusterIP ${NEMO_URL}"

echo "8. Build the UBI9 guarded-chat image..."
oc apply -f "${MANIFESTS}/build.yaml"
oc start-build guarded-chat --from-dir="${REPO_ROOT}/apps/nemo-chat" --follow -n "$NS"

echo "9. Guarded chat Deployment and Route..."
apply_rendered "${MANIFESTS}/workloads.yaml"
oc set env deploy/guarded-chat -n "$NS" "NEMO_URL=${NEMO_URL}" --overwrite
oc rollout status deployment/guarded-chat -n "$NS" --timeout=300s
apply_rendered "${MANIFESTS}/route.yaml"
oc annotate route guarded-chat -n "$NS" \
  haproxy.router.openshift.io/timeout=120s --overwrite

assert_maas
echo ""
echo "NeMo Guardrails lab is installed."
echo "Presenter page: https://guarded-chat.${CLUSTER_DOMAIN}"
echo "Run: bash setup/12-verify-nemo-guardrails.sh"
echo "Undo: bash setup/12-uninstall-nemo-guardrails.sh"
echo "========================================="
