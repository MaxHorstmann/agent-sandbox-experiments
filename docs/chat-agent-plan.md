# Per-session chat agents on Agent Sandbox (kind)

> **Status:** proposed plan, not implemented yet.

## Context

We have a working kind cluster with agent-sandbox v1.0.14, the sandbox router, and a warm pool (`setup-kind.sh`). Next step: orchestrate real agents. Research of the Agent SDK docs (hosting, secure-deployment) and two reference implementations (claude-cookbooks `claude_agent_sdk/hosting/kubernetes`, GKE `anthropic-agent-sandbox` sample) shows the recommended pattern is: **the Agent SDK runs inside the sandbox; credentials stay outside behind an egress proxy (`ANTHROPIC_BASE_URL`); egress is locked down.** User chose: Agent SDK in pod, Python, demo = **per-session chat** (long-lived sandbox per conversation; files and conversation survive pod restarts).

Design = cookbook's gateway/pod-per-session architecture, with its hand-rolled standby pool replaced by agent-sandbox's `SandboxTemplate` + `SandboxWarmPool` + `SandboxClaim`, and its gateway replaced by the sandbox router.

## Architecture

```
chat.py (Mac) ──port-forward──► sandbox-router ──X-Sandbox-ID/Port──► Sandbox pod (agent server :8000)
   │ creates/deletes SandboxClaim (k8s API)                                │ claude-agent-sdk + claude binary
                                                                           │ /workspace = PVC (files + CLAUDE_CONFIG_DIR)
                                                                           ▼ ANTHROPIC_BASE_URL (placeholder key)
                                                                  egress-proxy (nginx) ── injects real key ──► api.anthropic.com
```

Verified on the live cluster (`kubectl explain`): `SandboxTemplate.spec` has `networkPolicy{ingress,egress}`, `networkPolicyManagement`, `service`, `volumeClaimTemplates(+Policy)`, `envVarsInjectionPolicy`; `SandboxClaim.spec` has `env`, `lifecycle{shutdownPolicy,shutdownTime,ttlSecondsAfterFinished}`, `warmPoolRef`; `Sandbox.spec.operatingMode` is `Running|Suspended`; `Sandbox.status.serviceFQDN` exists. The controller already generates a NetworkPolicy per template (default: ingress only from `sandbox-router` in `agent-sandbox-system`; egress public IPs only, which blocks cluster DNS). Router README (v1.0.14): plain HTTP to any port via `X-Sandbox-ID`, `X-Sandbox-Namespace`, `X-Sandbox-Port` headers.

## Files (all new, under `chat-agent/` unless noted)

1. **`chat-agent/server.py`**: FastAPI app run by uvicorn in the pod.
   - `GET /health` for the readiness probe.
   - `POST /message {"prompt"}` streams the turn back as SSE events (assistant text, tool-use summaries, final result with cost/turns).
   - One long-lived `ClaudeSDKClient` per pod (a sandbox is one session). Options: `cwd=/workspace`, `model="claude-opus-5-5"`, `permission_mode="bypassPermissions"` (the sandbox is the boundary, per the docs), `setting_sources=[]`, WebFetch disallowed (egress is blocked anyway).
   - Saves the session id to `/workspace/.agent/session_id` and passes `resume=` on startup, so the conversation continues after the pod restarts.
   - Exact SDK names (`ClaudeSDKClient`, `ClaudeAgentOptions`, `receive_response`, `resume`) get checked against code.claude.com/docs/en/agent-sdk/python before writing.
2. **`chat-agent/Dockerfile`**:
   - `python:3.12-slim` with `claude-agent-sdk`, `fastapi` and `uvicorn` (the SDK bundles the Claude Code binary), plus `git` and `ripgrep`.
   - Runs as non-root uid 1000 (bypass mode refuses to run as root).
   - Env: `CLAUDE_CONFIG_DIR=/workspace/.claude`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, `DISABLE_AUTOUPDATER=1`.
3. **`chat-agent/k8s/egress-proxy.yaml`**:
   - An nginx Deployment and Service in namespace `agent-chat`.
   - The config uses an `/etc/nginx/templates` envsubst template: `proxy_pass https://api.anthropic.com`, `proxy_set_header x-api-key ${ANTHROPIC_API_KEY}`, `proxy_ssl_server_name on`, and `proxy_buffering off` for streaming.
   - The key comes from Secret `anthropic-api-key`. Only the proxy mounts it.
