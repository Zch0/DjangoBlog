#!/usr/bin/env bash
# Exercise secret parsing without contacting GitHub or a deployment target.
set -euo pipefail
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
ssh-keygen -q -t ed25519 -N '' -f "$fixture/client"
ssh-keygen -q -t ed25519 -N '' -f "$fixture/host"
export GITHUB_REPOSITORY=example/djangoblog GITHUB_ACTOR=ci GH_TOKEN=test-token
export GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export APP_IMAGE PRODUCTION_KNOWN_HOSTS PRODUCTION_SSH_KEY
APP_IMAGE="ghcr.io/example/djangoblog@sha256:$(printf '%064d' 1)"
export PRODUCTION_HOST=ssh.example.invalid PRODUCTION_USER=deploy PRODUCTION_PORT=2222
export PRODUCTION_DOMAIN=blog.example.invalid
host_pub=$(cat "$fixture/host.pub")
PRODUCTION_KNOWN_HOSTS="[$PRODUCTION_HOST]:2222 $host_pub"

gh() { echo "$GITHUB_SHA"; }
ssh() {
    [[ $* == *StrictHostKeyChecking=yes* && $* != *"$GH_TOKEN"* ]] || return 1
    local target=$PRODUCTION_HOST hosts
    if [[ $PRODUCTION_PORT != 22 ]]; then target="[$PRODUCTION_HOST]:$PRODUCTION_PORT"; fi
    for arg in "$@"; do
        if [[ $arg == UserKnownHostsFile=* ]]; then hosts=${arg#*=}; fi
    done
    grep -Fq "$target ssh-ed25519 $EXPECTED_KEY" "$hosts" || return 1
    case ${!#} in
        *'tar -xf'*) tar -tf - >/dev/null ;;
        *'bash deploy.sh'*) [[ $(tail -n 1) == "$GH_TOKEN" ]] ;;
        *) return 1 ;;
    esac
}
export -f gh ssh
export EXPECTED_KEY
EXPECTED_KEY=$(awk '{print $2}' "$fixture/host.pub")

PRODUCTION_SSH_KEY=$(sed 's/$/\r/' "$fixture/client")
bash deploy/production/publish.sh
PRODUCTION_SSH_KEY=$(awk '{printf "%s\\n", $0}' "$fixture/client")
bash deploy/production/publish.sh
if PRODUCTION_PORT=22 bash deploy/production/publish.sh 2>"$fixture/error"; then exit 1; fi
grep -q '::error::PRODUCTION_KNOWN_HOSTS' "$fixture/error"
PRODUCTION_KNOWN_HOSTS=$host_pub
bash deploy/production/publish.sh
PRODUCTION_PORT=22 bash deploy/production/publish.sh
if PRODUCTION_KNOWN_HOSTS='ssh-ed25519 invalid' bash deploy/production/publish.sh 2>"$fixture/error"; then exit 1; fi
grep -q '::error::PRODUCTION_KNOWN_HOSTS' "$fixture/error"
if PRODUCTION_SSH_KEY=invalid bash deploy/production/publish.sh 2>"$fixture/error"; then exit 1; fi
grep -q '::error::PRODUCTION_SSH_KEY' "$fixture/error"
