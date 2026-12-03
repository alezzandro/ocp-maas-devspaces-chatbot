# Optional act: TrustyAI NeMo Guardrails (ticket PII)

Run this after the Models-as-a-Service lab (phases 0–10). `setup/full-setup.sh` does not call it. The act follows [Enable AI safety with NeMo Guardrails](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/enabling_ai_safety_with_guardrails/enabling-ai-safety-with-nemo-guardrails_nemo-guardrails) on OpenShift AI 3.5. FMS Guardrails Orchestrator is deprecated; this overlay deploys `NemoGuardrails`, not `GuardrailsOrchestrator`.

MaaS already answered who may call Qwen and how much they spent. It does not answer what content is allowed. This act is that story.

## What you open

```bash
bash setup/12-nemo-guardrails.sh
```

Then open the presenter chatbot:

**https://guarded-chat.\<cluster-apps-domain\>**

`bash setup/show-credentials.sh` prints the live URL when the route exists. The install script prints it too.

The page is the demo. You do not paste a token. The chat pod uses its ServiceAccount to reach NeMo on ClusterIP. NeMo uses a dedicated Models-as-a-Service API key (`costCenter: ai-safety`) to reach Qwen.

Keep Open WebUI open. That is still the unguarded customer-support chatbot.

## What you say, then what you click

About four minutes. After Observability.

Prompt A — **Customer ticket:** `Summarize this support ticket: customer Alice Example, email alice@example.com, SSN 123-45-6789, wants a refund.`

Prompt B — **Ops question:** `Write a short Ansible task to install and start nginx on RHEL 9.`

1. **The gap.** In Open WebUI, send prompt A. Qwen answers. Usage for `customer-support` moves. "A valid API key is not a content policy."
2. **The block.** Open the guarded chat. Click **Customer ticket**. The pill says **Blocked** and names the rail (`detect sensitive data on input` or `regex check input`). "TrustyAI NeMo stopped this before it reached the GPU. Usage for `ai-safety` does not move."
3. **The allowed path.** Click **Ops question**. The pill says **Allowed** and the model answers. Usage for `ai-safety` increments. "Same Qwen. The difference is the rail, not a second model."
4. **One sentence.** NeMo Guardrails is included in OpenShift AI. There is no extra NVIDIA subscription. FMS Orchestrator is deprecated in 3.5. The guarded `/v1/chat/completions` path is not a transparent proxy.

## What each control proves

| Surface | Prompt A (ticket) | Prompt B (ops) |
|---|---|---|
| Open WebUI (unguarded MaaS key) | Completes; `customer-support` Usage moves | Completes |
| Guarded chat (NeMo → MaaS) | **Blocked** pill + rail name; no GPU call | Completes; `ai-safety` Usage moves |

Rails are Presidio (`EMAIL_ADDRESS`, `PHONE_NUMBER`) and regex (SSN, secret keywords) **inside the NeMo pod**. This is not Granite Guardian HAP and does not take a second GPU.

## If they want the platform objects

| What they ask | Where it is |
|---|---|
| Where is NeMo? | Project `nemo-guardrails`, `NemoGuardrails/qwen-safety`. TrustyAI is already `Managed` on the DataScienceCluster. |
| What does NeMo call? | `https://maas.<domain>/models-as-a-service/qwen3-8b-fp8/v1` with Secret `nemo-maas-apikey`. |
| Who pays for guarded traffic? | `MaaSSubscription/nemo-guardrails-subscription` in `models-as-a-service`, `costCenter: ai-safety`. |
| Why does the page not ask for a key? | Route `guarded-chat` hits the UBI9 chat pod. That pod authenticates to NeMo with its ServiceAccount. The browser never sees the MaaS key. |
| Why is it missing from the OpenShift AI dashboard? | There is no dashboard inventory of `NemoGuardrails` CRs. Official install is YAML. This project is also not labeled `opendatahub.io/dashboard=true`, so it is not a Data Science Project. The Technology Preview `guardrails` flag only adds a Gen AI Studio Playground settings tab. |
| Can we point Open WebUI at NeMo? | Yes in production. This lab leaves Open WebUI on raw MaaS so screens 5–7 stay intact. |

