-- Durable, non-blocking baseline and supplemental experiment.
-- Parent events remain immutable. The supplement has only the unused parent budget.
alter table benchmark_private.runs add column supplement_plan jsonb;
alter table benchmark_private.runs add constraint valid_supplement_plan check (
 supplement_plan is null or (profile='standard' and jsonb_typeof(supplement_plan)='object'
 and supplement_plan ?& array['parent_run','candidate_ids','retry_targets','missing_models']));
do $migration$ declare d text; begin
 select pg_get_functiondef('benchmark_private.nb_claim(text,text,text)'::regprocedure) into d;
 if position('''max_batches'',r.max_batches)' in d)=0 then raise exception 'unexpected claim definition'; end if;
 execute replace(d,'''max_batches'',r.max_batches)','''max_batches'',r.max_batches,''supplement_plan'',r.supplement_plan)');
end $migration$;

create function benchmark_private.queue_supplement()
returns boolean language plpgsql set search_path to 'pg_catalog','benchmark_private' as $body$
declare r benchmark_private.runs%rowtype; candidate_ids jsonb; targets jsonb; missing jsonb; new_id text;
begin
 if exists(select 1 from benchmark_private.runs where status in ('queued','running')) then return false; end if;
 select * into r from benchmark_private.runs
 where profile='standard' and supplement_plan is null and status in ('completed','completed_with_gaps')
 and deadline>clock_timestamp()+interval '30 minutes'
 and left(run_id,13)='v2-'||to_char(date_trunc('week',timezone('UTC',clock_timestamp())-interval '4 hours'),'YYYY-MM-DD')
 and max_calls-calls>=100 and summary->>'batch_reason' in ('plan_exhausted','availability_nonblocking_close')
 order by run_id desc limit 1 for update;
 if not found then return false; end if;
 new_id:=left(r.run_id,13)||'-r90';
 if exists(select 1 from benchmark_private.runs where run_id=new_id) then return false; end if;
 select event->'data'->'candidate_ids' into candidate_ids from benchmark_private.events where run_id=r.run_id and event->>'kind'='inventory';
 if candidate_ids is null or jsonb_array_length(candidate_ids)=0 then return false; end if;
 if not exists(select 1 from benchmark_private.events where run_id=r.run_id and event->>'kind'='trial') then return false; end if;
 select coalesce(jsonb_agg(jsonb_build_object('model',event->'data'->>'model','phase',event->'data'->>'phase','test',event->'data'->>'test','repeat',(event->'data'->>'repeat')::int) order by identity),'[]'::jsonb)
 into targets from benchmark_private.events where run_id=r.run_id and event->>'kind'='trial'
 and event->'data'->>'status' in ('infra_error','unevaluable','context_overflow');
 select coalesce(jsonb_agg(m order by m),'[]'::jsonb) into missing
 from jsonb_array_elements_text(candidate_ids) x(m) where not exists(
 select 1 from benchmark_private.events e where e.run_id=r.run_id and e.event->>'kind'='trial' and e.event->'data'->>'model'=m);
 insert into benchmark_private.runs(run_id,profile,deadline,max_calls,max_batches,supplement_plan)
 values(new_id,'standard',r.deadline,r.max_calls-r.calls,504,jsonb_build_object('parent_run',r.run_id,'candidate_ids',candidate_ids,'retry_targets',targets,'missing_models',missing))
 on conflict(run_id) do nothing;
 return found;
end $body$;
revoke all on function benchmark_private.queue_supplement() from public,anon,authenticated;

-- Comparable effective baseline: a valid retry can replace only a non-evaluable
-- original. Supplemental stress repeat=100 never enters the primary 260-case score.
create view benchmark_private.effective_trials with (security_invoker=true) as
with observations as (
 select r.run_id as benchmark_run,e.run_id as source_run,e.event,0 as priority
 from benchmark_private.runs r join benchmark_private.events e on e.run_id=r.run_id
 where r.profile='standard' and r.supplement_plan is null and e.event->>'kind'='trial'
 union all
 select r.supplement_plan->>'parent_run',e.run_id,e.event,1
 from benchmark_private.runs r join benchmark_private.events e on e.run_id=r.run_id
 where r.supplement_plan is not null and e.event->>'kind'='trial' and (e.event->'data'->>'repeat')::int<100
), ranked as (
 select *,row_number() over(partition by benchmark_run,event->'data'->>'model',event->'data'->>'phase',event->'data'->>'test',event->'data'->>'repeat'
 order by case when event->'data'->>'status' in ('infra_error','unevaluable','context_overflow') then 1 else 0 end,priority,source_run) rn
 from observations
) select benchmark_run,source_run,event from ranked where rn=1;
revoke all on benchmark_private.effective_trials from public,anon,authenticated;
