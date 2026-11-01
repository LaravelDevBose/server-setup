#!/usr/bin/env bash
# Bootstrap a fresh Ubuntu/Debian VPS as a GitHub Actions self-hosted runner. Safe to re-run.
#
#   sudo REPO_URL=https://github.com/OWNER/REPO GH_PAT=ghp_xxx RUNNER_LABELS=prod ./setup-runner.sh
#
# Auth, pick one:
#   GH_PAT        PAT with repo admin rights (classic: "repo"; fine-grained: Administration r/w).
#                 Script fetches a fresh registration token itself. Best for rebuilds.
#   RUNNER_TOKEN  One-time token from Settings > Actions > Runners > New (expires in ~1h).
# Optional: RUNNER_DIR (one dir per runner; use different dirs to run several), RUNNER_USER (default runner; existing user is reused), RUNNER_NAME (default hostname), RUNNER_LABELS (comma list), NETWORKS (default "proxy bcs-net").
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo"; exit 1; }
: "${REPO_URL:?set REPO_URL=https://github.com/OWNER/REPO (or https://github.com/ORG for org runner)}"
REPO_URL=${REPO_URL%/}
RUNNER_NAME=${RUNNER_NAME:-$(hostname)}
RUNNER_LABELS=${RUNNER_LABELS:-}
NETWORKS=${NETWORKS-proxy bcs-net}
RUNNER_USER=${RUNNER_USER:-runner}
DIR=${RUNNER_DIR:-/home/$RUNNER_USER/actions-runner}

# 1. Docker
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh

# 2. Non-root runner user (docker group = can deploy)
id "$RUNNER_USER" >/dev/null 2>&1 || adduser --disabled-password --gecos "" "$RUNNER_USER"
usermod -aG docker "$RUNNER_USER"

# 3. Shared docker networks used by the stacks
for n in $NETWORKS; do docker network inspect "$n" >/dev/null 2>&1 || docker network create "$n"; done

# 4. Download runner (latest release, matching CPU arch)
case "$(uname -m)" in x86_64) ARCH=x64;; aarch64|arm64) ARCH=arm64;; *) echo "unsupported arch"; exit 1;; esac
if [ ! -x "$DIR/config.sh" ]; then
  json=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest)   # no "curl | grep -m1": pipefail + SIGPIPE
  VER=$(sed -nE 's/.*"tag_name": *"v([^"]+)".*/\1/p' <<<"$json" | head -n1)
  [ -n "$VER" ] || { echo "could not detect runner version"; exit 1; }
  sudo -u "$RUNNER_USER" mkdir -p "$DIR"
  curl -fsSL "https://github.com/actions/runner/releases/download/v${VER}/actions-runner-linux-${ARCH}-${VER}.tar.gz" | sudo -u "$RUNNER_USER" tar xz -C "$DIR"
  "$DIR/bin/installdependencies.sh"
fi

# 5. Register (skip if already configured)
if [ ! -f "$DIR/.runner" ]; then
  if [ -z "${RUNNER_TOKEN:-}" ]; then
    : "${GH_PAT:?set GH_PAT or RUNNER_TOKEN}"
    path=${REPO_URL#https://github.com/}
    case "$path" in */*) api="repos/$path";; *) api="orgs/$path";; esac
    json=$(curl -fsSL -X POST -H "Authorization: Bearer $GH_PAT" -H "Accept: application/vnd.github+json" \
      "https://api.github.com/$api/actions/runners/registration-token")
    RUNNER_TOKEN=$(sed -nE 's/.*"token": *"([^"]+)".*/\1/p' <<<"$json" | head -n1)
    [ -n "$RUNNER_TOKEN" ] || { echo "could not get registration token (check PAT permission)"; exit 1; }
  fi
  # --replace: takes over the stale "offline" entry left by a destroyed server with the same name
  sudo -u "$RUNNER_USER" "$DIR/config.sh" --unattended --replace --url "$REPO_URL" --token "$RUNNER_TOKEN" \
    --name "$RUNNER_NAME" ${RUNNER_LABELS:+--labels "$RUNNER_LABELS"}
fi

# 6. Service (starts on boot)
cd "$DIR"
./svc.sh status >/dev/null 2>&1 || ./svc.sh install "$RUNNER_USER"
./svc.sh start || true
./svc.sh status | head -5
echo "Done. Runner '$RUNNER_NAME' should show Idle at $REPO_URL/settings/actions/runners"
