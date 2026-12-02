alter table benchmark_private.runs drop constraint runs_profile_check;
alter table benchmark_private.runs add constraint runs_profile_check check(profile in ('standard','qualification-v1','qualification-resume-v1'));
alter table benchmark_private.runs add constraint nb_resume_budget check(profile<>'qualification-resume-v1' or (max_calls<=200 and max_batches between 2 and 3));
create or replace function public.nb_finish(p_token text,p_run text,p_lease text,p_status text,p_summary jsonb) returns text
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare r benchmark_private.runs%rowtype; s text; n integer;
begin
 perform benchmark_private.verify_token(p_token);
 select * into r from benchmark_private.runs where run_id=p_run for update;
 if not found or r.status<>'running' or r.lease_id is distinct from p_lease or r.lease_until<=clock_timestamp() then raise exception 'lease denied'; end if;
 if p_status not in ('queued','completed','completed_with_gaps','partial_budget','failed','week_ended')
 or p_summary->>'run_id' is distinct from p_run or (p_summary->>'calls')::integer is distinct from r.calls then raise exception 'invalid summary'; end if;
 s:=p_status;
 if s='queued' and r.deadline<=clock_timestamp() then s:='week_ended'; end if;
 if s='queued' and (r.calls>=r.max_calls or r.batch>=r.max_batches) then s:='partial_budget'; end if;
 if s='completed' and r.profile in ('qualification-v1','qualification-resume-v1') then
 select count(*) into n from benchmark_private.events where run_id=p_run and event->>'kind'='trial'
 and event->'data'->>'status' not in ('infra_error','unevaluable','context_overflow');
 if (r.profile='qualification-resume-v1' and r.batch<2) or n<>48 or (select count(*) from benchmark_private.events where run_id=p_run and event->>'kind'='trial')<>48
 or (select count(*) from benchmark_private.events where run_id=p_run and event->>'kind'='probe' and event->'data'->>'ok'='true')<>6
 or p_summary->>'qualification_pass' is distinct from 'true' then raise exception 'qualification not proven'; end if;
 end if;
 update benchmark_private.runs set status=s,lease_id=null,lease_until=null,summary=p_summary where run_id=p_run;
 return s;
end $$;


revoke all on function public.nb_finish(text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.nb_finish(text,text,text,text,jsonb) to anon;