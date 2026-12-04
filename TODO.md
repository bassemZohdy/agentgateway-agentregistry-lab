# TODO

- [ ] Enrich the external agent's catalog record with its Agent Card (skills, capabilities, service
      endpoint). agentregistry 0.4.0 accepts a source-less `Agent` metadata record, but has no field
      for a live endpoint or a card URL (asymmetric with `MCPServer.spec.remote.url`), and no A2A
      card import (the A2A curated-registry API is still an open proposal, a2aproject/A2A#741).
      Revisit with a newer agentregistry or Solo Enterprise (running-agent inventory).
- [ ] Auth for `/v1` (API key or JWT). Not built on purpose: the kagent profile calls `/api`, and the lab's clients are in
      the cluster. Revisit if `/v1` is exposed outside the cluster.
- [ ] Token budgets on the LLM route `/v1` (`rateLimit.local[].tokens`) that stay re-runnable: a `Minutes` or `Hours`
      window stays drained across E2E re-runs. Decide how the E2E resets or waits for the window first.
- [ ] Keycloak with an external PostgreSQL, TLS and a production start (`start build` / `start --optimized`), instead of
      dev mode with H2 and HTTP.
- [ ] Decide whether the open `/mcp` route should move behind the Keycloak JWT (the registry and kagent use it).
- [ ] Per-tool authorization with CEL (`traffic.authorization`, `mcp.methodName`, tool name, for example `mcp.tool.name`),
      and per-caller rate limits (`rateLimit.local[].key`, for example `jwt.sub`).
- [ ] Global rate limiting with an Envoy rate limit service and Redis, for per-tool quotas across replicas.
- [ ] Measure a clean kagent install from an empty Docker image cache and record it in the README.
- [ ] Add CI that runs `scripts/up.sh` and `scripts/e2e.sh` (core and kagent) on a Linux runner.
- [ ] Run kagent with a hosted LLM provider (needs an API key from the user; kagent v0.10.x only).
- [ ] Evaluate a larger local model for reliable tool calling (`llama3.2:1b` or bigger) and update the README.
- [ ] Registry deploy-to-runtime: deploy a published agent or MCP server to the kagent runtime.
- [ ] Replace the bundled PostgreSQL (kagent and agentregistry) with external databases for anything beyond
      local evaluation (both charts print a bundled-database warning).
