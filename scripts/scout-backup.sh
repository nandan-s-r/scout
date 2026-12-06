#!/usr/bin/env bash
# Requires pg_dump/psql matching the server major, GnuPG, sha256sum and a libpq service.
# With SCOUT_PG_CONTAINER set, use the Postgres tools inside that local Docker container.
set -euo pipefail
umask 077
pgtool() {
  if [[ -n "${SCOUT_PG_CONTAINER:-}" ]]; then
    docker exec -i "$SCOUT_PG_CONTAINER" "$1" -U postgres -d postgres "${@:2}"
  else
    : "${PGSERVICE:?Set PGSERVICE to the named database in your libpq service file}"
    "$@"
  fi
}
query() { pgtool psql -XqtA -v ON_ERROR_STOP=1 "$@"; }
usage() {
  echo "Usage: scout-backup.sh export ARCHIVE.gpg RECIPIENT_FINGERPRINT | restore ARCHIVE.gpg" >&2
  exit 2
}
[[ $# -ge 2 ]] || usage
action=$1
archive=$2
if [[ "$action" == export && $# == 3 ]]; then
  [[ ! -e "$archive" ]] || { echo "Archive exists" >&2; exit 1; }
  [[ "$3" =~ ^([a-fA-F0-9]{40}|[a-fA-F0-9]{64})$ ]] || { echo "Use the backup recipient's full fingerprint" >&2; exit 1; }
  versions=$(query -c "select string_agg(version,',' order by version) from supabase_migrations.schema_migrations")
  [[ "$versions" =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo "Missing migration history" >&2; exit 1; }
  query -c 'select 1 from public.workspace_backup_status limit 0' >/dev/null
  tmp=$(mktemp -- "$(dirname -- "$archive")/.scout-export.XXXXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  {
    cat <<SQL
-- Scout encrypted logical export. Requires an empty target with identical migration versions.
do \$guard\$
begin
  if (select string_agg(version,',' order by version) from supabase_migrations.schema_migrations) is distinct from '$versions'
    then raise exception 'Migration versions differ'; end if;
  if exists(select from public.workspaces) or exists(select from auth.users)
    then raise exception 'Restore target already contains users or workspaces'; end if;
end \$guard\$;
create temporary table scout_restore_triggers on commit drop as
select t.tgname, t.tgrelid::regclass as target,t.tgenabled from pg_catalog.pg_trigger t
join pg_catalog.pg_class c on c.oid=t.tgrelid
join pg_catalog.pg_namespace n on n.oid=c.relnamespace
where n.nspname='public' and not t.tgisinternal and t.tgenabled<>'D';
do \$trg\$ declare t record; begin
  for t in select * from scout_restore_triggers loop
    execute format('alter table %s disable trigger %I',t.target,t.tgname);
  end loop;
end \$trg\$;
SQL
    # One database snapshot. Include the private memo tables by name so future
    # internal operational or secret tables are never picked up implicitly.
    # pg_dump permits unmatched individual patterns on earlier Scout schemas.
    pgtool pg_dump --data-only --no-owner --no-privileges --quote-all-identifiers \
      --table='public.*' --table='scout_internal.company_memos' --table='scout_internal.company_memo_revisions' \
      --table='auth.users' --table='auth.identities' || exit 1
    cat <<'SQL'
do $trg$ declare t record; begin
  for t in select * from pg_temp.scout_restore_triggers loop
    execute format('alter table %s enable %s trigger %I',t.target,
      case t.tgenabled when 'A' then 'always' when 'R' then 'replica' else '' end,t.tgname);
  end loop;
end $trg$;
SQL
    echo 'update public.worker_tokens set revoked_at=now() where revoked_at is null;'
  } | gpg --batch --trust-model always --recipient "$3" --encrypt > "$tmp"
  # Link publishes atomically without replacing a concurrent backup.
  ln -- "$tmp" "$archive"
  checksum=$(sha256sum -- "$archive" | cut -d' ' -f1)
  query -v digest="$checksum" <<'SQL'
insert into public.workspace_backup_status(workspace_id,completed_at,archive_sha256)
select id,clock_timestamp(),:'digest' from public.workspaces
on conflict(workspace_id) do update set completed_at=excluded.completed_at,archive_sha256=excluded.archive_sha256;
SQL
  echo "Backup completed. SHA-256 $checksum"
elif [[ "$action" == restore && $# == 2 ]]; then
  [[ -s "$archive" ]] || { echo "Missing encrypted archive" >&2; exit 1; }
  # Feed SQL only after GPG verifies the entire ciphertext. Use a private, encrypted
  # local volume or tmpfs as TMPDIR for the brief decrypted staging file.
  tmp=$(mktemp -- "${TMPDIR:-/tmp}/.scout-restore.XXXXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  gpg --decrypt "$archive" > "$tmp"
  query -1 < "$tmp" >/dev/null
  echo "Restore transaction committed."
else
  usage
fi
