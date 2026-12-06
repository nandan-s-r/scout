from uuid import uuid4

from test_db import as_admin_role, as_user, db, q, submit, world


def test_search_uses_visible_sourced_facts_and_keeps_name_search_literal(db, world):
    workspace, company = world["ws"], world["co"]
    owner_job = submit(db, world)["job_id"]
    q(db, "update research_jobs set visibility='private' where id=%s", owner_job)
    q(db, """insert into sources(workspace_id,id,url,source_family,access_method,config)
        values(%s,'directory','https://directory.example','incubator','http_text',
        '{"permitted_retention":"listing_fields_only"}')""", workspace)
    snapshot = uuid4()
    q(db, """insert into source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,
        retrieved_at,source_family,parser_version) values(%s,%s,'directory','https://directory.example/list',
        'https://directory.example/list','ok',now(),'incubator','fixture')""", snapshot, workspace)
    text = "Our optical interconnects use C++"
    ident = q(db, """insert into claims(workspace_id,subject_type,subject_id,field_path,value,status,
        source_role,extractor_version) values(%s,'company',%s,'product.description',
        jsonb_build_object('kind','text','text',%s::text),'excerpt_grounded','first_party','fixture') returning id""",
        workspace, company, text)[0][0]
    q(db, """insert into claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
        values(%s,%s,%s,%s,0,%s)""", workspace, ident, snapshot, text, len(text))

    def search(term):
        return q(db, "select id,match_value from search_stored_companies(%s,%s)", workspace, term)

    as_user(db, world["ids"]["viewer"])
    assert search("optical interconnects") == search("C++") == [(company, text)]
    assert search("Lumen") == [(company, None)]
    assert search("interconnects optical") == search("C#") == search("%") == []
    as_user(db, world["ids"]["outsider"])
    assert search("optical interconnects") == search("Lumen") == []

    # A public first citation must not hide a second private/restricted support.
    as_admin_role(db)
    other = uuid4()
    q(db, """insert into sources(workspace_id,id,url,source_family,access_method,config) values
        (%s,'second','https://second.example','incubator','http_text','{"permitted_retention":"body_allowed"}')""", workspace)
    q(db, """insert into source_snapshots(id,workspace_id,source_id,canonical_url,final_url,fetch_status,
        retrieved_at,source_family,parser_version,job_id) values(%s,%s,'second','https://second.example/item',
        'https://second.example/item','ok',now(),'incubator','fixture',%s)""", other, workspace, owner_job)
    q(db, """insert into claim_support(workspace_id,claim_id,snapshot_id,quote,start_offset,end_offset)
        values(%s,%s,%s,%s,0,%s)""", workspace, ident, other, text, len(text))
    as_user(db, world["ids"]["viewer"])
    assert search("optical interconnects") == []
    as_user(db, world["ids"]["analyst"])
    returned_url = q(db, "select source_url from search_stored_companies(%s,'C++')", workspace)
    assert returned_url == q(db, """select s.canonical_url from claim_support cs join source_snapshots s
        on s.id=cs.snapshot_id where cs.claim_id=%s order by cs.id limit 1""", ident)
    as_admin_role(db)
    q(db, """update sources set config='{"permitted_retention":"metadata_only"}'
        where workspace_id=%s and id='second'""", workspace)
    as_user(db, world["ids"]["analyst"])
    assert search("C++") == []
    as_admin_role(db)
    q(db, "delete from claim_support where snapshot_id=%s", other)

    q(db, "update source_snapshots set job_id=%s where id=%s", owner_job, snapshot)
    as_user(db, world["ids"]["viewer"])
    assert search("optical interconnects") == []
    as_user(db, world["ids"]["analyst"])
    assert search("optical interconnects") == [(company, text)]
    as_admin_role(db)
    q(db, "update source_snapshots set job_id=null where id=%s", snapshot)
    q(db, "update claims set job_id=%s where id=%s", owner_job, ident)
    as_user(db, world["ids"]["viewer"])
    assert search("optical interconnects") == []
    as_admin_role(db)
    q(db, """update sources set config='{"permitted_retention":"metadata_only"}'
        where workspace_id=%s and id='directory'""", workspace)
    as_user(db, world["ids"]["analyst"])
    assert search("optical interconnects") == []
