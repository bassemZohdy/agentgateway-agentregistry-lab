# The lab's registry-owned demo agent: a minimal A2A v0.3 echo server that conforms to what the
# agentregistry deploy flow expects — serves the Agent Card at /.well-known/agent-card.json on
# port 8080 (the readiness probe path the registry generates) and answers JSON-RPC message/send.
import time

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

CARD = {
    "name": "Registry-Owned Echo Agent",
    "description": "Echo A2A agent deployed by agentregistry (agw-registry lab)",
    "url": "http://localhost:8080",
    "version": "0.1.0",
    "protocolVersion": "0.3.0",
    "capabilities": {"streaming": False},
    "defaultInputModes": ["text"],
    "defaultOutputModes": ["text"],
    "skills": [
        {
            "id": "echo",
            "name": "Echo",
            "description": "Echoes the input text back",
            "tags": ["echo"],
        }
    ],
}

app = FastAPI()


@app.get("/.well-known/agent-card.json")
def agent_card():
    return JSONResponse(CARD)


@app.post("/")
async def rpc(req: Request):
    body = await req.json()
    rid = body.get("id", "1")
    method = body.get("method", "")
    params = body.get("params", {})
    message = params.get("message", params) if isinstance(params, dict) else {}
    text = ""
    if isinstance(message, dict):
        for part in message.get("parts", []):
            value = part.get("text", "")
            if isinstance(value, str):
                text += value
    if method not in ("message/send", "tasks/send"):
        return JSONResponse(
            {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "method not found"}}
        )
    reply = {
        "jsonrpc": "2.0",
        "id": rid,
        "result": {
            "id": rid,
            "status": {
                "state": "completed",
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "message": {
                    "role": "agent",
                    "parts": [{"kind": "text", "text": f"registry-owned echo: {text}"}],
                },
            },
        },
    }
    return JSONResponse(reply)
