begin;
-- Rollback-only checks for migration 016 (suggested changes). Run in the SQL Editor; nothing survives.
do $$begin
 if exists(select 1 from public.places where coalesce(program->>'title','')<>'' and coalesce(program->>'id','')='') then raise exception 'Main programme without id';end if;
 if exists(select 1 from public.places,jsonb_array_elements(public._arr(program->'other_programs')||public._arr(program->'dismissed')) v where jsonb_typeof(v)='object' and coalesce(v->>'id','')='') then raise exception 'Programme without id';end if;
end;$$;
set local role anon;
do $$begin
 begin perform 1 from public.changes; raise exception 'Visitors can read suggestions';
 exception when insufficient_privilege then null; end;
 begin perform public.suggest_change('place','x','[]'); raise exception 'Visitors can suggest';
 exception when insufficient_privilege then null; end;
end;$$;
reset role;
select set_config('request.jwt.claim.sub',(select user_id::text from public.admins limit 1),true);
set local role authenticated;
do $$declare pl text; old text; c uuid; r jsonb;
begin
 if not public.is_admin() then raise exception 'Admin context required';end if;
 select id,ticket into pl,old from public.places where active order by name limit 1;
 c:=public.suggest_change('place',pl,'[{"path":"ticket","after":"QA ticket"}]','QA');
 if (select ticket from public.places where id=pl)<>old then raise exception 'Suggestion applied before review';end if;
 begin perform public.suggest_change('place',pl,'[{"path":"ticket","after":"QA ticket"}]'); raise exception 'Duplicate accepted';
 exception when others then if sqlerrm not like 'DUPLICATE%' then raise; end if; end;
 r:=public.review_change(c,true);
 if r->>'status'<>'applied' or (select ticket from public.places where id=pl)<>'QA ticket' then raise exception 'Approve failed: %',r;end if;
 r:=public.revert_change(c);
 if (select ticket from public.places where id=pl)<>old then raise exception 'Revert failed: %',r;end if;
 begin perform public._change_set('place',pl,'ticket','"x"'); raise exception 'Internal setter is callable';
 exception when insufficient_privilege then null; end;
end;$$;
rollback;
