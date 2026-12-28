#!/usr/bin/env bash
# Run from a freshly transferred releases/<id> directory. Never source .env.
set -euo pipefail
umask 077
cd -P -- "$(dirname -- "$0")"
release=$PWD
id=${release##*/}
root=$(cd ../.. && pwd -P)
[[ $release == "$root/releases/$id" && $id =~ ^[a-zA-Z0-9_-]+$ && -w $root ]]
exec 9>"$root/deploy.lock"
flock -n 9 || { echo '已有部署正在进行。' >&2; exit 1; }

fail() { echo "$*" >&2; exit 1; }
for tool in docker curl gzip openssl; do
    command -v "$tool" >/dev/null || fail "缺少 $tool"
done
docker compose version
docker info >/dev/null
[[ $(df -Pk "$root" | awk 'END {print $4}') -ge 1048576 ]] || fail '部署目录可用空间不足 1 GiB。'
[[ ! -e "$root/migration-pending" ]] || fail '上次数据库迁移未确认，请先检查备份和数据库。'
old=
if [[ -L "$root/current" ]]; then
    old=$(readlink -e "$root/current")
    [[ -f "$old/release.env" && $old != "$release" ]] || fail '当前版本记录无效或版本重复。'
fi

# A missing secret file or volume on an existing installation must not silently
# initialize an empty blog with new credentials.
volumes=$(docker volume ls --format '{{.Name}}')
if [[ -n $old ]]; then
    for volume in mysql uploads user_static whoosh; do
        grep -Fxq "djangoblog_$volume" <<< "$volumes" || fail "缺少持久卷 djangoblog_$volume"
    done
fi
if [[ ! -f "$root/.env" ]]; then
    if [[ -n $old ]] || grep -Fxq djangoblog_mysql <<< "$volumes"; then
        fail '请恢复原始 .env。'
    fi
    secret=$(openssl rand -hex 48)
    password=$(openssl rand -hex 32)
    root_password=$(openssl rand -hex 32)
    printf 'DJANGO_SECRET_KEY=%s\nDJANGO_MYSQL_PASSWORD=%s\nMYSQL_ROOT_PASSWORD=%s\n' \
        "$secret" "$password" "$root_password" > "$root/.env.new"
    mv "$root/.env.new" "$root/.env"
fi
chmod 600 "$root/.env"
mkdir -p "$root/backups"

# Keep registry credentials out of the server's persistent Docker config.
DOCKER_CONFIG=$(mktemp -d)
export DOCKER_CONFIG
interrupted=false
finish() {
    local result=$?
    trap - EXIT
    if [[ $interrupted == true ]]; then
        echo '发布失败，正在检查恢复条件。' >&2
        ./compose.sh stop nginx web || true
        if [[ -f "$root/migration-pending" ]]; then
            echo '数据库可能已改变，保持停机。请核查迁移和备份，禁止自动覆盖数据。' >&2
        elif [[ -n $old ]]; then
            echo "恢复上一版本 ${old##*/}" >&2
            if ! start_and_check "$old"; then
                echo '旧版健康检查失败，请立即检查服务。' >&2
            fi
        fi
    fi
    rm -rf -- "$DOCKER_CONFIG"
    exit "$result"
}
trap finish EXIT

manage() {
    local dir=$1
    shift
    "$dir/compose.sh" run --rm -T --no-deps --entrypoint python web manage.py "$@"
}

probe() {
    local domain=$1 body asset
    local -a request=(curl -fs --max-time 5 -H "Host: $domain")
    "${request[@]}" http://127.0.0.1:8000/health/ | grep -Eq '"status":[[:space:]]*"healthy"' || return 1
    body=$("${request[@]}" http://127.0.0.1:8000/) || return 1
    [[ $body =~ /static/blog/dist/js/main-[a-zA-Z0-9_-]+\.js ]] || return 1
    asset=${BASH_REMATCH[0]}
    "${request[@]}" "http://127.0.0.1:8000$asset" -o /dev/null
}

start_and_check() {
    local dir=$1 domain deadline
    domain=$(sed -n 's/^DJANGO_SITE_DOMAIN=//p' "$dir/release.env") || return 1
    # Synchronize Django Sites and invalidate the dedicated Redis cache on
    # both deployment and rollback, including after a domain change.
    manage "$dir" shell -c '
from django.conf import settings
from django.contrib.sites.models import Site
from django.core.cache import cache
Site.objects.filter(pk=settings.SITE_ID).update(domain=settings.SITE_DOMAIN)
cache.clear()' || return 1
    "$dir/compose.sh" up -d --no-deps --force-recreate web nginx || return 1
    deadline=$((SECONDS + ${HEALTH_TIMEOUT:-300}))
    until probe "$domain"; do
        if (( SECONDS >= deadline )); then
            "$dir/compose.sh" ps >&2
            return 1
        fi
        sleep 3
    done
}

case ${1:-deploy} in
    rollback)
        [[ -n $old && $release -ef "$root/previous" && ! -f "$old/schema-changed" ]] ||
            fail '仅允许回滚至相邻且数据库结构兼容的版本。'
        image=$(sed -n 's/^APP_IMAGE=//p' release.env)
        docker image inspect "$image" >/dev/null
        docker volume inspect "djangoblog_assets_$id" >/dev/null
        ;;
    deploy)
        IFS= read -r image
        IFS= read -r domain
        IFS= read -r actor
        [[ $domain =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ ]] || fail '域名格式不正确。'
        [[ ! -e release.env ]] || fail '请使用全新的发布目录。'
        if [[ $image =~ ^ghcr\.io/[a-z0-9._-]+/djangoblog@sha256:[0-9a-f]{64}$ ]]; then
            docker login ghcr.io --username "$actor" --password-stdin
            docker pull "$image"
        elif [[ $image =~ ^djangoblog-ci:[a-z]+$ && $root == /tmp/djangoblog-ci.* ]]; then
            # Isolated CI on a disposable runner uses an already loaded image.
            docker image inspect "$image" >/dev/null
        else
            fail '需要 GHCR 镜像摘要。'
        fi
        printf 'APP_IMAGE=%s\nDJANGO_SITE_DOMAIN=%s\nRELEASE_ID=%s\n' "$image" "$domain" "$id" > release.env
        ;;
    *) fail '未知部署命令。' ;;
