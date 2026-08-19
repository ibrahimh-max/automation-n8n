#!/usr/bin/env bash
set -a
source .env
set +a
export NODE_FUNCTION_ALLOW_BUILTIN=fs,path
export N8N_BLOCK_ENV_ACCESS_IN_NODE=false
exec npx n8n start
