FROM node:26.12.1-slim
RUN apt-get update && apt-get install -y --no-install-recommends git jq shellcheck ca-certificates && rm -rf /var/lib/apt/lists/*
