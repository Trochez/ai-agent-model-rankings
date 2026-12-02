-- Staged migration: apply only to a dedicated Supabase Free project after review.
-- No credentials or automatically scheduled work in this migration.
begin;
create schema if not exists benchmark_private;
revoke all on schema benchmark_private from public, anon, authenticated;
create table if not exists benchmark_private.config (
 singleton boolean primary key default true check(singleton),
 token_sha256 text not null check(token_sha256 ~ '^[a-f0-9]{64}$')
);
create table if not exists benchmark_private.runs (
 run_id text primary key check(run_id ~ '^v2-[0-9]{4}-[0-9]{2}-[0-9]{2}(-r[0-9]+)?$'),
 profile text not null check(profile in ('standard','qualification-v1')),
 status text not null default 'queued' check(status in ('queued','running','completed','completed_with_gaps','partial_budget','failed','week_ended')),
 deadline timestamptz not null,
 max_calls integer not null check(max_calls between 1 and 7000),
 max_batches integer not null check(max_batches between 1 and 168),
 calls integer not null default 0 check(calls >= 0 and calls <= max_calls),
 batch integer not null default 0 check(batch >= 0 and batch <= max_batches),
 calls_ceiling integer not null default 0 check(calls_ceiling between calls and max_calls),
 lease_id text,
 lease_until timestamptz,
 summary jsonb,
 check(profile <> 'qualification-v1' or (max_calls <= 200 and max_batches = 1))
);
create unique index if not exists nb_one_active_run on benchmark_private.runs ((true)) where status in ('queued','running');
create table if not exists benchmark_private.events (
 run_id text not null references benchmark_private.runs(run_id),
 identity text not null,
 seq bigint generated always as identity,
 event jsonb not null,
 primary key(run_id,identity),
 unique(seq)
);
alter table benchmark_private.config enable row level security;
alter table benchmark_private.runs enable row level security;
alter table benchmark_private.events enable row level security;
revoke all on all tables in schema benchmark_private from public, anon, authenticated;
create or replace function benchmark_private.verify_token(p_token text) returns void
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
begin
 if p_token is null or length(p_token)<32 or not exists(
 select 1 from benchmark_private.config where singleton and
 token_sha256=encode(sha256(convert_to(p_token,'UTF8')),'hex')) then
 raise exception 'unauthorized';
 end if;
end $$;
revoke all on function benchmark_private.verify_token(text) from public,anon,authenticated;

create or replace function public.nb_claim(p_token text,p_run text,p_lease text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare r benchmark_private.runs%rowtype; n bigint;
begin
 perform benchmark_private.verify_token(p_token);
 if p_lease is null or p_lease !~ '^[a-f0-9]{32}$' then raise exception 'invalid lease'; end if;
 select * into r from benchmark_private.runs where run_id=p_run for update;
 if not found or r.status not in ('queued','running') then return null; end if;
 if r.status='running' and r.lease_until>clock_timestamp() then return null; end if;
 if r.deadline<=clock_timestamp() or left(p_run,13)<>
 'v2-'||to_char(date_trunc('week',timezone('UTC',clock_timestamp())-interval '4 hours'),'YYYY-MM-DD') then
 update benchmark_private.runs set status='week_ended',lease_id=null,lease_until=null where run_id=p_run;
 return null; end if;
 if r.calls>=r.max_calls or r.batch>=r.max_batches then
 update benchmark_private.runs set status='partial_budget',lease_id=null,lease_until=null where run_id=p_run;
 return null; end if;
 update benchmark_private.runs set status='running',batch=batch+1,
 calls_ceiling=least(max_calls,calls+900),lease_id=p_lease,
 lease_until=clock_timestamp()+interval '16 minutes' where run_id=p_run returning * into r;
 select count(*) into n from benchmark_private.events where run_id=p_run;
 return jsonb_build_object('run_id',r.run_id,'lease_id',r.lease_id,'calls',r.calls,'batch',r.batch,
 'calls_ceiling',r.calls_ceiling,'event_count',n,'profile',r.profile,'max_calls',r.max_calls,
 'max_batches',r.max_batches);
end $$;

create or replace function public.nb_reserve(p_token text,p_run text,p_lease text) returns integer
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare n integer;
begin
 perform benchmark_private.verify_token(p_token);
 update benchmark_private.runs set calls=calls+1 where run_id=p_run and lease_id=p_lease
 and status='running' and lease_until>clock_timestamp() and deadline>clock_timestamp()
 and calls<calls_ceiling and calls<max_calls returning calls into n;
 if not found then raise exception 'reservation denied'; end if;
 return n;
end $$;

create or replace function public.nb_append(p_token text,p_run text,p_lease text,p_event jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare r benchmark_private.runs%rowtype; d jsonb; k text; i text; tr jsonb;
begin
 perform benchmark_private.verify_token(p_token);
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
 if (d-array['model','request_model','trial','ok','elapsed_s','error'])<>'{}'::jsonb or d->>'model' is null or (d->>'trial')::integer not between 1 and 3 then raise exception 'invalid probe'; end if;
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

create or replace function public.nb_read_events(p_token text,p_run text,p_lease text,p_offset integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
declare out jsonb;
begin
 perform benchmark_private.verify_token(p_token);
 if p_offset<0 or not exists(select 1 from benchmark_private.runs where run_id=p_run and lease_id=p_lease and status='running' and lease_until>clock_timestamp()) then raise exception 'lease denied'; end if;
 select coalesce(jsonb_agg(event order by seq),'[]'::jsonb) into out from
 (select seq,event from benchmark_private.events where run_id=p_run order by seq offset p_offset limit 100) s;
 return out;
end $$;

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
 if s='completed' and r.profile='qualification-v1' then
 select count(*) into n from benchmark_private.events where run_id=p_run and event->>'kind'='trial'
 and event->'data'->>'status' not in ('infra_error','unevaluable','context_overflow');
 if n<>48 or (select count(*) from benchmark_private.events where run_id=p_run and event->>'kind'='trial')<>48
 or (select count(*) from benchmark_private.events where run_id=p_run and event->>'kind'='probe' and event->'data'->>'ok'='true')<>6
 or p_summary->>'qualification_pass' is distinct from 'true' then raise exception 'qualification not proven'; end if;
 end if;
 update benchmark_private.runs set status=s,lease_id=null,lease_until=null,summary=p_summary where run_id=p_run;
 return s;
end $$;

revoke all on function public.nb_claim(text,text,text),public.nb_reserve(text,text,text),public.nb_append(text,text,text,jsonb),public.nb_read_events(text,text,text,integer),public.nb_finish(text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.nb_claim(text,text,text),public.nb_reserve(text,text,text),public.nb_append(text,text,text,jsonb),public.nb_read_events(text,text,text,integer),public.nb_finish(text,text,text,text,jsonb) to anon;
commit;

-- Activation is separate. Requires pg_cron, pg_net and Vault in the Free project.
-- Store a random >=32-character token in Vault (name nvidia_dispatch_token),
-- store its SHA-256 hex digest in benchmark_private.config, and the same token
-- in Render's BENCHMARK_DISPATCH_TOKEN secret. Never commit any actual value.
-- Only after a reviewed, explicit run insertion, schedule this function:
-- select cron.schedule('nvidia-benchmark-dispatch','*/20 * * * *',
--   $$select benchmark_private.dispatch_due()$$);
-- See autonomous_dispatch.sql.
