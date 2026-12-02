#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ -f config/.env ]]; then
  # Configuration is trusted shell syntax; keep it out of command output.
  source config/.env
fi

: "${DEPLOY_HOST:?Set DEPLOY_HOST in config/.env or the environment}"
: "${DEPLOY_SSH_KEY:?Set DEPLOY_SSH_KEY in config/.env or the environment}"
: "${DEPLOY_PATH:?Set DEPLOY_PATH in config/.env or the environment}"
[[ -f config/.env ]] || { echo 'config/.env is required for deployment' >&2; exit 1; }
DEPLOY_PORT=${DEPLOY_PORT:-22}
DEPLOY_PM2_NAME=${DEPLOY_PM2_NAME:-local-socket-codex-bridge}
DEPLOY_NODE_BIN=${DEPLOY_NODE_BIN:-/opt/node-v24.23.0-linux-x64/bin}
[[ $DEPLOY_HOST =~ ^[a-zA-Z0-9_.@-]+$ && $DEPLOY_HOST != -* ]] || { echo 'Invalid DEPLOY_HOST' >&2; exit 1; }
[[ $DEPLOY_PORT =~ ^[0-9]+$ ]] || { echo 'Invalid DEPLOY_PORT' >&2; exit 1; }
for value in "$DEPLOY_PATH" "$DEPLOY_NODE_BIN"; do
  [[ $value =~ ^/[a-zA-Z0-9_./-]+$ && $value != / && $value != *..* ]] || { echo 'Invalid remote path' >&2; exit 1; }
done
[[ $DEPLOY_PM2_NAME =~ ^[a-zA-Z0-9_.-]+$ && $DEPLOY_PM2_NAME != -* ]] || { echo 'Invalid PM2 name' >&2; exit 1; }
[[ -f $DEPLOY_SSH_KEY ]] || { echo 'SSH key not found' >&2; exit 1; }

ssh_cmd=(ssh -i "$DEPLOY_SSH_KEY" -p "$DEPLOY_PORT" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "$DEPLOY_HOST")
archive=$(mktemp "${TMPDIR:-/tmp}/agent-socket-deploy.XXXXXX")
trap 'rm -f "$archive"' EXIT
git ls-files -z --cached --others --exclude-standard -- package.json package-lock.json server public |
  COPYFILE_DISABLE=1 tar -cf "$archive" --null -T - \
    --exclude '*/.env' --exclude '*/.env.*' --exclude '*/.npmrc' \
    --exclude '*/.ssh/*' --exclude '*/id_rsa' --exclude '*/id_ed25519' --exclude '*/id_ecdsa' \
    --exclude '*.pem' --exclude '*.key' --exclude '*.p12' --exclude '*.pfx' \
    --exclude '*.token' --exclude '*.secret' --exclude '*/credentials*.json' --exclude '*/secrets*.json'
remote_stage=$("${ssh_cmd[@]}" 'mktemp -d /tmp/agent-socket-deploy.XXXXXXXX')
[[ $remote_stage =~ ^/tmp/agent-socket-deploy\.[a-zA-Z0-9]+$ ]] || { echo 'Invalid staging directory' >&2; exit 1; }
trap 'rm -f "$archive"; "${ssh_cmd[@]}" "rm -rf -- $remote_stage" >/dev/null 2>&1 || true' EXIT
"${ssh_cmd[@]}" "cat > $remote_stage/release.tar" < "$archive"
"${ssh_cmd[@]}" "umask 077; cat > $remote_stage/config.env" < config/.env
"${ssh_cmd[@]}" bash -s -- "$remote_stage" "$DEPLOY_PATH" "$DEPLOY_PM2_NAME" "$DEPLOY_NODE_BIN" <<'REMOTE'
set -euo pipefail
stage=$1 target=$2 service=$3 node_bin=$4
export PATH="$node_bin:$PATH"
[[ -x "$node_bin/node" && -x "$node_bin/npm" && -d "$target" ]]
pm2 describe "$service" >/dev/null
mkdir "$stage/release"
tar -xf "$stage/release.tar" -C "$stage/release"
cd "$stage/release"
npm ci --omit=dev --ignore-scripts --no-audit --no-fund
node --check server/index.js
node --check server/codex-rpc-client.js
backup=$(mktemp -d "${target%/*}/agent-socket-backup.XXXXXXXX")
for item in server public package.json package-lock.json node_modules; do
  if [[ -e "$target/$item" ]]; then cp -a "$target/$item" "$backup/"; fi
done
if [[ -f "$target/config/.env" ]]; then
  mkdir -p "$backup/config"
  cp -p "$target/config/.env" "$backup/config/.env"
fi
rollback() {
  status=$?
  if (( status != 0 )); then
    echo "Deployment failed; restoring backup $backup" >&2
    for item in server public package.json package-lock.json node_modules; do
      if [[ -e "$backup/$item" ]]; then rm -rf "$target/$item"; cp -a "$backup/$item" "$target/"; fi
    done
    if [[ -f "$backup/config/.env" ]]; then
      mkdir -p "$target/config"
      cp -p "$backup/config/.env" "$target/config/.env"
    else
      rm -f "$target/config/.env"
    fi
    pm2 restart "$service" >/dev/null || true
  fi
}
trap rollback EXIT
cp -a server/. "$target/server/"
cp -a public/. "$target/public/"
cp package.json package-lock.json "$target/"
mkdir -p "$target/config"
install -m 600 "$stage/config.env" "$target/config/.env"
rm -rf "$target/node_modules"
cp -a node_modules "$target/"
pm2 restart "$service"
for attempt in {1..20}; do
  if curl -fsS --max-time 2 http://127.0.0.1:8787/api/health >/dev/null; then
    echo "Deployment complete; backup: $backup"
    exit 0
  fi
  sleep 1
done
echo 'Service health check failed' >&2
exit 1
REMOTE
