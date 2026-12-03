begin;
-- Rollback-only checks for migration 018 (translations). Run in the SQL Editor after 018; nothing survives.
-- Signed-in users (even admins) never write the table directly: steps that need a direct write run as the owner.
set local role anon;
do $$begin
 perform 1 from public.translations limit 1;
 begin insert into public.translations(place_id,item_id,lang,field,value) values('x','p1','en','title','x'); raise exception 'Visitors can write translations';
 exception when insufficient_privilege then null; end;
end;$$;
reset role;

-- The programme under test, with no translations to start from.
select set_config('qa.place',id,true),set_config('qa.prog',program->>'id',true)
 from public.places where active and coalesce(program->>'id','')<>'' order by name limit 1;
do $$begin if current_setting('qa.place',true) is null or current_setting('qa.place',true)='' then raise exception 'Need an active place with a programme';end if;end;$$;
delete from public.translations where place_id=current_setting('qa.place') and item_id=current_setting('qa.prog');
select set_config('request.jwt.claim.sub',(select user_id::text from public.admins limit 1),true);

-- 1. Translate an existing programme: applied only after approval; same value is a no-op; bad input refused.
set local role authenticated;
do $$declare pl text:=current_setting('qa.place'); pid text:=current_setting('qa.prog'); c uuid; r jsonb;
begin
 if not public.is_admin() then raise exception 'Admin context required';end if;
 begin delete from public.translations where place_id=pl; raise exception 'Signed-in users can delete translations';
 exception when insufficient_privilege then null; end;
 begin perform public._tr_put(pl,pid,'en','title','"x"'); raise exception 'Internal writer is callable';
 exception when insufficient_privilege then null; end;

 c:=public.suggest_change('place',pl,jsonb_build_array(
   jsonb_build_object('path','program.'||pid||'.translations.en.title','after','QA title'),
   jsonb_build_object('path','program.'||pid||'.translations.ru.description','after','QA описание')),'QA');
 if exists(select 1 from public.translations where place_id=pl and item_id=pid) then raise exception 'Translation applied before review';end if;
 r:=public.review_change(c,true);
 if r->>'status'<>'applied' or (select value from public.translations where place_id=pl and item_id=pid and lang='en' and field='title')<>'QA title' then raise exception 'Approve failed: %',r;end if;

 begin perform public.suggest_change('place',pl,jsonb_build_array(jsonb_build_object('path','program.'||pid||'.translations.en.title','after','QA title'))); raise exception 'No-op accepted';
 exception when others then if sqlerrm not like 'Nothing changes%' then raise; end if; end;
 begin perform public.suggest_change('place',pl,jsonb_build_array(jsonb_build_object('path','program.'||pid||'.translations.de.title','after','x'))); raise exception 'Unknown language accepted';
 exception when others then if sqlerrm not like 'Unknown field%' then raise; end if; end;
 begin perform public.suggest_change('place',pl,'[{"path":"program.nosuch.translations.en.title","after":"x"}]'); raise exception 'Unknown programme accepted';
 exception when others then if sqlerrm not like 'Programme % not found%' then raise; end if; end;

 -- a removal, reviewed after the text changes underneath it (step 2)
 c:=public.suggest_change('place',pl,jsonb_build_array(jsonb_build_object('path','program.'||pid||'.translations.en.title','after',null)));
 perform set_config('qa.change',c::text,true);
end;$$;
reset role;

-- 2. Someone changes the text after the suggestion was made (owner write).
update public.translations set value='changed meanwhile' where place_id=current_setting('qa.place') and item_id=current_setting('qa.prog') and lang='en' and field='title';

-- 3. The outdated removal is skipped; a fresh one removes; a new programme brings its translations.
set local role authenticated;
do $$declare pl text:=current_setting('qa.place'); pid text:=current_setting('qa.prog'); c uuid; r jsonb; newid text;
begin
 r:=public.review_change(current_setting('qa.change')::uuid,true);
 if r->>'status'<>'open' then raise exception 'Outdated translation change was applied: %',r;end if;
 perform public.review_change(current_setting('qa.change')::uuid,false);
 c:=public.suggest_change('place',pl,jsonb_build_array(jsonb_build_object('path','program.'||pid||'.translations.en.title','after',null)));
 perform public.review_change(c,true);
 if exists(select 1 from public.translations where place_id=pl and item_id=pid and lang='en' and field='title') then raise exception 'null did not remove the translation';end if;

 c:=public.suggest_change('place',pl,'[{"path":"program.new","after":{"title":"QA eredeti","translations":{"en":{"title":"QA original","description":"Text"},"ru":{"title":""}}}}]');
 newid:=(select x->'after'->>'id' from public.changes, jsonb_array_elements(changes) x where id=c);
 r:=public.review_change(c,true);
 if (select count(*) from public.translations where place_id=pl and item_id=newid)<>2 then raise exception 'New programme translations not saved';end if;
 if exists(select 1 from public.places p,
     jsonb_array_elements(case when jsonb_typeof(p.program->'other_programs')='array' then p.program->'other_programs' else '[]'::jsonb end||jsonb_build_array(p.program)) v
   where p.id=pl and v ? 'translations') then raise exception 'translations stored inside the programme';end if;
end;$$;
rollback;