esac

./compose.sh config --quiet
./compose.sh pull --policy missing db redis nginx
./compose.sh up -d --no-recreate --wait --wait-timeout 150 db redis
interrupted=true
if [[ -n $old ]]; then
    "$old/compose.sh" stop nginx web
    backup="$root/backups/$(date -u +%Y%m%dT%H%M%SZ)-$id.sql.gz"
    # The database container expands its own environment variables.
    # shellcheck disable=SC2016
    ./compose.sh exec -T db sh -ec '
        MYSQL_PWD="$MYSQL_PASSWORD" exec mysqldump --single-transaction --no-tablespaces \
            --set-gtid-purged=OFF -u "$MYSQL_USER" "$MYSQL_DATABASE"' | gzip > "$backup.part"
    gzip -t "$backup.part"
    mv "$backup.part" "$backup"
fi

if [[ ${1:-deploy} == deploy ]]; then
    if ! manage "$release" migrate --check --noinput; then
        # Distinguish pending migrations from a failed DB connection or import.
        manage "$release" migrate --plan --noinput
        # MySQL DDL can commit even if a later migration fails. Only automatic
        # application rollback across an unchanged schema is safe.
        echo "$id" > "$root/migration-pending"
        touch schema-changed
        manage "$release" migrate --noinput
    fi
    manage "$release" collectstatic --noinput
    manage "$release" compress --force
fi
start_and_check "$release"

if [[ -n $old ]]; then
    ln -sfn "$old" "$root/previous"
fi
ln -sfn "$release" "$root/current.new"
mv -Tf "$root/current.new" "$root/current"
interrupted=false
rm -f "$root/migration-pending"
echo "部署成功 $id"
