// JSON schemas used by the Edge handler and its offline tests.
import { memoSchema } from "../company-memos/schema.ts";
const uuid = {type: "string", format: "uuid"};
const text = (maxLength: number) => ({type: "string", minLength: 1, maxLength, pattern: "\\S"});
const visibility = {enum: ["private", "team"]};
const bool = {type: "boolean"};
const revision = {type: "integer", minimum: 1};
function object(properties: Record<string, unknown>, required = Object.keys(properties)) {
  return {type: "object", properties, required, additionalProperties: false};
}
function action(op: string, fields: Record<string, unknown>, optional: string[] = []) {
  const properties = {op: {const: op}, ...fields};
  return object(properties, Object.keys(properties).filter(key => !optional.includes(key)));
}
const claimIds = {type: "array", items: uuid, maxItems: 20, uniqueItems: true};
const date = {type: "string", format: "date"};
const decisionFields = {
  label: {enum: ["pursue","watch","pass","revisit"]}, rationale: text(3000),
  research_as_of: date, evidence_claim_ids: claimIds, reason_tags: {type: "array", maxItems: 12, items: text(60), uniqueItems: true},
  considered_job_id: uuid, revisit_on: date, revisit_trigger: text(500),
};
const optionalDecision = ["reason_tags","considered_job_id","revisit_on","revisit_trigger"];
const citation = {
  submission_key: uuid, value: text(500), quote: text(1200), reason: text(1000),
  source_url: {type: "string", format: "uri", maxLength: 2000, pattern: "^https?://"},
  observed_at: {type: "string", format: "date-time"}, published_on: date,
  source_role: {enum: ["first_party","official_record","independent","syndicated","unknown"]},
};
export const analystSchemas = {
  "company-memos": memoSchema,
  "research-export": {oneOf: [
    object({kind:{const:"weekly_operations"}, week_of:date}),
    object({kind:{const:"profile"}, company_id:uuid, cursor:object({
      revision:{type:"string",pattern:"^[0-9a-f]{64}$"},offset:{type:"integer",minimum:1,maximum:2147483647}
    })}, ["kind","company_id"]),
    object({kind:{const:"companies"}, company_ids:{type:"array",items:uuid,minItems:1,maxItems:100,uniqueItems:true}}),
    object({kind:{const:"draft"}, draft_id:uuid, revision}),
  ]},
  "research-cancel": object({job_id: uuid}),
  "analyst-mutate": {oneOf: [
    action("link_company_identity", {link_id:uuid, alias_id:uuid, canonical_id:uuid, alias_claim_id:uuid, canonical_claim_id:uuid,
      basis:{enum:["shared_homepage","registration_identifier","documented_alias"]},reason:text(1000)}),
    action("undo_identity_link", {link_id:uuid,reason:text(1000)}),
    action("create_company_from_source", {...citation, field:{const:"name"}, visibility:{const:"team"}}, ["published_on"]),
    action("record_company_evidence", {...citation, company_id:uuid, visibility, field:{enum:["name","website","headquarters.country","operating_base.country","parent.country","legal.incorporation_date","stage.assessed_current","product.description","team.reported_founder","subtheme.relevance","product.startup"]},
      topic_sector:text(100), effective_on:date, legal_entity_id:uuid, legal_name:text(200)}, ["published_on","effective_on","legal_entity_id","legal_name","topic_sector"]),
    action("record_professional", {person_id:uuid,role_id:uuid,idempotency_key:uuid,
      category:{enum:["employment","education","prior_venture","publication","patent","technical_work","professional_page","published_work_email","company_inbox"]},
      detail:text(400),quote:text(1200),source_url:{type:"string",format:"uri",maxLength:2000},observed_at:{type:"string",format:"date-time"},
      source_role:{enum:["first_party","independent","official_record","syndicated","unknown"]},reason:text(1000),
      started_on:date,ended_on:date,published_on:date}, ["started_on","ended_on","published_on"]),
    action("decision_create", {company_id: uuid, decision_id: uuid, visibility, ...decisionFields}, [...optionalDecision,"visibility"]),
    action("decision_revise", {decision_id: uuid, expected_version: revision, ...decisionFields}, optionalDecision),
    action("decision_archive", {decision_id: uuid, expected_version: revision, rationale: text(3000)}),
    action("decision_set_visibility", {decision_id: uuid, expected_version: revision, visibility}),
    action("technical_assess", {company_id: uuid, dimension: {enum: ["prototype","performance","independent_evaluation","integration","manufacturability","ip_ownership","customer_validation","engineering_dependency"]},
      status: {enum: ["unknown","self_reported","demonstrated","independently_supported","disputed","not_applicable"]},
      basis: {enum: ["undetermined","measured","simulated","prototype_demo","patent_application","granted_patent","university_owned_ip","pilot","paid_customer","independent_test","other"]},
      supporting_claim_ids: claimIds, counter_claim_ids: claimIds, explanation:text(3000),
      test_conditions:text(1500), next_question:text(1000), review_by:date, supersedes_id:uuid},
      ["test_conditions","next_question","review_by","supersedes_id"]),
    action("record_funding_report", {company_id:uuid, event_id:uuid, submission_key:uuid,
      source_url:citation.source_url, quote:citation.quote, source_role:citation.source_role, observed_at:citation.observed_at,
      published_on:date, event_on:date, instrument:{enum:["equity","debt","grant","convertible","unknown"]},
      amount_scope:{enum:["individual_closing","financing_total","unspecified"]},
      reported_amount:text(200), party:text(200), round_label:text(120)},
      ["event_id","published_on","event_on","reported_amount","party","round_label"]),
    action("add_note", {company_id: uuid, body: text(5000), visibility}),
    action("create_shortlist", {name: text(120), visibility}),
    action("set_shortlist_member", {company_id: uuid, shortlist_id: uuid, included: bool}),
    action("add_task", {company_id: uuid, body: text(1000)}),
    action("set_task_done", {task_id: uuid, done: bool}),
    action("review_claim", {claim_id: uuid, status: {enum: ["analyst_confirmed","disputed","rejected"]}, reason: text(1000)}),
    action("confirm_founder", {claim_id: uuid, person_id: uuid}, ["person_id"]),
    action("review_qualification", {assessment_id: uuid, dimension: {enum: ["company_identity","india_base","incorporation_age","current_stage","subtheme_relevance","product_startup"]},
      state: {enum: ["pass","fail","unknown","review"]}, reason: text(1000), evidence_claim_ids: claimIds}, ["evidence_claim_ids"]),
    action("save_sender", {sender_name: text(120), title: text(120), signature: text(500)}),
    action("revise_draft", {draft_id: uuid, expected_revision: revision, body: text(10000), sender_profile_id: uuid}, ["sender_profile_id"]),
    action("review_draft", {draft_id: uuid, expected_revision: revision}),
    action("archive_draft", {draft_id: uuid, expected_revision: revision}),
  ]},
  "membership-admin": {oneOf: [
    action("list_members", {}),
    action("list_audit", {before:{type:"string",pattern:"^[1-9][0-9]{0,17}$"}}, ["before"]),
    action("set_member", {member_id: uuid, role: {enum: ["admin","analyst","viewer"]}, status: {enum: ["active","revoked"]}}),
    action("register_worker", {name: text(120)}),
    action("rotate_worker", {worker_id: uuid}),
  ]},
};
