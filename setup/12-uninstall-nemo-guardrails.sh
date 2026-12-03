#!/bin/bash
# Remove only the NeMo Guardrails lab. Does not run setup/uninstall-demo.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/ensure-authenticated.sh"

echo "========================================="
echo "Uninstall NeMo Guardrails lab"
echo "========================================="

oc delete nemoguardrails qwen-safety -n nemo-guardrails --ignore-not-found
oc delete maasauthpolicy nemo-guardrails-access -n models-as-a-service --ignore-not-found
oc delete maassubscription nemo-guardrails-subscription -n models-as-a-service --ignore-not-found
oc delete group nemo-guardrails-users --ignore-not-found
oc delete namespace nemo-guardrails --ignore-not-found --wait=false

echo "Waiting for namespace nemo-guardrails to finish deleting..."
for _ in $(seq 1 60); do
  if ! oc get namespace nemo-guardrails >/dev/null 2>&1; then
    break
  fi
  sleep 5
done

ENF="$(oc get authpolicy maas-gateway-auth -n openshift-ingress \
  -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null || echo missing)"
PROG="$(oc get gateway maas-default-gateway -n openshift-ingress \
  -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo missing)"
echo "maas-gateway-auth Enforced=${ENF}"
echo "maas-default-gateway Programmed=${PROG}"
if [[ "$ENF" != "True" || "$PROG" != "True" ]]; then
  echo "WARNING: MaaS gateway is not healthy after uninstall. Do not patch it from this script."
  exit 1
fi
echo "========================================="
