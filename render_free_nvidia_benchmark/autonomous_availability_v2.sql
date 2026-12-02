-- Qualification cohort selected by successful probes, independently of official inventory.
create or replace function benchmark_private.valid_qualification_cohort(p_run text) returns boolean
language sql stable security invoker set search_path=pg_catalog,benchmark_private as $$
 with trials as (
   select event->'data'->>'model' as model,event->'data'->>'phase' as phase,count(*) as n
   from benchmark_private.events where run_id=p_run and event->>'kind'='trial' group by 1,2
 ), cohort as (select distinct model from trials),
 probes as (
 select e.event->'data'->>'model' as model,count(*) as n,
 count(*) filter(where e.event->'data'->>'ok'='true') as ok
 from benchmark_private.events e join cohort c on c.model=e.event->'data'->>'model'
 where e.run_id=p_run and e.event->>'kind'='probe' group by 1
 )
 select (select count(*) from cohort)=2
 and (select count(*)=6 and coalesce(bool_and(n=case phase when 'behavior' then 12 when 'anti_loop' then 8 when 'recovery' then 4 else -1 end),false) from trials)
 and (select count(*)=2 and coalesce(bool_and(n=3 and ok=3),false) from probes)
 and not exists (select 1 from cohort where model not in (
 'nvidia/nvidia/nemotron-3.5-lightning-30b-a3b',
 'nvidia/nvidia/nemotron-3.5-bolt-e4b',
 'nvidia/nvidia/nemotron-3-nano-omni-30b-a3b-reasoning',
 'nvidia/poolside/laguna-xs-2.1',
 'nvidia/nvidia/nemotron-3-ultra-550b-a55b',
 'nvidia/minimaxai/minimax-m3.1-flash'))
$$;
revoke all on function benchmark_private.valid_qualification_cohort(text) from public,anon,authenticated;

create or replace function benchmark_private.nb_append(p_token text,p_run text,p_lease text,p_event jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare r benchmark_private.runs%rowtype; d jsonb; k text; i text; tr jsonb;
begin
 perform benchmark_private.verify_worker(p_token);
 select * into r from benchmark_private.runs where run_id=p_run for update;
 if not found or r.status<>'running' or r.lease_id is distinct from p_lease or r.lease_until<=clock_timestamp() then raise exception 'lease denied'; end if;
 if p_event->>'run_id' is distinct from p_run or p_event->>'schema' is distinct from '2'
 or octet_length(p_event::text)>65536 or jsonb_typeof(p_event->'data') is distinct from 'object'
 or (p_event-'schema'-'run_id'-'kind'-'data'-'calls'-'utc'-'process_id'-'call_base'-'process_calls')<>'{}'::jsonb
 or (p_event->>'calls')::integer not between 0 and r.calls then raise exception 'invalid event'; end if;
 d:=p_event->'data'; k:=p_event->>'kind';
 if k='inventory' then
 if (d-array['candidate_ids','started_utc','count'])<>'{}'::jsonb or jsonb_typeof(d->'candidate_ids') is distinct from 'array' then raise exception 'invalid inventory'; end if;
 i:='inventory';
 elsif k='probe' then
 if (d-array['model','request_model','trial','ok','elapsed_s','error'])<>'{}'::jsonb or d->>'model' is null or (d->>'trial')::integer not between 1 and (case when r.profile='standard' then 39 else 3 end) then raise exception 'invalid probe'; end if;
 i:=jsonb_build_array(k,d->>'model',d->>'trial')::text;
 elsif k='trial' then
 if (d-array['model','phase','test','repeat','status','elapsed_s','tool_calls','trace'])<>'{}'::jsonb
 or not (d ?& array['model','phase','test','repeat','status']) or d->>'phase' not in ('behavior','anti_loop','recovery') then raise exception 'invalid trial'; end if;
 if d ? 'trace' then
 if jsonb_typeof(d->'trace')<>'array' then raise exception 'invalid trace'; end if;
 for tr in select value from jsonb_array_elements(d->'trace') loop
 if jsonb_typeof(tr)<>'object' or (tr-array['step','ok','elapsed_s','error','finish_reason','prompt_tokens','completion_tokens','reasoning_tokens','input_chars','retries'])<>'{}'::jsonb then raise exception 'invalid trace fields'; end if;
 end loop; end if;
 i:=jsonb_build_array(k,d->>'model',d->>'phase',d->>'test',d->>'repeat')::text;
 else raise exception 'invalid kind'; end if;
 insert into benchmark_private.events(run_id,identity,event) values(p_run,i,p_event);
 return true;
end $$;


create or replace function benchmark_private.nb_finish(p_token text,p_run text,p_lease text,p_status text,p_summary jsonb) returns text
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare r benchmark_private.runs%rowtype; s text; n integer;
begin
 perform benchmark_private.verify_worker(p_token);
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
 or (r.profile='qualification-v1' and (select count(*) from benchmark_private.events where run_id=p_run and event->>'kind'='probe' and event->'data'->>'ok'='true')<>6)
 or (r.profile='qualification-resume-v1' and not benchmark_private.valid_qualification_cohort(p_run))
 or p_summary->>'qualification_pass' is distinct from 'true' then raise exception 'qualification not proven'; end if;
 end if;
 update benchmark_private.runs set status=s,lease_id=null,lease_until=null,summary=p_summary where run_id=p_run;
 return s;
end $$;



create or replace function benchmark_private.dispatch_due() returns bigint
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare selected_run text; dispatch_token text; request_id bigint;
begin
 -- Finalize only expired/inactive leases, never interrupt an active worker.
 update benchmark_private.runs set status='week_ended',lease_id=null,lease_until=null
 where (status='queued' or (status='running' and lease_until<=clock_timestamp()))
 and (deadline<=clock_timestamp() or left(run_id,13)<>
 'v2-'||to_char(date_trunc('week',timezone('UTC',clock_timestamp())-interval '4 hours'),'YYYY-MM-DD'));
 update benchmark_private.runs set status='partial_budget',lease_id=null,lease_until=null
 where (status='queued' or (status='running' and lease_until<=clock_timestamp()))
 and (calls>=max_calls or batch>=max_batches);
 select run_id into selected_run from benchmark_private.runs
 where (status='queued' or (status='running' and lease_until<=clock_timestamp()))
 and deadline>clock_timestamp() and calls<max_calls and batch<max_batches
 and (status='running' or coalesce((summary->>'next_dispatch_utc')::timestamptz,'-infinity'::timestamptz)<=clock_timestamp())
 order by run_id limit 1;
 if not found then return null; end if;
 select decrypted_secret into dispatch_token from vault.decrypted_secrets
 where name='nvidia_dispatch_token' limit 1;
 perform benchmark_private.verify_token(dispatch_token);
 select net.http_post(
 url:='https://nvidia-ranking-free-benchmark.onrender.com/batch/dispatch',
 headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||dispatch_token),
 body:=jsonb_build_object('run_id',selected_run),
 timeout_milliseconds:=120000) into request_id;
 return request_id;
