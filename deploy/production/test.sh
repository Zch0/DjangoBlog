#!/usr/bin/env bash
# Integration test for a disposable GitHub-hosted runner. No SSH or GHCR access.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${CI_RUNNER_KIND:-} == github-hosted ]]
[[ -z $(docker ps -aq --filter label=com.docker.compose.project=djangoblog) ]]
[[ -z $(docker volume ls -q --filter name=^djangoblog_) ]]
docker run --rm --entrypoint sh djangoblog-ci:candidate -ec '
    test ! -f .env && test ! -f db.sqlite3 && test ! -d deploy/k8s && test -x deploy/entrypoint.sh
'
root=$(mktemp -d /tmp/djangoblog-ci.XXXXXXXX)
candidate() {
    local dir="$root/releases/$1"
    mkdir -p "$dir"
    cp deploy/production/{compose.yaml,compose.sh,nginx.conf,deploy.sh} "$dir"
}
deploy() {
    printf '%s\n' "djangoblog-ci:$2" blog.example.org ci |
        bash "$root/releases/$1/deploy.sh"
}
compose() { "$root/current/compose.sh" "$@"; }
request() { curl -fsS -H 'Host: blog.example.org' "http://127.0.0.1:8000$1"; }

candidate first
deploy first candidate
[[ $(stat -c %a "$root/.env") == 600 ]]
cp "$root/.env" "$root/initial.env"
compose exec -T web python manage.py shell -c '
from pathlib import Path
from accounts.models import BlogUser
from blog.models import Article, Category
from django.contrib.sites.models import Site
assert Site.objects.get_current().domain == "blog.example.org"
assert not BlogUser.objects.exists()
user = BlogUser.objects.create(username="test")
category = Category.objects.create(name="test")
Article.objects.create(title="Persistent article", body="test", author=user, category=category)
for path in ["uploads/test.txt", "static/avatar/test.txt", "static/image/test.txt", "static/files/test.txt", "whoosh_index/test.txt"]:
    file = Path(path)
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text("persistent")
'

# An unavailable candidate must not interrupt the active release.
candidate missing
if deploy missing nonexistent; then exit 1; fi
request /health/ >/dev/null
[[ "$root/current" -ef "$root/releases/first" ]]

docker tag djangoblog-ci:candidate djangoblog-ci:second
candidate second
deploy second second
cmp "$root/initial.env" "$root/.env"
[[ "$root/current" -ef "$root/releases/second" && "$root/previous" -ef "$root/releases/first" ]]
gzip -t "$root"/backups/*-second.sql.gz
compose exec -T web python manage.py shell -c '
from pathlib import Path
from blog.models import Article
assert Article.objects.get(title="Persistent article").author.username == "test"
assert Path("whoosh_index/test.txt").read_text() == "persistent"
'
for path in /media /static/avatar /static/image /static/files; do
    [[ $(request "$path/test.txt") == persistent ]]
done

# Fail only the candidate's health check. The old release must recover.
candidate broken
sed -i '/listen 80;/a\    location = /health/ { return 503; }' "$root/releases/broken/nginx.conf"
if HEALTH_TIMEOUT=20 deploy broken candidate; then exit 1; fi
[[ "$root/current" -ef "$root/releases/second" ]]
request /health/ >/dev/null
[[ $(request /media/test.txt) == persistent ]]
bash "$root/previous/deploy.sh" rollback
[[ "$root/current" -ef "$root/releases/first" ]]
request /health/ >/dev/null
cmp "$root/initial.env" "$root/.env"

# Verify that a failed migration blocks automatic rollback and further updates.
candidate migration
leaf=$(compose exec -T web python manage.py shell --verbosity 0 -c '
from django.db.migrations.loader import MigrationLoader
print(MigrationLoader(None).graph.leaf_nodes("blog")[0][1])' | tail -n 1)
[[ $leaf =~ ^[a-zA-Z0-9_]+$ ]]
cat > "$root/releases/migration/failed_migration.py" <<PY
from django.db import migrations

class Migration(migrations.Migration):
    dependencies = [('blog', '$leaf')]
    operations = [migrations.RunSQL('SELECT * FROM deliberately_missing_table')]
PY
sed -i '/- logs:\/code\/djangoblog\/logs/a\      - ./failed_migration.py:/code/djangoblog/blog/migrations/9999_failed.py:ro' \
    "$root/releases/migration/compose.yaml"
if deploy migration second; then exit 1; fi
[[ -s "$root/migration-pending" && "$root/current" -ef "$root/releases/first" ]]
[[ -z $(compose ps -q --status running web nginx) ]]
gzip -t "$root"/backups/*-migration.sql.gz
candidate blocked
if deploy blocked second; then exit 1; fi
[[ ! -e "$root/releases/blocked/release.env" ]]
echo '首次部署、持久化、更新、回滚和迁移保护验证通过。'
