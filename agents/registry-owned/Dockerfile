# The lab's registry-owned demo agent image: a minimal A2A v0.3 echo server conforming to what the
# agentregistry deploy flow generates — Agent Card at /.well-known/agent-card.json on port 8080
# (the readiness probe path and port the registry's operator injects) and JSON-RPC message/send.
# Built and pushed to the local kind registry by scripts/up.sh (the lab's single image build).
FROM python:3.13-slim
WORKDIR /app
RUN pip install --no-cache-dir fastapi uvicorn
COPY main.py .
EXPOSE 8080
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8080"]
