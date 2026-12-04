# The lab's registry-owned demo MCP server image: a minimal Streamable HTTP MCP server (official MCP
# Python SDK / FastMCP) exposing one `echo` tool on port 8000 at /mcp — the transport and path the
# agentregistry deploy flow maps onto the kagent MCPServer CR (httpTransport, targetPort 8000).
# Built and pushed to the local kind registry by scripts/up.sh (the lab's second built image).
FROM python:3.13-slim
WORKDIR /app
RUN pip install --no-cache-dir "mcp[cli]<2"
COPY server.py .
EXPOSE 8000
CMD ["python", "server.py"]
