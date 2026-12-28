#!/usr/bin/env bash
# Runs on the GitHub runner with a read-only packages token.
set -euo pipefail
umask 077

head_sha=$(gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/master" --jq '.object.sha')
if [[ $head_sha != "$GITHUB_SHA" ]]; then
    echo 'master 已更新，跳过旧版本。'
    exit 0
fi

: "${PRODUCTION_SSH_KEY:?}" "${PRODUCTION_KNOWN_HOSTS:?}" "${GH_TOKEN:?}"
invalid() { echo "::error::请检查 $1 的配置" >&2; exit 1; }
[[ $PRODUCTION_USER =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || invalid PRODUCTION_USER
[[ $PRODUCTION_HOST =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || invalid PRODUCTION_HOST
[[ $PRODUCTION_PORT =~ ^[0-9]{1,5}$ ]] || invalid PRODUCTION_PORT
[[ $PRODUCTION_DOMAIN =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ ]] || invalid PRODUCTION_DOMAIN
[[ $APP_IMAGE == "ghcr.io/${GITHUB_REPOSITORY,,}@"* && $APP_IMAGE =~ @sha256:[0-9a-f]{64}$ ]] || invalid APP_IMAGE
release="$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$GITHUB_SHA"
[[ $release =~ ^[0-9]+-[0-9]+-[0-9a-f]{40}$ ]]

keys=$(mktemp -d)
trap 'rm -rf -- "$keys"' EXIT
printf '%s\n' "$PRODUCTION_SSH_KEY" > "$keys/id"
printf '%s\n' "$PRODUCTION_KNOWN_HOSTS" > "$keys/known_hosts"
remote=(ssh -T -p "$PRODUCTION_PORT" -i "$keys/id" -o BatchMode=yes -o IdentitiesOnly=yes
    -o ConnectTimeout=20 -o ServerAliveInterval=30 -o StrictHostKeyChecking=yes
    -o "UserKnownHostsFile=$keys/known_hosts" "$PRODUCTION_USER@$PRODUCTION_HOST")

dest="/opt/djangoblog/releases/$release"
tar -C deploy/production -cf - compose.yaml compose.sh deploy.sh nginx.conf |
    "${remote[@]}" "set -eu; umask 077; mkdir -p /opt/djangoblog/releases; mkdir '$dest'; tar -xf - -C '$dest'"

# Send the short-lived token only via stdin, never in the remote command line.
printf '%s\n' "$APP_IMAGE" "$PRODUCTION_DOMAIN" "$GITHUB_ACTOR" "$GH_TOKEN" |
    "${remote[@]}" "cd '$dest' && bash deploy.sh"
