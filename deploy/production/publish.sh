#!/usr/bin/env bash
# Runs on the GitHub runner with a read-only packages token.
set -euo pipefail
umask 077

head_sha=$(gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/master" --jq '.object.sha')
if [[ $head_sha != "$GITHUB_SHA" ]]; then
    echo 'master 已更新，跳过旧版本。'
    exit 0
fi

: "${GH_TOKEN:?}"
invalid() { echo "::error::请检查 $1 的配置" >&2; exit 1; }
[[ $PRODUCTION_USER =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || invalid PRODUCTION_USER
[[ $PRODUCTION_HOST =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || invalid PRODUCTION_HOST
[[ $PRODUCTION_PORT =~ ^[1-9][0-9]{0,4}$ && $PRODUCTION_PORT -le 65535 ]] || invalid PRODUCTION_PORT
[[ $PRODUCTION_DOMAIN =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ ]] || invalid PRODUCTION_DOMAIN
[[ $APP_IMAGE == "ghcr.io/${GITHUB_REPOSITORY,,}@"* && $APP_IMAGE =~ @sha256:[0-9a-f]{64}$ ]] || invalid APP_IMAGE
release="$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$GITHUB_SHA"
[[ $release =~ ^[0-9]+-[0-9]+-[0-9a-f]{40}$ ]]

keys=$(mktemp -d)
trap 'rm -rf -- "$keys"' EXIT
# GitHub secrets may be pasted with CRLF or literal \n separators.
normalize_lines() {
    printf '%s\n' "$1" | sed 's/\\r\\n/\n/g; s/\\n/\n/g; s/\r$//'
}
normalize_lines "${PRODUCTION_SSH_KEY:-}" > "$keys/id"
unset PRODUCTION_SSH_KEY
if ! ssh-keygen -y -P '' -f "$keys/id" >/dev/null 2>&1; then
    echo '::error::PRODUCTION_SSH_KEY 无法读取。请填写完整、无口令的部署私钥，包含首尾标记。' >&2
    exit 1
fi
host_pattern=$PRODUCTION_HOST
if [[ $PRODUCTION_PORT != 22 ]]; then
    host_pattern="[$PRODUCTION_HOST]:$PRODUCTION_PORT"
fi
# A server's ssh_host_ed25519_key.pub omits the host field. Only add it to
# bare keys. Never change the host binding of existing known_hosts entries.
normalize_lines "${PRODUCTION_KNOWN_HOSTS:-}" | awk -v host="$host_pattern" '
    $1 == "ssh-ed25519" { print host, $1, $2; next }
    { print }
' > "$keys/known_hosts"
unset PRODUCTION_KNOWN_HOSTS
if ! ssh-keygen -F "$host_pattern" -l -f "$keys/known_hosts" >/dev/null 2>&1; then
    echo '::error::PRODUCTION_KNOWN_HOSTS 没有匹配的有效主机公钥。请填写服务器 ssh_host_ed25519_key.pub 的完整内容，或带正确主机和端口的 known_hosts 记录。' >&2
    exit 1
fi
remote=(ssh -T -p "$PRODUCTION_PORT" -i "$keys/id" -o BatchMode=yes -o IdentitiesOnly=yes
    -o ConnectTimeout=20 -o ServerAliveInterval=30 -o StrictHostKeyChecking=yes
    -o "UserKnownHostsFile=$keys/known_hosts" "$PRODUCTION_USER@$PRODUCTION_HOST")

dest="/opt/djangoblog/releases/$release"
tar -C deploy/production -cf - compose.yaml compose.sh deploy.sh nginx.conf |
    "${remote[@]}" "set -eu; umask 077; mkdir -p /opt/djangoblog/releases; mkdir '$dest'; tar -xf - -C '$dest'" 2>"$keys/ssh.log" || {
        result=$?
        case $(<"$keys/ssh.log") in
            *"Host key verification failed"*) reason='服务器主机公钥校验失败，请通过服务器控制台核对 PRODUCTION_KNOWN_HOSTS。' ;;
            *"Permission denied (publickey"*) reason='SSH 登录失败，请核对 PRODUCTION_USER 及其 authorized_keys 中的部署公钥。' ;;
            *"Could not resolve hostname"*|*"connect to host"*) reason='SSH 无法连接，请核对 PRODUCTION_HOST、PRODUCTION_PORT 和防火墙。' ;;
            *) reason='SSH 上传失败，请检查连接及 /opt/djangoblog 目录的写入权限。' ;;
        esac
        cat "$keys/ssh.log" >&2
        echo "::error::$reason" >&2
        exit "$result"
    }

# Send the short-lived token only via stdin, never in the remote command line.
printf '%s\n' "$APP_IMAGE" "$PRODUCTION_DOMAIN" "$GITHUB_ACTOR" "$GH_TOKEN" |
    "${remote[@]}" "cd '$dest' && bash deploy.sh"
