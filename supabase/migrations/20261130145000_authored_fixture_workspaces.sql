-- Only a trusted fixture bootstrap sets this flag. Existing workspace membership
-- policies govern reads of it with the rest of the workspace metadata.
alter table public.workspaces add column contains_authored_fixtures boolean not null default false;

-- Rehearsals run before the marker existed can be identified by their authored
-- bytes at the exact synthetic source. A company name or workspace name is ambiguous.
update public.workspaces w set contains_authored_fixtures = true
where exists (
  select from public.source_snapshots s
  where s.workspace_id = w.id and (s.source_id, s.canonical_url, s.content_hash) in (
    ('fsid_iisc_incubatees', 'https://source.example/list', 'efaec77de59ce477e1bf260337dae1a1b87a1138480ea337fa07d8309012c17c'),
    ('example_optics', 'https://optics.example/', 'acbef9d49ed6b7a3007de7a87cbabbed2ddde605b4c41b50d5f2fa50cfffb595')
  )
);
