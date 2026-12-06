from uuid import uuid4

from psycopg.types.json import Jsonb

from test_db import as_user, db, expect_error, q, submit, world

RPC = "select company_memos(%s,%s,%s)"


def args(w, body, user="analyst"):
    return w["ids"][user], w["ws"], Jsonb({"company_id": str(w["co"]), **body})


def call(conn, w, body, user="analyst"):
    return q(conn, RPC, *args(w, body, user))[0][0]


def save(**updates):
    return {
        "op": "save",
        "memo_id": str(uuid4()),
        "expected_version": 0,
        "idempotency_key": str(uuid4()),
        "title": "Optics review",
        "sections": {"risks": "Check manufacturing assumptions."},
        "claim_ids": [],
        **updates,
    }


def evidence(conn, w):
    ws, co = w["ws"], w["co"]
    q(
        conn,
        """insert into sources(workspace_id,id,url,source_family,access_method,config)
        values(%s,'memo-fixture','https://memo.example','incubator','http_text','{"permitted_retention":"body_allowed"}')""",
        ws,
    )
    snapshot = q(
        conn,
        """insert into source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,
        retrieved_at,published_at,source_family,parser_version) values(gen_random_uuid(),%s,'memo-fixture','https://memo.example/fact',
        'https://memo.example/fact','ok','2026-11-08','2026-11-01','incubator','fixture') returning id""",
        ws,
    )[0][0]
    fact = q(
        conn,
        """insert into claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,extractor_version)
        values(%s,'company',%s,'product.description','{"kind":"text","text":"Photon counters"}','excerpt_grounded',
        'first_party','fixture') returning id""",
        ws,
        co,
    )[0][0]
    q(
        conn,
        """insert into claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
        values(%s,%s,%s,'Photon counters',0,15)""",
        ws,
        fact,
        snapshot,
    )
    return str(fact), snapshot


def test_private_memo_history_cas_membership_and_idempotency(db, world):
    q(
        db,
        "insert into workspace_members(workspace_id,user_id,role) values(%s,%s,'analyst')",
        world["ws"],
        world["ids"]["analyst2"],
    )
    initial = save()
    mid = initial["memo_id"]
    first = call(db, world, initial)
    assert first["memo"]["template_version"] == 1 and first["memo"]["version"] == 1
    assert (
        first["memo"]["sections"]["mandate_fit"] == ""
        and len(first["memo"]["sections"]) == 10
    )
    assert first["memo"]["facts"] == [] and first["memo"]["visibility"] == "private"
    read = {"op": "open", "memo_id": mid}
    for peer in ["admin", "analyst2", "viewer"]:
        assert call(db, world, {"op": "list"}, peer)["memos"] == []
        expect_error(db, "not_found", RPC, *args(world, read, peer))
    expect_error(db, "forbidden", RPC, *args(world, save(), "viewer"))
    expect_error(db, "forbidden", RPC, *args(world, {"op": "list"}, "outsider"))
    expect_error(
        db, "not_found", RPC, *args(world, {**read, "company_id": str(world["co2"])})
    )
    expect_error(db, "not_found", RPC, *args(world, initial, "admin"))
    second = {
        **initial,
        "expected_version": 1,
        "idempotency_key": str(uuid4()),
        "title": "Later judgement",
    }
    assert call(db, world, second)["memo"]["version"] == 2
    retried = call(db, world, initial)
    assert (
        retried["memo"]["title"] == initial["title"]
        and retried["memo"]["latest_version"] == 2
    )
    assert [v["version"] for v in retried["history"]] == [2, 1]
    assert call(db, world, {**read, "version": 1}) == retried
    for conflicting in [
        {**initial, "idempotency_key": str(uuid4())},
        {**initial, "title": "Changed"},
        {**initial, "memo_id": str(uuid4())},
    ]:
        expect_error(db, "idempotency_conflict", RPC, *args(world, conflicting))
    q(
        db,
        "update workspace_members set role='viewer' where workspace_id=%s and user_id=%s",
        world["ws"],
        world["ids"]["analyst"],
    )
    assert call(db, world, read)["memo"]["title"] == second["title"]
    expect_error(db, "forbidden", RPC, *args(world, second))
    q(
        db,
        "update workspace_members set status='revoked' where workspace_id=%s and user_id=%s",
        world["ws"],
        world["ids"]["analyst"],
    )
    expect_error(db, "forbidden", RPC, *args(world, read))
    as_user(db, world["ids"]["analyst2"])
    assert q(
        db,
        """select has_function_privilege(current_user,'public.company_memos(uuid,uuid,jsonb)','execute'),
        has_table_privilege(current_user,'scout_internal.company_memo_revisions','select')""",
    ) == [(False, False)]


