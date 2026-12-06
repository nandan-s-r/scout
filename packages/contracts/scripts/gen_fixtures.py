"""Generate shared contract fixtures (deterministic). Run: python3 scripts/gen_fixtures.py"""
import hashlib, json, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent / "fixtures"
U = lambda n: f"00000000-0000-4000-8000-{n:012d}"
T = "2026-11-28T10:00:00Z"
WS, REQ, JOB, LEASE, CO, SNAP, MV, IK, CYC = (U(i) for i in range(1, 10))
REQ_ID = "req_fixture"

def canon(o): return json.dumps(o, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
def sha(o): return hashlib.sha256(canon(o).encode()).hexdigest()

def write(kind, name, schema, data, desc):
    p = ROOT / kind / f"{name}.json"
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps({"schema": schema, "description": desc, "data": data}, indent=2, ensure_ascii=False) + "\n")

lease = {"job_id": JOB, "lease_id": LEASE, "fence": 3}
budgets = {"run_searches_remaining": 4, "run_pages_remaining": 17, "run_seconds_remaining": 1020, "month_searches_remaining": 880}
def ok(op, result, cancel=False, lease_exp="2026-11-28T10:05:00Z"):
    return {"ok": True, "op": op, "request_id": REQ_ID, "server_time": T, "lease_expires_at": lease_exp,
            "cancel_requested": cancel, "budgets": budgets, "result": result}
def err(code, msg, retryable, http, retry_after=None, cancel=False):
    d = {"ok": False, "request_id": REQ_ID, "server_time": T, "cancel_requested": cancel,
         "error": {"code": code, "safe_message": msg, "retryable": retryable, "retry_after_seconds": retry_after, "request_id": REQ_ID}}
    return d, http

job = {"job_id": JOB, "parent_job_id": None, "kind": "company_research", "state": "leased", "workspace_id": WS,
       "request_id": REQ, "company_id": CO, "research_cycle_id": CYC, "depth": "quick_screen",
       "query": "photonics optical interconnects", "sector": "photonics", "subtheme": "optical interconnects",
       "stages": ["pre-seed", "seed"],
       "mandate": {"mandate_version_id": MV, "geography": "IN", "max_incorporation_age_years": 10, "research_as_of": "2026-11-28"},
       "limits": {"max_searches": 2, "max_pages": 6, "max_active_seconds": 360, "max_fetch_bytes": 3145728,
                  "max_extracted_chars": 120000, "fetch_timeout_seconds": 20, "max_redirects": 3},
       "completed_steps": []}

snapshot = {"snapshot_id": SNAP, "source_id": "fsid_iisc_incubatees", "canonical_url": "https://example.org/incubatees",
            "final_url": "https://example.org/incubatees", "fetch_status": "ok", "http_status": 200,
            "content_type": "text/html; charset=utf-8", "content_hash": "a" * 64, "byte_length": 48211,
            "extracted_chars": 9120, "retrieved_at": "2026-11-28T09:58:12Z", "published_at": None,
            "source_family": "incubator", "parser_version": "fsid_iisc@0.1.0", "from_cache": False,
            "excerpt": "Lumen Photonics Pvt Ltd - silicon photonics transceivers, Bengaluru", "extraction_status": "extracted"}
claims = [
    {"claim_key": "c1", "subject_type": "company", "subject_ref": CO, "field_path": "product.description",
     "value": {"kind": "text", "text": "silicon photonics transceivers"}, "valid_from": None, "event_date": None,
     "status": "excerpt_grounded", "source_role": "independent", "origin_family": None,
     "extractor_version": "incubator_parser@0.1.0", "model_version": None, "prompt_version": None,
     "support": [{"snapshot_id": SNAP, "quote": "silicon photonics transceivers", "start_offset": 25, "end_offset": 55}]},
    {"claim_key": "c2", "subject_type": "funding_event", "subject_ref": "tmp:funding_event:1", "field_path": "amount",
     "value": {"kind": "money", "amount": "25000000", "currency": "INR", "original_text": "Rs 2.5 crore", "instrument": "grant"},
     "valid_from": None, "event_date": "2025-03-01", "status": "candidate", "source_role": "independent",
     "origin_family": None, "extractor_version": "incubator_parser@0.1.0", "model_version": None, "prompt_version": None,
     "support": [{"snapshot_id": SNAP, "quote": "Rs 2.5 crore", "start_offset": 120, "end_offset": 132}]},
]
dim = lambda s, r: {"state": s, "reasons": [r], "evidence_claim_keys": []}
qa = {"subject_ref": CO, "mandate_version_id": MV, "research_as_of": "2026-11-28", "assessed_at": T, "rules_version": "rules@0.1.0",
      "dimensions": {"company_identity": dim("review", "domain not yet confirmed"), "india_base": dim("unknown", "no HQ evidence"),
                     "incorporation_age": dim("unknown", "no legal incorporation date"), "current_stage": dim("unknown", "no current stage evidence"),
                     "subtheme_relevance": dim("pass", "product matches optical interconnects"), "product_startup": dim("pass", "sells a product")}}
