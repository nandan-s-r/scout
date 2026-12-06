from copy import deepcopy
from decimal import Decimal, localcontext
from uuid import uuid4

import pytest
from psycopg.types.json import Jsonb
from test_db import as_admin_role, as_user, db, expect_error, q, world


CALC = "select calculate_investment_scenario(%s,%s,%s)"
SAVE = "select save_investment_scenario(%s,%s,%s,%s,%s,%s,%s)"


def sample():
    return dict(instrument="fully_diluted_priced_equity", currency="INR", entry=dict(
        date="2024-01-01", valuation_basis="pre_money", valuation="800", round_total="200", investment="100"),
        rounds=[dict(date="2024-12-31", valuation_basis="pre_money", valuation="2000",
                     round_total="500", investment="150")], exit=dict(equity_value="5000", date="2025-12-31"))


def calc(db, world, data):
    return q(db, CALC, world["ws"], world["co"], Jsonb(data))[0][0]


def test_pre_post_follow_on_and_gross_exit(db, world):
    as_user(db, world["ids"]["analyst"])
    scenario = sample()
    result = calc(db, world, scenario)
    assert result == {
        "model_version": 1, "currency": "INR", "entry": {"pre_money":"800", "post_money":"1000", "ownership":"0.1"},
        "rounds": [{"pre_money":"2000", "post_money":"2500", "ownership_before":"0.1",
                    "retained_ownership":"0.08","ownership":"0.14"}],
        "total_invested":"250","exit_ownership":"0.14","gross_proceeds":"700","gross_moic":"2.8",
        "dated_irr":"1","irr_status":"calculated",
    }
    scenario["entry"].update(valuation_basis="post_money",valuation="1000")
    scenario["rounds"][0].update(valuation_basis="post_money",valuation="2500")
    assert calc(db, world, scenario) == result
    scenario["rounds"][0].update(investment="0", date=None)
    result = calc(db, world, scenario)
    assert (result["total_invested"],result["gross_proceeds"],result["gross_moic"],result["dated_irr"]) == ("100","400","4","1")
    scenario["rounds"][0]["investment"]="50"  # pro-rata, retains the original 10%.
    assert calc(db,world,scenario)["exit_ownership"] == "0.1"
    assert calc(db,world,scenario)["irr_status"] == "missing_cash_flow_dates"


def test_irr_date_loss_same_day_and_undefined_cases(db, world):
    as_user(db, world["ids"]["analyst"])
    scenario = sample()
    scenario["rounds"]=[]
    scenario["exit"].update(equity_value="500",date="2024-12-31")
    assert calc(db,world,scenario)["dated_irr"] == "-0.5"
    scenario["exit"].update(date="2025-01-01")
    with localcontext() as ctx:
        ctx.prec=60
        expected = (Decimal("0.5") ** (Decimal(365)/366)-1).quantize(Decimal("1e-12"))
    assert Decimal(calc(db,world,scenario)["dated_irr"]) == expected
    scenario["exit"]["date"]="2024-01-01"
    scenario["exit"]["equity_value"]="1200"
    assert calc(db,world,scenario)["irr_status"] == "no_elapsed_investment"
    scenario["exit"].update(equity_value="0")
    r=calc(db,world,scenario)
    assert (r["gross_moic"],r["gross_proceeds"],r["dated_irr"],r["irr_status"]) == ("0","0",None,"no_positive_terminal_flow")
    scenario=sample()
    scenario["rounds"][0]["date"]=scenario["exit"]["date"]
    with localcontext() as ctx:
        ctx.prec=60
        expected=(Decimal("5.5").sqrt()-1).quantize(Decimal("1e-12"))
    assert Decimal(calc(db,world,scenario)["dated_irr"])==expected
    scenario["exit"]["equity_value"]="500"  # 70 repaid on the same day as a 150 outlay.
    assert calc(db,world,scenario)["irr_status"]=="no_positive_terminal_flow"
    scenario["rounds"]=[]
    for value in ("0.001","999999999999999999"):
        scenario["exit"].update(equity_value=value,date="2024-01-02")
        assert calc(db,world,scenario)["irr_status"]=="outside_precision"


def test_exact_financial_results_survive_deep_dilution(db, world):
    as_user(db, world["ids"]["analyst"])
    a=sample()
    a["entry"].update(valuation="2",round_total="1",investment="1")
    a["rounds"]=[dict(valuation_basis="pre_money",valuation="2",round_total="1",investment="0") for _ in range(12)]
    a["exit"].update(equity_value="999999999999999999.999999", date=None)
    r=calc(db,world,a)
    with localcontext() as ctx:
        ctx.prec=90
        ownership=Decimal(2)**12/(3**13)
        proceeds=ownership*Decimal(a["exit"]["equity_value"])
        assert Decimal(r["gross_proceeds"])==proceeds.quantize(Decimal("1e-6"))
        assert Decimal(r["gross_moic"])==proceeds.quantize(Decimal("1e-12"))
    a["entry"].update(valuation="999999999999999999",round_total="0.000001",investment="0.000001")
    a["rounds"]=[]
    a["exit"]["equity_value"]="999999999999999999"
    r=calc(db,world,a)
    assert r["exit_ownership"]=="0" and r["gross_proceeds"]=="0.000001" and r["gross_moic"]=="1"


