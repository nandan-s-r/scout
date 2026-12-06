#!/usr/bin/env bash
# End-to-end: Claude's backend (migrations + worker-control handler) <-> Codex's worker CLI.
# Throwaway Postgres -> migrations -> seed workspace/mandate/worker token/job via submit_research
# -> local worker-control server -> `scout-worker` claims and runs ONE real job -> assert DB state.
set -euo pipefail
cd "$(dirname "$0")/../.."
MODE=${1:-fixture}
case "$MODE" in
  fixture) TOPIC="optical interconnects"; SECTOR="photonics" ;;
  --live-nirman) TOPIC="fertilizers"; SECTOR="agriculture" ;;
  --live-pib) TOPIC="circular economy"; SECTOR="cleantech" ;;
  *) echo "Usage: e2e.sh [--live-pib|--live-nirman]" >&2; exit 2 ;;
esac
DOCKER="docker ${DOCKER_CONTEXT:+--context $DOCKER_CONTEXT}"
NAME=scout_e2e_$$; PGPORT=${SCOUT_E2E_PG_PORT:-54434}; APIPORT=${SCOUT_E2E_API_PORT:-54480}
IMAGE=${SCOUT_PG_IMAGE:-public.ecr.aws/supabase/postgres:17.6.1.106}
DSN=postgresql://postgres:postgres@127.0.0.1:$PGPORT/postgres
TOKEN="scout_wk_$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TOKEN_HASH=$(printf '%s' "$TOKEN" | sha256sum | cut -d' ' -f1)