payload = {"snapshots": [snapshot], "candidate_claims": claims, "qualification_assessments": [qa]}
commit = {"op": "commit_batch", "schema_version": "1.0", **lease, "idempotency_key": IK,
          "step_key": f"company_screen:{CO}:v1", **payload, "snapshot_refs": [],
          "usage_receipts": [{"attempt_id": U(20), "provider": "http", "resource": "page_fetch", "units": 1, "outcome": "not_charged"}],
          "output_hash": sha(payload)}
commit_result = {"kind": "commit_batch", "commit_id": U(30), "replayed": False,
                 "accepted_claims": [{"claim_key": "c1", "claim_id": U(31)}, {"claim_key": "c2", "claim_id": U(32)}],
                 "rejected_claims": [], "snapshot_ids": [SNAP]}

R, S = "worker_control.schema.json#/$defs/request", "worker_control.schema.json#/$defs/response"
V = "valid"
write(V, "wc_claim_request", R, {"op": "claim", "schema_version": "1.0", "worker_version": "0.1.0", "capabilities": ["http_text"]}, "Worker asks for work.")
write(V, "wc_claim_response_empty_queue", S, ok("claim", {"kind": "claim", "job": None, "poll_after_seconds": 30}, lease_exp=None) | {"budgets": None}, "Empty queue: job null, poll later. HTTP 200.")
write(V, "wc_claim_response_job", S, ok("claim", {"kind": "claim", "job": {"lease_id": LEASE, "fence": 3, "job": job}}), "Job leased for 5 min; heartbeat every 60 s.")
write(V, "wc_heartbeat_request", R, {"op": "heartbeat", "schema_version": "1.0", **lease, "progress": {"current_step_key": f"company_screen:{CO}:v1", "pages_fetched": 1, "searches_used": 0, "message": None}}, "Heartbeat renews the lease.")
write(V, "wc_heartbeat_response", S, ok("heartbeat", {"kind": "heartbeat"}), "Lease renewed.")
write(V, "wc_heartbeat_response_cancel_requested", S, ok("heartbeat", {"kind": "heartbeat"}, cancel=True), "Cancellation acknowledged: worker must stop before next fetch; further commit_batch -> 409 cancelled; then send complete(partial) or fail.")
reserve = {"op": "reserve_usage", "schema_version": "1.0", **lease, "attempt_id": U(20),
           "provider": "http", "resources": [{"resource": "page_fetch", "units": 1}]}
write(V, "wc_reserve_usage", R, reserve, "Reserve a page before the fetch.")
write("invalid", "wc_reserve_zero", R, {**reserve, "resources": [{"resource": "page_fetch", "units": 0}]},
      "Reservation must be positive.")
write(V, "wc_reserve_usage_response", "worker_control.schema.json#/$defs/response",
      ok("reserve_usage", {"kind": "reserve_usage", "decision": "granted"}), "Permission to attempt one external call.")
plan = {"version": 1, "topic": "optical interconnects", "phrases": ["optical links"],
        "source_targets": [{"source_id": "example_cohort", "config_hash": "a" * 64}],
        "evidence_questions": ["What prototype was demonstrated?"], "vocabulary_version": "v1",
        "page_limit": 6, "search_limit": 2}
plan_request = {"op": "discovery_plan", "schema_version": "1.0", **lease, "plan": plan}
write(V, "wc_discovery_plan_request", R, plan_request, "Persist the first discovery plan for a leased job.")
write(V, "wc_discovery_plan_response", S, ok("discovery_plan", {"kind": "discovery_plan", "plan": plan}),
      "Return the original plan on every accepted retry.")
write("invalid", "wc_discovery_plan_invalid_terms", R, {**plan_request, "plan": {**plan, "phrases": [""]}},
      "A matching phrase must contain at least one character.")