4. **`chat-agent/k8s/sandbox-template.yaml`**: SandboxTemplate `chat-agent` plus SandboxWarmPool `chat-agent-pool` (replicas: 1).
   - Image `agent-chat:dev` with `imagePullPolicy: IfNotPresent`. Resources: requests 250m/1Gi, limits 1 CPU/2Gi.
   - Readiness probe on `/health:8000`. Security context: `runAsNonRoot`, drop ALL capabilities, no privilege escalation, `automountServiceAccountToken: false`.
   - Env: `ANTHROPIC_BASE_URL=http://egress-proxy.agent-chat.svc:8080` and `ANTHROPIC_API_KEY=placeholder`.
   - `volumeClaimTemplates`: a 1Gi `workspace` volume at `/workspace`. `service: true`, so the router's DNS fallback works.
   - `networkPolicy`: ingress from the router only. Egress only to egress-proxy pods on 8080 and kube-dns on 53 (UDP and TCP).
5. **`chat.py`** (repo root): a uv script with inline dependencies (`kubernetes`, `httpx`).
   - `new`: creates a SandboxClaim, waits for Ready, and prints the session id (the claim name).
   - `list`: shows claims, the sandbox each is bound to, and its age.
   - `chat <id>`: a REPL. It starts `kubectl port-forward svc/sandbox-router-svc` in the background, resolves `claim.status.sandbox.name`, POSTs with the `X-Sandbox-*` headers, and prints the streamed events.
   - `suspend <id>` / `resume <id>`: patch `Sandbox.spec.operatingMode`.
   - `end <id>`: deletes the claim, which deletes the sandbox and its PVC.
6. **`setup-chat.sh`** (repo root):
   - Requires the cluster from `setup-kind.sh` and `ANTHROPIC_API_KEY` set on the Mac.
   - `docker build` followed by `kind load docker-image agent-chat:dev --name agent-sandbox-test`.
   - Creates namespace `agent-chat` and the Secret, applies the manifests, then waits for the egress proxy and for `sandboxwarmpool/chat-agent-pool` readyReplicas=1.
   - `down` removes the namespace.
7. **`README.md`**: a section on the chat demo covering the architecture, the commands, and where credentials live.

## Risks to check early (in this order)

- **Does Claude Code accept a placeholder `ANTHROPIC_API_KEY` with `ANTHROPIC_BASE_URL`?** The proxy overwrites the `x-api-key` header. The fallback is `ANTHROPIC_AUTH_TOKEN` with the proxy setting `x-api-key`.
- **Does the router stream SSE without buffering?** The fallback is to return a single JSON response per turn.
- **Does kindnet enforce NetworkPolicy?** Test it with `curl https://example.com` from the pod.
- **What does `operatingMode: Suspended` actually do?** I expect the pod to go and the PVC to stay. If it doesn't work that way, drop `suspend` and `resume`.

## Verification

1. `./setup-chat.sh`: the proxy is ready, the warm pool shows 1/1, and `kubectl get networkpolicy -n agent-chat` shows the template's policy.
2. `uv run chat.py new`, then `chat <id>`: ask it to "create fib.py that prints the first 10 Fibonacci numbers and run it". The streamed reply should include the tool use and the output.
3. **Persistence:** delete the sandbox pod, wait for it to come back, then `chat <id>`, and ask "what files did you create earlier, and what did fib.py print?" The answer should show both the files and the conversation survived.
4. **Credential isolation:** `kubectl exec <pod> -- env | grep ANTHROPIC` shows only the placeholder and the proxy URL.
5. **Egress:** `kubectl exec <pod> -- curl -m5 https://example.com` fails, and so does `curl https://api.anthropic.com` directly. Requests through the proxy work.
6. **Suspend and resume:** the pod goes away and the PVC stays. After resuming, the chat continues.
7. **Cleanup:** `chat.py end <id>` removes the claim, the sandbox and the PVC, and the warm pool refills to 1.
8. Each test turn costs real API tokens on `claude-opus-5-5`. The result event reports the cost of each turn.
