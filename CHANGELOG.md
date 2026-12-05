# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [0.12.0] - 2026-12-05

### Added
- Registry-owned MCP deploy-to-runtime: an `MCPServer` artifact with a **source package** (OCI origin,
  `transport: {type: http, port: 8000, path: /mcp}` — the registry validates `transport.type` as
  `stdio` or `http`) plus a `Deployment` artifact targeting it; the registry's operator creates a
  kagent `MCPServer` CR (`transportType: http`, `httpTransport.targetPort`) and the pod in the
  `agentregistry` namespace. `GET /v0/deployments` now lists both registry-owned targets
  (`Agent` and `MCPServer`).
- The lab's second built image: `agents/registry-owned-mcp/` — a minimal Streamable HTTP MCP server
  (official MCP Python SDK FastMCP, `mcp<2` pinned after the SDK's 2.x `FastMCP`→`MCPServer` rename)
  exposing one `echo` tool on port 8000 at `/mcp`. (The pinned website-fetcher image is SSE-only and
  incompatible with kagent's `httpTransport` — discovered live.)
- Kagent E2E step r extension: artifacts applied, the registry-created rollout completes, both
  deployment targets listed, and a real MCP session runs against the deployed server (initialize with
  session header, `tools/list` shows `echo`, `tools/call echo` echoes back).
- E2E step 15 — catalog completeness through the secured `/v0` route: all four list endpoints answer
  (`?namespace=default` is required; without it the registry returns a truncated view), every fleet
  artifact is present (wanted lists built from the random fleet counts), the external agent record is
  listed, and unknown skills/prompts/agents return 404.
- Kagent E2E step e: gateway access-log evidence now also covers the model-fleet route
  (`/models/qwen2.5-0.5b`).
- Verified on the live cluster: `e2e.sh kagent` **210 checks** and `e2e.sh core` 142 checks, exit 0.

## [0.11.0] - 2026-12-04

### Added
- Hosted-model tier (optional; the last planned feature): kagent `ModelConfig lab-hosted-model` on an
  OpenRouter free-tier model (`meta-llama/llama-3.3-70b-instruct:free`; env-overridable) plus a demo
  `Agent hosted-agent` that reuses the `gateway-fetch` MCP tool, so its tool traffic still crosses
  agentgateway.
  - The API key lives only in a Kubernetes Secret (`kagent/openrouter-key`, key `api-key`), created
    from the `OPENROUTER_API_KEY` environment variable at run time — never printed, never committed.
  - kagent calls OpenRouter directly (`spec.openAI.baseUrl`); agentgateway 1.8.1 backends cannot
    inject a provider key themselves (backend-level auth is a newer-CRD feature), so the gateway is
    not in the hosted model's chat path — the hosted agent's tool path still is.
  - Fully skip-safe: without the key, `up.sh` and the E2E log "hosted models skipped" and the lab
    still passes with zero checks skipped silently (the step logs its skip). With the key, the E2E
    adds step o: ModelConfig accepted, hosted agent rollout, direct chat completions for both free
    models (key read from the Secret in-cluster, never printed), and an A2A round trip.
- Verified: `e2e.sh kagent` 187 checks, exit 0, with the tier skipped (no key set). The with-key run
  follows once the owner sets the variable.

## [0.10.0] - 2026-12-04

### Added
- Registry-owned deploy-to-runtime (the last planned item, now built): the registry's operator deploys
  an agent pod into the connected `kubernetes-default` runtime, filling the registry UI's Deployments
  view.
  - The lab's one built image: `agents/registry-owned/` — a minimal A2A v0.3 echo agent conforming to
    the contract the registry's deploy flow generates (Agent Card at `/.well-known/agent-card.json`
    on port 8080, which is also the injected readiness probe path and port, plus JSON-RPC
    `message/send`). Built and pushed to a **local OCI registry** by `up.sh` (`ensure_local_registry`:
    a `kind-registry` container on the kind docker network published at `127.0.0.1:5001`, plus an
    idempotent containerd mirror patch on the node — `scripts/kind-registry-patch.toml`, also carried
    by `kind/cluster.yaml` for fresh clusters). The direct `kind load` path was not viable: the
    kubelet pulled the node-loaded image despite `IfNotPresent`.
  - The catalog `Agent` artifact (`source.image: localhost:5001/agw-lab/registry-owned-agent:v0.2.0`)
    and the `Deployment` artifact (`runtimeRef: kubernetes-default`) are applied through the secured
    `/v0` route (no `arctl` needed).
  - Kagent E2E step r: artifacts applied, the registry-created rollout
    `registry-owned-agent-latest-registry-owned-a` completes in the `agentregistry` namespace,
    `GET /v0/deployments` lists the deployment with runtime conditions, and the deployed agent
    answers A2A `message/send`.
- Verified on the live cluster: `e2e.sh kagent` 187 checks, exit 0 (core unchanged at 131).

## [0.9.0] - 2026-12-04

### Added
- Model fleet (kagent profile, `scripts/fleet.sh`): 2–5 tiny CPU models chosen once from a catalog of
  five (`smollm:135m`, `qwen2.5:0.5b`, `tinyllama:1.1b`, `qwen2.5:1.5b`, `llama3.2:1b`) and persisted
  in ConfigMap `fleet-counts` (key `model_names`; the kagent default `LLM_MODEL` is always a member).
  The chosen list reaches the shared Ollama pod through ConfigMap `ollama-models` (namespace `llm`),
  which the pod reads at start to pull every model.
  - One `AgentgatewayBackend` (AI, one pinned model) and one `HTTPRoute /models/<slug>` per model;
    routes live under `/models/` so they cannot collide with the `/v1` prefix route. No policies on
    the model routes (consistent with `/api`).
  - `install_llm` creates the ConfigMap before applying `profiles/kagent/manifests/ollama.yaml` (the
    pod reads it at start); the Ollama memory limit is raised to 4 Gi (request 2 Gi) for the larger
    fleet models; the readiness probe still checks the default model, and the E2E waits for the rest.
  - Kagent E2E step m: every model listed by Ollama, and a chat completion through each model's route
    returning 200, non-empty content, and the requested model name in the response.
- `ensure_model_fleet`, `apply_model_fleet_config` and `apply_model_fleet_routes` in
  `scripts/fleet.sh`; `MODEL_FLEET_PULL_TIMEOUT` (900s) for the first pull of up to ~4 GB of models.

## [0.8.0] - 2026-12-04

### Added
- External agent archetype (`manifests/external/external-agent.yaml`, namespace `external`): the upstream
  A2A echo agent (`gcr.io/solo-public/docs/test-a2a-agent`, pinned by index digest), not managed by
  kagent or agentregistry — the "already running, externally hosted" agent type. `AgentgatewayBackend`
  (a2a type) + `HTTPRoute a2a-external` (`URLRewrite` to the agent's root path) expose it at
  `/a2a-external` behind the same governed pattern as every other route: `a2a-external-jwt` (Strict,
  Keycloak), `a2a-external-authz` (role `mcp-user`) and `a2a-external-ratelimit` (5 requests per
  second, burst 5). agentgateway rewrites the Agent Card's `url` field, so the agent is discovered
  through the gateway. Source: agentgateway A2A docs (Kubernetes, 1.8.x). Verified on the live
  cluster: `e2e.sh core` 131 checks and `e2e.sh kagent` 160 checks, both exit 0.
- E2E step 14: route and policy acceptance, agent card `401`/`403`/`200`, the card `url` rewritten to
  the gateway route, an A2A `tasks/send` round trip through the gateway (the demo agent speaks A2A
  v0.2; its reply embeds the request text), and the catalog registration of the external agent.
- External agent catalog registration: agentregistry 0.4.0 accepts a **source-less `Agent` apply**
  (metadata record, namespace `default`) — `external-echo-agent` appears in the Agents view even
  though the registry neither deploys nor owns it. Registered and read back through the secured
  `/v0` route in the E2E. (An earlier README statement that a catalog Agent needs an image or git
  source was wrong for the metadata-only case; corrected.)

### Changed
- `up.sh` applies the external agent in the core path (no kagent needed). Core E2E gains step 14.
- `lib.sh` pins `A2A_TEST_IMAGE` and renders `@A2A_TEST_IMAGE@`; new `apply_external_agent` helper.

## [0.7.0] - 2026-12-03

### Added
- Demo fleet (`scripts/fleet.sh`): a random 2–5 instances of each artifact type — MCP servers, agents,
  skills and prompts — served through agentgateway and registered in agentregistry. The counts are
  chosen randomly once and persisted in ConfigMap `fleet-counts` (namespace `demo`), so re-runs
  reconcile to the same fleet; delete the ConfigMap to re-roll. A pre-prompts ConfigMap gains its
  `prompts` key on the first run (patched once, values preserved).
  - Fleet MCP server `mcp-fleet-<i>` (core profile): Deployment + Service (demo fetcher image),
    `AgentgatewayBackend`, `HTTPRoute /mcp-fleet-<i>` on the gateway, and catalog entry
    `gateway-fetch-mcp-<i>` registered through the secured `/v0` route with a token.
  - Fleet agent `fleet-agent-<i>` (kagent profile): declarative kagent `Agent` (model `lab-model`)
    whose tool is `RemoteMCPServer fleet-mcp-<i>` → gateway `/mcp-fleet-<i>`. Applied after
    `install_kagent` and checked by the kagent E2E (Ready + MCP discovery; the 0.5B model is a smoke
    test, so tool calling is not asserted).
  - Fleet skill `fleet-skill-<i>` (core profile): a metadata-only catalog `Skill` entry (the shape the
    `arctl` skill scaffold publishes). Skills are referenced artifacts, not runtime objects.
  - Fleet prompt `fleet-prompt-<i>` (core profile): a catalog `Prompt` entry with `spec.content` and a
    description (the shape the `arctl` prompt scaffold publishes).
  - Registry `Agent` artifacts are deliberately not registered for the fleet: a catalog Agent needs a
    built OCI image or git source, and the lab builds no images (see README "Not included").
- `apply_fleet_mcps` / `apply_fleet_agents` in `scripts/fleet.sh`; `up.sh` applies the MCP servers in
  the core path and the agents in the kagent path.
- E2E fleet checks: fleet route acceptance, per-instance apply + read-back through the secured `/v0`
  route, a full MCP session on every fleet route (core steps 11–13), and kagent fleet-agent readiness.
  Check counts now vary with the fleet size (14 checks per fleet MCP and 3 per fleet skill in the core
  profile, 2 per fleet agent in the kagent profile). Verified: `e2e.sh core` 114 checks and
  `e2e.sh kagent` 143 checks on the live cluster with a 2/2/4/3 fleet (MCPs/agents/skills/prompts),
  both exit 0.

## [0.6.0] - 2026-12-03

### Added
- Secured registry API route through the gateway (`manifests/registry/registry-route.yaml`): `HTTPRoute
  registry-v0` (path prefix `/v0`, namespace `agentregistry`) to the plain registry Service via an
  `AgentgatewayBackend` (static), plus three `AgentgatewayPolicy` objects reusing the `/mcp-secure`
  pattern: `registry-v0-jwt` (Strict JWT, issuer + audience `lab-mcp` + remote JWKS), `registry-v0-authz`
  (CEL: realm role `mcp-user`) and `registry-v0-ratelimit` (5 requests per second, burst 5).
- The route reuses the same Keycloak client (`lab-agent`), audience (`lab-mcp`) and role (`mcp-user`) as
  `/mcp-secure` — one lab principal for both secured routes (no realm change needed).
- `apply_registry_route` in `scripts/lib.sh`, called by `up.sh` (after the registry installs) and by
  `e2e.sh`, so `e2e.sh` also works on a cluster brought up by 0.5.0.
- E2E checks: registry route and policy acceptance, `401` without a token, `403` with the roleless
  `lab-guest` token, and `200` for `lab-agent` on `GET /v0/health` through the gateway. Catalog
  registration (`POST /v0/apply`) and discovery now run through the gateway with the token. Core E2E
  runs 63 checks (was 57).

### Changed
- `scripts/e2e.sh` requests the Keycloak tokens before the registry checks (the registry API is now
  authenticated), and `http_get`/`http_post_yaml` take extra curl arguments (for the Authorization
  header). `route_condition_true` takes an optional namespace (like `policy_condition_true`).
- Kagent E2E step g proves both paths: the direct in-cluster `GET /v0/runtimes` without a token (the
  kagent path, unchanged) and the same call through the secured gateway route with a fresh token.
  The kagent profile runs 88 checks (was 79).

## [0.5.0] - 2026-12-03

### Added
- Keycloak 26.8.2 as the OIDC provider, in namespace `keycloak` and in both profiles (`manifests/keycloak/`). Dev mode
  (`start-dev`, built-in H2 in an emptyDir, HTTP inside the cluster): lab and evaluation only.
- Realm `lab` (`manifests/keycloak/lab-realm.template.json`): clients `lab-agent` and `lab-guest` (confidential,
  `client_credentials`), role `mcp-user` on the `lab-agent` service account only, and an audience mapper giving
  `aud: lab-mcp`. The realm is rendered at run time with generated client secrets and imported at Keycloak start.
- Generated credentials (`scripts/lib.sh`, `openssl rand`), stored only in Secrets: `keycloak-admin`,
  `keycloak-lab-clients`, `keycloak-realm-import`. Created once; re-runs keep them. Nothing is committed.
- Gateway policies on `/mcp-secure` (`manifests/demo/mcp-secure.yaml`): `mcp-secure-jwt` (JWT, `Strict`, issuer,
  audience, JWKS from Keycloak) and `mcp-secure-authz` (CEL: the token has realm role `mcp-user`).
- E2E checks: Keycloak discovery and issuer, token claims for both clients, 401 without or with a malformed token, 403
  for a valid token without the role, and the full MCP session with the `lab-agent` token. Core E2E runs 57
  checks (was 41). The kagent profile is unchanged in its checks.

### Changed
- Breaking for clients of `/mcp-secure`: the API key is replaced by a Keycloak JWT (`Authorization: Bearer <access token>`).
  The old Secret `mcp-secure-apikey` and policy `mcp-secure-apikey` are deleted by the next `up.sh` or `e2e.sh` run.
- `ensure_mcp_secure_key` and `mcp_secure_key` are replaced by `ensure_random_secret`, `apply_keycloak` and
  `apply_keycloak_realm`. `apply_demo` no longer creates a key and deletes the retired objects.
- Rate limit on `/mcp-secure` is unchanged (per route, 5 requests per second, burst 5).

## [0.4.0] - 2026-12-03

### Added
- Gateway policies on the LLM route `/v1` (kagent profile, `profiles/kagent/manifests/llm-policies.yaml`), both in
  namespace `llm` and targeting `HTTPRoute ollama-v1`:
  - `llm-v1-promptguard`: a regex prompt guard (`backend.ai.promptGuard`, `Reject`). A prompt containing the
    synthetic marker `LAB-FORBIDDEN-PHRASE` gets `403` with the body `Request blocked by the lab prompt guard.`
    before it reaches Ollama. The marker and message are set in `scripts/lib.sh`.
  - `llm-v1-ratelimit`: a local request limit of 5 requests per second with a burst of 5 (`traffic.rateLimit`).
    A limited request gets `429` with the body `rate limit exceeded`. No token budget (see TODO).
- Both policies are Accepted and Attached on agentgateway 1.8.1 together on one route; both are enforced.
- `apply_llm_policies` in `scripts/lib.sh`. `scripts/up.sh kagent` applies it after the `/v1` route, and the kagent
  E2E applies it too, so `e2e.sh kagent` works on a cluster set up by 0.3.0.
- Kagent E2E checks f, b, b2 and b3 (`profiles/kagent/e2e.sh`): policies accepted and attached, a normal prompt
  still returns `200`, the trigger returns `403` with the guard message, and a parallel burst of 30 requests
  returns both `200` and `429`, then the bucket refills. The kagent profile now runs 63 checks (was 56).

### Changed
- `policy_condition_true` in `scripts/e2e.sh` takes an optional namespace (default: the demo namespace).
- The kagent E2E chat requests go through one helper (`llm_v1_chat`), so the burst and the guard use the same request shape.
- The `/v1` route has no authentication, on purpose: the kagent agent calls `/api`, and the lab's clients are in
  the cluster. `/api` has no policy. Documented in the README.

## [0.3.0] - 2026-12-03

### Added
- Secured MCP route `/mcp-secure` (`manifests/demo/mcp-secure.yaml`): the same demo MCP server as `/mcp`, behind
  two `AgentgatewayPolicy` objects in the core profile.
  - `mcp-secure-apikey`: API key authentication in `Strict` mode (`Authorization: Bearer`, 401 without a valid key).
  - `mcp-secure-ratelimit`: local rate limit of 5 requests per second with a burst of 5.
- The API key is generated at run time (`openssl rand -hex 24`) and stored in the Secret `mcp-secure-apikey`
  (namespace `demo`). `scripts/lib.sh` creates it only when it is missing, so re-runs keep the same key. Nothing
  secret is committed.
- `apply_demo` in `scripts/lib.sh` applies the demo workload, both routes and the policies. `scripts/up.sh` and
  `scripts/e2e.sh` both call it, so `e2e.sh` works on a cluster brought up by 0.2.0.
- Core E2E checks 7 to 9: policy and route acceptance, 401 for a missing or wrong key, a full MCP session with a
  valid key, a rate-limit burst (accepted and limited requests, then a refill wait), and the open `/mcp` route
  without a key. Core E2E now runs 41 checks (was 21).

### Changed
- `mcp_post` takes the URL and extra headers as arguments, and the MCP session checks are shared by the open and
  the secured route.

## [0.2.0] - 2026-12-03

### Added
- `kagent` profile: `scripts/up.sh kagent` and `scripts/e2e.sh kagent` (superset of the core profile).
  - Ollama in namespace `llm` serving `qwen2.5:0.5b` (readiness passes only once the model is listed).
  - `AgentgatewayBackend` and `HTTPRoute` routes for `/v1` (OpenAI-style chat) and `/api` (Ollama native)
    through `agentgateway-proxy` (`profiles/kagent/manifests/llm-route.yaml`).
  - kagent 0.10.7 (`kagent-crds` and `kagent` charts) with the demo agents and Grafana MCP disabled.
  - kagent resources: `ModelConfig lab-model`, `RemoteMCPServer gateway-fetch` (the same MCP URL the registry
    publishes), and `Agent lab-agent`.
  - Kagent E2E checks (`profiles/kagent/e2e.sh`): model listed, chat completion through the gateway, CR health,
    A2A `message/send` reply, gateway log evidence for both LLM paths, and registry runtime and URL consistency.
- `scripts/e2e.sh` takes an optional profile and auto-detects the kagent profile from the `kagent` namespace.
- `scripts/up.sh` warns when Docker has less than 6 GiB of memory.

### Changed
- `scripts/up.sh` and `scripts/e2e.sh` take the profile as their first argument (default `core`).
- Core E2E asserts the apply status (`created` or `unchanged`) and that the fetch result contains the
  registry health payload instead of only checking for non-empty content.

### Fixed
- Windows (Git Bash): config paths for `kind.exe` and `helm.exe` are converted with `cygpath -m`.

## [0.1.0] - 2026-12-03

### Added
- Kind cluster `agw-registry` (`kind/cluster.yaml`, node image pinned in `scripts/lib.sh`).
- agentgateway v1.8.1 (Gateway API 1.7.0 CRDs, agentgateway CRDs and controller) and the
  `agentgateway-proxy` Gateway exposed as an internal ClusterIP service (`manifests/gateway.yaml`).
- agentregistry 0.4.0 with the bundled PostgreSQL (`helm/agentregistry-values.yaml`).
- Demo MCP server (`mcp-website-fetcher`) routed at `/mcp` through agentgateway (`manifests/demo/`).
- Registry catalog entry `gateway-fetch-mcp` pointing at the gateway URL (`manifests/demo/registry-entry.yaml`).
- Scripts: `scripts/up.sh` (idempotent install), `scripts/e2e.sh` (in-cluster end-to-end scenario),
  `scripts/down.sh` (delete the cluster), and `scripts/lib.sh` (helpers and all version pins).