def test_citations_reauthorize_recheck_retention_and_pin_historical_fact(db, world):
    q(
        db,
        "insert into workspace_members(workspace_id,user_id,role) values(%s,%s,'analyst')",
        world["ws"],
        world["ids"]["analyst2"],
    )
    cid, snapshot = evidence(db, world)
    recorded = save(
        claim_ids=[cid], sections={"technology": f"Check replication [[{cid}]]."}
    )
    picked = {"op": "evidence", "query": "PRODUCT"}
    fact = call(db, world, picked)["facts"][0]
    assert (
        fact["claim_id"] == cid
        and fact["available"]
        and fact["quote"] == "Photon counters"
    )
    assert fact["published_at"].startswith("2026-11-01") and fact[
        "retrieved_at"
    ].startswith("2026-11-08")
    assert call(db, world, recorded)["memo"]["facts"] == [fact]
    read = {"op": "open", "memo_id": recorded["memo_id"], "version": 1}
    bad = {**recorded, "idempotency_key": str(uuid4()), "expected_version": 1}
    expect_error(db, "invalid_contract", RPC, *args(world, {**bad, "claim_ids": []}))
    other = q(
        db,
        "insert into companies(workspace_id,display_name) values(%s,'Unrelated') returning id",
        world["ws"],
    )[0][0]
    expect_error(
        db,
        "invalid_contract",
        RPC,
        *args(world, save(claim_ids=[cid], company_id=str(other))),
    )
    assert call(db, world, {**picked, "company_id": str(other)})["facts"] == []
    private = submit(db, world, user="analyst2")["job_id"]
    q(db, "update research_jobs set visibility='private' where id=%s", private)
    other_snap = q(
        db,
        """insert into source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,retrieved_at,
        source_family,parser_version,job_id) select gen_random_uuid(),workspace_id,source_id,canonical_url,final_url,fetch_status,retrieved_at,
        source_family,parser_version,%s from source_snapshots where id=%s returning id""",
        private,
        snapshot,
    )[0][0]
    q(
        db,
        "insert into claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset) values(%s,%s,%s,'Private',0,7)",
        world["ws"],
        cid,
        other_snap,
    )

    def hidden():
        appendix = call(db, world, read)["memo"]["facts"]
        assert (
            len(appendix) == 1
            and appendix[0]["claim_id"] == cid
            and not appendix[0]["available"]
        )
        assert all(
            v is None
            for k, v in appendix[0].items()
            if k not in {"claim_id", "available"}
        )
        assert not call(db, world, picked)["facts"]
        expect_error(db, "invalid_contract", RPC, *args(world, bad))

    hidden()
    q(db, "delete from claim_support where snapshot_id=%s", other_snap)
    q(db, "update claims set job_id=%s where id=%s", private, cid)
    hidden()
    assert call(db, world, picked, "analyst2")["facts"] == [fact]
    q(db, "update claims set job_id=null where id=%s", cid)
    q(
        db,
        """update sources set config='{"permitted_retention":"link_only"}' where workspace_id=%s and id='memo-fixture'""",
        world["ws"],
    )
    hidden()
    q(
        db,
        """update sources set config='{"permitted_retention":"listing_fields_only"}' where workspace_id=%s and id='memo-fixture'""",
        world["ws"],
    )
    assert call(db, world, read)["memo"]["facts"] == [fact]
    q(db, "update claims set status='disputed' where id=%s", cid)
    hidden()
    q(
        db,
        """update claims set status='excerpt_grounded',value='{"kind":"text","text":"Edited"}' where id=%s""",
        cid,
    )
    assert not call(db, world, read)["memo"]["facts"][0]["available"]
    assert call(db, world, bad)["memo"]["facts"][0]["value"]["text"] == "Edited"


def test_memo_list_evidence_and_revision_history_cursors(db, world):
    cid, snapshot = evidence(db, world)
    ws, co = world["ws"], world["co"]
    q(
        db,
        """with copied as (insert into claims(workspace_id,subject_type,subject_id,field_path,value,status,source_role,extractor_version)
        select workspace_id,subject_type,subject_id,field_path,value,status,source_role,extractor_version from claims,
        generate_series(1,20) where id=%s returning id)
        insert into claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
        select %s,id,%s,'Quote',0,5 from copied""",
        cid,
        ws,
        snapshot,
    )
    first = call(db, world, {"op": "evidence"})
    second = call(db, world, {"op": "evidence", "cursor": first["next_cursor"]})
    assert (
        len(first["facts"]) == 20
        and len(second["facts"]) == 1
        and second["next_cursor"] is None
    )
    assert len({v["claim_id"] for v in first["facts"] + second["facts"]}) == 21
    main = save()
    call(db, world, main)
    for n in range(1, 21):
        call(db, world, save(title=f"Memo {n}"))
        call(
            db, world, {**main, "expected_version": n, "idempotency_key": str(uuid4())}
        )
    first = call(db, world, {"op": "list"})
    second = call(db, world, {"op": "list", "cursor": first["next_cursor"]})
    assert (
        len(first["memos"]) == 20
        and len(second["memos"]) == 1
        and second["next_cursor"] is None
    )
    assert len({v["id"] for v in first["memos"] + second["memos"]}) == 21
    op = {"op": "open", "memo_id": main["memo_id"]}
    history = call(db, world, op)
    rest = call(
        db,
        world,
        {**op, "history_before_version": history["next_history_before_version"]},
    )
    assert [v["version"] for v in history["history"] + rest["history"]] == list(
        range(21, 0, -1)
    )
    assert rest["next_history_before_version"] is None
