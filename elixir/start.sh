#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

export PATH="$HOME/.local/bin:$HOME/node_modules/.bin:$PATH"

mix escript.build

exec ./bin/symphony WORKFLOW.md --i-understand-that-this-will-be-running-without-the-usual-guardrails "$@"