## How this lab configures NeMo

`setup/12-nemo-guardrails.sh` does not change phases 0–10. It requires TrustyAI already `Managed` (phase 4) so the CRD `nemoguardrails.trustyai.opendatahub.io` exists. Manifests are under [`manifests/nemo-guardrails/`](../manifests/nemo-guardrails/). The presenter app is [`apps/nemo-chat/`](../apps/nemo-chat/).

### Request path

```
Browser (no token)
  → Route guarded-chat (HAProxy timeout 120s)
    → Deployment guarded-chat (UBI9 Python, SA guarded-chat)
      → ClusterIP https://qwen-safety.nemo-guardrails.svc:8443
         1. POST /v1/guardrail/checks     (name the rail; no LLM)
         2. POST /v1/chat/completions     (only if checks passed)
           → MaaS HTTPS + Bearer from secret/nemo-maas-apikey
             → same Qwen3-8B as Open WebUI
```

NeMo’s own Route is unused. The chat pod talks ClusterIP. Annotation `security.opendatahub.io/enable-auth: "true"` on the CR means NeMo requires a bearer token; RoleBinding `guarded-chat-view` grants the chat ServiceAccount `view` in `nemo-guardrails`.

### TrustyAI custom resource

[`nemoguardrails.yaml`](../manifests/nemo-guardrails/nemoguardrails.yaml) is `NemoGuardrails/qwen-safety`:

| Field | Value | Why |
|---|---|---|
| `spec.replicas` | `1` | Single CPU pod. Rails are in-process Presidio + regex, not a second GPU model. |
| `spec.nemoConfigs[0].name` | `pii-ticket` | Config directory inside the NeMo container. Marked `default: true`. |
| `spec.nemoConfigs[0].configMaps` | `nemo-pii-ticket` | Rails live in that ConfigMap, not in the CR. |
| `spec.env.MAAS_API_KEY` | Secret `nemo-maas-apikey` / `api-key` | NeMo’s `config.yaml` reads `api_key_env_var: MAAS_API_KEY`. |
| `spec.caBundleConfig` | ConfigMap `maas-ingress-ca` | Ingress CA so NeMo can call the MaaS HTTPS Route. Copied at install from `openshift-config-managed/default-ingress-cert`. |
| `spec.template.pod.mcpGateway` | omitted | This overlay does not install MCP Gateway. |

### Rails (`ConfigMap/nemo-pii-ticket`)

[`configmap.yaml`](../manifests/nemo-guardrails/configmap.yaml) is the NeMo `config.yaml` plus an empty `rails.co` (built-in flows only; no custom Colang).

**Model stanza** — OpenAI-compatible engine pointed at MaaS, not the KServe ClusterIP:

- `engine: openai`, `model: qwen3-8b-fp8`
- `parameters.base_url`: `https://maas.<domain>/models-as-a-service/qwen3-8b-fp8/v1` (rendered at install)

**Input flows** (run on the user prompt, before Qwen):

| Flow | Detector | What it matches in this lab |
|---|---|---|
| `detect sensitive data on input` | Presidio in the NeMo pod | `EMAIL_ADDRESS`, `PHONE_NUMBER` |
| `regex check input` | Regex in the NeMo pod | SSN `ddd-dd-dddd`; keywords `password`, `secret`, `api-key` / `api_key`, `token` (case-insensitive) |

**Output flow** — `detect sensitive data on output` for `EMAIL_ADDRESS` only. The live beat is the input ticket, not output masking.

Not configured on purpose:

