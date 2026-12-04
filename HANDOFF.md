# HANDOFF

State of the lab at **v0.5.0** (2026-12-03). Read this first, then `README.md` (user-facing), `TODO.md` (open work) and
`CHANGELOG.md` (history). Repo: `bassemZohdy/agentgateway-agentregistry-lab` (public, Apache-2.0).

## What this is

A Kind cluster running **agentgateway** and **agentregistry** with an automated E2E scenario, in two profiles:

- `core`: agentgateway + agentregistry + Keycloak + a demo MCP server, plus the demo fleet's MCP
  servers, skills and prompts (a random 2–5 instances of each, registered through the secured `/v0`
  route), and the external A2A agent archetype behind a governed gateway route. No LLM.
- `kagent`: core plus in-cluster Ollama (`qwen2.5:0.5b`, no API key, no outside subscription), LLM routes and
  policies, kagent, the fleet agents wired to the fleet MCPs, and a model fleet (2–5 tiny CPU models on
  the shared Ollama, each behind its own `/models/` gateway route).

Everything runs from `scripts/` with `up.sh`, `e2e.sh` and `down.sh`, each taking `core` or `kagent`.

## Run it

```bash
scripts/up.sh core        # or: kagent. Idempotent; safe to re-run.
scripts/e2e.sh core       # last known: 142 checks with the current fleet (2 MCPs, 4 skills, 3 prompts) + external agent, exit 0
scripts/e2e.sh kagent     # last known: 210 checks (core + 2 fleet agents + registry-owned deployments), exit 0
                          # hosted-model step o runs when OPENROUTER_API_KEY is set (skipped otherwise)
scripts/down.sh           # deletes the cluster
```

- Needs Docker, kind, kubectl, helm, curl, openssl, jq. On Windows use Git Bash (`MSYS_NO_PATHCONV=1`; `cygpath -m` is
  already used for kind/helm paths, see `native_path` in `scripts/lib.sh`).
- A first kagent bring-up takes about 35 min, mostly image pulls. Re-runs are fast.
- Cluster `agw-registry`, kube context `kind-agw-registry`. The scripts always pass `--context`; do not change the
  current context.

## Layout

| Path | Purpose |
|---|---|
| `scripts/lib.sh` | All version pins and image digests, plus helpers: `kc`, `hc`, `render` (`@PLACEHOLDER@` tokens), `apply_manifest`, `poll`, `rollout_ok`, `ensure_random_secret`, `apply_keycloak`, `apply_demo`, `apply_llm_policies`, `apply_registry_route` |
| `scripts/fleet.sh` | Demo fleet: random 2–5 instances each of MCP servers (core), skills and prompts (core, catalog-only), agents (kagent side) and small CPU models (kagent side, shared Ollama); counts persisted in ConfigMap `fleet-counts` (ns demo) |
| `scripts/up.sh`, `e2e.sh`, `down.sh` | Install, verify, tear down |
| `manifests/gateway.yaml` | Gateway `agentgateway-proxy` (ClusterIP via `AgentgatewayParameters`) |
| `manifests/registry/registry-route.yaml` | Secured `/v0` registry route (JWT, role, rate limit) |
| `manifests/external/` | External A2A agent archetype (unmanaged echo agent, governed `/a2a-external` route) |
| `manifests/demo/` | Demo MCP server, backend, open `/mcp` route, secured `/mcp-secure` route and policies, registry entry, `e2e-client` curl pod |
| `manifests/keycloak/` | Keycloak 26.8.2 (dev mode) and the realm template |
| `profiles/kagent/` | Ollama, LLM route and policies, kagent resources, kagent Helm values, kagent-only E2E steps |
| `helm/agentregistry-values.yaml`, `kind/cluster.yaml` | Chart values, cluster config |

## Pinned versions

Gateway API 1.7.0 CRDs, agentgateway v1.8.1, agentregistry 0.4.0, kagent 0.10.7 (**only v0.10.x is compatible with the
registry**), Keycloak 26.8.2, Ollama 0.40.19, Kind node v1.37.0. Images are pinned by digest in `scripts/lib.sh`.

## Design decisions

- **E2E runs inside the cluster** from an `e2e-client` curl pod. Nothing depends on host port-forwards.
- **Secrets are generated at run time** (`openssl rand`) into Kubernetes Secrets (`keycloak-admin`,
  `keycloak-lab-clients`, `keycloak-realm-import`). Never committed. The realm import Secret holds rendered client
  secrets, so treat it like the others.
- **`/mcp-secure`**: Keycloak realm `lab`, `client_credentials`. Client `lab-agent` has realm role `mcp-user`;
  `lab-guest` does not. Policies: `mcp-secure-jwt` (Strict, issuer + audience `lab-mcp` + remote JWKS), `mcp-secure-authz`
  (CEL on `jwt.realm_access.roles`), `mcp-secure-ratelimit` (5 req/s, burst 5). Expected: no token or malformed 401,
  guest 403, lab-agent a full MCP session.
- **`/mcp` stays open** because the registry and kagent use it. Moving it behind JWT is an open decision (TODO).
- **The registry API `/v0` is also served through the gateway** (`manifests/registry/registry-route.yaml`,
  namespace `agentregistry`): Strict JWT + `mcp-user` role + rate limit, reusing the `lab-agent` client,
  audience `lab-mcp` and role `mcp-user` (one lab principal for both secured routes — a per-route audience
  would need a realm change, and the realm only imports on a fresh Keycloak pod). The direct in-cluster
  registry Service stays tokenless on purpose: the chart has no auth support, and kagent plus the demo
  fetch tool read `/v0` directly.
