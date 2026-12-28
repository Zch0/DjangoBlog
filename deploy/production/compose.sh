#!/usr/bin/env bash
set -euo pipefail
cd -P -- "$(dirname -- "$0")"
# The release and server files are authoritative, including on manual rollback.
unset APP_IMAGE RELEASE_ID DJANGO_SITE_DOMAIN DJANGO_SECRET_KEY DJANGO_MYSQL_PASSWORD MYSQL_ROOT_PASSWORD
exec docker compose --project-name djangoblog --env-file ../../.env \
    --env-file release.env -f compose.yaml "$@"
