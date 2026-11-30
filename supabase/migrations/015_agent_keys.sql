-- API keys for Claude / automation, used only by the `agent` Edge Function.
-- ro keys read places, posts (including drafts) and reports; rw keys can also update places and
-- create or edit drafts. No key can publish, send newsletters or delete: the function has no such
-- operations. Only a SHA-256 hash of each key is stored; the key is shown once when issued.
begin;

create table public.agent_keys(
 id uuid primary key default gen_random_uuid(),
 name text not null unique check(length(name) between 1 and 80),
 scope text not null check(scope in ('ro','rw')),
 key_hash text not null unique check(key_hash ~ '^[0-9a-f]{64}$'),
 owner_id uuid references auth.users(id),
 created_at timestamptz not null default now(),
 last_used_at timestamptz,
 revoked_at timestamptz,
 check(scope='ro' or owner_id is not null)
);
alter table public.agent_keys enable row level security;
revoke all on public.agent_keys from anon,authenticated;
grant select on public.agent_keys to authenticated;
create policy agent_keys_admin_read on public.agent_keys for select to authenticated using(public.is_admin());

create table public.agent_audit(
 id bigint generated always as identity primary key,
 key_id uuid not null references public.agent_keys(id),
 at timestamptz not null default now(),
 action text not null check(length(action) between 1 and 60),
 target text not null default '',
 detail jsonb not null default '{}'::jsonb
);
alter table public.agent_audit enable row level security;
revoke all on public.agent_audit from anon,authenticated;
grant select on public.agent_audit to authenticated;
create policy agent_audit_admin_read on public.agent_audit for select to authenticated using(public.is_admin());
create index agent_audit_key_at on public.agent_audit(key_id,at desc);

-- Issue a key. Run in the SQL Editor (as the database owner) or as a signed-in admin.
-- rw keys need an owner: drafts they create are authored by that user.
--   select public.issue_agent_key('claude · dima', 'rw', 'you@example.com');
--   select public.issue_agent_key('claude · reports', 'ro');
create function public.issue_agent_key(key_name text, key_scope text, owner_email text default null)
returns text language plpgsql security definer set search_path='' as $$
declare k text; owner uuid;
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required'; end if;
 if key_scope not in ('ro','rw') then raise exception 'Scope must be ro or rw'; end if;
 if owner_email is not null then
  select id into owner from auth.users where lower(email)=lower(owner_email);
  if owner is null then raise exception 'No user with email %', owner_email; end if;
 elsif auth.uid() is not null then owner := auth.uid();
 end if;
 if key_scope='rw' and owner is null then raise exception 'rw keys need owner_email'; end if;
 k := 'ak_'||key_scope||'_'||replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-','');
 insert into public.agent_keys(name,scope,key_hash,owner_id) values(key_name,key_scope,encode(sha256(convert_to(k,'UTF8')),'hex'),owner);
 return k;
end;$$;

create function public.revoke_agent_key(key_name text) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required'; end if;
 update public.agent_keys set revoked_at=now() where name=key_name and revoked_at is null;
 if not found then raise exception 'No active key named %', key_name; end if;
end;$$;

revoke all on function public.issue_agent_key(text,text,text) from public,anon;
revoke all on function public.revoke_agent_key(text) from public,anon;
grant execute on function public.issue_agent_key(text,text,text) to authenticated;
grant execute on function public.revoke_agent_key(text) to authenticated;

commit;
