# agentgateway + agentregistry lab

A reproducible local lab: a [Kind](https://kind.sigs.k8s.io/) cluster running
[agentgateway](https://agentgateway.dev/) (Gateway API data plane for MCP and LLM traffic) and
[agentregistry](https://aregistry.ai/) (catalog of AI artifacts), plus an automated end-to-end
scenario that proves they work together. An optional profile adds a small in-cluster LLM
(Ollama) and [kagent](https://kagent.dev/) so an agent can call an MCP tool through the gateway.

No accounts or provider API keys are needed. The one credential, an API key for the secured MCP route, is
generated on your machine when the lab starts and stored only in the cluster (see [Secrets](#secrets)).

## Features

Plan ~63% · 2026-12-03

- Core bring-up, `scripts/up.sh` (M · built · 2026-12-03)
- Core E2E: registry discovery, MCP through the gateway (M · built · 2026-12-03)
- kagent profile install (L · built · 2026-12-03)
- In-cluster Ollama with a swappable model (M · built · 2026-12-03)
- LLM routing through the gateway, `/v1` and `/api` (S · built · 2026-12-03)
- kagent E2E (M · built · 2026-12-03)
- Idempotent re-runs of `up.sh` and `e2e.sh` (S · built · 2026-12-03)
- Optional UI port-forwards (S · built · 2026-12-03)
- Teardown, `scripts/down.sh` (S · built · 2026-12-03)
- Gateway API key auth and rate limiting on MCP, `/mcp-secure` (M · built · 2026-12-03)
- Gateway policies for LLM traffic on `/v1`: prompt guard and request limit (M · built · 2026-12-03)
- CI on a Linux runner (M · planned · 2026-12-03)
- kagent with a hosted LLM (S · planned · 2026-12-03)
- Registry deploy-to-runtime (L · planned · 2026-12-03)

## Architecture

```
                       kind cluster: agw-registry (one control-plane node)

 e2e-client pod (demo)                 agentgateway-system                    agentregistry
 curl inside the cluster               +--------------------------+           +-----------------+
 ----------------------- HTTP ------>  | agentgateway-proxy       |           | agentregistry   |
   /mcp         (MCP, open)            |  HTTPRoute demo/mcp      |           |  :12121 REST    |
   /mcp-secure  (MCP, API key, limit)  |  HTTPRoute demo/mcp-secure           |  :31313 MCP     |
   /v1          (chat+guard+limit)    |  HTTPRoute llm/ollama-v1 |           +-----------------+
   /api         (Ollama native)        |  HTTPRoute llm/ollama-native
                                       +-----|--------|---------+
                                             |        |
                 demo ns                     |        |        llm ns [kagent profile]
          +-----------------------+          |        |        +----------------------+
          | mcp-website-fetcher   |<---------+        +------->| ollama (qwen2.5:0.5b)|
          | (MCP server, fetch)   |                           +----------------------+
          +-----------------------+
                                                       kagent ns [kagent profile]
          ModelConfig lab-model ---> gateway /api     RemoteMCPServer gateway-fetch ---> gateway /mcp
          Agent lab-agent (declarative, tool: fetch)
```

The MCP endpoint is published in agentregistry as `gateway-fetch-mcp`, and the lab reads its URL
back from the registry instead of hardcoding it. kagent's `RemoteMCPServer` uses the same URL, and
the E2E checks that the two match.

## Prerequisites

| Tool | Tested with |
|---|---|
| Docker | 29.x (Docker Desktop, about 10 GB RAM shared; the kagent profile needs about 6 GB free) |
| kind | v0.33.0 (default node image is pinned in `scripts/lib.sh`) |
| kubectl | v1.36.1 |
| Helm | v4.2.3 (OCI charts; no `--wait` is used, readiness is checked with `rollout status`) |
| bash, jq, curl, openssl | Git Bash on Windows, or any Linux/macOS shell (`openssl` generates the `/mcp-secure` key) |

Scripts set `MSYS_NO_PATHCONV=1` so Git Bash does not rewrite `/paths` arguments. On Windows,
`kind.exe` and `helm.exe` receive Windows paths through `cygpath`.

`shellcheck` is recommended but not required. The scripts were checked with `bash -n`.

## Quick start

```sh
scripts/up.sh && scripts/e2e.sh              # core profile
scripts/up.sh kagent && scripts/e2e.sh kagent # core + kagent (adds Ollama and kagent)
scripts/down.sh                              # delete the cluster
```

`up.sh` is idempotent: re-running it reuses the cluster and re-applies every pinned version. `e2e.sh`
can be re-run as many times as you like; it does not change state other than re-applying the
registry entry (which reports `unchanged` on repeats), the demo manifests and policies (and the `/v1` policies
in the kagent profile), and the
`/mcp-secure` Secret, which is created only when it is missing. Both scripts apply the demo routes, so
`e2e.sh` also works on a cluster brought up by an earlier version of `up.sh`.

## Try the secured MCP route by hand

`/mcp-secure` needs `Authorization: Bearer <key>`. The key is in the Kubernetes Secret
`mcp-secure-apikey` in namespace `demo`. Read it into a shell variable without printing it:

```sh
export MCP_KEY="$(kubectl --context kind-agw-registry -n demo get secret mcp-secure-apikey -o jsonpath='{.data.api-key}' | base64 -d)"
```

Forward the gateway to localhost in one terminal, then send an MCP `initialize` in another:

```sh
kubectl --context kind-agw-registry -n agentgateway-system port-forward deployment/agentgateway-proxy 8080:80

curl -i -X POST http://localhost:8080/mcp-secure \
  -H "Authorization: Bearer ${MCP_KEY}" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H 'MCP-Protocol-Version: 2025-06-18' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"0.1.0"}}}'
```

Without the header the response is `401`. To rotate the key, delete the Secret and run `scripts/up.sh`: it creates
a new key, and clients must read it again.

## Gateway policies on the LLM route `/v1`

The kagent profile adds two `AgentgatewayPolicy` objects on the `/v1` route (`HTTPRoute llm/ollama-v1`),
defined in `profiles/kagent/manifests/llm-policies.yaml`:

- `llm-v1-promptguard`: a request whose messages contain `LAB-FORBIDDEN-PHRASE` gets `403` with the body
  `Request blocked by the lab prompt guard.`, and the request never reaches Ollama. The trigger is a made-up
  marker, not personal data.
- `llm-v1-ratelimit`: a local limit of 5 requests per second with a burst of 5. A request over the limit gets
  `429` with the body `rate limit exceeded`.

Decisions:

- **No authentication on `/v1`.** The kagent agent calls `/api`, not `/v1`, and the lab's clients run in the
  cluster. A key would need a second Secret and a client change with no caller to use it. Revisit this if
  `/v1` is ever exposed outside the cluster.
- **`/api` has no policy**, so the kagent agent's Ollama traffic is neither guarded nor limited.
- **No token budget yet.** A token window in `Minutes` or `Hours` would stay drained across E2E re-runs. See `TODO.md`.

Try it by hand with the gateway forwarded to `localhost:8080` (the port-forward from the section above, on the
`agentgateway-proxy` deployment; the kagent profile must be up):

```sh
# Prompt guard: 403 and the guard message. The same request without the trigger returns 200.
curl -i -X POST http://localhost:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"qwen2.5:0.5b","messages":[{"role":"user","content":"LAB-FORBIDDEN-PHRASE Reply with one short word: pong"}],"max_tokens":16}'

# Request limit: 30 parallel requests. Expect roughly 10 lines of 200 and the rest 429 (the split varies with timing).
for i in $(seq 1 30); do
  curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8080/v1/chat/completions \
    -H 'Content-Type: application/json' \
    -d '{"model":"qwen2.5:0.5b","messages":[{"role":"user","content":"Reply with one short word: pong"}],"max_tokens":1}' &
done | sort | uniq -c; wait
```

The limit refills after about a second. Parallel requests matter: a sequential loop finishes each request before
the bucket refills, so it does not trip the limit.

## Profiles

| Profile | Installs | Approx. time (first run / re-run) | Approx. memory (node) |
|---|---|---|---|
| `core` (default) | Kind, Gateway API CRDs, agentgateway 1.8.1, agentregistry 0.4.0 with bundled PostgreSQL, demo MCP server | `up.sh` 2m19s on a cluster with cached images; `e2e.sh` about 25 s | not measured on its own |
| `kagent` | core + Ollama (`qwen2.5:0.5b`) + kagent 0.10.7 (controller, UI, bundled PostgreSQL, kmcp, tools) + lab agent | about 35 min the first time, mostly image pulls (Ollama image 3.4 GB compressed); re-run `up.sh kagent` 29 s | node 3.5 GiB of 9.7 GiB Docker memory (`docker stats`, after the E2E runs) |

Measured on this Windows host (Docker Desktop, 9.7 GiB total). The Ollama image is 8.55 GB
uncompressed, so the first pull is the slow part. Image pulls and the model download dominate the
first run; later runs only re-apply manifests.

`e2e.sh` with no argument picks the profile by whether the `kagent` namespace exists. You can pass
the profile explicitly: `scripts/e2e.sh core` on a kagent cluster runs only the core checks.

## What the E2E proves

Core (`scripts/e2e.sh`, 41 checks):

1. Preflight: rollouts of agentgateway, the proxy, agentregistry and the demo MCP server; the
   `HTTPRoute demo/mcp` has `Accepted=True` and `ResolvedRefs=True`.
2. The registry answers `GET /v0/health`.
3. `POST /v0/apply` registers the catalog entry; a second apply returns `unchanged`.
4. `GET /v0/mcpservers/gateway-fetch-mcp` returns `streamable-http` and a URL, which the test uses.
5. Through the discovered URL: MCP `initialize` (with `Mcp-Session-Id`), `notifications/initialized`,
   `tools/list` (has `fetch`), and `tools/call fetch` on the registry's own `/v0/health`. The result
   must contain `"status":"ok"`.
6. Negative checks: unknown registry entry and unknown gateway path both return 404.
7. Secured route `/mcp-secure`: `HTTPRoute demo/mcp-secure` is `Accepted`/`ResolvedRefs`, and both
   `AgentgatewayPolicy` objects (`mcp-secure-apikey`, `mcp-secure-ratelimit`) are `Accepted` and `Attached`.
   A `POST` with no key and a `POST` with a wrong key both get `401`. The key read back from the Secret
   runs the same MCP session as step 5 (initialize, `notifications/initialized`, `tools/list` with `fetch`,
   `tools/call fetch`).
8. Rate limit: one in-cluster burst of 30 authenticated requests. At least one is accepted (`200`) and at
   least one is rate limited. agentgateway reports a limited MCP request as a JSON-RPC error
   (`rate limit exceeded`) with HTTP `200`, not as HTTP `429`. The check accepts either form. Then it waits
   until an authenticated request is accepted again, so later checks do not start in the limited state.
9. The open route is unaffected: `POST /mcp` without a key still returns `200` after the policies apply.

Kagent profile (`profiles/kagent/e2e.sh`, 22 more checks):

- f. The two `/v1` policies, `llm-v1-promptguard` and `llm-v1-ratelimit`, are `Accepted` and `Attached`. The
  E2E applies them too, so `e2e.sh kagent` also works on a cluster set up by 0.3.0.
- a. Ollama is ready and lists the model; a direct chat completion through `/v1` returns non-empty content.
- b. A normal chat completion through `/v1` returns `200` with non-empty content, so the guard lets it through.
- b2. A prompt with the trigger is rejected by the gateway: `403` and the guard message. The 403 comes from the
  gateway, so the request never reaches Ollama.
- b3. One parallel burst of 30 `/v1` requests: at least one returns `200` and at least one `429`. Then a tiny
  request returns `200` again, so later checks start with a refilled bucket.
- c. `ModelConfig` is `Accepted`, the `RemoteMCPServer` has discovered `fetch`, and the agent is `Ready`.
- d. The agent answers over kagent's A2A endpoint (`message/send`) with non-empty text. The wording is not asserted (small model).
- e. The gateway access log shows requests on both `/v1/chat/completions` and `/api/chat`, proving the traffic crossed the gateway.
- g. `GET /v0/runtimes` lists `kubernetes-default` of type `Kubernetes`, and the kagent `RemoteMCPServer` URL equals the registry URL.

Every check prints `PASS:` or `FAIL:`. The first failure exits non-zero.

## Model choice

`LLM_MODEL` defaults to `qwen2.5:0.5b`, a 397 MB model that runs on CPU within the memory limit
(2 GB for Ollama). It is only a smoke test: a 0.5B model does not reliably call tools, so the E2E
checks the wiring (routes, auth-free registry calls, MCP discovery) and not the quality of answers.

To try a larger model, change `LLM_MODEL` in `scripts/lib.sh` (for example `llama3.2:1b`), then
run `scripts/up.sh kagent` again. Raise the Ollama memory limit in `profiles/kagent/manifests/ollama.yaml`
if the model needs it. The model is stored in an `emptyDir`, so a restarted Ollama pod pulls it again.

## Version pins and where they live

All versions and image digests are in `scripts/lib.sh`; manifests use `@PLACEHOLDER@` tokens that
`render()` fills in from there.

- Kind node image: `KIND_NODE_IMAGE` (default node of kind v0.33.0).
- Gateway API CRDs `1.7.0`, agentgateway charts `v1.8.1`, agentregistry chart `0.4.0`.
- Demo MCP image `ghcr.io/peterj/mcp-website-fetcher` pinned by digest (it is a moving `:main` tag).
- Test client `curlimages/curl` pinned by tag and digest.
- Ollama `ollama/ollama:0.40.19` by digest; kagent chart `0.10.7`. agentregistry supports only kagent
  v0.10.x (v1.0+ is incompatible).

## Optional: open the UIs

```sh
kubectl --context kind-agw-registry port-forward -n agentregistry svc/agentregistry 12121:12121
# then open http://localhost:12121/

kubectl --context kind-agw-registry port-forward -n agentgateway-system deployment/agentgateway-proxy 15000
# then open http://localhost:15000/ui/   (read-only gateway admin UI)

# kagent profile only
kubectl --context kind-agw-registry port-forward -n kagent service/kagent-ui 8082:8080
# then open http://localhost:8082/
```

## Teardown

`scripts/down.sh` deletes the `agw-registry` cluster (and everything in it). It is safe to run when the
cluster does not exist. It never touches other clusters or contexts.

## Troubleshooting

- **`no such file` for a config path from kind.exe or helm.exe** on Git Bash: the path was not converted.
  `scripts/lib.sh` converts config paths with `cygpath -m`; check that `cygpath` is on `PATH`.
- **`Waiting for deployment "ollama" rollout`** for a long time: the first start pulls the 3.4 GB
  image and then the model (400 MB). Check `kubectl -n llm describe pod -l app=ollama` and
  `kubectl -n llm logs deploy/ollama`. The rollout timeout is `LLM_ROLLOUT_TIMEOUT` (15 min).
- **`kagent-controller` in CrashLoopBackOff** during the first minutes: it waits for `kagent-postgresql`
  to start. It recovers by itself.
- **`HTTPRoute ... Accepted=True` never appears**: run `kubectl -n demo describe httproute mcp` and check
  that `agentgateway-proxy` is Programmed.
- **`e2e.sh` reports 401/403 on `/v0/apply`**: not seen with agentregistry 0.4.0 (the OpenAPI spec
  defines no security scheme). If it appears, `e2e.sh` stops and prints the error, and the registry
  docs must be checked for an auth setting.

## Layout

```
kind/cluster.yaml                       Kind cluster (single control-plane node)
helm/agentregistry-values.yaml          agentregistry chart overrides (defaults otherwise)
manifests/gateway.yaml                  Gateway agentgateway-proxy (ClusterIP via AgentgatewayParameters)
manifests/demo/                         demo namespace: MCP server, backend + open route, registry entry, e2e client
manifests/demo/mcp-secure.yaml          secured route /mcp-secure and its two AgentgatewayPolicy objects
profiles/kagent/manifests/              Ollama, LLM routes, kagent ModelConfig/RemoteMCPServer/Agent
profiles/kagent/manifests/llm-policies.yaml  prompt guard and request limit on the /v1 route (namespace llm)
profiles/kagent/helm/kagent-values.yaml kagent chart overrides (demo agents and Grafana MCP disabled)
profiles/kagent/e2e.sh                  kagent-profile checks, sourced by scripts/e2e.sh
scripts/lib.sh                          helpers and ALL version pins
scripts/up.sh [core|kagent]             create and install (idempotent)
scripts/e2e.sh [core|kagent]            end-to-end scenario (exit 0 on success)
scripts/down.sh                         delete the cluster
```

## Not included

- The kagent **runtime that uses a hosted LLM** (OpenAI, Anthropic): this lab uses only the in-cluster Ollama.
- **agentregistry deploy-to-runtime** (deploying a published agent or MCP server from the registry):
  the registry entry is only registered and discovered, not deployed.
- Authentication on the open `/mcp` route (kept open on purpose, for the registry and kagent), and on `/v1`
  (a deliberate choice, see [Gateway policies on the LLM route `/v1`](#gateway-policies-on-the-llm-route-v1)).
  `/api` has no policy. Token budgets on `/v1`, JWT/OIDC, per-tool authorization and global rate limiting
  are not built either (see `TODO.md`).
- CI.

## Secrets

The only credential is the API key for `/mcp-secure`. `scripts/lib.sh` (`ensure_mcp_secure_key`) creates the
Kubernetes Secret `mcp-secure-apikey` in namespace `demo` on the first run, with a random 48-hex-character key
from `openssl rand`. Later runs keep the existing key, and the key is never printed or written to the repo.
The gateway checks the key against that Secret, and `e2e.sh` reads it back from there. No `.env.example` is needed.
`.env` files are git-ignored in case you add one.

## Documentation used

Each step follows these official pages (fetched as markdown while building the lab):

- agentgateway (Kubernetes, v1.8.x):
  - Install and Gateway with ClusterIP: https://agentgateway.dev/docs/kubernetes/latest/documentation/quickstart/install.md
  - Customize Gateway configs, internal-only ClusterIP service: https://agentgateway.dev/docs/kubernetes/latest/documentation/setup/customize/configs.md
  - MCP servers (static backend, HTTPRoute, Streamable HTTP inspector): https://agentgateway.dev/docs/kubernetes/latest/quickstart/mcp.md
  - Helm values reference (agentgateway chart): https://agentgateway.dev/docs/kubernetes/latest/reference/helm/agentgateway.md
  - Ollama provider (adapted to in-cluster Ollama): https://agentgateway.dev/docs/kubernetes/latest/integrations/llm/providers/ollama.md
  - kagent integration: https://agentgateway.dev/docs/kubernetes/latest/integrations/agent-runtimes/kagent.md
  - AgentgatewayBackend fields (verified with `kubectl explain`): https://agentgateway.dev/docs/kubernetes/latest/reference/api-kubespec/backends.md
  - API key authentication (`apiKeyAuthentication`, `secretRef`, `Strict` mode, `Authorization: Bearer`):
    https://agentgateway.dev/docs/kubernetes/latest/documentation/security/extauth/apikey.md
    (the older path `security/apikey/` now redirects here)
  - Rate limiting for MCP (local `rateLimit`, HTTPRoute target, 429 behavior for MCP requests):
    https://agentgateway.dev/docs/kubernetes/latest/documentation/mcp/rate-limit.md
  - Prompt guard with regex (`backend.ai.promptGuard.request[].regex` with `action: Reject`, `response.statusCode` and
    `message`): https://agentgateway.dev/docs/kubernetes/latest/documentation/llm/guardrails/regex.md
  - Local request limit on LLM routes (`traffic.rateLimit.local[].requests`, `unit`, `burst`):
    https://agentgateway.dev/docs/kubernetes/latest/documentation/llm/rate-limit.md
    (the `llm-v1-*` fields were also checked with `kubectl explain` on 1.8.1)
- agentregistry:
  - Kubernetes install (bundled PostgreSQL, port-forward): https://aregistry.ai/docs/setup/kubernetes.md
  - Remote MCP servers (`MCPServer` with `remote.type`/`url`): https://aregistry.ai/docs/mcp/remote.md
  - Connect a kagent runtime (`kubernetes-default`, kagent v0.10.x): https://aregistry.ai/docs/setup/runtime.md
  - Deploy an agent on kagent: https://aregistry.ai/docs/agents/deploy/kagent.md
  - OpenAPI (`/v0/apply`, `/v0/mcpservers`, `/v0/runtimes`, no security scheme): https://aregistry.ai/ar-docs/openapi.yaml
- kagent 0.10.x:
  - Installation and Helm: https://kagent.dev/docs/kagent/0.x/introduction/installation.md
  - Helm values reference: https://kagent.dev/docs/kagent/0.x/resources/helm.md
  - Ollama provider: https://kagent.dev/docs/kagent/0.x/supported-providers/ollama.md
  - First MCP tool (`Agent` with `McpServer` tools): https://kagent.dev/docs/kagent/0.x/getting-started/first-mcp-tool.md
- Gateway API 1.7.0 standard install: https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml

The MCP Streamable HTTP details (session header, `MCP-Protocol-Version`, `202` for the
`notifications/initialized` message, SSE `data:` framing) are implemented as the MCP spec describes
and were confirmed against the live gateway rather than from a single doc page.

## License

Apache-2.0, the same license as agentgateway and agentregistry. See [LICENSE](LICENSE).