write(V, "wc_checkpoint_request", R, {"op": "checkpoint", "schema_version": "1.0", **lease, "step": {"step_key": f"company_screen:{CO}:v1", "status": "completed", "input_hash": "b" * 64, "policy_version": "policy@0.1.0", "schema_version": "1.0", "output_hash": commit["output_hash"], "output_refs": [U(30)]}}, "Record a completed step (resume boundary).")
write(V, "wc_commit_batch_request", R, commit, "Commit evidence. output_hash = sha256(canonical JSON of snapshots+candidate_claims+qualification_assessments, sorted keys, no spaces).")
write(V, "wc_commit_batch_response", S, ok("commit_batch", commit_result), "First commit.")
write(V, "wc_commit_batch_response_replayed", S, ok("commit_batch", commit_result | {"replayed": True}), "Response to the first commit was lost; worker retried same idempotency_key + same output_hash -> original result, replayed=true. HTTP 200.")
write(V, "wc_complete_request", R, {"op": "complete", "schema_version": "1.0", **lease, "outcome": "partial", "summary": "Screen done; funding not found.", "missing_work": ["funding_evidence"]}, "Partial completion is honest completion.")
write(V, "wc_fail_request", R, {"op": "fail", "schema_version": "1.0", **lease, "error_code": "source_blocked", "safe_message": "All permitted sources blocked.", "retryable": False}, "Non-retryable failure.")
for name, (d, http), desc in [
    ("wc_error_stale_lease", err("stale_lease", "Lease expired or superseded.", False, 409), "Expired lease / old fence: HTTP 409; stop work, do not retry this lease."),
    ("wc_error_idempotency_conflict", err("idempotency_conflict", "Key reused with different output_hash.", False, 409), "Same idempotency_key, DIFFERENT output_hash: HTTP 409, nothing committed."),
    ("wc_error_cancelled", err("cancelled", "Job cancelled.", False, 409, cancel=True), "commit_batch after acknowledged cancellation: HTTP 409."),
    ("wc_error_rate_limited", err("rate_limited", "Slow down.", True, 429, retry_after=30), "HTTP 429 with Retry-After."),
    ("wc_error_invalid_credential", err("invalid_credential", "Worker token invalid or revoked.", False, 401), "HTTP 401: token revoked; stop."),
]:
    write(V, name, S, d, desc + f" (HTTP {http})")

write(V, "research_request_live", "research_request.schema.json", {"schema_version": "1.0", "request_type": "live_discovery", "query": "photonics optical interconnects", "sector": "photonics", "subtheme": "optical interconnects", "stages": ["pre-seed", "seed", "pre-Series A"], "depth": "quick_screen", "target_results": 25, "mandate_version": "server-selected-current-version", "idempotency_key": IK}, "Plan sec 7 example.")
write(V, "qualification_assessment", "qualification_assessment.schema.json", qa, "Mostly unknown: an honest early screen.")
write(V, "draft_request", "draft.schema.json", {"schema_version": "1.0", "recipient_person_id": U(40), "goal": "Ask for a 20-minute technical intro on their transceiver work", "evidence_claim_ids": [U(31)], "relationship_context": None, "format": "email", "sender_profile_id": None, "tone": None, "max_words": 150, "idempotency_key": U(41)}, "Sender missing -> saved as needs_context draft.")

write(V, "source_snapshot_no_usable_text", "source_snapshot.schema.json", snapshot | {"snapshot_id": U(50), "content_hash": "c" * 64, "extracted_chars": 0, "excerpt": None, "extraction_status": "no_usable_text"}, "HTTP 200 but nothing extractable: keep the observation, claim nothing from it.")
I = "invalid"
write(I, "source_snapshot_bad_extraction_status", "source_snapshot.schema.json", snapshot | {"extraction_status": "guessed"}, "Unknown extraction status.")
write(I, "worker_claim_analyst_confirmed", "claim.schema.json", claims[0] | {"status": "analyst_confirmed"}, "Workers may never set analyst_confirmed.")
write(I, "claim_money_float", "claim.schema.json", claims[1] | {"value": {"kind": "money", "amount": 25000000.0, "currency": "INR"}}, "Money must be a decimal string.")
write(I, "claim_no_support", "claim.schema.json", claims[0] | {"support": []}, "Every claim needs a source excerpt.")
write(I, "research_request_deep_diligence", "research_request.schema.json", {"schema_version": "1.0", "request_type": "live_discovery", "query": "x ray", "depth": "deep_diligence", "idempotency_key": IK}, "deep_diligence is R2.")
write(I, "research_request_sets_workspace", "research_request.schema.json", {"schema_version": "1.0", "request_type": "live_discovery", "query": "photonics", "depth": "quick_screen", "idempotency_key": IK, "workspace_id": WS}, "Client cannot pick workspace.")
write(I, "wc_commit_batch_too_many_claims", R, commit | {"candidate_claims": [claims[0] | {"claim_key": f"c{i}"} for i in range(51)]}, "Max 50 claims per batch.")
write(I, "wc_unknown_op", R, {"op": "drop_table", "schema_version": "1.0"}, "Unknown ops rejected.")
write(I, "wc_heartbeat_missing_fence", R, {"op": "heartbeat", "schema_version": "1.0", "job_id": JOB, "lease_id": LEASE}, "Lease ops need fence.")
write(I, "draft_request_sent_flag", "draft.schema.json", {"schema_version": "1.0", "recipient_person_id": U(40), "goal": "Intro call please", "evidence_claim_ids": [U(31)], "format": "email", "idempotency_key": U(41), "send": True}, "No send capability exists.")
print("fixtures written")
