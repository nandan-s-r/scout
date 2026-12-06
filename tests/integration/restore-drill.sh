#!/usr/bin/env bash
# Two isolated databases and an ephemeral GPG recipient. Uses no account or live data.
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
tmp=$(mktemp -d)
export GNUPGHOME="$tmp/keyring"
mkdir -m 700 "$GNUPGHOME"
src="scout_backup_source_$$"
dst="scout_backup_target_$$"
network="scout_backup_network_$$"
cleanup() {
  docker rm -f "$src" "$dst" "${src}_auth" "${dst}_auth" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  gpgconf --homedir "$GNUPGHOME" --kill gpg-agent 2>/dev/null || true
  rm -rf -- "$tmp"
}
trap cleanup EXIT
psql_in() { docker exec -i "$1" psql -XqtA -v ON_ERROR_STOP=1 -U postgres -d postgres "${@:2}"; }
docker network create --internal "$network" >/dev/null
for db in "$src" "$dst"; do
  docker run --rm -d --network "$network" --name "$db" -e POSTGRES_PASSWORD=fixture \
    "${SCOUT_PG_IMAGE:-public.ecr.aws/supabase/postgres:17.6.1.106}" >/dev/null
done
gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key \
  'Scout Restore Drill <drill@example.invalid>' rsa2048 encr 1d >/dev/null 2>&1
recipient=$(gpg --batch --with-colons --list-keys | awk -F: '$1=="fpr" {print $10;exit}')
for db in "$src" "$dst"; do
  for _ in {1..90}; do
    if docker exec "$db" pg_isready -U postgres -h localhost >/dev/null 2>&1; then break; fi
    sleep 1
  done
  # Apply the actual Auth service schema before importing account rows.
  docker exec -i -e PGPASSWORD=fixture "$db" psql -Xq -v ON_ERROR_STOP=1 -U supabase_admin -d postgres \
    -c "alter role supabase_auth_admin password 'fixture'"
  docker run -d --name "${db}_auth" --network "$network" \
    -e GOTRUE_API_HOST=0.0.0.0 -e GOTRUE_API_PORT=9999 -e API_EXTERNAL_URL=http://localhost:9999 \
    -e GOTRUE_SITE_URL=http://localhost -e GOTRUE_JWT_SECRET=isolated-drill-secret-with-thirty-two-bytes \
    -e GOTRUE_DB_DRIVER=postgres -e GOTRUE_DB_DATABASE_URL="postgres://supabase_auth_admin:fixture@$db:5432/postgres?search_path=auth" \
    "${SCOUT_AUTH_IMAGE:-public.ecr.aws/supabase/gotrue:v2.188.1}" >/dev/null
  for _ in {1..60}; do
    if [[ $(psql_in "$db" -c "select to_regclass('auth.identities') is not null") == t ]]; then break; fi
    if [[ $(docker inspect --format '{{.State.Running}}' "${db}_auth") == false ]]; then
      echo "Fixture Auth initialization failed" >&2; exit 1
    fi
    sleep 1
  done
  psql_in "$db" <<'SQL'
create schema if not exists supabase_migrations;
create table if not exists supabase_migrations.schema_migrations(version text primary key);
SQL
  for migration in supabase/migrations/*.sql; do
    filename=${migration##*/}
    if [[ "$filename" == 20261130160000_* ]]; then
      # Exercise the exporter against the previous release before either
      # workbench feature exists. Both databases have identical histories here.
      if [[ "$db" == "$src" ]]; then
        psql_in "$db" -c "insert into workspaces(name) values('Legacy restore fixture')"
        SCOUT_PG_CONTAINER="$db" scripts/scout-backup.sh export "$tmp/legacy.gpg" "$recipient"
      else
        SCOUT_PG_CONTAINER="$db" scripts/scout-backup.sh restore "$tmp/legacy.gpg"
        [[ $(psql_in "$db" -c "select name from workspaces") == 'Legacy restore fixture' ]]
      fi
      psql_in "$db" -c "delete from workspace_backup_status where workspace_id in (select id from workspaces where name='Legacy restore fixture');
        delete from workspaces where name='Legacy restore fixture'"
    fi
    psql_in "$db" -1 < "$migration"
    psql_in "$db" -c "insert into supabase_migrations.schema_migrations(version) values('${filename%%_*}')"
  done