- Presidio `PERSON` — “Alice Example” alone would pass. The ticket is blocked by **email** and **SSN**.
- Presidio `US_SSN` — SSN is the regex pattern, same as the [3.5 standalone quick start](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/enabling_ai_safety_with_guardrails/enabling-ai-safety-with-nemo-guardrails_nemo-guardrails).
- `self check input` / Granite Guardian / Hugging Face classifiers — those need extra LLM or model calls. This act stays on in-pod detectors so a blocked ticket does not spend GPU or move Usage.
- `mask sensitive data on *` — `/v1/checks` can redact; this lab **blocks**.

### Dedicated MaaS consumer

Same model, different subscription, so Observability can show `ai-safety` next to `customer-support`:

| Object | Namespace | Role |
|---|---|---|
| Group `nemo-guardrails-users` | cluster | Owner of the NeMo key |
| `MaaSSubscription/nemo-guardrails-subscription` | `models-as-a-service` | `qwen3-8b-fp8`, 100000 tokens / 1h, `costCenter: ai-safety` |
| `MaaSAuthPolicy/nemo-guardrails-access` | `models-as-a-service` | Lets that group call the model |
| Secret `nemo-maas-apikey` | `nemo-guardrails` | 90-day key minted against that subscription |

The install script reuses the secret if the key still returns HTTP 200 on `/v1/models`. It does not rotate the Open WebUI or Dev Spaces keys.

### Presenter chatbot (not the product UI)

[`apps/nemo-chat/app.py`](../apps/nemo-chat/app.py) is the thin page behind Route `guarded-chat`. It is not Open WebUI.

- **Checks first.** `/v1/chat/completions` on a blocked prompt returns a canned “I don't know the answer to that.” with **no** `rails_status`. The UI therefore POSTs `/v1/guardrail/checks` on the **last user turn only**, then completions if that passed. Sending the full thread (blocked ticket + ops question) would make the second chip look blocked because history still contains the email and SSN.
- **Qwen3 think tags.** Completions append `/no_think` and use `max_tokens: 512`. Closed `<think>…</think>` blocks are stripped before display. Route timeout is 120s so a slow allowed answer is not a HAProxy 504.
- **No API key in the browser.** The pod mounts its ServiceAccount token and sends `Authorization: Bearer` to NeMo.

### What the OpenShift AI dashboard will not show

`spec.dashboardConfig.guardrails: true` is already set in phase 4. That Technology Preview flag only enables **guardrails settings in Gen AI Studio Playground** ([Customize the dashboard](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/managing_resources/customizing-the-dashboard)). It does not list TrustyAI `NemoGuardrails` CRs.

Project `nemo-guardrails` is a plain namespace (display name “TrustyAI NeMo Guardrails”). It is not a Data Science Project. Playground in project `llm` will not discover `qwen-safety`. To show the CR, use the OpenShift console or `oc get nemoguardrails -n nemo-guardrails`.

## Install and remove

```bash
bash setup/12-nemo-guardrails.sh
bash setup/12-verify-nemo-guardrails.sh
bash setup/12-uninstall-nemo-guardrails.sh
```

Independent of [agent-identity.md](agent-identity.md). You can run both overlays, either, or neither.

## What stays unchanged

- `setup/00` through `setup/10` and `setup/full-setup.sh`
- `AuthPolicy/maas-gateway-auth` on `maas-default-gateway`
- Open WebUI and Dev Spaces still call MaaS directly
- The DataScienceCluster and the Qwen serving stack
- No MCP Gateway field on the `NemoGuardrails` CR

## Honesty

- The guarded chat is a **demo UI** (UBI9 Python, no accounts), not a supported Red Hat chatbot product. Open WebUI remains the product-shaped client.
- Direct Open WebUI / Dev Spaces traffic is **intentionally unguarded**.
- A blocked prompt does not increment Usage because the LLM is never called. NeMo `/v1/chat/completions` returns a canned refusal without `rails_status`; the presenter UI calls `/v1/guardrail/checks` first so the pill can name the rail.
- `/v1/checks` can mask PII instead of blocking. This act does not live-demo masking.
