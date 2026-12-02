-- Suggested changes ("changes"): proposed edits to live places and posts, reviewed in Studio.
-- Anyone allowed to suggest (admins, members of a place, agent keys through the `agent` Edge Function)
-- creates an open change: a list of {path, before, after}. `before` is captured by the server.
-- An admin approves (all or some fields) or rejects it. Approving re-checks every field: if the live
-- value no longer equals `before`, that field is outdated and is not applied.
-- Admins' direct saves can go through save_change, so History shows every change.
-- Until Studio has a review screen, approve from the SQL Editor:
--   select id,target_label,author_label,changes from public.changes where status='open';
--   select public.review_change('<id>', true);   -- or false to reject
-- An agent applies changes itself only when its user asks and an admin allowed that key:
--   select public.set_agent_key_apply('dima · laptop', true);
-- Agent keys last agent_key_life() (7 days) and are then renewed in Studio → AI Agents
-- (create_agent_key, rotate_agent_key, revoke_agent_key), or in the SQL Editor:
--   select public.rotate_agent_key('dima · laptop');
-- Details (values, note, sources) are kept for change_keep() after review, then trimmed to
-- who / where / which fields / result / reviewer note.
begin;

-- ---------- programme ids ----------
-- Programmes live inside places.program: the main one at the top level, more in other_programs,
-- hidden ones in dismissed. Each gets a short permanent id so changes can point at it.
create function public._arr(x jsonb) returns jsonb language sql immutable set search_path='' as
$$select case when jsonb_typeof(x)='array' then x else '[]'::jsonb end$$;
create function public._new_pid() returns text language sql volatile set search_path='' as
$$select 'p'||substr(md5(random()::text||clock_timestamp()::text),1,6)$$;
create function public._prog_with_ids(prog jsonb) returns jsonb language plpgsql volatile set search_path='' as $$
declare p jsonb:=coalesce(prog,'{}'::jsonb); k text;
begin
 if jsonb_typeof(p)<>'object' then return p;end if;
 if coalesce(p->>'title','')<>'' and coalesce(p->>'id','')='' then p:=p||jsonb_build_object('id',public._new_pid());end if;
 foreach k in array array['other_programs','dismissed'] loop
  if jsonb_typeof(p->k)='array' then
   p:=jsonb_set(p,array[k],(select coalesce(jsonb_agg(case when jsonb_typeof(v)='object' and coalesce(v->>'id','')='' then v||jsonb_build_object('id',public._new_pid()) else v end order by i),'[]'::jsonb)
     from jsonb_array_elements(p->k) with ordinality x(v,i)));
  end if;
 end loop;
 return p;
end;$$;
create function public._places_program_ids() returns trigger language plpgsql security definer set search_path='' as
$$begin new.program:=public._prog_with_ids(new.program);return new;end;$$;
create trigger places_program_ids before insert or update of program on public.places for each row execute function public._places_program_ids();
update public.places set program=program;

-- Find a programme by id: {at: main|other_programs|dismissed, idx, item} or null.
create function public._prog_find(prog jsonb, pid text) returns jsonb language sql immutable set search_path='' as $$
 select case when prog->>'id'=pid then jsonb_build_object('at','main','idx',0,'item',prog-'other_programs'-'dismissed')
 else coalesce(
  (select jsonb_build_object('at','other_programs','idx',i-1,'item',v) from jsonb_array_elements(public._arr(prog->'other_programs')) with ordinality x(v,i) where v->>'id'=pid limit 1),
  (select jsonb_build_object('at','dismissed','idx',i-1,'item',v) from jsonb_array_elements(public._arr(prog->'dismissed')) with ordinality x(v,i) where v->>'id'=pid limit 1)) end
$$;

-- Keys an admin allowed to apply changes when their user asks (see agent_review_change).
alter table public.agent_keys add column can_apply boolean not null default false;
alter table public.agent_keys add constraint agent_keys_apply_rw check(not can_apply or scope='rw');

-- Keys are pasted into agent conversations, so they always expire: rotate them every agent_key_life().
create function public.agent_key_life() returns interval language sql immutable set search_path='' as $$select interval '7 days'$$;
alter table public.agent_keys add column expires_at timestamptz, add column rotated_at timestamptz;
update public.agent_keys set expires_at=coalesce(revoked_at,now()+public.agent_key_life());
alter table public.agent_keys alter column expires_at set default now()+public.agent_key_life(), alter column expires_at set not null;

