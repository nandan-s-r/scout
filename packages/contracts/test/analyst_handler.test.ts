import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import test from "node:test";
import Ajv2020 from "ajv/dist/2020.js";
import addFormats from "ajv-formats";
import {handleAnalyst, type Endpoint} from "../../../supabase/functions/_shared/analyst.ts";
import {analystSchemas} from "../../../supabase/functions/_shared/analyst_schemas.ts";

const load = (path: string) => JSON.parse(readFileSync(new URL(path, import.meta.url), "utf8"));
const ajv = new (Ajv2020 as any)({strict:false});
(addFormats as any)(ajv);
ajv.addSchema(load("../schemas/common.schema.json"));
const schemas = {"research-submit": load("../schemas/research_request.schema.json"), "draft-request": load("../schemas/draft.schema.json"), ...analystSchemas};
const check = Object.fromEntries(Object.entries(schemas).map(([k,s]) => [k,ajv.compile(s)]));
const ws = crypto.randomUUID(), actor = crypto.randomUUID(), token = "session";
function fixture(endpoint: Endpoint, body: unknown, bearer = token, method = "POST") {
  const calls: {name: string; args: Record<string, unknown>}[] = [];
  const request = new Request("http://local.test/", {method, headers: {"authorization": "Bearer "+bearer, "x-workspace-id": ws},
    body: method === "POST" ? JSON.stringify(body) : undefined});
  const result = handleAnalyst(endpoint,request,{
    authenticate: async t => t === token ? actor : null,
    validate: (name,body) => check[name](body) ? [] : [{path:"/",message:"invalid"}],
    rpc: async (name,args) => { calls.push({name,args}); return {id: "new"}; },
  });
  return {calls,result};
}
test("verified identity and selected workspace reach the user RPCs", async () => {
  const cases = [
    ["research-submit","submit_research",load("../fixtures/valid/research_request_live.json").data,202],
    ["company-memos","company_memos",{op:"list",company_id:crypto.randomUUID()},200],
    ["research-cancel","scoped_cancel",{job_id: crypto.randomUUID()},200],
    ["draft-request","request_draft",load("../fixtures/valid/draft_request.json").data,202],
    ["analyst-mutate","analyst_mutate",{op:"review_claim",claim_id:crypto.randomUUID(),status:"rejected",reason:"Wrong company"},200],
    ["membership-admin","manage_membership",{op:"list_members"},200],
  ] as const;
  for (const [route,name,body,status] of cases) {
    const {result,calls} = fixture(route,body);
    assert.equal((await result).status,status);
    assert.equal(calls[0].name,name);
    assert.equal(calls[0].args.p_user_id,actor);
    assert.equal(calls[0].args.p_workspace_id,ws);
  }
});
test("invalid sessions, unknown write fields and oversized bodies never issue RPCs", async () => {
  const cases = [
    [fixture("analyst-mutate",{op:"add_note"},"expired"),401],
    [fixture("research-submit",load("../fixtures/invalid/research_request_sets_workspace.json").data),400],
    [fixture("analyst-mutate",{op:"review_claim",reason:"  "}),400],
    [fixture("draft-request",load("../fixtures/invalid/draft_request_sent_flag.json").data),400],
    [fixture("membership-admin",{op:"list_members",user_id:actor}),400],
    [fixture("analyst-mutate",{op:"add_note",body:"界".repeat(12000)}),413],
  ] as const;
  for (const [{result,calls},status] of cases) {
    assert.equal((await result).status,status);
    assert.deepEqual(calls,[]);
  }
});
test("preflight allows workspace selection; credential registration persists only the hash", async () => {
  const preflight = await fixture("membership-admin",null,"","OPTIONS").result;
  assert.equal(preflight.status,204);
  assert.match(preflight.headers.get("access-control-allow-headers")!,/x-workspace-id/);
  const {result,calls} = fixture("membership-admin",{op:"register_worker",name:"Pilot"});
  const response = await result;
  const payload = await response.json();
  assert.equal(response.headers.get("cache-control"),"no-store");
  assert.match(payload.token,/^[0-9a-f]{64}$/);
  assert.equal(calls[0].args.p_token_hash,createHash("sha256").update(payload.token).digest("hex"));
  assert.ok(!JSON.stringify(calls).includes(payload.token));
});

test("decision and technical operations derive the reviewer from the session", async () => {
  const decision = {op:"decision_create",decision_id:crypto.randomUUID(),company_id:crypto.randomUUID(),label:"pass",
    rationale:"Insufficient technical evidence",research_as_of:"2026-11-30",evidence_claim_ids:[]};
  const proof = {op:"technical_assess",company_id:decision.company_id,dimension:"ip_ownership",status:"unknown",
    basis:"patent_application",explanation:"Ownership requires separate evidence",supporting_claim_ids:[],counter_claim_ids:[]};
  for (const [body, rpc] of [[decision, "decision_mutate"], [proof, "assess_technical_evidence"]] as const) {
    const {result,calls}=fixture("analyst-mutate",body);
    assert.equal((await result).status,200);
    assert.equal(calls[0].name,rpc);
    assert.equal(calls[0].args.p_user_id,actor);
    const forged = fixture("analyst-mutate",{...body,author_user_id:actor});
    assert.equal((await forged.result).status,400);
    assert.deepEqual(forged.calls,[]);
  }
});

test("private memo requests accept only human sections and selected claim IDs", async () => {
  const body = {
    op: "save", company_id: crypto.randomUUID(), memo_id: crypto.randomUUID(), expected_version: 0,
    idempotency_key: crypto.randomUUID(), title: "Research memo", sections: {risks: "Check independently."}, claim_ids: [],
  };
  const {result,calls} = fixture("company-memos",body);
  assert.equal((await result).status,200);
  assert.deepEqual(calls,[{name:"company_memos",args:{p_user_id:actor,p_workspace_id:ws,p_input:body}}]);
  for (const invalid of [{...body,visibility:"team"}, {...body,author_id:actor}, {...body,sections:{sourced_facts:"Unverified"}},
    {...body,claim_ids:[ws,ws]}, {...body,expected_version:-1}]) {
    const rejected = fixture("company-memos",invalid);
    assert.equal((await rejected.result).status,400);
    assert.deepEqual(rejected.calls,[]);
  }
});
