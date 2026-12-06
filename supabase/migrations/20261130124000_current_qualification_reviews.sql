create view public.current_qualification_reviews with (security_invoker=true) as
select distinct on (workspace_id, assessment_id, dimension)
  workspace_id, assessment_id, dimension, state, reason
from public.qualification_reviews
order by workspace_id, assessment_id, dimension, created_at desc, id;

revoke all on public.current_qualification_reviews from public, anon, authenticated;
grant select on public.current_qualification_reviews to authenticated;
