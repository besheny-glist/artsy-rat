-- AI Agents in Studio: names are per person, and connecting again with a name you already use
-- quietly gives that agent a new key (new settings, another 7 days) instead of saying "name taken".
-- Studio manages keys by id; the by-name functions stay for the SQL Editor and refuse ambiguous names.
begin;

alter table public.agent_keys drop constraint agent_keys_name_key;
create unique index agent_keys_owner_name on public.agent_keys(owner_id,name) where owner_id is not null;
create unique index agent_keys_ownerless_name on public.agent_keys(name) where owner_id is null;

-- One key by name, for the SQL Editor helpers.
create function public._agent_key_named(key_name text) returns uuid language plpgsql stable security definer set search_path='' as $$
declare n int; kid uuid;
begin
 select count(*),min(id::text)::uuid into n,kid from public.agent_keys where name=key_name and revoked_at is null;
 if n=0 then raise exception 'No active key named %',key_name;end if;
 if n>1 then raise exception 'Several people have a key named %; manage it in Studio → AI Agents',key_name;end if;
 return kid;
end;$$;

-- Connect: a new key, or a fresh one for your agent with the same name (also one you disconnected).
create or replace function public.create_agent_key(key_name text, key_scope text, allow_apply boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare k text; r public.agent_keys;
begin
 if auth.uid() is null or not public.is_admin() then raise exception 'Administrator required';end if;
 key_name:=btrim(coalesce(key_name,''));
 if key_name='' or length(key_name)>80 then raise exception 'Give the key a name (up to 80 characters)';end if;
 if key_scope not in ('ro','rw') then raise exception 'Scope must be ro or rw';end if;
 if allow_apply and key_scope<>'rw' then raise exception 'Only read-write keys can apply changes';end if;
 k:=public._new_agent_key(key_scope);
 update public.agent_keys set scope=key_scope,can_apply=allow_apply,key_hash=encode(sha256(convert_to(k,'UTF8')),'hex'),
  expires_at=now()+public.agent_key_life(),rotated_at=now(),last_used_at=null,revoked_at=null
 where owner_id=auth.uid() and name=key_name returning * into r;
 if r.id is null then
  insert into public.agent_keys(name,scope,key_hash,owner_id,can_apply) values(key_name,key_scope,encode(sha256(convert_to(k,'UTF8')),'hex'),auth.uid(),allow_apply)
  returning * into r;
 end if;
 return jsonb_build_object('id',r.id,'name',r.name,'scope',r.scope,'key',k,'expires_at',r.expires_at);
end;$$;

-- Studio, by id: renew (new key, 7 more days, old one stops), disconnect, and what it can do.
create function public.renew_agent_key(key_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.agent_keys; k text;
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 select * into r from public.agent_keys where id=key_id;
 if r.id is null then raise exception 'Key not found';end if;
 if r.revoked_at is not null then raise exception 'This agent was disconnected; connect it again';end if;
 k:=public._new_agent_key(r.scope);
 update public.agent_keys set key_hash=encode(sha256(convert_to(k,'UTF8')),'hex'),expires_at=now()+public.agent_key_life(),rotated_at=now(),last_used_at=null
 where id=r.id returning * into r;
 return jsonb_build_object('id',r.id,'name',r.name,'scope',r.scope,'key',k,'expires_at',r.expires_at);
end;$$;

create function public.disconnect_agent_key(key_id uuid) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 update public.agent_keys set revoked_at=now() where id=key_id and revoked_at is null;
end;$$;

create function public.set_agent_key_access(key_id uuid, allowed boolean) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 update public.agent_keys set can_apply=allowed where id=key_id and revoked_at is null and (not allowed or scope='rw');
 if not found then raise exception 'Only connected read-write agents can make changes';end if;
end;$$;

-- SQL Editor helpers by name, now that two people may use the same name.
create or replace function public.rotate_agent_key(key_name text) returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 return public.renew_agent_key(public._agent_key_named(key_name));
end;$$;

create or replace function public.revoke_agent_key(key_name text) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 perform public.disconnect_agent_key(public._agent_key_named(key_name));
end;$$;

create or replace function public.set_agent_key_apply(key_name text, allowed boolean) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 perform public.set_agent_key_access(public._agent_key_named(key_name),allowed);
end;$$;

revoke all on function public._agent_key_named(text) from public,anon,authenticated;
revoke all on function public.renew_agent_key(uuid),public.disconnect_agent_key(uuid),public.set_agent_key_access(uuid,boolean) from public,anon;
grant execute on function public.renew_agent_key(uuid),public.disconnect_agent_key(uuid),public.set_agent_key_access(uuid,boolean) to authenticated;

commit;
