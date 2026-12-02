-- Apply after autonomous_controller.sql and after enabling pg_cron, pg_net and Vault.
-- No schedule is created by applying this file.
begin;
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
commit;
-- Explicit activation, only once the worker and credentials have passed qualification:
-- select cron.schedule('nvidia-benchmark-dispatch','*/20 * * * *',
-- $$select benchmark_private.dispatch_due()$$);
-- No HTTP requests are issued when there is no eligible pending work.
