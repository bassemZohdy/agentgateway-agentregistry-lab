# TODO

- [ ] Add an `AgentgatewayPolicy` for authentication and rate limiting on `/mcp` and `/v1` (the
      docs have guardrail and JWT examples; the lab has none).
- [ ] Measure a clean kagent install from an empty Docker image cache and record it in the README.
- [ ] Add CI that runs `scripts/up.sh` and `scripts/e2e.sh` (core and kagent) on a Linux runner.
- [ ] Run kagent with a hosted LLM provider (needs an API key from the user; kagent v0.10.x only).
- [ ] Evaluate a larger local model for reliable tool calling (`llama3.2:1b` or bigger) and update the README.
- [ ] Registry deploy-to-runtime: deploy a published agent or MCP server to the kagent runtime.
- [ ] Replace the bundled PostgreSQL (kagent and agentregistry) with external databases for anything beyond
      local evaluation (both charts print a bundled-database warning).
