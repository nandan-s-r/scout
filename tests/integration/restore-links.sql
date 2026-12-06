-- Compare the exact linked records across the two databases, including generated UUIDs,
-- previous text, authorship, evidence, retrieval timestamps and queue lineage.
with evidence as (
  select parent.id as discovery,child.id as child,child.research_cycle_id as cycle,child.company_id,
    c.id as cited,cs.id as support,s.id as snapshot,s.retrieved_at,s.content_hash,cs.quote,c.value,p.plan,p.created_at as plan_time,
    a.attempt_id as page_attempt,a.http_source_id,a.http_targets,a.http_reserved_at,a.http_not_before
  from public.research_jobs parent join public.research_jobs child on child.parent_job_id=parent.id
  join public.discovery_plans p on p.job_id=parent.id and p.workspace_id=parent.workspace_id
  join public.usage_attempts a on a.workspace_id=parent.workspace_id and a.job_id=parent.id
    and a.http_source_id='example_cohort' and a.outcome='charged' and a.http_not_before>a.http_reserved_at+interval '1 day'
  join public.claims c on c.subject_id=child.company_id and c.job_id=parent.id
  join public.claim_support cs on cs.claim_id=c.id join public.source_snapshots s on s.id=cs.snapshot_id
  where parent.kind='discovery' and child.kind='company_research' and c.field_path='product.description'
    and c.grounding_checked_by='server' and c.status='excerpt_grounded' and position(cs.quote in s.excerpt)>0
), revisions as (
  select e.*,d.id as draft,d.job_id as draft_job,dr.revision as v,dr.body,ir.decision_id,
    ir.label,ir.rationale,ir.author_user_id,ir.created_at as decided_at
  from evidence e join public.investment_decision_revisions ir on e.cited=any(ir.evidence_claim_ids)
    and ir.considered_job_id=e.child
  join public.investment_decisions i on i.id=ir.decision_id and i.company_id=e.company_id
    and i.current_revision=2 and i.visibility='private'
  join public.draft_revisions dr on dr.revision=ir.revision and e.cited=any(dr.evidence_claim_ids)
  join public.drafts d on d.id=dr.draft_id and d.current_revision=2 and d.owner_id=i.owner_user_id
  join public.research_jobs dj on dj.id=d.job_id and dj.visibility='private' and dj.state='completed'
)
select jsonb_agg(to_jsonb(revisions) order by v) from revisions
having count(*)=2 and array_agg(label order by v)=array['watch','pursue']
 and bool_or(v=2 and body='Human-reviewed transceiver question.');
