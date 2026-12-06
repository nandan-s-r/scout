from psycopg.types.json import Jsonb
from test_db import as_admin_role, as_user, db, expect_error, q, world


def test_worker_catalog_scope_and_reporter_disagreement(db, world):
    source = dict(id="publisher", origin="https://public.example.org", family="incubator", terms="allowed",
                  robots="allowed", retention="listing_fields_only", readiness="ready", interval_seconds=86400)
    args = world["ids"]["admin"], world["ws"]
    other = q(db, "select admin_register_worker(%s,%s,'second',repeat('9',64))", *args)[0][0]["worker_id"]
    report = "select worker_claim_with_sources(%s,%s)"
    current = "select enabled,readiness,permitted_retention from sources where workspace_id=%s and id='publisher'"
    expect_error(db, "invalid_contract", report, world["worker"], Jsonb([{**source, "origin":"https://host.example/path?key=secret"}]))
    expect_error(db, "invalid_contract", report, world["worker"], Jsonb([{**source, "family":"founder_provided"}]))
    q(db, report, world["worker"], Jsonb([source]))
    assert q(db, current, world["ws"]) == [(True, "ready", "listing_fields_only")]
    q(db, report, other, Jsonb([{**source, "readiness":"disabled", "retention":"metadata_only"}]))
    assert q(db, current, world["ws"]) == [(False, "policy_conflict", "unresolved")]
    q(db, report, other, Jsonb([]))
    assert q(db, current, world["ws"]) == [(True, "ready", "listing_fields_only")]
    as_user(db, world["ids"]["outsider"])
    assert not q(db, current, world["ws"])
    as_admin_role(db)
    q(db, report, world["worker"], Jsonb([]))
    assert q(db, current, world["ws"]) == [(False, "removed", "unresolved")]


def test_snapshot_freshness_uses_the_original_observation(db, world):
    snapshot = """insert into source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,
       extraction_status,retrieved_at,source_family,parser_version,from_cache)
       values(gen_random_uuid(),%s,'publisher','https://public.example/a','https://public.example/a',%s,%s,%s,'incubator','1',%s)"""
    for time, status, extraction, cached in [
        ("2026-11-25","timeout","not_extracted",False), ("2026-11-20","ok","extracted",False),
        ("2026-11-27","ok","extracted",True),
    ]:
        q(db, snapshot, world["ws"],status,extraction,time,cached)
    view = """select last_attempt_at::date::text,last_success_at::date::text,error_state
      from sources where workspace_id=%s and id='publisher'"""
    assert q(db, view, world["ws"]) == [("2026-11-25","2026-11-20","timeout")]
    q(db, snapshot, world["ws"],"ok","extracted","2026-11-28",False)
    assert q(db, view, world["ws"]) == [("2026-11-28","2026-11-28",None)]


def test_worker_presence_uses_heartbeat_and_current_membership(db, world):
    worker = world["worker"]
    read = "select presence from worker_presence where id=%s"
    assert q(db, read, worker) == [("Never connected",)]
    q(db, "select worker_claim(%s)", worker)
    as_user(db, world["ids"]["viewer"])
    assert q(db, read, worker) == [("Recent heartbeat",)]
    as_admin_role(db)
    q(db, "update worker_nodes set last_heartbeat_at=now()-interval '4 minutes' where id=%s", worker)
    assert q(db, read, worker) == [("Recent heartbeat",)]
    q(db, "update worker_nodes set last_heartbeat_at=now()-interval '7 minutes' where id=%s", worker)
    assert q(db, read, worker) == [("Heartbeat overdue",)]
    q(db, "update worker_nodes set last_heartbeat_at=now(), status='disabled' where id=%s", worker)
    assert q(db, read, worker) == [("Disabled",)]
    as_user(db, world["ids"]["outsider"])
    assert not q(db, read, worker)
