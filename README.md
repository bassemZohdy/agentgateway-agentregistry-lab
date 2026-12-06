# agentgateway + agentregistry lab

A reproducible local lab: a [Kind](https://kind.sigs.k8s.io/) cluster running
[agentgateway](https://agentgateway.dev/) (Gateway API data plane for MCP and LLM traffic) and
[agentregistry](https://aregistry.ai/) (catalog of AI artifacts), plus an automated end-to-end
scenario that proves they work together. An optional profile adds a small in-cluster LLM
(Ollama) and [kagent](https://kagent.dev/) so an agent can call an MCP tool through the gateway.
[Keycloak](https://www.keycloak.org/) (Apache-2.0) runs in the cluster as the OIDC provider for the secured MCP route.

No accounts or provider API keys are needed. The credentials (a Keycloak admin password and two client secrets) are
generated on your machine when the lab starts and stored only in the cluster (see [Secrets](#secrets)).

## Features

Plan ~74% · 2026-12-04

- Core bring-up, `scripts/up.sh` (M · built · 2026-12-03)
- Core E2E: registry discovery, MCP through the gateway (M · built · 2026-12-03)
- kagent profile install (L · built · 2026-12-03)
- In-cluster Ollama with a swappable model (M · built · 2026-12-03)
- LLM routing through the gateway, `/v1` and `/api` (S · built · 2026-12-03)
- kagent E2E (M · built · 2026-12-03)
- Idempotent re-runs of `up.sh` and `e2e.sh` (S · built · 2026-12-03)
- Optional UI port-forwards (S · built · 2026-12-03)
- Teardown, `scripts/down.sh` (S · built · 2026-12-03)
- Keycloak OIDC/JWT authn + role-based authz on MCP, `/mcp-secure` (M · built · 2026-12-03)
- Gateway policies for LLM traffic on `/v1`: prompt guard and request limit (M · built · 2026-12-03)
- Secured registry API route, `/v0` through the gateway (M · built · 2026-12-03)
- Demo fleet: random 2–5 MCP servers routed through the gateway (M · built · 2026-12-03)
- Demo fleet: random 2–5 kagent agents wired to the fleet MCPs (M · built · 2026-12-03)
- Demo fleet: random 2–5 skills registered in the catalog (S · built · 2026-12-03)
- Demo fleet: random 2–5 prompts registered in the catalog (S · built · 2026-12-04)
- Demo fleet: random 2–5 small CPU models served through `/models/` routes (M · built · 2026-12-04)
- External A2A agent through the governed gateway route + catalog record (M · built · 2026-12-04)
- Registry deploy-to-runtime: registry-owned agent deployed by agentregistry (L · built · 2026-12-04)
- kagent with a hosted LLM (OpenRouter free tier, optional key) (S · built · 2026-12-04)
- Registry-owned MCP deploy-to-runtime (M · built · 2026-12-05)
- K8s config companion page for the admin UI (S · built · 2026-12-06)
- CI on a Linux runner (M · planned · 2026-12-04)

## Architecture

```
                       kind cluster: agw-registry (one control-plane node)

 e2e-client pod (demo)                 agentgateway-system                    agentregistry
 curl inside the cluster               +--------------------------+           +-----------------+
 ----------------------- HTTP ------>  | agentgateway-proxy       |           | agentregistry   |
   /mcp         (MCP, open)            |  HTTPRoute demo/mcp      |           |  :12121 REST    |
   /mcp-secure  (MCP, JWT, role, limit)|  HTTPRoute demo/mcp-secure          |  :31313 MCP     |
   /v0          (registry API, JWT,   |  HTTPRoute agentregistry/           +-----------------+
                role, limit)          |    registry-v0 --> registry:12121
   /v1          (chat+guard+limit)    |  HTTPRoute llm/ollama-v1 |
   /api         (Ollama native)        |  HTTPRoute llm/ollama-native
                                       +-----|--------|---------+
                                             |        |  JWKS (public keys, cached)
                 demo ns                     |        |        llm ns [kagent profile]
          +-----------------------+          |        |        +----------------------+
          | mcp-website-fetcher   |<---------+        +------->| ollama (qwen2.5:0.5b)|
          | (MCP server, fetch)   |                           +----------------------+
          +-----------------------+
                                                       keycloak ns (all profiles)
          client_credentials: lab-agent (mcp-user)     +--------------------------+
          and lab-guest (no role) ---> token -------->  | keycloak, realm lab      |
                                                       |  issuer = in-cluster URL |
                                                       +--------------------------+
                                                       kagent ns [kagent profile]
          ModelConfig lab-model ---> gateway /api     RemoteMCPServer gateway-fetch ---> gateway /mcp
          Agent lab-agent (declarative, tool: fetch)
```

The MCP endpoint is published in agentregistry as `gateway-fetch-mcp`, and the lab reads its URL
back from the registry instead of hardcoding it. kagent's `RemoteMCPServer` uses the same URL, and
the E2E checks that the two match.

`/mcp-secure` checks two things. The gateway verifies the token's signature against Keycloak's keys
(JWKS), its issuer and its audience. Then a CEL rule requires the realm role `mcp-user`. The gateway
does not call Keycloak per request; it only fetches the keys.

## Registry API through the gateway (`/v0`)

The registry's REST API (`:12121`) is also served through the gateway at `/v0`, behind the same policy
pattern as `/mcp-secure` (`manifests/registry/registry-route.yaml`): `registry-v0-jwt` (Strict JWT,
issuer + audience + JWKS), `registry-v0-authz` (CEL: realm role `mcp-user`), `registry-v0-ratelimit`
(5 requests per second, burst 5). The HTTPRoute and the policies live in the `agentregistry` namespace
and target the plain registry Service through an `AgentgatewayBackend` (static).

Decisions:

- **One lab principal.** The `/v0` route reuses the same client (`lab-agent`), audience (`lab-mcp`) and
  role (`mcp-user`) as `/mcp-secure`. A separate per-route audience or role would need a Keycloak realm
  change, and the realm is only imported on a fresh Keycloak pod. Revisit if routes need isolation.
- **The direct in-cluster registry Service stays tokenless.** The registry chart has no auth support
  (its OpenAPI defines no security scheme), and kagent plus the demo MCP server's `fetch` tool read
  `/v0` directly. The gateway is the secured front door; in-cluster access is a deliberate exception.

The E2E registers and discovers the catalog entry through this route (a token on every call), and
proves the negative cases (`401` without a token, `403` for the roleless `lab-guest` token).

## Agent archetypes: internal and external

The lab demonstrates both agent archetypes (the distinction WSO2 Agent Manager makes explicit as
Platform-Hosted vs Externally-Hosted):

| Archetype | In this lab | Registered in agentregistry? |
|---|---|---|
| **Internal** (the platform owns the runtime) | kagent `Agent` CRs (`lab-agent` plus the fleet agents): declarative, model `lab-model` via the gateway `/api`, tools via the gateway MCP routes, invoked over A2A. The platform (kagent) builds, runs and reconciles them. | No — a kagent CR is not a catalog artifact. Registry `Agent` artifacts would need an image or git source to be deployable (see [Demo fleet](#demo-fleet)). |
| **External** (already running, governed as a record) | `external-echo-agent` (`manifests/external/external-agent.yaml`): an A2A echo agent in namespace `external` that neither kagent nor the registry manage. `AgentgatewayBackend` (a2a type) + `HTTPRoute /a2a-external` (URLRewrite to the agent's root) put it behind the same governed door as everything else: Keycloak JWT (`lab-agent`, role `mcp-user`), rate limit. agentgateway rewrites the Agent Card's `url` field, so discovery happens through the gateway (`/a2a-external/.well-known/agent.json`), not at the agent's own address. | Yes, as a metadata record: OSS 0.4.0 accepts a source-less `Agent` apply (`external-echo-agent`, namespace `default`). The registry neither deploys nor owns it. An Agent Card import (registering by card URL) is still not supported — see `TODO.md`. |
| **Registry-owned** (deployed by agentregistry into the connected runtime) | `registry-owned-agent` (`agents/registry-owned/`): the lab's one built image — a minimal A2A v0.3 echo agent conforming to the registry's deploy contract (Agent Card at `/.well-known/agent-card.json` on port 8080, the readiness probe the registry injects). Built and pushed to a local OCI registry (`kind-registry` container + a containerd mirror patch on the node, both managed by `scripts/lib.sh ensure_local_registry`); the `Agent` artifact (`source.image`) and the `Deployment` artifact (`runtimeRef: kubernetes-default`) are applied through the secured `/v0` route, and the registry's operator deploys the pod into the `agentregistry` namespace. E2E step r verifies the rollout, `GET /v0/deployments`, and an A2A round trip against the deployed agent. | Yes, fully: the registry owns the runtime (this is the `Deployment`-artifact flow that fills the registry UI's Deployments view). |

The E2E (step 14) proves the external path: route and policies accepted, `401` without a token, `403`
for the roleless client, the card served with its `url` rewritten to the gateway route, an A2A
`tasks/send` round trip through the gateway, and the catalog record applied and read back through the
secured `/v0` route.

## Demo fleet

`scripts/fleet.sh` deploys a random fleet: **2–5 instances of each type** — MCP servers, agents,
skills and prompts — all registered in agentregistry and served through the gateway (where a runtime
object applies). The MCP servers and the skills/prompts are part of the **core profile**; the agents
are the **kagent profile** side (they need kagent and the in-cluster model). The counts are chosen
randomly once and persisted in ConfigMap `fleet-counts` (namespace `demo`), so re-runs of `up.sh` and
`e2e.sh` reconcile to the same fleet instead of picking new sizes; delete the ConfigMap to re-roll.

| Type | Per instance | Where | Profile |
|---|---|---|---|
| MCP server | `mcp-fleet-<i>`: Deployment + Service (demo fetcher image), `AgentgatewayBackend`, `HTTPRoute /mcp-fleet-<i>`, catalog entry `gateway-fetch-mcp-<i>` via `POST /v0/apply` | `demo` namespace | core |
| Agent | `fleet-agent-<i>`: declarative kagent `Agent` (model `lab-model`) whose tool is `RemoteMCPServer fleet-mcp-<i>` → gateway `/mcp-fleet-<i>` | `kagent` namespace | kagent |
| Skill | `fleet-skill-<i>`: a metadata-only catalog `Skill` entry (the shape the `arctl` skill scaffold publishes) | agentregistry catalog only | core |
| Prompt | `fleet-prompt-<i>`: a catalog `Prompt` entry with `spec.content` + description (the shape the `arctl` prompt scaffold publishes) | agentregistry catalog only | core |
| Model | `model-<slug>`: a small CPU model from a catalog of five (smollm:135m, qwen2.5:0.5b, tinyllama:1.1b, qwen2.5:1.5b, llama3.2:1b), pulled by the shared Ollama and served through `HTTPRoute /models/<slug>` | `llm` namespace (one Ollama pod) | kagent |

Decisions:

- **Skills are catalog-only.** A skill is a referenced artifact (instructions), not a runtime object;
  there is nothing to deploy for it. Its entry needs only `metadata.name` and `spec.title/description`.
- **The model fleet shares one Ollama pod.** The chosen models (the kagent default `LLM_MODEL` always
  first, then random extras from the catalog) are persisted in ConfigMap `fleet-counts` (key
  `model_names`), and ConfigMap `ollama-models` (namespace `llm`) carries the same list to the Ollama
  pod, which pulls every model on start. One `AgentgatewayBackend` (AI, one pinned model) and one
  `HTTPRoute /models/<slug>` route per model. Routes live under `/models/` so they cannot collide with
  the `/v1` prefix of the default model; the model routes carry no policies (consistent with `/api`).
  First run can pull up to ~4 GB of models; a pod restart re-pulls (emptyDir).
- **No registry `Agent` artifacts for the fleet.** A catalog Agent requires a built OCI image (or a git
  source); the lab builds no images. The fleet agents are kagent Agents, visible in the kagent UI and
  backed by the in-cluster Ollama model.
- **The 0.5B model is a smoke test** (see [Model choice](#model-choice)): the fleet agents' E2E checks
  readiness and MCP discovery, not tool calling.

The E2E applies the fleet, registers every entry through the secured `/v0` route with a token, and
runs a full MCP session on every fleet route (core steps 11–13); the kagent profile additionally
checks that every fleet agent is `Ready` with its `RemoteMCPServer` having discovered `fetch`. The
check count therefore varies with the fleet size.

## Prerequisites

| Tool | Tested with |
|---|---|
| Docker | 29.x (Docker Desktop, about 10 GB RAM shared; the kagent profile needs about 6 GB free; Keycloak adds about 1 GB, limit 1 GiB) |
| kind | v0.33.0 (default node image is pinned in `scripts/lib.sh`) |
| kubectl | v1.36.1 |
| Helm | v4.2.3 (OCI charts; no `--wait` is used, readiness is checked with `rollout status`) |
| bash, jq, curl, openssl | Git Bash on Windows, or any Linux/macOS shell (`openssl` generates the Keycloak passwords and client secrets) |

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
in the kagent profile), and the Keycloak manifests and realm Secret. The Keycloak Secrets (admin password, client
secrets) are created only when they are missing, so re-runs keep the same credentials. Both scripts apply the demo
routes and Keycloak, so `e2e.sh` also works on a cluster brought up by an earlier version of `up.sh`
(the retired `mcp-secure-apikey` policy and Secret are deleted on the first apply).

## Try the secured MCP route by hand

`/mcp-secure` needs `Authorization: Bearer <access token>` from Keycloak, for a client with the `mcp-user` role
(`lab-agent`). Get the token as in [Get a token by hand](#get-a-token-by-hand), then store it in a shell variable without
printing it. The token is issued for the in-cluster issuer, so the token request runs in the cluster (above).

Forward the gateway to localhost in one terminal, then send an MCP `initialize` in another. The token travels
in the `Authorization` header, and `MCP_TOKEN` must hold the `access_token` value:

```sh
kubectl --context kind-agw-registry -n agentgateway-system port-forward deployment/agentgateway-proxy 8080:80

curl -i -X POST http://localhost:8080/mcp-secure \
  -H "Authorization: Bearer ${MCP_TOKEN}" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H 'MCP-Protocol-Version: 2025-06-18' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"0.1.0"}}}'
```

Without a token the response is `401`. With a token from `lab-guest` it is `403`. Tokens expire after a few minutes
(Keycloak default); request a new one when the call returns `401`.
Note: the `iss` of a token fetched through a localhost port-forward is `localhost`, so such a token gets `401` here.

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
| `core` (default) | Kind, Gateway API CRDs, agentgateway 1.8.1, agentregistry 0.4.0 with bundled PostgreSQL, Keycloak 26.8.2 (dev mode), demo MCP server | `up.sh` 2m19s on a cluster with cached images (before Keycloak; re-measure); `e2e.sh` about 25 s plus the token requests | Keycloak limited to 1 GiB |
| `kagent` | core + Ollama (`qwen2.5:0.5b`) + kagent 0.10.7 (controller, UI, bundled PostgreSQL, kmcp, tools) + lab agent | about 35 min the first time, mostly image pulls (Ollama image 3.4 GB compressed); re-run `up.sh kagent` 29 s | node 3.5 GiB of 9.7 GiB Docker memory (`docker stats`, after the E2E runs) |

Measured on this Windows host (Docker Desktop, 9.7 GiB total). The Ollama image is 8.55 GB
uncompressed, so the first pull is the slow part. Image pulls and the model download dominate the
first run; later runs only re-apply manifests.

`e2e.sh` with no argument picks the profile by whether the `kagent` namespace exists. You can pass
the profile explicitly: `scripts/e2e.sh core` on a kagent cluster runs only the core checks.

## What the E2E proves

Core (`scripts/e2e.sh`; 63 base checks plus the fleet — 14 checks per fleet MCP server, 3 per fleet
skill or prompt, and 2 for the fresh registration token, so the total varies with the random fleet
size):

1. Preflight: rollouts of agentgateway, the proxy, agentregistry, Keycloak and the demo MCP server (Keycloak
   is applied idempotently first, the demo routes and the secured registry route after that); `HTTPRoute
   demo/mcp` and `HTTPRoute agentregistry/registry-v0` are `Accepted=True` and `ResolvedRefs=True`.
2. Keycloak OIDC: the discovery document (`/realms/lab/.well-known/openid-configuration`) returns `200` and its
   `issuer` equals the configured issuer. The client pod requests `client_credentials` tokens for `lab-agent` and
   `lab-guest` (secrets read from the Secret, sent on stdin, never printed). Decoded claims: `iss` is the issuer,
   `aud` includes `lab-mcp`, and `realm_access.roles` has `mcp-user` for `lab-agent` only.
3. Registry API through the gateway: the three `AgentgatewayPolicy` objects (`registry-v0-jwt`,
   `registry-v0-authz`, `registry-v0-ratelimit`) are `Accepted` and `Attached`. `GET /v0/health` through the
   gateway returns `401` without a token, `403` with the roleless `lab-guest` token and `200` with the
   `lab-agent` token.
4. `POST /v0/apply` (through the gateway, with the token) registers the catalog entry; a second apply returns
   `unchanged`.
5. `GET /v0/mcpservers/gateway-fetch-mcp` (through the gateway, with the token) returns `streamable-http` and a
   URL, which the test uses.
6. Through the discovered URL: MCP `initialize` (with `Mcp-Session-Id`), `notifications/initialized`,
   `tools/list` (has `fetch`), and `tools/call fetch` on the registry's own `/v0/health`. The result
   must contain `"status":"ok"`.
7. Negative checks: unknown registry entry (through the gateway, with the token) and unknown gateway path
   both return 404.
8. Secured route `/mcp-secure`: `HTTPRoute demo/mcp-secure` is `Accepted`/`ResolvedRefs`, and the three
   `AgentgatewayPolicy` objects (`mcp-secure-jwt`, `mcp-secure-authz`, `mcp-secure-ratelimit`) are `Accepted` and
   `Attached`. A `POST` with no token gets `401`, a malformed token gets `401`, and a valid `lab-guest` token gets
   `403` (no `mcp-user` role). The `lab-agent` token runs the same MCP session as step 6 (initialize,
   `notifications/initialized`, `tools/list` with `fetch`, `tools/call fetch`).
9. Rate limit: one in-cluster burst of 30 authenticated requests (`lab-agent` token). At least one is accepted (`200`) and at
   least one is rate limited. agentgateway reports a limited MCP request as a JSON-RPC error
   (`rate limit exceeded`) with HTTP `200`, not as HTTP `429`. The check accepts either form. Then it waits
   until an authenticated request is accepted again, so later checks do not start in the limited state.
10. The open route is unaffected: `POST /mcp` without a token still returns `200` after the policies apply.
11. Fleet apply: the random-size fleet of MCP servers (2–5, counts persisted in ConfigMap `fleet-counts`)
    is applied, and every `HTTPRoute demo/mcp-fleet-<i>` is `Accepted`/`ResolvedRefs`.
12. Fleet registration: every fleet MCP entry (`gateway-fetch-mcp-<i>`), every fleet skill
    (`fleet-skill-<i>`) and every fleet prompt (`fleet-prompt-<i>`) is applied through the secured
    `/v0` route with a token (`created` on the first run, `unchanged` on re-runs) and read back
    through the same route.
13. Fleet sessions: a full MCP session (initialize, tools/list with `fetch`, tools/call fetch) on every
    fleet route.
14. External agent: the A2A echo agent's route and policies are `Accepted`/`Attached`; the agent card
    returns `401` without a token, `403` for `lab-guest`, and `200` for `lab-agent` with its `url`
    rewritten to the gateway route; an A2A `tasks/send` round trip echoes a marker back; the source-less
    catalog `Agent` record is applied and read back through the secured `/v0` route. (Kagent step r adds
    the registry-owned deploy-to-runtime scenario — see [Agent archetypes](#agent-archetypes-internal-and-external).)

Kagent profile (`profiles/kagent/e2e.sh`, 25 base checks plus 2 per fleet agent; the fleet agents are
applied here, after the core steps):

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
- g. `GET /v0/runtimes` lists `kubernetes-default` of type `Kubernetes` (both directly in-cluster without a
  token, the kagent path, and through the secured gateway route with a fresh `lab-agent` token), and the
  kagent `RemoteMCPServer` URL equals the registry URL.
- h. The fleet agents (2–5, the kagent side of the fleet): every `Agent fleet-agent-<i>` is `Ready`, its
  `RemoteMCPServer fleet-mcp-<i>` discovered `fetch` through the gateway, and its rollout is complete.
- m. The model fleet (2–5 tiny CPU models, chosen once and persisted): every model is pulled by the
  shared Ollama and answers a chat completion through its own `/models/<slug>` route, with the
  response naming the requested model.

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
- Keycloak `quay.io/keycloak/keycloak:26.8.2` by index digest (the newest 26.x tag on quay.io when this was built).
  The image is about 265 MB compressed. Its realm, clients and roles are in `manifests/keycloak/lab-realm.template.json`.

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
manifests/demo/mcp-secure.yaml          secured route /mcp-secure and its three AgentgatewayPolicy objects (JWT, role, rate limit)
manifests/keycloak/keycloak.yaml        Keycloak namespace, Service and Deployment (dev mode, all profiles)
manifests/keycloak/lab-realm.template.json  realm lab: clients lab-agent and lab-guest, role mcp-user (secrets rendered at run time)
manifests/registry/registry-route.yaml  secured /v0 registry route (HTTPRoute + JWT, role and rate-limit policies, ns agentregistry)
manifests/external/external-agent.yaml  external A2A agent archetype (unmanaged echo agent, governed /a2a-external route, ns external)
profiles/kagent/manifests/              Ollama, LLM routes, kagent ModelConfig/RemoteMCPServer/Agent
profiles/kagent/manifests/llm-policies.yaml  prompt guard and request limit on the /v1 route (namespace llm)
profiles/kagent/helm/kagent-values.yaml kagent chart overrides (demo agents and Grafana MCP disabled)
profiles/kagent/e2e.sh                  kagent-profile checks, sourced by scripts/e2e.sh
scripts/lib.sh                          helpers and ALL version pins
scripts/fleet.sh                        demo fleet generators (random 2-5 MCP servers, agents, skills; counts in ConfigMap fleet-counts)
scripts/up.sh [core|kagent]             create and install (idempotent)
scripts/e2e.sh [core|kagent]            end-to-end scenario (exit 0 on success)
scripts/down.sh                         delete the cluster
```

## Not included

- A hosted LLM **key** is never needed to run the lab: the hosted tier (`kagent with a hosted LLM`,
  OpenRouter free models, see [Agent archetypes](#agent-archetypes-internal-and-external)) activates
  only when `OPENROUTER_API_KEY` is set in the environment, and the key lives in a Kubernetes Secret
  at run time. Without it the lab passes identically. The hosted tier covers one demo agent; paid
  models, per-agent model selection and agentregistry model artifacts (`provider: bedrock` only in
  OSS 0.4.0) are not built.
- **agentregistry deploy-to-runtime** for MCP servers is now built for **source-package** MCP servers
  (the registry-owned MCP scenario); the three lab MCP entries are remote URLs, which are correctly
  non-deployable (their Deploy buttons stay disabled by design).
- Authentication on the open `/mcp` route (kept open on purpose, for the registry and kagent), and on `/v1`
  (a deliberate choice, see [Gateway policies on the LLM route `/v1`](#gateway-policies-on-the-llm-route-v1)).
  `/api` has no policy. Token budgets on `/v1`, per-tool authorization (CEL on `mcp.tool`), per-caller rate limits
  and global rate limiting are not built either (see `TODO.md`).
- Authentication on the registry's in-cluster Service: `/v0` is secured at the gateway
  ([Registry API through the gateway](#registry-api-through-the-gateway-v0)), but the direct in-cluster
  Service path stays tokenless — the registry chart has no auth support, and kagent and the demo MCP
  server's `fetch` tool use it.
- Production Keycloak: the lab runs `start-dev` with the built-in H2 database and HTTP. Not for real users (see
  [Keycloak](#keycloak-oidc-for-mcp-secure)).
- CI.

## Secrets

No credential is committed. `scripts/lib.sh` generates the Keycloak secrets with `openssl rand -hex 24` the first time
the lab starts, and stores them only in the cluster:

| Secret (namespace) | Keys | Used by |
|---|---|---|
| `keycloak-admin` (`keycloak`) | `admin-password` | Keycloak admin console (user `admin`) |
| `keycloak-lab-clients` (`keycloak`) | `lab-agent-secret`, `lab-guest-secret` | client_credentials for the two lab clients |
| `keycloak-realm-import` (`keycloak`) | `lab-realm.json` | the realm, rendered with the client secrets; Keycloak imports it at start |

Later runs keep the existing values, and nothing is printed or written to the repo. `e2e.sh` reads the client secrets
from the Secret and sends them on stdin to the in-cluster client pod. To rotate them, delete the three Secrets and the
`keycloak` pod (it starts with an empty database and imports the new realm), then run `scripts/up.sh` again, and
clients must read them again. No `.env.example` is needed. `.env` files are git-ignored in case you add one.

The API key of v0.4.0 (`mcp-secure-apikey`) is removed by the next `up.sh` or `e2e.sh` run.

## Keycloak (OIDC for `/mcp-secure`)

- **Dev mode, lab only.** Keycloak runs `start-dev` with the built-in H2 database in an `emptyDir` (the data is lost
  when the pod restarts) and HTTP inside the cluster. It is not hardened for production: use an external database,
  TLS and a real identity source for anything beyond local evaluation (see `TODO.md`). The bundled PostgreSQL of
  agentregistry and kagent carries the same warning.
- **Issuer.** `http://keycloak.keycloak.svc.cluster.local:8080/realms/lab`. Keycloak builds the `iss` claim from the
  request's `Host` header (`KC_HOSTNAME_STRICT=false`), so tokens requested in the cluster carry the value the gateway
  checks. A request through a localhost port-forward gets a different `iss` and is rejected with `401`; send
  `Host: keycloak.keycloak.svc.cluster.local:8080` in that case.
- **Realm `lab`.** Clients `lab-agent` and `lab-guest` are confidential with `client_credentials` (service
  accounts). The `lab-agent` service account has the realm role `mcp-user`; `lab-guest` has no role. Both tokens
  carry the audience `lab-mcp` (an audience mapper). The role is in the `realm_access.roles` claim. The same
  tokens also serve the secured registry route `/v0` (one lab principal for both secured routes).
- **Gateway policies** (`manifests/demo/mcp-secure.yaml`): `mcp-secure-jwt` validates signature (keys from the JWKS
  endpoint, cached 5 minutes), issuer and audience, `Strict`. `mcp-secure-authz` allows the request only when
  `jwt.realm_access.roles` contains `mcp-user` (CEL). `mcp-secure-ratelimit` is unchanged.

### Get a token by hand

The client secrets are in the Secret `keycloak-lab-clients`. Read one into a shell variable without printing it, then
request a token from inside the cluster (the e2e client pod has `curl`):

```sh
export KC_SECRET="$(kubectl --context kind-agw-registry -n keycloak get secret keycloak-lab-clients -o jsonpath='{.data.lab-agent-secret}' | base64 -d)"
printf 'grant_type=client_credentials&client_id=lab-agent&client_secret=%s' "${KC_SECRET}" | \
  kubectl --context kind-agw-registry -n demo exec -i e2e-client -- curl -sS -X POST \
  -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @- \
  http://keycloak.keycloak.svc.cluster.local:8080/realms/lab/protocol/openid-connect/token
```

The response is JSON with `access_token`. Use the `lab-guest` client and secret key `lab-guest-secret` to see a token
without the role. The admin console is reachable through a port-forward. Tokens requested through that forward carry a
`localhost` issuer, so do not send them to `/mcp-secure`:

```sh
kubectl --context kind-agw-registry -n keycloak port-forward deployment/keycloak 8081:8080
# then open http://localhost:8081/admin/  (user admin; password in Secret keycloak-admin, key admin-password)
```

`e2e.sh` decodes the claims of both tokens (header and signature are never printed). To call `/mcp-secure` by hand,
forward the gateway as in the `/v1` section and send `Authorization: Bearer <access_token>`. Without a token the
response is `401`; with the guest token it is `403`.

Documentation used for Keycloak: https://www.keycloak.org/server/containers (start-dev, bootstrap admin, health,
realm import) and https://www.keycloak.org/getting-started/getting-started-kube. The `KC_HOSTNAME_STRICT` option is in
the same container guide. The JWT, authorization and JWKS fields are described in the agentgateway API reference below.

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
  - AgentgatewayPolicy API reference (`traffic.jwtAuthentication` with `providers[].issuer`, `audiences`, `jwks.remote.url`,
    `mode: Strict`; `traffic.authorization` with `action` and `policy.matchExpressions`):
    https://agentgateway.dev/docs/kubernetes/latest/reference/api-kubespec/policies.md
    (also checked with `kubectl explain` on 1.8.1)
  - CEL in YAML and authorization examples (`jwt.*` claims in expressions):
    https://agentgateway.dev/docs/kubernetes/latest/reference/cel/yaml-and-examples.md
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
