#!/usr/bin/env bash
# Throwaway Postgres (Supabase image) -> apply migrations -> run RLS/queue tests -> remove container.
set -euo pipefail
cd "$(dirname "$0")/../.."
DOCKER="docker ${DOCKER_CONTEXT:+--context $DOCKER_CONTEXT}"
NAME=scout_pgtest_$$; PORT=${SCOUT_TEST_PORT:-54433}
IMAGE=${SCOUT_PG_IMAGE:-public.ecr.aws/supabase/postgres:17.6.1.106}
$DOCKER run -d --rm --name "$NAME" -e POSTGRES_PASSWORD=postgres -p 127.0.0.1:$PORT:5432 "$IMAGE" >/dev/null
trap '$DOCKER stop "$NAME" >/dev/null' EXIT
until $DOCKER exec "$NAME" pg_isready -U postgres -h localhost >/dev/null 2>&1; do sleep 1; done; sleep 5
for f in supabase/migrations/*.sql; do $DOCKER exec -i "$NAME" psql -U postgres -X -q -v ON_ERROR_STOP=1 < "$f"; done
SCOUT_TEST_DB=postgresql://postgres:postgres@127.0.0.1:$PORT/postgres \
  uv run --no-project --with 'psycopg[binary]==3.2.13' --with 'pytest==8.4.2' pytest tests/security -q -p no:cacheprovider "$@"
