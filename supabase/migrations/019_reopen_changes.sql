-- Reopen a reviewed suggestion: the same record goes back to Studio → Review → Suggested changes with its
-- original values, so an editor can approve it after all (or reject it again).
--   rejected: every field is open again.
--   partial:  the fields that were applied stay applied; they move into the review history, and only the
--             others are open again.
-- Fully applied changes are not reopened (use revert_change to undo them). Values are still compared with
-- what was live when it was suggested ("before"): a field that changed since shows as outdated and is
-- skipped if approved. Once a change is trimmed (change_keep() after review) its values are gone and it
-- can no longer be reopened.
-- Reviewed suggestions now keep their values for 30 days (was 1 day in 016), so they can be reopened or
-- reverted for a month. Ones already trimmed stay trimmed: their values are gone.
-- Safe to run again (it was first published keeping 1 day).
-- Every earlier review is kept in `reviews`: [{status, reviewer, reviewed_at, note, applied, reopened_by, reopened_at}].
begin;

create or replace function public.change_keep() returns interval language sql immutable set search_path='' as $$select interval '30 days'$$;

alter table public.changes add column if not exists reviews jsonb not null default '[]'::jsonb check(jsonb_typeof(reviews)='array');

create or replace function public.reopen_change(change_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare c public.changes; dup uuid; keep jsonb; done jsonb;
begin
 if not public.is_admin() then raise exception 'Administrator required';end if;
 select * into c from public.changes where id=change_id for update;
 if c.id is null then raise exception 'Change not found';end if;
 if c.status not in ('rejected','partial') then raise exception 'Only rejected or partly applied changes can be reopened';end if;
 if c.trimmed then raise exception 'This change is too old to reopen: its values are no longer kept';end if;
 select coalesce(jsonb_agg(x) filter (where not ((x->>'path')=any(c.applied_paths))),'[]'::jsonb),
        coalesce(jsonb_agg(x) filter (where (x->>'path')=any(c.applied_paths)),'[]'::jsonb)
   into keep,done from jsonb_array_elements(c.changes) x;
 if jsonb_array_length(keep)=0 then raise exception 'Nothing left to reopen';end if;
 select o.id into dup from public.changes o where o.status='open' and o.id<>c.id and o.target_type=c.target_type and o.target_id=c.target_id
   and public._change_key(o.changes)=public._change_key(keep) limit 1;
 if dup is not null then raise exception 'DUPLICATE: the same suggestion is already open (%)',dup;end if;
 update public.changes set status='open',changes=keep,applied_paths='{}',
   reviews=reviews||jsonb_build_array(jsonb_build_object('status',c.status,'reviewer',c.reviewer_label,'reviewed_at',c.reviewed_at,
     'note',c.review_note,'applied',done,'reopened_by',public._user_label(auth.uid()),'reopened_at',now())),
   reviewed_by=null,reviewer_label='',reviewed_at=null,review_note=''
 where id=c.id;
 return jsonb_build_object('id',c.id,'status','open','fields',jsonb_array_length(keep));
end;$$;

revoke all on function public.reopen_change(uuid) from public,anon;
grant execute on function public.reopen_change(uuid) to authenticated;

commit;