- **The demo fleet counts are random once** (2–5 per type), persisted in ConfigMap `fleet-counts`; delete it
  to re-roll. Skills are metadata-only catalog entries; registry `Agent` artifacts are not registered for the
  fleet (they need a built image or git source).
- **Agent archetypes**: internal agents = kagent CRs (platform-owned runtime); external agents = unmanaged
  A2A workloads behind a governed gateway route, registered in the catalog as a source-less `Agent`
  metadata record (the registry does not deploy or own them; card import is a TODO); registry-owned agents
  = `Agent` + `Deployment` artifacts applied through the secured `/v0` route, whose image lives in a
  local OCI registry (`kind-registry` container + containerd mirror patch, both managed by
  `ensure_local_registry`; the ONE built image is `agents/registry-owned/`).
- **The hosted-model tier is optional**: kagent on OpenRouter free models, active only when
  `OPENROUTER_API_KEY` is set in the environment; the key lives in Secret `kagent/openrouter-key`
  (created at run time, never printed/committed). kagent calls OpenRouter directly (1.8.1 backends
  cannot inject provider keys).
- **LLM route `/v1` and `/api`**: kagent 0.10.7's Ollama provider calls Ollama's native `/api/chat`, so both are routed.
  `llm-v1-promptguard` (regex reject, 403) and `llm-v1-ratelimit` (5 req/s, burst 5) apply to `/v1` only.
- **JWKS is fetched through the policy `url` field**, not a `backendRef`, because a cross-namespace backendRef would need
  a ReferenceGrant.

## Gotchas

- agentgateway 1.8.1 returns a rate-limited MCP request as **HTTP 200 with a JSON-RPC error**, not 429. The E2E accepts
  either; the README documents it.
- Token issuer is the in-cluster URL. A token fetched through a `localhost` port-forward has another `iss` and gets 401.
- Keycloak realm import only happens on a fresh pod. To rotate secrets: delete the three Secrets and the Keycloak pod,
  then re-run `up.sh`. Keycloak is dev mode (H2 in an emptyDir, HTTP): lab only.
- The 0.5B model does not reliably call tools. The kagent E2E checks wiring (A2A `message/send` reaches the agent and
  the model answers), not tool use.
- Git Bash on Windows rewrites paths that start with `/`: use `MSYS_NO_PATHCONV=1` for `gh api /...` and similar.
- Files must stay LF (`.gitattributes`); CRLF breaks the shell scripts and the realm template.
- **Do not touch** the unrelated `agent00-*` Docker Compose stack or the `docker-desktop` kube context on the owner's
  machine.

## Verified vs not verified

Verified on the live cluster by running it: `e2e.sh core` (142 checks with the current fleet, exit 0) and
`e2e.sh kagent` (210 checks, exit 0); the `/mcp-secure`, `registry-v0` and `a2a-external` policies
Accepted and Attached; the registry-owned Agent and MCP deployments running with `GET /v0/deployments`
listing both; a scan of the repo for the generated secrets found nothing.

Not verified: a clean kagent bring-up from an empty image cache; shellcheck (not installed); tool calling by
the agent with the 0.5B model; the README's hand-run Keycloak curl steps; the Keycloak admin console in a
browser; the fleet on a fresh cluster (delete the ConfigMap and re-roll first run only).

## Git state

- `main` and `develop` are at the same commit on GitHub; tags `v0.3.0`, `v0.4.0`, `v0.5.0` are pushed.
- Branch work from `develop` as `feature/<short-description>`; merge with `--no-ff`; update `README.md` (including the
  `## Features` size tags and `Plan ~NN% · date` line), `CHANGELOG.md` and `TODO.md`; semantic versions.
- Commit messages end with `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>` when Claude wrote them.
- **Ask the owner before pushing, tagging or any other outward-facing action** (including adding CI). Earlier approvals
  covered one push each.

## Next steps (from `TODO.md`)

Done since this file was written: the registry API `/v0` is behind the gateway and Keycloak (secured route
`registry-v0`), the demo fleet (random 2–5 MCP servers / skills / prompts in core, agents and small CPU
models in the kagent profile) is registered through that secured route, and registry-owned
deploy-to-runtime is built (Agent + Deployment artifacts through the secured route; the registry's
operator deploys the pod).

In order of value: decide on `/mcp` JWT; per-tool CEL authorization and per-caller rate limits; token budgets
on `/v1` that survive E2E re-runs; measure a clean kagent install; CI on a Linux runner (ask first); Keycloak
with an external PostgreSQL and TLS; hosted-LLM kagent (needs the owner's API key); a larger local model for
tool calling; external databases.

## Rules for the next agent

- Use the official docs: <https://agentgateway.dev/docs/kubernetes/latest/> and <https://aregistry.ai/docs/>. Check the
  CRD fields on the installed version (`kubectl explain`) before writing a policy.
- Never read, print, log or commit secrets. Refer to Secrets by name.
- Prove changes by running `up.sh` and both `e2e.sh` profiles; quote the check counts and exit codes.
- Keep `up.sh` and `e2e.sh` idempotent and re-runnable on the existing cluster.