end $$;
revoke all on function benchmark_private.dispatch_due() from public,anon,authenticated;

-- One-time promotion for the explicitly authorized current-week run.
-- All results remain in the durable ledger. Fail closed unless the live
-- qualification proves two distinct processes, exact coverage and restore.
create or replace function benchmark_private.promote_qualified_run() returns boolean
language plpgsql security invoker set search_path=pg_catalog,benchmark_private as $$
declare q benchmark_private.runs%rowtype;
  week_start timestamptz;
  counts_ok boolean;
begin
 select * into q from benchmark_private.runs where run_id='v2-2026-11-30-r3' for update;
 if not found or q.profile<>'qualification-resume-v1' or q.status<>'completed'
 or q.batch<>2 or q.calls not between 1 and 200
 or q.summary->>'qualification_pass' is distinct from 'true'
 or q.summary->>'restored_trials' is distinct from '24'
 or q.summary->>'checkpoint_source' is distinct from 'supabase_ledger' then return false; end if;
 if exists(select 1 from benchmark_private.runs where run_id='v2-2026-11-30-r4' or status in ('queued','running')) then return false; end if;
 week_start := (date_trunc('week',timezone('UTC',clock_timestamp())-interval '4 hours')+interval '4 hours') at time zone 'UTC';
 if to_char(week_start at time zone 'UTC','YYYY-MM-DD')<>'2026-11-30' then return false; end if;
 if not benchmark_private.valid_qualification_cohort(q.run_id)
 or (select count(*) from benchmark_private.events where run_id=q.run_id and event->>'kind'='inventory')<>1
 or (select count(*) from benchmark_private.events where run_id=q.run_id and event->>'kind'='trial'
 and event->'data'->>'status' not in ('infra_error','unevaluable','context_overflow'))<>48 then return false; end if;
 select count(*)=2 and coalesce(bool_and(n=24),false) into counts_ok from (
 select event->>'process_id' as pid,count(*) as n from benchmark_private.events
 where run_id=q.run_id and event->>'kind'='trial' and event->>'process_id' ~ '^[a-f0-9]{32}$' group by 1
 ) s;
 if not counts_ok then return false; end if;
 insert into benchmark_private.runs(run_id,profile,deadline,max_calls,max_batches)
 values('v2-2026-11-30-r4','standard',week_start+interval '7 days',7000,168);
 return true;
end $$;
revoke all on function benchmark_private.promote_qualified_run() from public,anon,authenticated;
create or replace function benchmark_private.tick() returns bigint
language plpgsql security invoker set search_path=pg_catalog,benchmark_private as $$
begin
 perform benchmark_private.promote_qualified_run();
 return benchmark_private.dispatch_due();
end $$;
revoke all on function benchmark_private.tick() from public,anon,authenticated;
