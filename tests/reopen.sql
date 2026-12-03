begin;
-- Rollback-only checks for migration 019 (reopen a reviewed suggestion). Run in the SQL Editor after 019; nothing survives.
set local role anon;
do $$begin
 begin perform public.reopen_change(gen_random_uuid()); raise exception 'Visitors can reopen';
 exception when insufficient_privilege then null; end;
end;$$;
reset role;
-- Owner-only helper: checked outside the authenticated role.
do $$begin if public.change_keep()<>interval '30 days' then raise exception 'Reviewed values should be kept 30 days';end if;end;$$;
select set_config('request.jwt.claim.sub',(select user_id::text from public.admins limit 1),true);
set local role authenticated;
do $$declare pl text; t0 text; m0 text; c uuid; r jsonb; row public.changes;
begin
 if not public.is_admin() then raise exception 'Admin context required';end if;
 select id,ticket,map_url into pl,t0,m0 from public.places where active order by name limit 1;

 -- 1. Rejected: reopened with all its fields and the old review in history; approving then applies it.
 c:=public.suggest_change('place',pl,'[{"path":"ticket","after":"QA ticket"},{"path":"map_url","after":"https://maps.example.test/qa"}]','QA');
 perform public.review_change(c,false,null,'Not now');
 r:=public.reopen_change(c);
 select * into row from public.changes where id=c;
 if row.status<>'open' or jsonb_array_length(row.changes)<>2 or row.reviewed_at is not null or row.review_note<>'' then raise exception 'Reopen (rejected) failed: %',to_jsonb(row);end if;
 if row.reviews->0->>'status'<>'rejected' or row.reviews->0->>'note'<>'Not now' then raise exception 'Review history missing: %',row.reviews;end if;
 begin perform public.reopen_change(c); raise exception 'An open change was reopened';
 exception when others then if sqlerrm not like 'Only rejected%' then raise; end if; end;

 -- 2. Partly applied: the applied field stays applied and leaves the suggestion; the other one is open again.
 r:=public.review_change(c,true,array['ticket']);
 if r->>'status'<>'partial' then raise exception 'Partial approve failed: %',r;end if;
 r:=public.reopen_change(c);
 select * into row from public.changes where id=c;
 if row.status<>'open' or jsonb_array_length(row.changes)<>1 or row.changes->0->>'path'<>'map_url' or row.applied_paths<>'{}' then raise exception 'Reopen (partial) failed: %',to_jsonb(row);end if;
 if jsonb_array_length(row.reviews)<>2 or row.reviews->1->'applied'->0->>'path'<>'ticket' then raise exception 'Partial history missing: %',row.reviews;end if;
 if (select ticket from public.places where id=pl)<>'QA ticket' then raise exception 'Reopen undid an applied field';end if;
 r:=public.review_change(c,true);
 if r->>'status'<>'applied' or (select map_url from public.places where id=pl)<>'https://maps.example.test/qa' then raise exception 'Approve after reopen failed: %',r;end if;

 -- 3. Fully applied changes are not reopened; neither is a duplicate of an open suggestion.
 begin perform public.reopen_change(c); raise exception 'An applied change was reopened';
 exception when others then if sqlerrm not like 'Only rejected%' then raise; end if; end;
 c:=public.suggest_change('place',pl,'[{"path":"ticket","after":"QA again"}]');
 perform public.review_change(c,false);
 perform public.suggest_change('place',pl,'[{"path":"ticket","after":"QA again"}]');
 begin perform public.reopen_change(c); raise exception 'Duplicate reopened';
 exception when others then if sqlerrm not like 'DUPLICATE%' then raise; end if; end;
end;$$;
rollback;