@pytest.mark.parametrize("kind,field,value",[
    ("scenario","instrument","convertible_note"),("scenario","currency","ZZZ"),("scenario","fund_size","200"),
    ("scenario","currency","XXX"),("scenario","rounds",[{}]*13),("scenario","result",{}),
    ("entry","valuation",2.1),("entry","investment","0"),("entry","investment","201"),
    ("entry","valuation","1e3"),("entry","valuation","012"),("entry","investment","0.0000001"),
    ("entry","valuation","1000000000000000000"),("entry","valuation_basis","enterprise_value"),
    ("entry","option_pool","0.1"),("entry","date","2026-02-30"),("entry","date","2200-01-01"),
    ("later","date","2023-01-01"),("later","round_total","0"),("later","investment","-1"),
    ("exit","equity_value",None),("exit","date","2024-01-02"),("exit","currency","USD"),
])
def test_rejects_ambiguous_assumptions(db, world, kind, field, value):
    as_user(db, world["ids"]["analyst"])
    a=sample()
    target={"scenario":a,"entry":a["entry"],"later":a["rounds"][0],"exit":a["exit"]}[kind]
    target[field]=value
    expect_error(db,"invalid_contract",CALC,world["ws"],world["co"],Jsonb(a))


def test_records_and_retries_obey_private_membership(db, world):
    who,ws,co=world["ids"],world["ws"],world["co"]
    a=sample()
    sid,req=uuid4(),uuid4()
    args=(ws,co,sid,0,req,"Base",Jsonb(a))
    as_user(db,who["analyst"])
    first=q(db,SAVE,*args)[0][0]
    assert first["result"]==calc(db,world,a) and first["version"]==1
    assert q(db,SAVE,*args)[0][0]==first
    other=deepcopy(a)
    other["exit"]["equity_value"]="10000"
    expect_error(db,"idempotency_conflict",SAVE,ws,co,sid,0,req,"Changed",Jsonb(other))
    expect_error(db,"idempotency_conflict",SAVE,ws,co,sid,0,uuid4(),"Changed",Jsonb(other))
    updated=q(db,SAVE,ws,co,sid,1,uuid4(),"Upside",Jsonb(other))[0][0]
    assert updated["version"]==2 and updated["result"]["gross_proceeds"]=="1400"
    assert q(db,SAVE,*args)[0][0]==first
    assert q(db,"select version,title,result->>'gross_proceeds' from investment_scenario_revisions order by version")==[
        (1,"Base","700"),(2,"Upside","1400")]
    for user in ("admin","viewer","outsider"):
        as_user(db,who[user])
        assert q(db,"select id from investment_scenarios")==[]
        assert q(db,"select result from investment_scenario_revisions")==[]
        if user=="admin":
            expect_error(db,"idempotency_conflict",SAVE,ws,co,sid,1,uuid4(),"Peer",Jsonb(a))
        else:
            expect_error(db,"forbidden",CALC,ws,co,Jsonb(a))
            expect_error(db,"forbidden",SAVE,*args)
    as_user(db,who["analyst"])
    expect_error(db,"not_found",CALC,ws,world["co2"],Jsonb(a))
    for tab in ("investment_scenarios","investment_scenario_revisions"):
        assert not q(db,"select has_table_privilege('authenticated',%s,'INSERT,UPDATE,DELETE')",tab)[0][0]
    as_admin_role(db)
    q(db,"update workspace_members set role='viewer' where workspace_id=%s and user_id=%s",ws,who["analyst"])
    as_user(db,who["analyst"])
    assert q(db,"select count(*) from investment_scenario_revisions")==[(2,)]
    expect_error(db,"forbidden",SAVE,*args)
    as_admin_role(db)
    q(db,"update workspace_members set status='revoked' where workspace_id=%s and user_id=%s",ws,who["analyst"])
    as_user(db,who["analyst"])
    assert not q(db,"select id from investment_scenarios")
    expect_error(db,"forbidden",SAVE,*args)


def test_concurrent_saves_share_one_revision_and_detect_stale_edit():
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    import psycopg
    from test_db import DSN

    ws, uid, co, sid = (uuid4() for _ in range(4))

    def race(expected, request_ids):
        barrier = Barrier(2)
        def save(request_id):
            try:
                with psycopg.connect(DSN) as conn:
                    as_user(conn, uid)
                    barrier.wait(timeout=8)
                    return q(conn, SAVE, ws, co, sid, expected, request_id, "Fixture", Jsonb(sample()))[0][0]["version"]
            except psycopg.errors.RaiseException as exc:
                return exc.diag.message_primary
        with ThreadPoolExecutor(2) as pool:
            return list(pool.map(save, request_ids))

    try:
        with psycopg.connect(DSN) as conn:
            q(conn, "insert into auth.users(id,email) values(%s,%s)",uid,f"{uid}@test.invalid")
            q(conn, "insert into workspaces(id,name) values(%s,'Synthetic concurrency')",ws)
            q(conn, "insert into workspace_members(workspace_id,user_id,role) values(%s,%s,'analyst')",ws,uid)
            q(conn, "insert into companies(workspace_id,id,display_name) values(%s,%s,'Synthetic company')",ws,co)
        same = uuid4()
        assert race(0, [same,same]) == [1,1]
        assert set(race(1, [uuid4(),uuid4()])) == {2, "idempotency_conflict"}
        with psycopg.connect(DSN) as conn:
            assert q(conn,"select version from investment_scenario_revisions where workspace_id=%s order by version",ws)==[(1,),(2,)]
    finally:
        with psycopg.connect(DSN) as conn:
            for table in ("investment_scenario_revisions","investment_scenarios","companies","workspace_members"):
                q(conn,f"delete from {table} where workspace_id=%s",ws)
            q(conn,"delete from workspaces where id=%s",ws)
            q(conn,"delete from auth.users where id=%s",uid)