-- ---------- table ----------
create table public.changes(
 id uuid primary key default gen_random_uuid(),
 target_type text not null check(target_type in ('place','post')),
 target_id text not null,
 place_id text references public.places(id),
 target_label text not null default '',
 changes jsonb not null check(jsonb_typeof(changes)='array'),
 note text not null default '' check(length(note)<=2000),
 sources jsonb not null default '[]'::jsonb check(jsonb_typeof(sources)='array'),
 author_id uuid references auth.users(id),
 agent_key_id uuid references public.agent_keys(id),
 author_label text not null default '',
 status text not null default 'open' check(status in ('open','applied','partial','rejected')),
 applied_paths text[] not null default '{}',
 direct boolean not null default false,
 reverts uuid references public.changes(id),
 reviewed_by uuid references auth.users(id),
 reviewer_label text not null default '',
 reviewed_at timestamptz,
 review_note text not null default '' check(length(review_note)<=2000),
 trimmed boolean not null default false,
 created_at timestamptz not null default now(),
 check(author_id is not null or agent_key_id is not null)
);
create index changes_open_place on public.changes(place_id) where status='open';
create index changes_target on public.changes(target_type,target_id,created_at desc);
create index changes_created on public.changes(created_at desc);
alter table public.changes enable row level security;
revoke all on public.changes from anon,authenticated;
grant select on public.changes to authenticated;
create policy changes_read on public.changes for select to authenticated using(public.is_admin() or author_id=auth.uid());

-- How long reviewed changes keep their full details.
create function public.change_keep() returns interval language sql immutable set search_path='' as $$select interval '1 day'$$;

-- ---------- reading and writing one field ----------
create function public._norm(v jsonb) returns jsonb language sql immutable set search_path='' as
$$select case when v is null or v='null'::jsonb or v='""'::jsonb then 'null'::jsonb else v end$$;

create function public._change_get(tt text, tid text, path text) returns jsonb language plpgsql stable set search_path='' as $$
declare pl public.places; po public.posts; f jsonb; m text[];
begin
 if tt='place' then
  select * into pl from public.places where id=tid;
  if pl.id is null then raise exception 'Place not found';end if;
  if path ~ '^(name|type|city|website|social_url|map_url|ticket)$' then return to_jsonb(pl)->path;end if;
  if path='program.new' then return null;end if;
  m:=regexp_match(path,'^program\.([A-Za-z0-9_-]{1,40})\.([a-z_]+)$');
  if m is null then raise exception 'Unknown field %',path;end if;
  f:=public._prog_find(pl.program,m[1]);
  if f is null then raise exception 'Programme % not found at this place',m[1];end if;
  if m[2]='dismissed' then return to_jsonb(f->>'at'='dismissed');end if;
  if m[2] !~ '^(title|description|artist|curator|start|end|dates|url|notes)$' then raise exception 'Unknown field %',path;end if;
  return f->'item'->m[2];
 elsif tt='post' then
  if tid !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then raise exception 'Post not found';end if;
  select * into po from public.posts where id=tid::uuid;
  if po.id is null then raise exception 'Post not found';end if;
  if path ~ '^(title|summary|body|source|links|images)$' then return to_jsonb(po)->path;end if;
  m:=regexp_match(path,'^translations\.(en|hu|ru)$');
  if m is not null then return po.translations->m[1];end if;
  m:=regexp_match(path,'^exhibition\.(startDate|endDate|category|free|first)$');
  if m is not null then return po.design->'exhibition'->m[1];end if;
  raise exception 'Unknown field %',path;
 end if;
 raise exception 'Unknown target type %',tt;
end;$$;

