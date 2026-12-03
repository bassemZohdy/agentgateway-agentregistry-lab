# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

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
