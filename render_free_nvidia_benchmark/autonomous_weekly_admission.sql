-- Weekly autonomous admission. No credentials, network calls, or paid resources added.
-- Schedule boundary: Monday 04:00 UTC = Sunday 23:00 Colombia.
create or replace function benchmark_private.week_start(p_at timestamptz)
returns timestamptz language sql immutable strict set search_path to 'pg_catalog' as $f$
 select (date_trunc('week',timezone('UTC',p_at)-interval '4 hours')+interval '4 hours') at time zone 'UTC'
$f$;
revoke all on function benchmark_private.week_start(timestamptz) from public,anon,authenticated;

create or replace function benchmark_private.queue_weekly_benchmark()
returns boolean language plpgsql set search_path to 'pg_catalog','benchmark_private' as $f$
declare w timestamptz; wid text; q benchmark_private.runs%rowtype;
begin
 if not pg_try_advisory_xact_lock(20261215,1701) then return false; end if;
 w:=benchmark_private.week_start(clock_timestamp());
 wid:='v2-'||to_char(w at time zone 'UTC','YYYY-MM-DD');
 -- Catch up the current week only. Past observations cannot be recreated.
 if w+interval '7 days'<=clock_timestamp()+interval '30 minutes' then return false; end if;
 if exists(select 1 from benchmark_private.runs where status in ('queued','running')) then return false; end if;
 if exists(select 1 from benchmark_private.runs where left(run_id,13)=wid and profile='standard') then return false; end if;
 -- Reuse the proven infrastructure gate, NOT prior model availability.
 select * into q from benchmark_private.runs where run_id='v2-2026-11-30-r3';
 if not found or q.status<>'completed' or q.profile<>'qualification-resume-v1' or q.batch<>2
 or q.calls not between 1 and 200 or q.summary->>'qualification_pass' is distinct from 'true'
 or q.summary->>'restored_trials' is distinct from '24'
 or q.summary->>'checkpoint_source' is distinct from 'supabase_ledger'
 or not benchmark_private.valid_qualification_cohort(q.run_id) then return false; end if;
 if (select count(*) from benchmark_private.events where run_id=q.run_id and event->>'kind'='trial')<>48
 or (select count(*) from benchmark_private.events where run_id=q.run_id and event->>'kind'='trial'
 and event->'data'->>'status' not in ('infra_error','unevaluable','context_overflow'))<>48
 or (select count(*) from (select event->>'process_id' pid from benchmark_private.events
 where run_id=q.run_id and event->>'kind'='trial' and event->>'process_id' ~ '^[a-f0-9]{32}$'
 group by 1 having count(*)=24) s)<>2 then return false; end if;
 insert into benchmark_private.runs(run_id,profile,deadline,max_calls,max_batches)
 values(wid||'-r1','standard',w+interval '7 days',7000,504)
 on conflict do nothing;
 return found;
end $f$;
revoke all on function benchmark_private.queue_weekly_benchmark() from public,anon,authenticated;

create or replace function benchmark_private.tick()
returns bigint language plpgsql set search_path to 'pg_catalog','benchmark_private' as $f$
declare request_id bigint;
begin
 -- Serialized controller; dispatch_due also finalizes expired inactive runs.
 if not pg_try_advisory_xact_lock(20261215,1701) then return null; end if;
 request_id:=benchmark_private.dispatch_due();
 if request_id is not null then return request_id; end if;
 perform benchmark_private.queue_supplement();
 perform benchmark_private.queue_weekly_benchmark();
 return benchmark_private.dispatch_due();
end $f$;
revoke all on function benchmark_private.tick() from public,anon,authenticated;

-- Read-only audit: missing historical weeks are explicitly visible, never invented.
create or replace view benchmark_private.weekly_schedule_status with (security_invoker=true) as
select w.week_start, w.week_start+interval '7 days' as deadline,
 'v2-'||to_char(w.week_start at time zone 'UTC','YYYY-MM-DD') as week_id,
 case when r.run_id is not null then r.status
 when w.week_start<benchmark_private.week_start(clock_timestamp()) then 'missed'
 else 'not_started' end as status, r.run_id, r.calls
from generate_series('2026-11-30 04:00:00+00'::timestamptz,
 benchmark_private.week_start(clock_timestamp()),interval '7 days') w(week_start)
left join lateral (select run_id,status,calls from benchmark_private.runs
 where profile='standard' and supplement_plan is null
 and left(run_id,13)='v2-'||to_char(w.week_start at time zone 'UTC','YYYY-MM-DD')
 order by run_id desc limit 1) r on true;
revoke all on benchmark_private.weekly_schedule_status from public,anon,authenticated;