done
if SCOUT_PG_CONTAINER="$dst" scripts/scout-backup.sh restore "$tmp/legacy.gpg" >"$tmp/old-version" 2>&1; then
  echo "A newer schema accepted an older archive" >&2; exit 1
fi
grep -Fq "Migration versions differ" "$tmp/old-version"
# An unrelated internal relation exists at both ends, but its data stays on the source.
for db in "$src" "$dst"; do
  psql_in "$db" -c "create table scout_internal.unrelated_drill_state(value text)"
done
psql_in "$src" -c "insert into scout_internal.unrelated_drill_state values('disposable exclusion sentinel')"
uid=11111111-1111-4111-8111-111111111111
peer=22222222-2222-4222-8222-222222222222
workspace=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
company=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb
psql_in "$src" <<SQL
set search_path=public,extensions;
insert into auth.users(id,email,email_confirmed_at,encrypted_password) values
 ('$uid','admin@example.invalid',now(),crypt(gen_random_uuid()::text,gen_salt('bf'))),
 ('$peer','viewer@example.invalid',now(),crypt(gen_random_uuid()::text,gen_salt('bf')));
SQL
for _ in 1 2; do
  psql_in "$src" -v workspace_id="$workspace" -v workspace_name=Fixture -v admin_id="$uid" < scripts/provision-admin.sql
done
psql_in "$src" <<SQL
insert into workspace_members(workspace_id,user_id,role) values('$workspace','$peer','viewer');
insert into companies(id,workspace_id,display_name) values('$company','$workspace','Lumen Photonics Pvt Ltd');
insert into analyst_notes(workspace_id,author_id,subject_type,subject_id,body,visibility)
 values('$workspace','$uid','company','$company','Private calibration note','private');
select public.admin_register_worker('$uid','$workspace','Drill worker',encode(sha256(convert_to('fixture-only-scoped-worker-credential','utf8')),'hex')) \g /dev/null
SQL
batch=$(python3 -c "import json; print(json.dumps(json.load(open('packages/contracts/fixtures/valid/wc_commit_batch_request.json'))['data']))")
psql_in "$src" -1 -v uid="$uid" -v ws="$workspace" -v co="$company" -v batch="$batch" < tests/integration/restore-sample.sql
workbench() {
  psql_in "$1" -v uid="$uid" -v ws="$workspace" -v co="$company" < tests/integration/restore-workbench.sql
}
original_workbench=$(workbench "$src")
[[ -n "$original_workbench" ]] || { echo "Private workbench fixture is incomplete" >&2; exit 1; }
original=$(psql_in "$src" < tests/integration/restore-links.sql)
[[ -n "$original" ]] || { echo "Linked fixture is incomplete" >&2; exit 1; }
SCOUT_PG_CONTAINER="$src" scripts/scout-backup.sh export "$tmp/fixture.gpg" "$recipient"
[[ $(psql_in "$src" -c 'select count(*) from workspace_backup_status') == 1 ]]
head -c -24 "$tmp/fixture.gpg" > "$tmp/truncated.gpg"
if SCOUT_PG_CONTAINER="$dst" scripts/scout-backup.sh restore "$tmp/truncated.gpg" >"$tmp/truncated-result" 2>&1; then
  echo "Truncated archive was accepted" >&2; exit 1
fi
[[ $(psql_in "$dst" -c 'select (select count(*) from auth.users)+(select count(*) from workspaces)+(select count(*) from claims)') == 0 ]]
SCOUT_PG_CONTAINER="$dst" scripts/scout-backup.sh restore "$tmp/fixture.gpg"
[[ $(workbench "$dst") == "$original_workbench" ]] || { echo "Restored author-visible workbench history differs" >&2; exit 1; }
[[ $(psql_in "$dst" -c "select count(*) from scout_internal.unrelated_drill_state") == 0 ]]
restored=$(psql_in "$dst" < tests/integration/restore-links.sql)
[[ "$restored" == "$original" ]] || { echo "Restored evidence, lineage or revision history differs" >&2; exit 1; }
if SCOUT_PG_CONTAINER="$dst" scripts/scout-backup.sh restore "$tmp/fixture.gpg" >"$tmp/repeat" 2>&1; then
  echo "A populated target accepted a second restore" >&2; exit 1
