#!/usr/bin/env bash
# Register this Codespace as a self-hosted GitHub Actions runner with label `agent-runner`.
# Idempotent: safe to run on every postCreate and postStart.
set -euo pipefail

RUNNER_DIR="$HOME/actions-runner"
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set (Codespaces sets it automatically)}"
LABEL="agent-runner"
RUNNER_NAME="codespace-$(hostname | tr '[:upper:]' '[:lower:]')"

if pgrep -f "Runner.Listener" >/dev/null; then
  echo "[setup-runner] Runner already alive — nothing to do."
  exit 0
fi

if [[ ! -f "$RUNNER_DIR/config.sh" ]]; then
  echo "[setup-runner] Installing actions runner..."
  mkdir -p "$RUNNER_DIR"
  cd "$RUNNER_DIR"
  V=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed 's/^v//')
  curl -fsSL "https://github.com/actions/runner/releases/download/v${V}/actions-runner-linux-x64-${V}.tar.gz" | tar xz
fi

cd "$RUNNER_DIR"

if [[ ! -f "$RUNNER_DIR/.runner" ]]; then
  echo "[setup-runner] Registering runner with $REPO as $RUNNER_NAME (label: $LABEL)..."
  REG_TOKEN=$(GH_TOKEN="${RUNNER_REG_PAT:?RUNNER_REG_PAT must be set as a Codespace secret}" \
    gh api -X POST "repos/$REPO/actions/runners/registration-token" --jq .token)
  ./config.sh \
    --url "https://github.com/$REPO" \
    --token "$REG_TOKEN" \
    --labels "$LABEL" \
    --name "$RUNNER_NAME" \
    --unattended --replace
fi

echo "[setup-runner] Starting runner (log: $HOME/runner.log)..."
nohup ./run.sh > "$HOME/runner.log" 2>&1 &
echo "[setup-runner] Done. PID: $!"
