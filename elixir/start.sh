#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

export PATH="$HOME/.local/bin:$HOME/node_modules/.bin:$PATH"
export GITHUB_TOKEN="${GITHUB_TOKEN:-$(gh auth token 2>/dev/null)}"

if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

mix escript.build

exec ./bin/symphony WORKFLOW.md --i-understand-that-this-will-be-running-without-the-usual-guardrails "$@"