fi
[[ $(psql_in "$dst" -c 'select count(*) from auth.users') == 2 ]]
[[ $(psql_in "$dst" -c 'select count(*) from mandate_versions where is_current') == 1 ]]
[[ $(psql_in "$dst" -c 'select count(*) from worker_tokens where revoked_at is null') == 0 ]]
visible() {
  psql_in "$dst" <<SQL
begin;
set local role service_role;
select jsonb_array_length(public.company_memos('$1','$workspace',
  jsonb_build_object('op','list','company_id','$company'))->'memos') as memo_count \gset
reset role;
set local role authenticated;
set local "request.jwt.claim.sub" = '$1';
select concat_ws(',', (select count(*) from analyst_notes where body='Private calibration note'),
  (select count(*) from investment_decisions),(select count(*) from investment_decision_revisions),
  (select count(*) from drafts),(select count(*) from draft_revisions),
  (select count(*) from research_jobs where kind='draft'),
  (select count(*) from investment_scenarios),(select count(*) from investment_scenario_revisions),:memo_count);
rollback;
SQL
}
[[ $(visible "$uid") == 1,1,2,1,2,1,1,2,1 && $(visible "$peer") == 0,0,0,0,0,0,0,0,0 ]]
[[ $(psql_in "$dst" -c "select count(*) from worker_authenticate(encode(sha256(convert_to('fixture-only-scoped-worker-credential','utf8')),'hex'))") == 0 ]]
psql_in "$dst" -1 -v uid="$uid" -v ws="$workspace" -v co="$company" <<'SQL'
select id as draft from public.drafts \gset
select public.analyst_mutate(:'uid',:'ws',jsonb_build_object('op','revise_draft','draft_id',:'draft',
  'expected_revision',2,'body','Post-restore edit.')) \g /dev/null
select id as decision from public.investment_decisions \gset
select public.decision_mutate(:'uid',:'ws',jsonb_build_object('op','decision_set_visibility',
  'decision_id',:'decision','expected_version',2,'visibility','team')) \g /dev/null
set local role service_role;
select public.company_memos(:'uid',:'ws',jsonb_build_object('op','list','company_id',:'co'))
  #>>'{memos,0,id}' as memo_id \gset
select public.company_memos(:'uid',:'ws',jsonb_build_object('op','open','company_id',:'co','memo_id',:'memo_id'))
  #>>'{memo,facts,0,claim_id}' as claim_id \gset
select public.company_memos(:'uid',:'ws',jsonb_build_object('op','save','memo_id',:'memo_id','company_id',:'co',
  'expected_version',2,'idempotency_key',gen_random_uuid(),'title','Recovered memo','sections',
  jsonb_build_object('recommendation','Recheck [['||:'claim_id'||']]'),'claim_ids',jsonb_build_array(:'claim_id'))) \g /dev/null
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub',:'uid',true) \g /dev/null
select scenario_id, assumptions from public.investment_scenario_revisions where version=2 \gset
select public.save_investment_scenario(:'ws',:'co',:'scenario_id',2,gen_random_uuid(),'Recovered scenario',:'assumptions') \g /dev/null
SQL
[[ $(visible "$uid") == 1,1,3,1,3,1,1,3,1 ]]
[[ $(psql_in "$dst" -c "select count(*) from scout_internal.company_memo_revisions where version=3 and title='Recovered memo'") == 1 ]]
[[ $(psql_in "$dst" -c "select count(*) from draft_revisions where revision=3 and body='Post-restore edit.'") == 1 ]]
[[ $(visible "$peer") == 0,1,3,0,0,0,0,0,0 ]]
echo "Restore drill passed: legacy archive on matching release, rejection on version mismatch, scoped private memo and financial scenario histories, truncated-archive refusal, retry, linked evidence and job lineage, private draft and decision revisions, owner edits, deliberate sharing, credential revocation and populated-target refusal."
