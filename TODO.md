# TODO

- [ ] Gateway policies for the LLM route `/v1`: token limits (`rateLimit.local[].tokens`) and prompt guards
      (the docs have guardrail examples). Auth for `/v1` needs a decision: the kagent profile calls `/api`, not `/v1`.
- [ ] JWT/OIDC authentication for MCP (`traffic.jwtAuthentication`), as a second option next to the API key on
      `/mcp-secure`. Decide whether the open `/mcp` route should move behind auth (the registry and kagent use it).
- [ ] Per-tool authorization with CEL (`traffic.authorization`, `mcp.methodName`, tool name) and per-caller rate
      limits (`rateLimit.local[].key`, for example `jwt.sub`).
- [ ] Global rate limiting with an Envoy rate limit service and Redis, for per-tool quotas across replicas.
- [ ] Measure a clean kagent install from an empty Docker image cache and record it in the README.
- [ ] Add CI that runs `scripts/up.sh` and `scripts/e2e.sh` (core and kagent) on a Linux runner.
- [ ] Run kagent with a hosted LLM provider (needs an API key from the user; kagent v0.10.x only).
- [ ] Evaluate a larger local model for reliable tool calling (`llama3.2:1b` or bigger) and update the README.
- [ ] Registry deploy-to-runtime: deploy a published agent or MCP server to the kagent runtime.
- [ ] Replace the bundled PostgreSQL (kagent and agentregistry) with external databases for anything beyond
      local evaluation (both charts print a bundled-database warning).
