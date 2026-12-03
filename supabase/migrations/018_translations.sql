-- Translations: one row per piece of text in one language, kept apart from the record it translates.
-- For now: programmes inside places.program (title and description). Programmes are written in the
-- venue's language; English, Hungarian and Russian versions live here.
-- They change only through suggestions (the changes table), like everything else that is live:
--   path program.ID.translations.LANG.FIELD   (LANG en|hu|ru, FIELD title|description; null removes)
--   program.new may carry {"translations": {"en": {"title", "description"}, ...}}
-- Anyone can read them (Studio, the agent API; later the public site).
begin;

create table public.translations(
 kind text not null default 'program' check(kind in ('program')),
 place_id text not null references public.places(id) on delete cascade,
 item_id text not null check(item_id ~ '^[A-Za-z0-9_-]{1,40}$'),
 lang text not null check(lang in ('en','hu','ru')),
 field text not null check(field in ('title','description')),
 value text not null check(length(value) between 1 and 20000),
 updated_at timestamptz not null default now(),
 primary key(kind,place_id,item_id,lang,field)
);
alter table public.translations enable row level security;
revoke all on public.translations from anon,authenticated;
grant select on public.translations to anon,authenticated;
create policy translations_read on public.translations for select to anon,authenticated using(true);

-- One translated value: text (title up to 180, description up to 20000) or null to remove.
create function public._tr_value(field text, v jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare s text;
begin
 if v is null or v='null'::jsonb then return 'null'::jsonb;end if;
 if jsonb_typeof(v)<>'string' then raise exception 'A translated % must be text',field;end if;
 s:=btrim(v#>>'{}');
 if s='' then return 'null'::jsonb;end if;
 if field='title' and length(s)>180 then raise exception 'A translated title must be up to 180 characters';end if;
 if length(s)>20000 then raise exception 'A translated % is too long',field;end if;
 return to_jsonb(s);
end;$$;

-- {"en": {"title", "description"}, ...} for a new programme; empty values dropped.
create function public._tr_clean(v jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare l text; o jsonb; f text; x jsonb; out jsonb:='{}'::jsonb; one jsonb;
begin
 if jsonb_typeof(v) is distinct from 'object' then raise exception 'translations must be {"en": {"title", "description"}, ...}';end if;
 for l,o in select key,value from jsonb_each(v) loop
  if l !~ '^(en|hu|ru)$' then raise exception 'Unknown translation language %',l;end if;
  if jsonb_typeof(o) is distinct from 'object' then raise exception 'translations.% must be {"title", "description"}',l;end if;
  one:='{}'::jsonb;
  for f,x in select key,value from jsonb_each(o) loop
   if f !~ '^(title|description)$' then raise exception 'Unknown translated field %',f;end if;
   x:=public._tr_value(f,x);
   if x<>'null'::jsonb then one:=one||jsonb_build_object(f,x);end if;
  end loop;
  if one<>'{}'::jsonb then out:=out||jsonb_build_object(l,one);end if;
 end loop;
 return out;
end;$$;

-- Write (or, for null/empty, remove) one programme translation.
create function public._tr_put(pid text, item text, l text, f text, val jsonb) returns void language plpgsql volatile set search_path='' as $$
begin
 if val is null or val='null'::jsonb or btrim(coalesce(val#>>'{}',''))='' then
  delete from public.translations where kind='program' and place_id=pid and item_id=item and lang=l and field=f;
 else
  insert into public.translations(kind,place_id,item_id,lang,field,value) values('program',pid,item,l,f,btrim(val#>>'{}'))
  on conflict(kind,place_id,item_id,lang,field) do update set value=excluded.value,updated_at=now();
 end if;
end;$$;

-- ---------- the 016 change engine, with translation paths ----------
create or replace function public._prog_clean(o jsonb, is_new boolean) returns jsonb language plpgsql volatile set search_path='' as $$
declare k text; v jsonb; s text; out jsonb:='{}'::jsonb;
begin
 if jsonb_typeof(o) is distinct from 'object' then raise exception 'A programme must be an object';end if;
 for k,v in select key,value from jsonb_each(o) loop
  if k='translations' then
   if not is_new then raise exception 'Translate an existing programme with program.ID.translations.LANG.FIELD';end if;
   out:=out||jsonb_build_object('translations',public._tr_clean(v));
   continue;
  end if;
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

create or replace function public._change_get(tt text, tid text, path text) returns jsonb language plpgsql stable set search_path='' as $$
declare pl public.places; po public.posts; f jsonb; m text[];
begin
 if tt='place' then
  select * into pl from public.places where id=tid;
  if pl.id is null then raise exception 'Place not found';end if;
  if path ~ '^(name|type|city|website|social_url|map_url|ticket)$' then return to_jsonb(pl)->path;end if;
  if path='program.new' then return null;end if;
  m:=regexp_match(path,'^program\.([A-Za-z0-9_-]{1,40})\.translations\.(en|hu|ru)\.(title|description)$');
  if m is not null then
   if public._prog_find(pl.program,m[1]) is null then raise exception 'Programme % not found at this place',m[1];end if;
   return (select to_jsonb(t.value) from public.translations t where t.kind='program' and t.place_id=tid and t.item_id=m[1] and t.lang=m[2] and t.field=m[3]);
  end if;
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

create or replace function public._change_set(tt text, tid text, path text, val jsonb) returns void language plpgsql set search_path='' as $$
declare prog jsonb; f jsonb; m text[]; item jsonb; idx int; rest jsonb; empty jsonb; tr jsonb;
begin
 if tt='place' then
  if path ~ '^(name|type|city|website|social_url|map_url|ticket)$' then
   execute format('update public.places set %I=$1 where id=$2',path) using coalesce(val#>>'{}',''),tid;
   return;
  end if;
  m:=regexp_match(path,'^program\.([A-Za-z0-9_-]{1,40})\.translations\.(en|hu|ru)\.(title|description)$');
  if m is not null then
   if public._prog_find((select program from public.places where id=tid),m[1]) is null then raise exception 'Programme % not found',m[1];end if;
   perform public._tr_put(tid,m[1],m[2],m[3],val);
   return;
  end if;
  select program into prog from public.places where id=tid for update;
  prog:=coalesce(prog,'{}'::jsonb);
  if path='program.new' then
   tr:=val->'translations'; val:=val-'translations';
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
  if tr is not null then
   perform public._tr_put(tid,val->>'id',l.key,f2.key,f2.value) from jsonb_each(tr) l, jsonb_each(l.value) f2;
  end if;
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

create or replace function public._change_clean(tt text, tid text, items jsonb) returns jsonb language plpgsql volatile set search_path='' as $$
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
   elsif p ~ '^program\.[A-Za-z0-9_-]{1,40}\.translations\.(en|hu|ru)\.(title|description)$' then
    v:=public._tr_value(split_part(p,'.',5),v);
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

revoke all on function public._tr_value(text,jsonb),public._tr_clean(jsonb),public._tr_put(text,text,text,text,jsonb) from public,anon,authenticated;

commit;