create function public._change_set(tt text, tid text, path text, val jsonb) returns void language plpgsql set search_path='' as $$
declare prog jsonb; f jsonb; m text[]; item jsonb; idx int; rest jsonb; empty jsonb;
begin
 if tt='place' then
  if path ~ '^(name|type|city|website|social_url|map_url|ticket)$' then
   execute format('update public.places set %I=$1 where id=$2',path) using coalesce(val#>>'{}',''),tid;
   return;
  end if;
  select program into prog from public.places where id=tid for update;
  prog:=coalesce(prog,'{}'::jsonb);
  if path='program.new' then
   if coalesce(prog->>'title','')<>'' then prog:=jsonb_set(prog,'{other_programs}',public._arr(prog->'other_programs')||jsonb_build_array(val));
   else prog:=val||jsonb_build_object('other_programs',public._arr(prog->'other_programs'),'dismissed',public._arr(prog->'dismissed'));end if;
  else
   m:=regexp_match(path,'^program\.([A-Za-z0-9_-]{1,40})\.([a-z_]+)$');
   f:=public._prog_find(prog,m[1]);
   if f is null then raise exception 'Programme % not found',m[1];end if;
   idx:=(f->>'idx')::int; item:=f->'item';
   if m[2]='dismissed' then
    if (val='true'::jsonb)=(f->>'at'='dismissed') then return;end if;
    if val='true'::jsonb then
     if f->>'at'='main' then
      rest:=public._arr(prog->'other_programs');
      prog:=case when jsonb_array_length(rest)>0 then (rest->0)||jsonb_build_object('other_programs',rest-0,'dismissed',public._arr(prog->'dismissed'))
            else jsonb_build_object('dismissed',public._arr(prog->'dismissed')) end;
     else
      prog:=jsonb_set(prog,'{other_programs}',public._arr(prog->'other_programs')-idx);
     end if;
     prog:=jsonb_set(prog,'{dismissed}',public._arr(prog->'dismissed')||jsonb_build_array(item||jsonb_build_object('dismissed_at',now())));
    else
     prog:=jsonb_set(prog,'{dismissed}',public._arr(prog->'dismissed')-idx);
     item:=item-'dismissed_at';
     if coalesce(prog->>'title','')<>'' then prog:=jsonb_set(prog,'{other_programs}',public._arr(prog->'other_programs')||jsonb_build_array(item));
     else prog:=item||jsonb_build_object('other_programs',public._arr(prog->'other_programs'),'dismissed',prog->'dismissed');end if;
    end if;
   else
    val:=coalesce(nullif(val,'null'::jsonb),'""'::jsonb);
    if f->>'at'='main' then prog:=jsonb_set(prog,array[m[2]],val);
    else prog:=jsonb_set(prog,array[f->>'at',idx::text,m[2]],val);end if;
   end if;
  end if;
  update public.places set program=prog where id=tid;
  return;
 end if;
 if path ~ '^(title|summary|body|source)$' then
  execute format('update public.posts set %I=$1 where id=$2',path) using coalesce(val#>>'{}',''),tid::uuid;
  return;
 end if;
 if path ~ '^(links|images)$' then
  execute format('update public.posts set %I=$1 where id=$2',path) using coalesce(nullif(val,'null'::jsonb),'[]'::jsonb),tid::uuid;
  return;
 end if;
 m:=regexp_match(path,'^translations\.(en|hu|ru)$');
 if m is not null then
  update public.posts set translations=case when val is null or val='null'::jsonb then translations-m[1] else jsonb_set(translations,array[m[1]],val) end where id=tid::uuid;
  return;
 end if;
 m:=regexp_match(path,'^exhibition\.(startDate|endDate|category|free|first)$');
 if m is not null then
  empty:=case when m[1] in ('free','first') then 'false'::jsonb else '""'::jsonb end;
  update public.posts set design=jsonb_set(coalesce(design,'{}'::jsonb),'{exhibition}',coalesce(design->'exhibition','{}'::jsonb)||jsonb_build_object(m[1],coalesce(nullif(val,'null'::jsonb),empty))) where id=tid::uuid;
  return;
 end if;
 raise exception 'Unknown field %',path;
end;$$;

-- ---------- validation ----------
create function public._prog_clean(o jsonb, is_new boolean) returns jsonb language plpgsql volatile set search_path='' as $$
declare k text; v jsonb; s text; out jsonb:='{}'::jsonb;
begin
 if jsonb_typeof(o) is distinct from 'object' then raise exception 'A programme must be an object';end if;
 for k,v in select key,value from jsonb_each(o) loop
  if k !~ '^(title|description|artist|curator|start|end|dates|url|notes)$' then raise exception 'Unknown programme field %',k;end if;
  if v<>'null'::jsonb and jsonb_typeof(v)<>'string' then raise exception 'Programme % must be text',k;end if;
  s:=btrim(coalesce(v#>>'{}',''));
  if k='title' and length(s) not between 1 and 180 then raise exception 'Programme title must be 1-180 characters';end if;
  if k in ('start','end') and s<>'' and s !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Programme % must be YYYY-MM-DD',k;end if;
  if k='url' and s<>'' and s !~ '^https?://[^\s@]+\.[^\s@]+$' then raise exception 'Programme url must be a full http(s) link';end if;
  if length(s)>20000 then raise exception 'Programme % is too long',k;end if;
  out:=out||jsonb_build_object(k,s);
 end loop;
 if is_new then
  if coalesce(out->>'title','')='' then raise exception 'A new programme needs a title';end if;
  if coalesce(out->>'start','')<>'' and coalesce(out->>'end','')<>'' and out->>'end'<out->>'start' then raise exception 'Programme end is before start';end if;
  out:=out||jsonb_build_object('id',public._new_pid());
 end if;
 return out;
end;$$;

-- Validates and normalises a list of {path, after}; returns [{path, before, after}] without no-op items.
create function public._change_clean(tt text, tid text, items jsonb) returns jsonb language plpgsql volatile set search_path='' as $$
declare it jsonb; p text; v jsonb; s text; k text; cur jsonb; po public.posts; out jsonb:='[]'::jsonb; seen text[]:='{}';
 url text:='^https?://[^\s@]+\.[^\s@]+$';
begin
 if jsonb_typeof(items) is distinct from 'array' or jsonb_array_length(items) not between 1 and 50 then raise exception 'changes must be a list of 1 to 50 items';end if;
 if tt='post' then
  if tid !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then raise exception 'Post not found';end if;
  select * into po from public.posts where id=tid::uuid and deleted_at is null;
  if po.id is null then raise exception 'Post not found';end if;
 elsif tt='place' then
  if not exists(select 1 from public.places where id=tid and active) then raise exception 'Place not found';end if;
 else raise exception 'target type must be place or post';end if;
 for it in select value from jsonb_array_elements(items) loop
  if jsonb_typeof(it) is distinct from 'object' or jsonb_typeof(it->'path') is distinct from 'string' or not it ? 'after' then raise exception 'Each change needs a path and an after value';end if;
  p:=it->>'path'; v:=it->'after';
  if p<>'program.new' then
   if p=any(seen) then raise exception 'Path % appears twice',p;end if;
   seen:=seen||p;
  end if;
  s:=case when jsonb_typeof(v)='string' then btrim(v#>>'{}') end;
  if tt='place' then
   if p ~ '^(name|type|city|website|social_url|map_url|ticket)$' then
    if v<>'null'::jsonb and jsonb_typeof(v)<>'string' then raise exception '% must be text',p;end if;
    s:=coalesce(s,'');
    if p='name' and length(s) not between 1 and 160 then raise exception 'name must be 1-160 characters';end if;
    if p in ('website','social_url','map_url') and s<>'' and s !~ url then raise exception '% must be a full http(s) link without @',p;end if;
    if length(s)>1000 then raise exception '% is too long',p;end if;
    v:=to_jsonb(s);
   elsif p='program.new' then
    v:=public._prog_clean(v,true);
   elsif p ~ '^program\.[A-Za-z0-9_-]{1,40}\.dismissed$' then
    if jsonb_typeof(v) is distinct from 'boolean' then raise exception '% must be true or false',p;end if;
   elsif p ~ '^program\.[A-Za-z0-9_-]{1,40}\.(title|description|artist|curator|start|end|dates|url|notes)$' then
    k:=split_part(p,'.',3);
    v:=public._prog_clean(jsonb_build_object(k,v),false)->k;
   else raise exception 'Unknown field % for a place',p;end if;
  else
   if p in ('title','summary','body','source') then
    if jsonb_typeof(v) is distinct from 'string' then raise exception '% must be text',p;end if;
    if p='title' and length(s) not between 1 and 180 then raise exception 'title must be 1-180 characters';end if;
    if p='summary' and length(s) not between 1 and 500 then raise exception 'summary must be 1-500 characters';end if;
    if p='body' and length(s) not between 1 and 20000 then raise exception 'body must be 1-20000 characters';end if;
    if p='body' and po.rich_body<>'' then raise exception 'This post uses rich text: edit its body in Studio';end if;
    if p='source' and s<>'' and s !~ url then raise exception 'source must be a full http(s) link';end if;
    v:=to_jsonb(s);
   elsif p='links' then
    if jsonb_typeof(v) is distinct from 'array' or jsonb_array_length(v)>30 or exists(select 1 from jsonb_array_elements(v) x where jsonb_typeof(x)<>'object' or coalesce(x->>'url','') !~ url or length(coalesce(x->>'label',''))>200) then
     raise exception 'links must be a list of {label, url} with http(s) urls';end if;
    v:=(select coalesce(jsonb_agg(jsonb_build_object('label',btrim(coalesce(x->>'label','')),'url',x->>'url') order by i),'[]'::jsonb) from jsonb_array_elements(v) with ordinality y(x,i));
   elsif p='images' then
    if jsonb_typeof(v) is distinct from 'array' or jsonb_array_length(v)>12 or exists(select 1 from jsonb_array_elements(v) x where jsonb_typeof(x)<>'string' or x#>>'{}' !~ '^https://') then
     raise exception 'images must be up to 12 https links';end if;
   elsif p ~ '^translations\.(en|hu|ru)$' then
    k:=split_part(p,'.',2);
    if k=po.language then raise exception '% is the original language of this post',k;end if;
    if v<>'null'::jsonb then
     if jsonb_typeof(v)<>'object' or length(btrim(coalesce(v->>'title',''))) not between 1 and 180 or length(btrim(coalesce(v->>'summary',''))) not between 1 and 500
        or length(btrim(coalesce(v->>'body',''))) not between 1 and 20000 then raise exception 'translations.% needs title (1-180), summary (1-500) and body',k;end if;
     v:=jsonb_build_object('title',btrim(v->>'title'),'summary',btrim(v->>'summary'),'body',btrim(v->>'body'));
    end if;
   elsif p ~ '^exhibition\.(startDate|endDate)$' then
    if v<>'null'::jsonb and (jsonb_typeof(v)<>'string' or (s<>'' and s !~ '^\d{4}-\d{2}-\d{2}$')) then raise exception '% must be YYYY-MM-DD',p;end if;
    v:=to_jsonb(coalesce(s,''));
   elsif p='exhibition.category' then
    if v<>'null'::jsonb and (jsonb_typeof(v)<>'string' or length(s)>100) then raise exception 'exhibition.category must be text up to 100 characters';end if;
    v:=to_jsonb(coalesce(s,''));
   elsif p ~ '^exhibition\.(free|first)$' then
    if jsonb_typeof(v) is distinct from 'boolean' then raise exception '% must be true or false',p;end if;
   else raise exception 'Unknown field % for a post',p;end if;
  end if;
  cur:=public._change_get(tt,tid,p);
  if p<>'program.new' and public._norm(cur) is not distinct from public._norm(v) then continue;end if;
  out:=out||jsonb_build_array(jsonb_build_object('path',p,'before',coalesce(cur,'null'::jsonb),'after',v));
 end loop;
 if jsonb_array_length(out)=0 then raise exception 'Nothing changes: every value is already current';end if;
 return out;
end;$$;

-- Comparable form of a change list (new programme ids ignored), for duplicate detection.
create function public._change_key(ch jsonb) returns jsonb language sql immutable set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('p',x->>'path','a',case when x->>'path'='program.new' then (x->'after')-'id' else x->'after' end)
   order by x->>'path',(x->'after')::text),'[]'::jsonb) from jsonb_array_elements(ch) x
$$;

create function public._user_label(uid uuid) returns text language sql stable security definer set search_path='' as
$$select coalesce((select coalesce(nullif(raw_user_meta_data->>'name',''),split_part(email,'@',1)) from auth.users where id=uid),'')$$;

create function public._suggest(tt text, tid text, items jsonb, note text, sources jsonb, author uuid, key_id uuid, label text, check_duplicate boolean)
returns uuid language plpgsql volatile set search_path='' as $$
declare clean jsonb; cid uuid; pid text; tl text; dup uuid; src jsonb:=coalesce(sources,'[]'::jsonb);
begin
 clean:=public._change_clean(tt,tid,items);
 if jsonb_typeof(src)<>'array' or jsonb_array_length(src)>20 or exists(select 1 from jsonb_array_elements(src) x where jsonb_typeof(x)<>'string' or x#>>'{}' !~ '^https?://[^\s@]+\.[^\s@]+$') then
  raise exception 'sources must be up to 20 http(s) links';end if;
 if length(coalesce(note,''))>2000 then raise exception 'note is too long';end if;
 if check_duplicate then
  select c.id into dup from public.changes c where c.status='open' and c.target_type=tt and c.target_id=tid and public._change_key(c.changes)=public._change_key(clean) limit 1;
  if dup is not null then raise exception 'DUPLICATE: the same suggestion is already open (%)',dup;end if;
 end if;
 if tt='place' then select id,name into pid,tl from public.places where id=tid;
 else
  select design->>'placeId',title into pid,tl from public.posts where id=tid::uuid;
  if pid is not null and not exists(select 1 from public.places where id=pid) then pid:=null;end if;
 end if;
 insert into public.changes(target_type,target_id,place_id,target_label,changes,note,sources,author_id,agent_key_id,author_label)
 values(tt,tid,pid,coalesce(tl,''),clean,btrim(coalesce(note,'')),src,author,key_id,coalesce(label,'')) returning id into cid;
 return cid;
end;$$;

create function public._changes_trim() returns void language sql volatile set search_path='' as $$
 update public.changes set changes=(select coalesce(jsonb_agg(jsonb_build_object('path',x->>'path')),'[]'::jsonb) from jsonb_array_elements(changes) x),
  note='',sources='[]'::jsonb,trimmed=true
 where not trimmed and status<>'open' and reviewed_at<now()-public.change_keep();
 update public.agent_audit set detail='{}'::jsonb where at<now()-public.change_keep() and detail<>'{}'::jsonb;
$$;

-- ---------- public API ----------
-- Suggest a change (admins, or members of the place). Agents use agent_suggest_change via the Edge Function.
create function public.suggest_change(target_type text, target_id text, changes jsonb, note text default '', sources jsonb default '[]'::jsonb)
returns uuid language plpgsql security definer set search_path='' as $$
declare pid text;
begin
 if auth.uid() is null then raise exception 'Sign in required';end if;
 if not public.is_admin() then
  pid:=case when target_type='place' then target_id
   when target_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (select design->>'placeId' from public.posts where id=target_id::uuid) end;
  if pid is null or not exists(select 1 from public.place_members m where m.user_id=auth.uid() and m.place_id=pid) then
   raise exception 'Only admins and members of this place can suggest changes';end if;
 end if;
 return public._suggest(target_type,target_id,changes,note,sources,auth.uid(),null,public._user_label(auth.uid()),true);
end;$$;

create function public.agent_suggest_change(key_id uuid, target_type text, target_id text, changes jsonb, note text default '', sources jsonb default '[]'::jsonb)
returns uuid language plpgsql security definer set search_path='' as $$
declare k public.agent_keys;
begin
 select * into k from public.agent_keys where id=key_id;
 if k.id is null or k.revoked_at is not null or k.expires_at<=now() or k.scope<>'rw' then raise exception 'This key cannot suggest changes';end if;
 return public._suggest(target_type,target_id,changes,note,sources,k.owner_id,k.id,k.name,true);
end;$$;

-- Monitoring sources follow a place's links. The admin check stays in the public wrapper; the internal
-- version lets approvals from the SQL Editor or by an agent key re-sync too. Same logic as migration 009.
create function public._sync_place_sources(venue_id text) returns void language plpgsql security definer set search_path='' as $$
declare p public.places; u text; k text; sid text;
begin
 select * into p from public.places where id=venue_id;
 if p.id is null then raise exception 'Place not found';end if;
 update public.monitor_sources set enabled=false,retired=true where place_id=p.id;
 for u in select distinct x from (select unnest(array[p.website,p.social_url,case when p.website='' and p.social_url='' then p.reference_url else '' end]) x union select jsonb_array_elements_text(p.additional_urls)) urls where x<>'' loop
  if u!~'^https?://' or u~'@' then raise exception 'Invalid public URL';end if;
  k=case when u~'(facebook|instagram)\.com' then 'manual' when u~'exindex.hu/.*/venue/' then 'exindex' else 'webpage' end;
  sid='place-source-'||md5(p.id||u);
  insert into public.monitor_sources(id,name,url,kind,category,city,enabled,place_id,retired) values(sid,p.name,u,k,case when lower(p.type||p.name) like '%museum%' then 'museum' else 'gallery' end,p.city,p.active,p.id,false)
  on conflict(id) do update set name=excluded.name,url=excluded.url,kind=excluded.kind,city=excluded.city,enabled=excluded.enabled,retired=false;
 end loop;
end;$$;
create or replace function public.sync_place_sources(venue_id text) returns void language plpgsql security definer set search_path='' as $$
begin
 if not public.is_admin() then raise exception 'Administrator required';end if;
 perform public._sync_place_sources(venue_id);
end;$$;

-- Core of approving (all fields, or only `paths`) or rejecting an open change. Callers check who may review.
-- Returns {id, status, applied, conflicts}; if every field is outdated nothing is applied and it stays open.
create function public._review(change_id uuid, approve boolean, paths text[], note text, reviewer uuid, reviewer_name text)
returns jsonb language plpgsql volatile set search_path='' as $$
declare c public.changes; it jsonb; p text; cur jsonb; applied text[]:='{}'; conflicts text[]:='{}'; st text; sync boolean:=false;
begin
 select * into c from public.changes where id=change_id for update;
 if c.id is null then raise exception 'Change not found';end if;
 if c.status<>'open' then raise exception 'This change was already reviewed';end if;
 if not approve then
  update public.changes set status='rejected',reviewed_by=reviewer,reviewer_label=coalesce(reviewer_name,''),reviewed_at=now(),review_note=left(btrim(coalesce(_review.note,'')),2000) where id=c.id;
  perform public._changes_trim();
  return jsonb_build_object('id',c.id,'status','rejected','applied','[]'::jsonb,'conflicts','[]'::jsonb);
 end if;
 if c.target_type='place' then
  if not exists(select 1 from public.places where id=c.target_id and active) then raise exception 'The place no longer exists';end if;
 elsif not exists(select 1 from public.posts where id=c.target_id::uuid and deleted_at is null) then raise exception 'The post no longer exists';
 end if;
 for it in select value from jsonb_array_elements(c.changes) loop
  p:=it->>'path';
  if paths is not null and not (p=any(paths)) then continue;end if;
  begin
   cur:=public._change_get(c.target_type,c.target_id,p);
  exception when others then
   conflicts:=conflicts||p; continue;
  end;
  if p<>'program.new' and public._norm(cur) is distinct from public._norm(it->'before') then conflicts:=conflicts||p; continue;end if;
  perform public._change_set(c.target_type,c.target_id,p,it->'after');
  applied:=applied||p;
  if c.target_type='place' and p in ('name','type','city','website','social_url') then sync:=true;end if;
 end loop;
 if cardinality(applied)=0 then
  return jsonb_build_object('id',c.id,'status','open','applied','[]'::jsonb,'conflicts',to_jsonb(conflicts));
 end if;
 st:=case when cardinality(applied)=jsonb_array_length(c.changes) then 'applied' else 'partial' end;
 update public.changes set status=st,applied_paths=applied,reviewed_by=reviewer,reviewer_label=coalesce(reviewer_name,''),reviewed_at=now(),
  review_note=left(btrim(coalesce(_review.note,'')),2000) where id=c.id;
 if sync then perform public._sync_place_sources(c.target_id);end if;
 perform public._changes_trim();
 return jsonb_build_object('id',c.id,'status',st,'applied',to_jsonb(applied),'conflicts',to_jsonb(conflicts));
end;$$;

-- Approve or reject as a person: an admin in Studio, or the database owner in the SQL Editor (no user session).
create function public.review_change(change_id uuid, approve boolean, paths text[] default null, note text default '')
returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if public.is_admin() then return public._review(change_id,approve,paths,note,auth.uid(),public._user_label(auth.uid()));end if;
 if auth.uid() is null and session_user in ('postgres','supabase_admin') and coalesce(current_setting('request.jwt.claims',true),'')='' then
  return public._review(change_id,approve,paths,note,null,'SQL Editor');end if;
 raise exception 'Administrator required';
end;$$;

-- Approve on the user's request, through the agent API. Only keys an admin allowed to apply
-- (set_agent_key_apply) and whose owner is an admin; recorded as approved by the key for its owner.
-- Any rw key may withdraw (reject) its own suggestions.
create function public.agent_review_change(key_id uuid, change_id uuid, approve boolean, paths text[] default null, note text default '')
returns jsonb language plpgsql security definer set search_path='' as $$
declare k public.agent_keys; c public.changes;
begin
 select * into k from public.agent_keys where id=key_id;
 if k.id is null or k.revoked_at is not null or k.expires_at<=now() or k.scope<>'rw' then raise exception 'This key cannot review changes';end if;
 select * into c from public.changes where id=change_id;
 if c.id is null then raise exception 'Change not found';end if;
 if approve or c.agent_key_id is distinct from k.id then
  if not k.can_apply or not exists(select 1 from public.admins where user_id=k.owner_id) then
   raise exception 'NOT_ALLOWED: this key may only suggest. A person approves it in Studio, or an admin switches "%" to Make changes when I ask in Studio → AI Agents.',k.name;
  end if;
 end if;
 return public._review(change_id,approve,paths,note,k.owner_id,k.name||' for '||public._user_label(k.owner_id));
end;$$;

-- Allow or stop a key applying changes when its user asks (SQL Editor or a signed-in admin).
create function public.set_agent_key_apply(key_name text, allowed boolean) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 update public.agent_keys set can_apply=allowed where name=key_name and revoked_at is null;
 if not found then raise exception 'No active key named %',key_name;end if;
end;$$;

-- ---------- agent keys in Studio ----------
-- Studio → AI Agents: an admin creates a key for themselves, rotates or revokes keys. The key is returned
-- once (Studio puts it in the prompt to copy); only its hash is stored. Rotating keeps the name and
-- settings, gives a new key for another agent_key_life() and stops the old one at once.
create function public._new_agent_key(key_scope text) returns text language sql volatile set search_path='' as
$$select 'ak_'||key_scope||'_'||replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-','')$$;

create function public.create_agent_key(key_name text, key_scope text, allow_apply boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare k text; e timestamptz;
begin
 if auth.uid() is null or not public.is_admin() then raise exception 'Administrator required';end if;
 key_name:=btrim(coalesce(key_name,''));
 if key_name='' then raise exception 'Give the key a name';end if;
 if key_scope not in ('ro','rw') then raise exception 'Scope must be ro or rw';end if;
 if allow_apply and key_scope<>'rw' then raise exception 'Only read-write keys can apply changes';end if;
 if exists(select 1 from public.agent_keys where name=key_name) then raise exception 'A key named % already exists',key_name;end if;
 k:=public._new_agent_key(key_scope);
 insert into public.agent_keys(name,scope,key_hash,owner_id,can_apply) values(key_name,key_scope,encode(sha256(convert_to(k,'UTF8')),'hex'),auth.uid(),allow_apply)
 returning expires_at into e;
 return jsonb_build_object('name',key_name,'scope',key_scope,'key',k,'expires_at',e);
end;$$;

create function public.rotate_agent_key(key_name text) returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.agent_keys; k text;
begin
 if auth.uid() is not null and not public.is_admin() then raise exception 'Administrator required';end if;
 select * into r from public.agent_keys where name=key_name;
 if r.id is null then raise exception 'No key named %',key_name;end if;
 if r.revoked_at is not null then raise exception 'This key was revoked; create a new one';end if;
 k:=public._new_agent_key(r.scope);
 update public.agent_keys set key_hash=encode(sha256(convert_to(k,'UTF8')),'hex'),expires_at=now()+public.agent_key_life(),rotated_at=now(),last_used_at=null
 where id=r.id returning * into r;
 return jsonb_build_object('name',r.name,'scope',r.scope,'key',k,'expires_at',r.expires_at);
end;$$;

-- Owner's name for the Studio list (select=*,agent_key_owner).
create function public.agent_key_owner(k public.agent_keys) returns text language sql stable security definer set search_path='' as
$$select case when public.is_admin() then public._user_label(k.owner_id) end$$;

-- Admin direct save: recorded as a change and applied at once.
create function public.save_change(target_type text, target_id text, changes jsonb, note text default '')
returns jsonb language plpgsql security definer set search_path='' as $$
declare cid uuid; r jsonb;
begin
 if not public.is_admin() then raise exception 'Administrator required';end if;
 cid:=public._suggest(target_type,target_id,changes,note,'[]'::jsonb,auth.uid(),null,public._user_label(auth.uid()),false);
 update public.changes set direct=true where id=cid;
 r:=public._review(cid,true,null,'',auth.uid(),public._user_label(auth.uid()));
 if r->>'status'='open' then raise exception 'Could not save: %',r->'conflicts';end if;
 return r;
end;$$;

-- Undo an applied change while its details are kept. Fields edited since are left alone and reported.
create function public.revert_change(change_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare c public.changes; it jsonb; p text; cur jsonb; items jsonb:='[]'::jsonb; conflicts text[]:='{}'; cid uuid; r jsonb;
begin
 if not public.is_admin() then raise exception 'Administrator required';end if;
 select * into c from public.changes where id=change_id;
 if c.id is null then raise exception 'Change not found';end if;
 if c.status not in ('applied','partial') or c.trimmed then raise exception 'This change can no longer be reverted';end if;
 for it in select value from jsonb_array_elements(c.changes) loop
  p:=it->>'path';
  if not (p=any(c.applied_paths)) then continue;end if;
  if p='program.new' then
   items:=items||jsonb_build_array(jsonb_build_object('path','program.'||(it->'after'->>'id')||'.dismissed','after',true));
   continue;
  end if;
  begin
   cur:=public._change_get(c.target_type,c.target_id,p);
  exception when others then
   conflicts:=conflicts||p; continue;
  end;
  if public._norm(cur) is distinct from public._norm(it->'after') then conflicts:=conflicts||p; continue;end if;
  items:=items||jsonb_build_array(jsonb_build_object('path',p,'after',coalesce(it->'before','null'::jsonb)));
 end loop;
 if jsonb_array_length(items)=0 then raise exception 'Nothing to revert: these fields were changed since (%)',array_to_string(conflicts,', ');end if;
 cid:=public._suggest(c.target_type,c.target_id,items,'Revert','[]'::jsonb,auth.uid(),null,public._user_label(auth.uid()),false);
 update public.changes set direct=true,reverts=c.id where id=cid;
 r:=public._review(cid,true,null,'',auth.uid(),public._user_label(auth.uid()));
 return r||jsonb_build_object('not_reverted',to_jsonb(conflicts));
end;$$;

-- Fields of an open change whose live value no longer matches `before` (PostgREST computed column:
-- select=*,outdated_paths).
create function public.outdated_paths(c public.changes) returns text[] language plpgsql stable security definer set search_path='' as $$
declare it jsonb; out text[]:='{}'; cur jsonb;
begin
 if c.status<>'open' or c.trimmed then return out;end if;
 for it in select value from jsonb_array_elements(c.changes) loop
  if it->>'path'='program.new' then continue;end if;
  begin
   cur:=public._change_get(c.target_type,c.target_id,it->>'path');
  exception when others then
   out:=out||(it->>'path'); continue;
  end;
  if public._norm(cur) is distinct from public._norm(it->'before') then out:=out||(it->>'path');end if;
 end loop;
 return out;
end;$$;

-- ---------- privileges ----------
revoke all on function public._arr(jsonb),public._new_pid(),public._prog_with_ids(jsonb),public._places_program_ids(),public._prog_find(jsonb,text),
 public.change_keep(),public._norm(jsonb),public._change_get(text,text,text),public._change_set(text,text,text,jsonb),public._prog_clean(jsonb,boolean),
 public._change_clean(text,text,jsonb),public._change_key(jsonb),public._user_label(uuid),public._suggest(text,text,jsonb,text,jsonb,uuid,uuid,text,boolean),
 public._changes_trim(),public._sync_place_sources(text),public._review(uuid,boolean,text[],text,uuid,text) from public,anon,authenticated;
revoke all on function public.suggest_change(text,text,jsonb,text,jsonb),public.review_change(uuid,boolean,text[],text),public.save_change(text,text,jsonb,text),
 public.revert_change(uuid),public.outdated_paths(public.changes) from public,anon;
grant execute on function public.suggest_change(text,text,jsonb,text,jsonb),public.review_change(uuid,boolean,text[],text),public.save_change(text,text,jsonb,text),
 public.revert_change(uuid),public.outdated_paths(public.changes) to authenticated;
revoke all on function public.agent_suggest_change(uuid,text,text,jsonb,text,jsonb),public.agent_review_change(uuid,uuid,boolean,text[],text) from public,anon,authenticated;
grant execute on function public.agent_suggest_change(uuid,text,text,jsonb,text,jsonb),public.agent_review_change(uuid,uuid,boolean,text[],text),public.outdated_paths(public.changes) to service_role;
revoke all on function public.set_agent_key_apply(text,boolean),public.create_agent_key(text,text,boolean),public.rotate_agent_key(text),
 public.agent_key_owner(public.agent_keys) from public,anon;
grant execute on function public.set_agent_key_apply(text,boolean),public.create_agent_key(text,text,boolean),public.rotate_agent_key(text),
 public.agent_key_owner(public.agent_keys) to authenticated;
revoke all on function public._new_agent_key(text) from public,anon,authenticated;
revoke all on function public.sync_place_sources(text) from public,anon;
grant execute on function public.sync_place_sources(text) to authenticated;

commit;