$DOCKER run -d --rm --name "$NAME" -e POSTGRES_PASSWORD=postgres -p 127.0.0.1:$PGPORT:5432 "$IMAGE" >/dev/null
STATE_DIR=$(mktemp -d)
SERVER_PID=""
cleanup() { [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true; rm -rf -- "$STATE_DIR"; $DOCKER stop "$NAME" >/dev/null; }
trap cleanup EXIT
until $DOCKER exec "$NAME" pg_isready -U postgres -h localhost >/dev/null 2>&1; do sleep 1; done; sleep 5
PSQL() { $DOCKER exec -i "$NAME" psql -U postgres -X -q -v ON_ERROR_STOP=1 -tA "$@"; }
for f in supabase/migrations/*.sql; do PSQL < "$f"; done

JOB=$(PSQL <<SQL
insert into auth.users (id, email, aud, role) values
  ('11111111-1111-4111-8111-111111111111', 'admin@test.invalid', 'authenticated', 'authenticated'),
  ('22222222-2222-4222-8222-222222222222', 'analyst@test.invalid', 'authenticated', 'authenticated');
insert into workspaces (id, name) values ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '247VC e2e');
insert into workspace_members (workspace_id, user_id, role) values
  ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '11111111-1111-4111-8111-111111111111', 'admin'),
  ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '22222222-2222-4222-8222-222222222222', 'analyst');
insert into mandate_versions (workspace_id, is_current) values ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', true);
select admin_register_worker('11111111-1111-4111-8111-111111111111', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'e2e-laptop', '$TOKEN_HASH') \g /dev/null
select submit_research('22222222-2222-4222-8222-222222222222', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  '{"schema_version":"1.0","request_type":"live_discovery","query":"$TOPIC",
    "sector":"$SECTOR","subtheme":"$TOPIC","stages":["pre-seed","seed"],
    "depth":"quick_screen","idempotency_key":"33333333-3333-4333-8333-333333333333"}'::jsonb)->>'job_id';
SQL
)
echo "seeded job $JOB"

(cd tests/integration && SCOUT_TEST_DB=$DSN PORT=$APIPORT exec node --experimental-strip-types worker_control_local.ts) \
  > "$STATE_DIR/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$APIPORT" && break; sleep 0.3; done

export SCOUT_CONTROL_URL="http://127.0.0.1:$APIPORT/functions/v1/worker-control"
echo "--- worker run 1 (should claim and finish the job)"
if [[ "$MODE" == fixture ]]; then
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/python tests/integration/fixture_worker.py "$STATE_DIR"
else
  # Share the usual source interval across live runs. A second immediate refresh must report cooldown.
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/scout-worker --sources config/sources
fi
CHILD=$(PSQL -c "select id from research_jobs where parent_job_id = '$JOB' and kind = 'company_research'")
[[ -n "$CHILD" ]] || { echo "FAIL: discovery did not enqueue a company screen"; exit 1; }
echo "--- worker run 2 (automatically queued company screen)"
SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/scout-worker --sources config/sources
[[ "$(PSQL -c "select count(*) from qualification_assessments where job_id = '$CHILD'")" == 1 ]] || { echo "FAIL: child screen missing"; exit 1; }
echo "--- wrong token (must be refused)"
if SCOUT_WORKER_TOKEN="scout_wk_$(printf 'x%.0s' $(seq 40))" worker/.venv/bin/scout-worker --sources config/sources; then
  echo "FAIL: bad token accepted"; exit 1; fi

echo "--- server log"; cat "$STATE_DIR/server.log"
echo "--- DB state"
STATE=$(PSQL -c "select state from research_jobs where id = '$JOB'")
STEPS=$(PSQL -c "select count(*) from job_steps where job_id = '$JOB' and status = 'completed'")
BATCHES=$(PSQL -c "select count(*) from job_batches where job_id = '$JOB'")
EVENTS=$(PSQL -c "select string_agg(event, ',' order by id) from job_events where job_id = '$JOB'")
LEASE=$(PSQL -c "select coalesce(lease_id::text, 'null') from research_jobs where id = '$JOB'")
echo "state=$STATE completed_steps=$STEPS batches=$BATCHES lease=$LEASE events=$EVENTS"
[[ "$STATE" == partial ]] || { echo "FAIL: job state $STATE"; exit 1; }
[[ "$STEPS" -ge 1 ]] || { echo "FAIL: no checkpointed steps"; exit 1; }
[[ "$LEASE" == null ]] || { echo "FAIL: lease not released"; exit 1; }
if [[ "$MODE" == fixture ]]; then
  FIELD=product.description
  EXPECTED='Example Optics|Develops optical interconnects for servers.'
elif [[ "$MODE" == --live-nirman ]]; then
  FIELD=name
  EXPECTED='LCB Fertilizers Private Limited|LCB Fertilizers Private Limited'
else
  FIELD=national_startup_awards.category
  EXPECTED='ECOSTP TECHNOLOGIES PRIVATE LIMITED|Circular Economy Innovator Award'
fi
RESULT=$(PSQL -c "select co.display_name || '|' || (c.value->>'text') from companies co
  join claims c on c.subject_id=co.id and c.field_path='$FIELD'
  join claim_support cs on cs.claim_id=c.id join source_snapshots s on s.id=cs.snapshot_id
  where c.job_id='$JOB' and s.job_id=c.job_id and c.grounding_checked_by='server'
    and c.status='excerpt_grounded' and position(cs.quote in s.excerpt)>0")
[[ "$RESULT" == "$EXPECTED" ]] || { echo "FAIL: missing grounded candidate"; exit 1; }
[[ "$(PSQL -c "select count(*) from companies")" == 1 ]] || { echo "FAIL: unrelated listing result"; exit 1; }
SCREEN=$(PSQL -c "select dimensions->'india_base'->>'state' from qualification_assessments
  where job_id='$JOB' and dimensions->'incorporation_age'->>'state'='unknown'
  and dimensions->'current_stage'->>'state'='unknown' and dimensions->'company_identity'->>'state'='review'")
[[ "$SCREEN" == unknown ]] || { echo "FAIL: missing or unsupported mandate assessment"; exit 1; }
echo "E2E PASS: $MODE listing produced a grounded company record"

if [[ "$MODE" == fixture ]]; then
  COMPANY=$(PSQL -c "select id from companies where display_name='Example Optics'")
  RESEARCH_JOB=$(PSQL <<SQL
select submit_research('22222222-2222-4222-8222-222222222222','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  '{"schema_version":"1.0","request_type":"company_research","query":"optical interconnects",
    "subtheme":"optical interconnects","depth":"researched_profile","company_id":"$COMPANY",
    "idempotency_key":"44444444-4444-4444-8444-444444444444"}'::jsonb)->>'job_id';
SQL
)
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/python tests/integration/fixture_worker.py "$STATE_DIR" company
  COMPANY_FIELDS=$(PSQL -c "select string_agg(c.field_path, ',' order by c.field_path)
    from claims c join claim_support cs on c.id=cs.claim_id join source_snapshots s on cs.snapshot_id=s.id
    where c.job_id='$RESEARCH_JOB' and c.subject_id='$COMPANY' and c.grounding_checked_by='server'
      and substring(s.excerpt from cs.start_offset+1 for cs.end_offset-cs.start_offset)=cs.quote")
  [[ "$COMPANY_FIELDS" == "company.description,funding.reported_grant,history.reported_founding_date,name,team.reported_founder,website" ]]
  GRANT=$(PSQL -c "select c.value->>'amount' from claims c join funding_events e on e.id=c.subject_id
    join claim_support q on q.claim_id=c.id join source_snapshots s on s.id=q.snapshot_id
    where c.job_id='$RESEARCH_JOB' and e.company_id='$COMPANY' and c.subject_type='funding_event'
      and c.field_path='funding.amount' and c.value->>'currency'='INR' and c.value->>'instrument'='grant'
      and substring(s.excerpt from q.start_offset+1 for q.end_offset-q.start_offset)=q.quote")
  [[ "$GRANT" == "12345678901234567.89" ]] || { echo "FAIL: exact sourced grant amount missing"; exit 1; }
  DIMENSIONS=$(PSQL -c "select concat_ws('|',dimensions->'company_identity'->>'state',
    dimensions->'subtheme_relevance'->>'state',dimensions->'india_base'->>'state',
    dimensions->'current_stage'->>'state',dimensions->'incorporation_age'->>'state')
    from qualification_assessments where job_id='$RESEARCH_JOB' and company_id='$COMPANY'")
  [[ "$DIMENSIONS" == "review|review|unknown|unknown|unknown" ]]
  [[ "$(PSQL -c "select state from research_jobs where id='$RESEARCH_JOB'")" == "partial" ]]
  echo "E2E PASS: direct research reused discovery evidence, extracted grounded founder and grant records, and assessed the canonical company"
  # Simulate the publisher interval expiring inside this disposable test database.
  expire_fixture_slot() {
    PSQL -c "update usage_attempts set http_reserved_at=now()-interval '4 days',http_not_before=now()-interval '1 day'
      where http_targets @> array['fsid_iisc_incubatees'];
      update sources set last_attempt_at=now()-interval '4 days' where id='fsid_iisc_incubatees'"
  }
  expire_fixture_slot
  TOKEN_B="scout_wk_$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  TOKEN_B_HASH=$(printf '%s' "$TOKEN_B" | sha256sum | cut -d' ' -f1)
  WORKER_B=$(PSQL -c "select admin_register_worker('11111111-1111-4111-8111-111111111111',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','second-fixture-worker','$TOKEN_B_HASH')->>'worker_id'")
  for node in laptop-a laptop-b; do
    mkdir "$STATE_DIR/$node"
    PSQL -c "select submit_research('22222222-2222-4222-8222-222222222222','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      jsonb_build_object('schema_version','1.0','request_type','live_discovery','query','unmatched-concurrency-fixture',
        'depth','quick_screen','idempotency_key',gen_random_uuid()))" >/dev/null
  done
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/python tests/integration/fixture_worker.py "$STATE_DIR/laptop-a" concurrent &
  FIRST_PID=$!
  SCOUT_WORKER_TOKEN=$TOKEN_B worker/.venv/bin/python tests/integration/fixture_worker.py "$STATE_DIR/laptop-b" concurrent &
  SECOND_PID=$!
  wait "$FIRST_PID"; wait "$SECOND_PID"
  [[ $(($(cat "$STATE_DIR/laptop-a/gets") + $(cat "$STATE_DIR/laptop-b/gets"))) == 1 ]]
  [[ "$(PSQL -c "select sum(j.usage_pages) from research_jobs j join research_requests r on r.id=j.request_id
    where r.query='unmatched-concurrency-fixture'")" == 1 ]]
  PSQL -c "update worker_nodes set status='disabled' where id='$WORKER_B'"
  echo "E2E PASS: two concurrently leased notebooks with empty caches made exactly one source GET"
  expire_fixture_slot
  PSQL -c "insert into usage_budget_windows(workspace_id, provider, resource, window_start, window_end, cap_units)
    values ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','http','page_fetch',now(),now()+interval '1 day',1)"
  DENIED_JOB=$(PSQL -c "select submit_research('22222222-2222-4222-8222-222222222222',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',jsonb_build_object('schema_version','1.0',
    'request_type','live_discovery','query','optical interconnects','subtheme','optical interconnects',
    'depth','quick_screen','idempotency_key',gen_random_uuid()))->>'job_id'")
  mkdir "$STATE_DIR/denied"
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/python tests/integration/fixture_worker.py "$STATE_DIR/denied" policy_denied
  [[ "$(PSQL -c "select outcome,units from usage_ledger where job_id='$DENIED_JOB'")" == "not_charged|0" ]]
  [[ "$(PSQL -c "select reserved_units,used_units from usage_budget_windows where provider='http'")" == "0|0" ]]
  [[ "$(PSQL -c "select usage_pages,state from research_jobs where id='$DENIED_JOB'")" == "1|partial" ]]
  echo "E2E PASS: local policy denial released provider quota and recorded the run attempt"
  REPEAT_JOB=$(PSQL -c "select submit_research('22222222-2222-4222-8222-222222222222',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',jsonb_build_object('schema_version','1.0',
    'request_type','live_discovery','query','optical interconnects','subtheme','optical interconnects',
    'depth','quick_screen','idempotency_key',gen_random_uuid()))->>'job_id'")
  expire_fixture_slot
  mkdir "$STATE_DIR/repeat"
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/python tests/integration/fixture_worker.py "$STATE_DIR/repeat"
  [[ "$(PSQL -c "select count(*) from companies")" == 1 ]]
  [[ "$(PSQL -c "select count(*) from qualification_assessments where job_id='$REPEAT_JOB' and company_id='$COMPANY'")" == 1 ]]
  [[ "$(PSQL -c "select reserved_units,used_units from usage_budget_windows where provider='http'")" == "0|1" ]]
  echo "E2E PASS: repeat discovery attached a fresh assessment to the existing company"
  # Finish the repeat discovery's child before queuing the next request.
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/scout-worker --sources config/sources
  PSQL -c "update usage_budget_windows set cap_units=3 where provider='http'"
  LIMITED_JOB=$(PSQL -c "select submit_research('22222222-2222-4222-8222-222222222222',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',jsonb_build_object('schema_version','1.0',
    'request_type','live_discovery','query','optical interconnects','target_results',1,
    'depth','quick_screen','idempotency_key',gen_random_uuid()))->>'job_id'")
  expire_fixture_slot
  mkdir "$STATE_DIR/multiple"
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/python tests/integration/fixture_worker.py "$STATE_DIR/multiple" two_sources
  [[ "$(PSQL -c "select count(distinct subject_id) from claims where job_id='$LIMITED_JOB' and field_path='name' and grounding_checked_by='server'")" == 2 ]]
  [[ "$(PSQL -c "select count(*) from research_jobs where parent_job_id='$LIMITED_JOB' and kind='company_research'")" == 1 ]]
  CATEGORY_QUOTE=$(PSQL -c "select support.quote from qualification_assessments a
    join claims c on c.job_id=a.job_id and c.subject_id=a.company_id
    join claim_support support on support.claim_id=c.id
    join source_snapshots snap on snap.id=support.snapshot_id
    where a.job_id='$LIMITED_JOB' and c.field_path='feed.category'
      and a.dimensions->'subtheme_relevance'->>'state'='review'
      and (a.dimensions->'subtheme_relevance'->'evidence_claim_keys') ? c.claim_key
      and substring(snap.excerpt from support.start_offset+1 for support.end_offset-support.start_offset)=support.quote")
  [[ "$CATEGORY_QUOTE" == "Optical interconnects" ]] || { echo "FAIL: missing topic review citation"; exit 1; }
  echo "E2E PASS: two sources retained two candidates and queued one requested company screen"
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/scout-worker --sources config/sources
  CATEGORY_JOB=$(PSQL -c "select submit_research('22222222-2222-4222-8222-222222222222',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',jsonb_build_object('schema_version','1.0',
    'request_type','company_research','company_id',id,'query','optical interconnects',
    'subtheme','optical interconnects','depth','researched_profile','idempotency_key',gen_random_uuid()))->>'job_id'
    from companies where display_name='Example Quartz'")
  SCOUT_WORKER_TOKEN=$TOKEN worker/.venv/bin/scout-worker --sources config/sources
  CATEGORY_REFERENCES=$(PSQL -c "select count(*) from qualification_assessments a join claims c
    on c.subject_id=a.company_id and c.job_id='$LIMITED_JOB' and c.field_path='feed.category'
    where a.job_id='$CATEGORY_JOB' and a.dimensions->'subtheme_relevance'->>'state'='review'
    and (a.dimensions->'subtheme_relevance'->'evidence_claim_keys') ? c.id::text")
  [[ "$CATEGORY_REFERENCES" == 1 ]] || { echo "FAIL: follow-up lost the discovery category claim"; exit 1; }
  echo "E2E PASS: researched profile cited the original discovery category and retained analyst review"
fi
