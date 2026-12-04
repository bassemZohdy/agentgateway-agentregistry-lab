# The lab's registry-owned demo MCP server: a minimal Streamable HTTP MCP server (the transport the
# agentregistry deploy flow maps to the kagent MCPServer CR httpTransport) exposing one `echo` tool.
# Built and pushed to the local kind registry by scripts/up.sh (the lab's second built image).
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("registry-owned-mcp", host="0.0.0.0", port=8000)


@mcp.tool()
def echo(text: str) -> str:
    """Echo the input text back."""
    return f"registry-owned mcp echo: {text}"


if __name__ == "__main__":
    mcp.run(transport="streamable-http")
