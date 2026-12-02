-- One-time promotion for the explicitly authorized current-week run.
-- All results remain in the durable ledger. Fail closed unless the live
-- qualification proves two distinct processes, exact coverage and restore.
create or replace function benchmark_private.promote_qualified_run() returns boolean
language plpgsql security invoker set search_path=pg_catalog,benchmark_private as $$
declare q benchmark_private.runs%rowtype;
  week_start timestamptz;
  counts_ok boolean;
begin
 select * into q from benchmark_private.runs where run_id='v2-2026-11-30-r2' for update;
 if not found or q.profile<>'qualification-resume-v1' or q.status<>'completed'
 or q.batch<>2 or q.calls not between 1 and 200
 or q.summary->>'qualification_pass' is distinct from 'true'
 or q.summary->>'restored_trials' is distinct from '24'
 or q.summary->>'checkpoint_source' is distinct from 'supabase_ledger' then return false; end if;
 if exists(select 1 from benchmark_private.runs where run_id='v2-2026-11-30-r3' or status in ('queued','running')) then return false; end if;
 week_start := (date_trunc('week',timezone('UTC',clock_timestamp())-interval '4 hours')+interval '4 hours') at time zone 'UTC';
 if to_char(week_start at time zone 'UTC','YYYY-MM-DD')<>'2026-11-30' then return false; end if;
 if (select count(*) from benchmark_private.events where run_id=q.run_id)<>55
 or (select count(*) from benchmark_private.events where run_id=q.run_id and event->>'kind'='inventory')<>1
 or (select count(*) from benchmark_private.events where run_id=q.run_id and event->>'kind'='probe' and event->'data'->>'ok'='true')<>6
 or (select count(*) from benchmark_private.events where run_id=q.run_id and event->>'kind'='trial'
 and event->'data'->>'status' not in ('infra_error','unevaluable','context_overflow'))<>48 then return false; end if;
 select count(*)=2 and coalesce(bool_and(n=24),false) into counts_ok from (
 select event->>'process_id' as pid,count(*) as n from benchmark_private.events
 where run_id=q.run_id and event->>'kind'='trial' and event->>'process_id' ~ '^[a-f0-9]{32}$' group by 1
 ) s;
 if not counts_ok then return false; end if;
 select count(*)=6 and coalesce(bool_and(
 model in ('nvidia/nvidia/nemotron-3.5-lightning-30b-a3b','nvidia/nvidia/nemotron-3-ultra-550b-a55b')
 and n=case phase when 'behavior' then 12 when 'anti_loop' then 8 when 'recovery' then 4 else -1 end),false)
 into counts_ok from (
 select event->'data'->>'model' as model,event->'data'->>'phase' as phase,count(*) as n
 from benchmark_private.events where run_id=q.run_id and event->>'kind'='trial' group by 1,2
 ) s;
 if not counts_ok then return false; end if;
 insert into benchmark_private.runs(run_id,profile,deadline,max_calls,max_batches)
 values('v2-2026-11-30-r3','standard',week_start+interval '7 days',7000,168);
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
